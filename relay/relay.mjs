// Corral's push relay: hands notes to Apple for the iPhone app. Notes come sealed (only the phone has the key), so
// neither the relay nor Apple can read them. Nothing is stored; tokens and notes are never logged. No dependencies.
import { createPrivateKey, sign } from 'node:crypto'
import { readFileSync } from 'node:fs'
import http from 'node:http'
import http2 from 'node:http2'
import { pathToFileURL } from 'node:url'

const MAX_BODY = 8 << 10
const MAX_SEALED = 3400
const DAY = 86_400_000
/** Apple wants the same one for 20 to 60 minutes. */
const JWT_LIFE = 40 * 60_000
const APPLE = { live: 'https://api.push.apple.com', sandbox: 'https://api.sandbox.push.apple.com' }
/** The phone took the app off, or never had this token: whoever asked forgets it. */
const GONE = new Set(['Unregistered', 'BadDeviceToken', 'ExpiredToken'])

export function configFrom(env) {
  const port = Number(env.PORT || 8080)
  const common = { port, trustProxy: env.TRUST_PROXY === '1' }
  if (env.UPSTREAM) {
    const upstream = new URL(env.UPSTREAM)
    if (upstream.protocol !== 'https:' && upstream.hostname !== 'localhost') throw new Error('UPSTREAM must be https')
    return { ...common, upstream: upstream.href.replace(/\/+$/, '') }
  }
  const pem = env.APNS_KEY_FILE ? readFileSync(env.APNS_KEY_FILE, 'utf8') : env.APNS_KEY?.replaceAll('\\n', '\n')
  for (const [name, value] of Object.entries({ APNS_KEY: pem, APNS_KEY_ID: env.APNS_KEY_ID, APNS_TEAM_ID: env.APNS_TEAM_ID })) {
    if (!value) throw new Error(`${name} is missing. Set it, or UPSTREAM to pass notes on to another relay.`)
  }
  return { ...common, key: createPrivateKey(pem), keyId: env.APNS_KEY_ID, teamId: env.APNS_TEAM_ID, topic: env.APNS_TOPIC || 'dev.corral.Corral' }
}

/** Counts per key in fixed windows; old windows go, so it can't grow for good. */
export class Limit {
  #counts = new Map()
  #window = 0
  constructor(most, span, now = Date.now, room = 100_000) { Object.assign(this, { most, span, now, room }) }
  get size() { return this.#counts.size }
  /** False once `key` had its share. */
  take(key) {
    if (!this.left(key)) return false
    const n = (this.#counts.get(key) ?? 0) + 1
    // A flood of keys drops the oldest, and never shuts others out.
    if (n === 1 && this.#counts.size >= this.room) this.#counts.delete(this.#counts.keys().next().value)
    this.#counts.set(key, n)
    return true
  }
  has(key) { return this.left(key) && this.#counts.has(key) }
  /** Whether it has any, without taking it. */
  left(key) {
    const window = Math.floor(this.now() / this.span)
    if (window !== this.#window) { this.#counts.clear(); this.#window = window }
    return (this.#counts.get(key) ?? 0) < this.most
  }
}

/** Who counts as one caller: an IPv6 network is one. */
export function caller(address) {
  const a = address.replace(/^::ffff:(?=\d+\.)/i, '').replace(/%.*$/, '')
  if (!a.includes(':')) return a
  const [head, tail] = a.split('::'), start = head ? head.split(':') : [], end = tail ? tail.split(':') : []
  const all = tail === undefined ? start : [...start, ...Array(Math.max(0, 8 - start.length - end.length)).fill('0'), ...end]
  return all.slice(0, 4).map((p) => (parseInt(p, 16) || 0).toString(16)).join(':')
}

/** The request, checked; null: not one. */
export function parseNote(text) {
  let m
  try { m = JSON.parse(text) } catch { return null }
  if (typeof m !== 'object' || m === null) return null
  const { token, sandbox = false, sealed, collapse, sound = false } = m
  if (typeof token !== 'string' || !/^(?:[0-9a-f]{2}){32,100}$/.test(token)) return null
  if (typeof sealed !== 'string' || sealed.length > MAX_SEALED || !/^[A-Za-z0-9+/]+={0,2}$/.test(sealed)) return null
  if (collapse !== undefined && (typeof collapse !== 'string' || !/^[A-Za-z0-9._-]{1,64}$/.test(collapse))) return null
  if (typeof sandbox !== 'boolean' || typeof sound !== 'boolean') return null
  return { token, sandbox, sealed, collapse, sound }
}

/** What Apple gets. The text shows only if the phone can't open the note. */
export function payload(note) {
  return JSON.stringify({
    aps: { alert: { title: 'Corral', body: 'Something needs a look.' }, 'mutable-content': 1, ...(note.sound && { sound: 'default' }) },
    sealed: note.sealed,
  })
}

class Apple {
  #sessions = new Map()
  #jwt = null
  constructor(config) { this.config = config; this.hosts = config.hosts ?? APPLE }

  #token() {
    const now = Date.now()
    if (!this.#jwt || now - this.#jwt.made > JWT_LIFE) {
      const part = (o) => Buffer.from(JSON.stringify(o)).toString('base64url')
      const head = `${part({ alg: 'ES256', kid: this.config.keyId })}.${part({ iss: this.config.teamId, iat: Math.floor(now / 1000) })}`
      const mark = sign('sha256', Buffer.from(head), { key: this.config.key, dsaEncoding: 'ieee-p1363' })
      this.#jwt = { made: now, text: `${head}.${mark.toString('base64url')}` }
    }
    return this.#jwt.text
  }

  #session(host) {
    const known = this.#sessions.get(host)
    if (known && !known.closed && !known.destroyed) return known
    const s = http2.connect(host)
    const drop = () => { if (this.#sessions.get(host) === s) this.#sessions.delete(host) }
    s.on('error', drop).on('close', drop).on('goaway', () => { drop(); s.close() })
    s.setTimeout(30 * 60_000, () => s.close())
    // An open connection alone doesn't keep the process.
    s.unref()
    this.#sessions.set(host, s)
    return s
  }

  async send(note) {
    try { return await this.#ask(note) } catch {
      // Apple had closed the connection meanwhile: once more, on a new one.
      return await this.#ask(note).catch(() => ({ status: 502, error: 'Apple can’t be reached.' }))
    }
  }

  #ask(note) {
    return new Promise((resolve, reject) => {
      const session = this.#session(note.sandbox ? this.hosts.sandbox : this.hosts.live)
      const stream = session.request({
        ':method': 'POST', ':path': `/3/device/${note.token}`, authorization: `bearer ${this.#token()}`,
        'apns-topic': this.config.topic, 'apns-push-type': 'alert', 'apns-priority': '10',
        'apns-expiration': String(Math.floor((Date.now() + DAY) / 1000)), ...(note.collapse && { 'apns-collapse-id': note.collapse }),
      })
      let status = 0, body = ''
      // No answer: the connection may be long dead. Two tries fit in what callers wait.
      stream.setTimeout(this.config.patience ?? 7_000, () => session.destroy(new Error('no answer')))
      stream.setEncoding('utf8')
      stream.on('response', (h) => { status = h[':status'] })
      stream.on('data', (d) => { if (body.length < 4096) body += d })
      stream.on('error', reject)
      stream.on('close', () => { if (status) resolve(this.#answer(status, body)); else reject(new Error('no answer')) })
      stream.end(payload(note))
    })
  }

  #answer(status, body) {
    if (status === 200) return { status: 200 }
    let reason = ''
    try { reason = String(JSON.parse(body).reason) } catch { /* no reason given */ }
    if (GONE.has(reason)) return { status: 410, error: reason }
    if (reason === 'ExpiredProviderToken') this.#jwt = null
    if (status !== 429) console.error(`Apple refused a note: ${status} ${reason.replace(/[^A-Za-z]/g, '').slice(0, 60)}`)
    return { status: status === 429 ? 429 : 502, error: status === 429 ? 'Too many notes.' : 'Apple refused the note.' }
  }

  close() { for (const s of this.#sessions.values()) s.close() }
}

/** Passes notes on, as they are, to a relay that has the app's key. */
class Upstream {
  constructor(config) { this.url = config.upstream + '/v1/push' }
  async send(note) {
    try {
      const r = await fetch(this.url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(note),
        redirect: 'error', signal: AbortSignal.timeout(15_000) })
      await r.body?.cancel()
      if (r.status === 200) return { status: 200 }
      if (r.status === 410) return { status: 410, error: 'Unregistered' }
      return r.status === 429 ? { status: 429, error: 'Too many notes.' } : { status: 502, error: 'The next relay refused the note.' }
    } catch { return { status: 502, error: 'The next relay can’t be reached.' } }
  }
  close() {}
}

export function createRelay(config) {
  const out = config.upstream ? new Upstream(config) : new Apple(config)
  const perToken = new Limit(config.perToken ?? 30, 60_000), perDay = new Limit(config.perDay ?? 1000, DAY), perAddress = new Limit(config.perAddress ?? 120, 60_000)
  /** Addresses Apple doesn't know: someone makes them up. */
  const bad = new Limit(config.perBad ?? 30, 3_600_000)
  /** Tokens Apple took lately: an address many share, such as another relay's, isn't shut for them by one who makes them up. */
  const good = new Limit(Infinity, 7 * DAY)

  function address(req) {
    // The last one is the proxy's own word, those before it the caller's.
    const through = config.trustProxy && req.headers['x-forwarded-for']?.split(',').at(-1).trim()
    return caller(through || req.socket.remoteAddress || '')
  }

  async function handle(req) {
    if (req.method === 'GET' && req.url === '/health') return { status: 200, mode: config.upstream ? 'forward' : 'apple' }
    if (req.url !== '/v1/push') return { status: 404, error: 'Nothing here.' }
    if (req.method !== 'POST') return { status: 405, error: 'POST only.' }
    const from = address(req)
    let body = '', size = 0
    req.setEncoding('utf8')
    for await (const part of req) {
      size += part.length
      if (size > MAX_BODY) return { status: 413, error: 'Too long.' }
      body += part
    }
    const note = parseNote(body)
    if (!note) return { status: perAddress.take(from) ? 400 : 429, error: 'Not a note.' }
    if (!good.has(note.token) && (!bad.left(from) || !perAddress.take(from))) return { status: 429, error: 'Too many notes.' }
    if (!perDay.left(note.token) || !perToken.take(note.token)) return { status: 429, error: 'Too many notes.' }
    const answer = await out.send(note)
    if (answer.status === 200) { perDay.take(note.token); good.take(note.token) }
    if (answer.status === 410) bad.take(from)
    return answer
  }

  const server = http.createServer({ requestTimeout: 15_000, headersTimeout: 10_000, maxHeaderSize: 8 << 10 }, (req, res) => {
    handle(req).catch(() => ({ status: 400, error: 'Cut short.' })).then(({ status, ...rest }) => {
      if (res.destroyed) return
      const text = JSON.stringify({ ok: status === 200, ...rest })
      res.writeHead(status, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(text), 'cache-control': 'no-store', ...(status === 413 && { connection: 'close' }) })
      res.end(text)
    })
  })
  server.maxConnections = 2000
  server.on('close', () => out.close())
  return server
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let config
  try { config = configFrom(process.env) } catch (e) { console.error(e.message); process.exit(1) }
  const server = createRelay(config)
  server.listen(config.port, () => console.log(`corral relay on port ${config.port}, ${config.upstream ? `passing notes on to ${new URL(config.upstream).host}` : `for ${config.topic}`}`))
  for (const s of ['SIGTERM', 'SIGINT']) process.on(s, () => { server.close(() => process.exit(0)); server.closeIdleConnections(); setTimeout(() => process.exit(0), 5000).unref() })
}
