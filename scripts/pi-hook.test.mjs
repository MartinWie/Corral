// node --test scripts/pi-hook.test.mjs (Node 22.13+). Exercise the shipped source offline.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { setImmediate as tick } from 'node:timers/promises'

const swift = readFileSync(new URL('../Sources/CorralCore/Integrations.swift', import.meta.url), 'utf8')
const source = swift.split('let piExtension = #"""\n')[1].split('\n    """#')[0].replace(/^    /gm, '')
const hook = stripTypeScriptTypes(source).replace(/^import .*$/gm, '').replace('export default function', 'return function')
const factory = new Function('net', 'runtime', 'process', 'Type', 'homedir', hook)
const child = '11111111-2222-3333-4444-555555555555'
const parent = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
function fixture(VERSION = '1.10.0') {
  const events = {}, calls = [], messages = [], waits = []
  const net = { createConnection: () => ({ on() { return this }, setTimeout() {}, end(line) { calls.push(JSON.parse(line)) } }) }
  const Type = new Proxy({}, { get: () => () => ({}) })
  const on = (name, fn) => { events[name] = fn }
  let tool
  const pi = {
    on, events: {on}, registerTool(t) { tool = t },
    sendMessage(m, o) { messages.push([m.content, o]) },
    async exec(_, args, {signal}) {
      if (args[0] === 'spawn') return {stdout: JSON.stringify({ok:true, session:{id:child, parent}})}
      assert.equal(args[0], 'wait')
      return new Promise(resolve => {
        waits.push(state => resolve({stdout:JSON.stringify({ok:true, session:{id:child, state}})}))
        signal.addEventListener('abort', () => resolve({stdout:''}), { once:true })
      })
    },
  }
  factory(net, {VERSION}, {cwd: () => '/', env:{CORRAL_SURFACE_ID:'test', CORRAL_SOCKET:'mock', CORRAL_SESSION:parent}}, Type, () => '')(pi)
  const ctx = {isIdle: () => true}
  const emit = (name, e = {}) => events[name]?.(e, ctx)
  emit('session_start')
  return {emit, calls, messages, last: () => calls.at(-1), spawn: () => tool.execute('', {prompt:'test'}, undefined, undefined, ctx),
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
  f.startCallback(); f.emit('ui_prompt_start', {title:'Confirm'})
  await f.childState('needs_input'); await f.childState('done')
  assert.equal(f.messages.length, 1); assert.equal(f.last().event, 'needs_input')
  f.emit('ui_prompt_end'); f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.messages[1][0], `Corral child ${child}: done.`)
  assert.ok(!f.calls.some(c => c.event === 'agent_end'))
  f.startCallback(); f.end(); f.emit('agent_settled'); await tick()
  assert.equal(f.last().event, 'agent_end')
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
  const f = fixture(), job = {id:child, controller:new AbortController(), ctx:{}}
  f.emit('agent_start'); f.emit('corral:watch',job); f.end(); f.emit('agent_settled'); await tick()
  assert.match(f.last().payload.message, /background/)
  f.emit('session_before_compact'); job.notify('done'); await tick(); assert.equal(f.messages.length, 0)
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

test('full queue rejects handoff instead of silently bypassing scheduling', async () => {
  const f = fixture()
  f.emit('agent_start')
  for (let i=0; i<8; i++) f.emit('corral:watch', {id:child, controller:new AbortController(), ctx:{}})
  const next = {id:child, controller:new AbortController(), ctx:{}}
  f.emit('corral:watch', next); assert.equal(next.full,true)
  await assert.rejects(f.spawn(), /another watch/)
  f.emit('session_tree'); await tick(); assert.equal(f.last().event, 'agent_end')
})
