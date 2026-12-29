import assert from 'node:assert/strict'
import { createPublicKey, generateKeyPairSync, verify } from 'node:crypto'
import { once } from 'node:events'
import http2 from 'node:http2'
import { test } from 'node:test'
import { caller, configFrom, createRelay, Limit, parseNote, payload } from './relay.mjs'

const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' })
const pem = privateKey.export({ type: 'pkcs8', format: 'pem' })
const token = 'ab'.repeat(32)
const note = { token, sealed: 'c2VhbGVk', collapse: 'n-1', sound: true }

/** Apple, as far as the relay sees it. */
async function apple(answer = () => [200]) {
  const got = [], sessions = new Set()
  const server = http2.createServer()
  server.on('session', (s) => { sessions.add(s); s.on('close', () => sessions.delete(s)) })
  server.on('stream', (stream, headers) => {
    let body = ''
    stream.on('data', (d) => { body += d }).on('end', () => {
      got.push({ headers, body: JSON.parse(body) })
      const [status, reason] = answer(got.length)
      stream.respond({ ':status': status })
      stream.end(reason ? JSON.stringify({ reason }) : '')
    })
  })
  server.listen(0)
  await once(server, 'listening')
  return { got, url: `http://localhost:${server.address().port}`, hangUp: () => sessions.forEach((s) => s.destroy()), close: () => { sessions.forEach((s) => s.destroy()); server.close() } }
}

async function relay(t, extra) {
  const server = createRelay({ key: privateKey, keyId: 'KEY', teamId: 'TEAM', topic: 'app', ...extra })
  server.listen(0)
  await once(server, 'listening')
  t.after(() => { server.closeAllConnections(); server.close() })
  const url = `http://localhost:${server.address().port}`
  return { url, post: (body, headers = {}) => fetch(`${url}/v1/push`, { method: 'POST', body: typeof body === 'string' ? body : JSON.stringify(body), headers }).then(async (r) => ({ status: r.status, ...(await r.json()) })) }
}

test('a note goes to Apple as it came, signed', async (t) => {
  const a = await apple(), live = await apple()
  t.after(() => { a.close(); live.close() })
  const r = await relay(t, { hosts: { live: live.url, sandbox: a.url } })
  assert.deepEqual(await r.post({ ...note, sandbox: true }), { status: 200, ok: true })
  assert.equal(live.got.length, 0)
  const { headers, body } = a.got[0]
  assert.equal(headers[':path'], `/3/device/${token}`)
  assert.equal(headers['apns-topic'], 'app')
  assert.equal(headers['apns-collapse-id'], 'n-1')
  assert.equal(body.sealed, note.sealed)
  assert.equal(body.aps['mutable-content'], 1)
  assert.equal(body.aps.sound, 'default')
  const [head, claims, mark] = headers.authorization.replace('bearer ', '').split('.')
  assert.ok(verify('sha256', Buffer.from(`${head}.${claims}`), { key: createPublicKey(privateKey), dsaEncoding: 'ieee-p1363' }, Buffer.from(mark, 'base64url')))
  assert.deepEqual(JSON.parse(Buffer.from(head, 'base64url')), { alg: 'ES256', kid: 'KEY' })
  assert.equal(JSON.parse(Buffer.from(claims, 'base64url')).iss, 'TEAM')
  // The same signature again, and a connection Apple hung up doesn't lose a note.
  await r.post(note)
  live.hangUp()
  await new Promise((f) => setTimeout(f, 50))
  assert.equal((await r.post(note)).status, 200)
  assert.equal(live.got[0].headers.authorization, headers.authorization)
  assert.equal(live.got.length, 2)
})

test('it tells who is gone, and what else went wrong', async (t) => {
  t.mock.method(console, 'error', () => {})
  const answers = [[410, 'Unregistered'], [400, 'BadDeviceToken'], [403, 'InvalidProviderToken'], [429, 'TooManyRequests'], [500], [400, 'DeviceTokenNotForTopic']]
  const a = await apple((n) => answers[n - 1])
  t.after(a.close)
  const r = await relay(t, { hosts: { live: a.url, sandbox: a.url } })
  const got = []
  for (const _ of answers) got.push((await r.post(note)).status)
  assert.deepEqual(got, [410, 410, 502, 429, 502, 502])
  for (const call of console.error.mock.calls) assert.ok(!call.arguments.join(' ').includes(token))
  const nobody = await relay(t, { hosts: { live: 'http://localhost:1', sandbox: 'http://localhost:1' } })
  assert.equal((await nobody.post(note)).status, 502)
})

test('anything else is refused', async (t) => {
  const r = await relay(t, { hosts: { live: 'http://localhost:1', sandbox: 'http://localhost:1' } })
  for (const bad of ['', '[]', 'null', '{"token":1}', { ...note, token: 'xyz' }, { ...note, token: `${token}/../x` }, { ...note, sealed: 'a b' },
    { ...note, sealed: 'A'.repeat(3401) }, { ...note, collapse: 'a\nb' }, { ...note, sandbox: 'yes' }]) assert.equal((await r.post(bad)).status, 400, JSON.stringify(bad))
  assert.equal((await r.post('x'.repeat(9000))).status, 413)
  assert.equal((await fetch(`${r.url}/v1/push`)).status, 405)
  assert.equal((await fetch(`${r.url}/`)).status, 404)
  assert.deepEqual(await (await fetch(`${r.url}/health`)).json(), { ok: true, mode: 'apple' })
  assert.ok(Buffer.byteLength(payload(parseNote(JSON.stringify({ ...note, sealed: 'A'.repeat(3400) })))) <= 4096)
})

test('nobody gets more than their share', async (t) => {
  const a = await apple()
  t.after(a.close)
  const hosts = { live: a.url, sandbox: a.url }
  const one = await relay(t, { hosts, perToken: 2 })
  assert.deepEqual([(await one.post(note)).status, (await one.post(note)).status, (await one.post(note)).status], [200, 200, 429])
  assert.equal((await one.post({ ...note, token: 'cd'.repeat(32) })).status, 200)
  // Behind a proxy each caller counts alone, and can't pose as another.
  const two = await relay(t, { hosts, perAddress: 1, trustProxy: true })
  const other = { ...note, token: 'ef'.repeat(32) }
  assert.equal((await two.post(note, { 'x-forwarded-for': '1.1.1.1' })).status, 200)
  assert.equal((await two.post(other, { 'x-forwarded-for': '9.9.9.9, 1.1.1.1' })).status, 429)
  // An iPhone Apple knows isn't shut out by the others at its address.
  assert.equal((await two.post(note, { 'x-forwarded-for': '1.1.1.1' })).status, 200)
  assert.equal((await two.post(note, { 'x-forwarded-for': '2.2.2.2' })).status, 200)
  // Made-up iPhones are cut off early, and take nobody's place.
  const none = await apple(() => [400, 'BadDeviceToken'])
  t.after(none.close)
  const three = await relay(t, { hosts: { live: none.url, sandbox: none.url }, perBad: 2 })
  const tries = []
  for (const n of ['11', '22', '33']) tries.push((await three.post({ ...note, token: n.repeat(32) })).status)
  assert.deepEqual(tries, [410, 410, 429])
  const mixed = await apple(() => (mixed.known-- > 0 ? [200] : [400, 'BadDeviceToken']))
  mixed.known = 1
  t.after(mixed.close)
  const four = await relay(t, { hosts: { live: mixed.url, sandbox: mixed.url }, perBad: 1 })
  assert.equal((await four.post(note)).status, 200)
  assert.equal((await four.post({ ...note, token: '11'.repeat(32) })).status, 410)
  assert.equal((await four.post({ ...note, token: '22'.repeat(32) })).status, 429)
  mixed.known = 1
  assert.equal((await four.post(note)).status, 200)
  const small = new Limit(1, 1000, () => 0, 2)
  assert.deepEqual(['a', 'b', 'c', 'c', 'a'].map((k) => small.take(k)), [true, true, true, false, true])
  assert.equal(small.size, 2)
  assert.equal(caller('2001:db8:1:2:aaaa::1'), caller('2001:db8:1:2::9'))
  assert.notEqual(caller('2001:db8:1:2::1'), caller('2001:db8:1:3::1'))
  assert.deepEqual(['::ffff:1.2.3.4', '1.2.3.4', '::1'].map(caller), ['1.2.3.4', '1.2.3.4', '0:0:0:0'])
  let now = 0
  const limit = new Limit(1, 1000, () => now)
  for (let i = 0; i < 100; i++) limit.take(i)
  now = 1000
  assert.ok(limit.take(1) && limit.size === 1)
})

test('a dead connection to Apple is given up', async (t) => {
  // The first takes the note and never answers.
  let sessions = 0
  const s = http2.createServer()
  s.on('session', () => { sessions++ })
  s.on('stream', (stream) => { stream.on('error', () => {}); if (sessions > 1) { stream.respond({ ':status': 200 }); stream.end() } })
  s.listen(0)
  await once(s, 'listening')
  t.after(() => s.close())
  const url = `http://localhost:${s.address().port}`
  const r = await relay(t, { hosts: { live: url, sandbox: url }, patience: 150 })
  assert.equal((await r.post(note)).status, 200)
  assert.equal(sessions, 2)
})

test('one relay can pass on to another', async (t) => {
  const a = await apple((n) => (n === 1 ? [200] : [410, 'Unregistered']))
  t.after(a.close)
  const last = await relay(t, { hosts: { live: a.url, sandbox: a.url } })
  const first = await relay(t, { upstream: last.url })
  assert.equal((await first.post(note)).status, 200)
  assert.equal(a.got[0].body.sealed, note.sealed)
  assert.equal((await first.post(note)).status, 410)
  assert.equal((await (await relay(t, { upstream: 'http://localhost:1' })).post(note)).status, 502)
})

test('its settings', () => {
  const c = configFrom({ APNS_KEY: pem.replaceAll('\n', '\\n'), APNS_KEY_ID: 'K', APNS_TEAM_ID: 'T' })
  assert.deepEqual([c.port, c.topic, c.key.asymmetricKeyType], [8080, 'dev.corral.Corral', 'ec'])
  assert.equal(configFrom({ UPSTREAM: 'https://relay.example/', PORT: '9' }).upstream, 'https://relay.example')
  assert.throws(() => configFrom({ UPSTREAM: 'http://relay.example' }), /https/)
  assert.throws(() => configFrom({}), /APNS_KEY is missing/)
})
