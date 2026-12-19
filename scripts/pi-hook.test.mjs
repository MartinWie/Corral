// node --test scripts/pi-hook.test.mjs (Node 22.13+). Exercise the shipped source offline.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { createHash } from 'node:crypto'
import { stripVTControlCharacters } from 'node:util'
import { setImmediate as tick } from 'node:timers/promises'

const swift = readFileSync(new URL('../Sources/CorralCore/Integrations.swift', import.meta.url), 'utf8')
const source = swift.split('let piExtension = #"""\n')[1].split('\n    """#')[0].replace(/^    /gm, '')
const hook = stripTypeScriptTypes(source).replace(/^import .*$/gm, '').replace('export default function', 'return function')
const factory = new Function('net', 'runtime', 'process', 'Type', 'homedir', 'createHash', 'stripVTControlCharacters', hook)
const child = '11111111-2222-3333-4444-555555555555'
const parent = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
function fixture(VERSION = '1.10.0') {
  const events = {}, calls = [], messages = [], waits = []
  const net = { createConnection: () => ({ on() { return this }, setTimeout() {}, end(line) { calls.push(JSON.parse(line)) } }) }
  const Type = new Proxy({}, { get: () => () => ({}) })
  const on = (name, fn) => { events[name] = fn }
  const tools = {}, commands = [], status = {id:child, parent, state:'working'}
  const pi = {
    on, events: {on}, registerTool(t) { tools[t.name] = t },
    sendMessage(m, o) { messages.push([m.content, o]) },
    async exec(_, args, {signal}) {
      commands.push(args)
      if (args[0] === 'status') return {code:0, stdout:JSON.stringify({ok:true, session:status})}
      if (args[0] === 'spawn') return {code:0, stdout: JSON.stringify({ok:true, session:{id:child, parent}})}
      assert.equal(args[0], 'wait')
      return new Promise(resolve => {
        waits.push(state => resolve({stdout:JSON.stringify({ok:true, session:{id:child, state}})}))
        signal.addEventListener('abort', () => resolve({stdout:''}), { once:true })
      })
    },
  }
  const resizes = new Set()
  const stdout = { on(e, fn) { if (e === 'resize') resizes.add(fn) }, off(e, fn) { if (e === 'resize') resizes.delete(fn) } }
  factory(net, {VERSION}, {cwd: () => '/', env:{CORRAL_SURFACE_ID:'test', CORRAL_SOCKET:'mock', CORRAL_SESSION:parent}, stdout}, Type, () => '', createHash, stripVTControlCharacters)(pi)
  let input
  const selector = { body:'Action', render: () => ['─', '', ' Confirm', ' ' + selector.body, '', ' → Yes', ' No', '', ' hints', '', '─'] }
  const ctx = {isIdle: () => true, ui: {
    onTerminalInput(fn) { input = fn; return () => { input = undefined } },
    setWidget(_, factory) { factory?.({terminal:{columns:80}, getFocusedComponent:() => selector}) },
  }}
  const emit = (name, e = {}) => events[name]?.(e, ctx)
  emit('session_start')
  return {emit, calls, messages, commands, status, selector, last: () => calls.at(-1), input: data => input?.(data),
    resize: () => resizes.forEach(fn => fn()), resizes,
    spawn: () => tools.corral_spawn_watch.execute('', {prompt:'test'}, undefined, undefined, ctx),
    watch: (id = child) => tools.corral_watch.execute('', {id}, undefined, undefined, ctx),
    startCallback() {
      emit('agent_start')
      emit('message_start', {message:{role:'custom', customType:'corral-child', content:messages.at(-1)[0]}})
    },
    async childState(state) { waits.shift()(state); await tick(); await tick() },
    end(errorMessage) { emit('agent_end', {messages:[{role:'assistant', stopReason:errorMessage ? 'error' : 'stop', errorMessage}]}) },
  }
}

test('parent remains working across a wait, a prompt and the callback turn', async () => {
  const f = fixture()
  f.emit('agent_start'); await f.spawn(); f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.last().event, 'agent_start'); assert.match(f.last().payload.message, /background/)
  await f.childState('needs_input')
  assert.deepEqual(f.messages, [[`Corral child ${child}: needs_input.`, {triggerTurn:true, deliverAs:'followUp'}]])
  f.startCallback(); f.emit('ui_prompt_start', {title:'Confirm', kind:'confirm'})
  assert.match(f.last().payload.notification_type, /^confirm:\d{30}:[a-f0-9]{64}$/)
  assert.equal(f.last().payload.notification_type.split(':')[2], createHash('sha256').update('Confirm\nAction').digest('hex'))
  await f.childState('needs_input'); await f.childState('done')
  assert.equal(f.messages.length, 1); assert.equal(f.last().event, 'needs_input')
  f.emit('ui_prompt_end'); f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.messages[1][0], `Corral child ${child}: done.`)
  assert.ok(!f.calls.some(c => c.event === 'agent_end'))
  f.startCallback(); f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.last().event, 'agent_end')
})

test('only the current untouched Pi confirmation translates one mobile answer', () => {
  const f = fixture()
  const ask = () => {
    f.emit('ui_prompt_start', {title:'Confirm', kind:'confirm'})
    return `\x1b[?7501;${f.last().payload.notification_type.split(':')[1]};`
  }
  const changed = ask()
  f.selector.body = 'Different action'
  assert.deepEqual(f.input(changed + '1z'), {consume:true})
  f.emit('ui_prompt_end')
  const stale = ask()
  f.emit('ui_prompt_end')
  assert.deepEqual(f.input(stale + '1z'), {consume:true})
  const current = ask()
  assert.deepEqual(f.input(stale + '1z'), {consume:true})
  assert.deepEqual(f.input(current + '1z'), {data:'\r'})
  assert.deepEqual(f.input(current + '1z'), {consume:true})
  f.emit('ui_prompt_end')
  assert.deepEqual(f.input(ask() + '0z'), {data:'\x1b'})
  f.emit('ui_prompt_end')
  const local = ask()
  assert.equal(f.input('\x1b[B'), undefined)
  const moved = `\x1b[?7501;${f.last().payload.notification_type.split(':')[1]};`
  assert.notEqual(moved, local)
  assert.deepEqual(f.input(local + '1z'), {consume:true})
  assert.deepEqual(f.input(moved + '0z'), {data:'\x1b'})
  f.emit('ui_prompt_end')
  const dismissed = ask()
  assert.equal(f.input('\r'), undefined)
  assert.equal(f.last().payload.notification_type, undefined)
  assert.deepEqual(f.input(dismissed + '1z'), {consume:true})
  f.emit('ui_prompt_end')
  f.emit('ui_prompt_start', {kind:'input'})
  assert.equal(f.last().payload.notification_type, undefined)
  assert.deepEqual(f.input(local + '1z'), {consume:true})
  f.emit('session_shutdown')
  assert.equal(f.input(local + '1z'), undefined)
})

test('terminal reports keep a Pi confirmation, and a refused or resized one is announced again', async () => {
  const f = fixture()
  const digest = body => createHash('sha256').update(`Confirm\n${body}`).digest('hex')
  const tag = () => f.last().payload.notification_type
  f.emit('ui_prompt_start', {title:'Confirm', kind:'confirm'})
  const first = tag(), sent = f.calls.length
  for (const report of ['\x1b[1;1:3B', '\x1b[13;1:3u', '\x1b[I', '\x1b[O', '\x1b[<35;10;5M', '\x1b[?1;2c', '\x1b[?2026;2$y',
    '\x1b]11;rgb:0000/0000/0000\x1b\\', '\x1bP1+r544e\x1b\\']) assert.equal(f.input(report), undefined)
  assert.equal(f.calls.length, sent)
  // A held arrow repeats as navigation.
  f.input('\x1b[1;1:2B')
  const moved = tag()
  assert.match(moved, /^confirm:\d{30}:/); assert.notEqual(moved, first)
  // Pi redrew after the server's check: the answer is dropped and the new body offered.
  f.selector.body = 'Other'
  assert.deepEqual(f.input(`\x1b[?7501;${moved.split(':')[1]};1z`), {consume:true})
  const fresh = tag()
  assert.notEqual(fresh, moved); assert.equal(fresh.split(':')[2], digest('Other'))
  f.resize(); f.resize()
  const before = f.calls.length
  await new Promise(r => setTimeout(r, 300))
  assert.equal(f.calls.length, before + 1)
  assert.match(tag(), /^confirm:/); assert.notEqual(tag(), fresh)
  f.emit('ui_prompt_end')
  const ended = f.calls.length
  f.resize()
  await new Promise(r => setTimeout(r, 300))
  assert.ok(f.calls.slice(ended).every(c => c.event !== 'needs_input'))
  // A timed confirm cancels itself and rewrites its title: terminal-only.
  f.selector.countdown = {}
  f.emit('ui_prompt_start', {title:'Confirm', kind:'confirm'})
  assert.equal(tag(), undefined)
  f.emit('session_shutdown')
  assert.equal(f.resizes.size, 0)
})

test('observe independent Pi jobs without starting a second callback', async () => {
  const f = fixture()
  f.emit('agent_start'); f.emit('pi:background', {count:2}); f.end(); f.emit('agent_settled'); await tick()
  assert.match(f.last().payload.message, /background/)
  f.emit('pi:background', {count:1}); await tick(); assert.equal(f.last().event, 'agent_start')
  f.emit('agent_start'); f.emit('pi:background', {count:0}); await tick()
  assert.ok(!f.calls.some(c => c.event === 'agent_end'))
  f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.last().event, 'agent_end'); assert.deepEqual(f.messages, [])
})

test('tree navigation clears busy in either script handler order', async () => {
  for (const runnerFirst of [true,false]) {
    const f = fixture()
    f.emit('pi:background', {count:1}); await tick()
    assert.equal(f.last().event, 'agent_start')
    if (runnerFirst) f.emit('pi:background', {count:0})
    f.emit('session_tree')
    if (!runnerFirst) f.emit('pi:background', {count:0})
    await tick(); assert.equal(f.last().event, 'agent_end')
  }
})

test('manual compaction, cancellation, failure, and compaction inside a run', async () => {
  const f = fixture()
  for (const aborted of [true, false]) {
    f.emit('session_before_compact'); assert.equal(f.last().payload.message, 'Compacting')
    f.emit('session_compact_failed', {aborted, errorMessage:'429 private'}); await tick()
    assert.equal(f.last().event, 'agent_end'); assert.equal(f.last().payload.status, aborted ? undefined : 'error')
  }
  f.emit('agent_start'); f.emit('session_before_compact'); f.emit('session_compact'); await tick()
  assert.equal(f.last().event, 'agent_start'); assert.equal(f.last().payload.message, undefined)
  f.end(); f.emit('agent_settled'); f.emit('session_before_compact'); await tick()
  assert.equal(f.last().payload.message, 'Compacting')
  f.emit('session_compact'); await tick(); assert.equal(f.last().event, 'agent_end')
})

test('report only terminal errors, not retries or Escape, never provider text', async () => {
  const f = fixture()
  f.emit('agent_start'); f.end('quota private'); await tick(); assert.equal(f.last().event, 'agent_start')
  f.emit('agent_start'); f.end(); f.emit('agent_settled'); await tick(); assert.equal(f.last().payload.status, undefined)
  for (const [error, detail] of [['usage limit private', /limit/], ['API did not respond private', /respond/], ['private', /failed/]]) {
    f.emit('agent_start'); f.end(error); f.emit('agent_settled'); await tick()
    assert.equal(f.last().payload.status, 'error'); assert.match(f.last().payload.message, detail)
  }
  assert.doesNotMatch(JSON.stringify(f.calls), /private/)
  f.emit('agent_start'); f.end('429'); f.emit('agent_settled', {aborted:true}); await tick()
  assert.equal(f.last().payload.status, undefined)
})

test('existing-child events wait for compaction; shutdown drops queued callbacks', async () => {
  const f = fixture()
  f.emit('agent_start'); await f.watch(); f.end(); f.emit('agent_settled'); await tick()
  assert.match(f.last().payload.message, /background/)
  f.emit('session_before_compact'); await f.childState('done'); assert.equal(f.messages.length, 0)
  f.emit('session_compact'); await tick(); assert.equal(f.messages.length, 1)
  f.startCallback(); await f.spawn(); await f.childState('done'); f.emit('agent_settled'); f.emit('session_shutdown'); await tick()
  assert.equal(f.messages.length, 1); assert.equal(f.last().event, 'session_shutdown')
})

test('terminal quota failure holds error while child notices are appended without another request', async () => {
  const f = fixture()
  f.emit('agent_start'); await f.spawn(); f.end('quota'); f.emit('agent_settled'); await tick()
  await f.childState('done')
  assert.equal(f.last().payload.status, 'error')
  assert.deepEqual(f.messages, [[`Corral child ${child}: done.`, {triggerTurn:false}]])
})

test('failed startup with no agent_start reports error and retains the callback', async t => {
  t.mock.timers.enable({apis:['setTimeout']})
  const f = fixture()
  f.emit('agent_start'); await f.spawn(); f.end(); f.emit('agent_settled'); await tick()
  await f.childState('done'); t.mock.timers.tick(1001); await tick()
  assert.equal(f.last().payload.status, 'error')
  assert.deepEqual(f.messages[1], [f.messages[0][0], {triggerTurn:false}])
})

test('a concurrent user turn cannot acknowledge a failed callback launch', async t => {
  t.mock.timers.enable({apis:['setTimeout']})
  const f = fixture()
  f.emit('agent_start'); await f.spawn(); f.end(); f.emit('agent_settled'); await tick()
  await f.childState('done')
  f.emit('agent_start'); f.emit('message_start', {message:{role:'user', content:'hello'}})
  f.end(); f.emit('agent_settled'); await tick()
  t.mock.timers.tick(1001); await tick()
  assert.equal(f.last().payload.status, 'error')
  assert.deepEqual(f.messages[1], [`Corral child ${child}: done.`, {triggerTurn:false}])
})

test('existing child requires direct ownership and matching ID, and returns ready state inline', async () => {
  const f = fixture()
  await assert.rejects(f.watch('--help'), /Invalid/)
  assert.equal(f.commands.length, 0)
  await assert.rejects(f.watch('22222222'), /verified/)
  f.status.parent = child
  await assert.rejects(f.watch(), /verified/)
  Object.assign(f.status, {parent, state:'done'})
  assert.deepEqual((await f.watch(child.slice(0,8))).details, {id:child, state:'done'})
  assert.ok(f.commands.every(args => args[0] === 'status'))
  assert.equal(f.messages.length, 0)
})

test('one-shot watch uses the full ID, stops on input, and never duplicates a live watch', async () => {
  const f = fixture()
  await f.watch(child.slice(0,8))
  assert.deepEqual(f.commands[1].slice(0,2), ['wait',child])
  await assert.rejects(f.watch(), /Already watching/)
  await f.childState('needs_input')
  assert.equal(f.commands.filter(args => args[0] === 'wait').length,1)
  assert.equal(f.messages[0][0], `Corral child ${child}: needs_input.`)
  f.startCallback(); await f.spawn()
  await assert.rejects(f.watch(), /Already watching/)
  f.emit('session_shutdown')
})

test('one-shot callbacks reserve their child until delivery, even after wait exits', async () => {
  for (const state of ['needs_input', 'done']) {
    const f = fixture()
    f.emit('agent_start'); await f.watch(); await f.childState(state)
    f.status.state = state === 'done' ? 'done' : 'working'
    await assert.rejects(f.watch(child.slice(0,8)), /callback is pending/)
    assert.equal(f.messages.length, 0)
    f.end(); f.emit('agent_settled'); await tick()
    await assert.rejects(f.watch(), /callback is pending/)
    assert.equal(f.messages.length, 1)
    f.startCallback(); await f.watch(); f.emit('session_shutdown')
  }
})

test('navigation during status lookup cancels registration', async () => {
  const f = fixture(), lookup = f.watch()
  f.emit('session_tree')
  await assert.rejects(lookup, /verified/)
  assert.equal(f.commands.length,1)
})

test('both tools share the same bounded queue', async () => {
  const f = fixture()
  f.emit('agent_start')
  for (let i=0; i<8; i++) {
    f.status.id = child.slice(0,-1) + i
    await f.watch(f.status.id)
  }
  await assert.rejects(f.watch(), /another watch/)
  await assert.rejects(f.spawn(), /another watch/)
  f.emit('session_tree'); await tick(); assert.equal(f.last().event, 'agent_end')
})
