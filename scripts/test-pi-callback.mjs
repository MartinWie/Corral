// Run with Node 24+. Exercise the shipped hook without spawning an agent or touching Pi configuration.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
const swift = readFileSync(new URL('../Sources/CorralCore/Integrations.swift', import.meta.url), 'utf8');
const source = swift.split('public static let piExtension = #"""\n')[1].split('\n    """#')[0].replace(/^    /gm, '');
const id = 'faaaaaaa-1111-2222-3333-444444444444', parent = 'baaaaaaa-1111-2222-3333-444444444444';
Object.assign(process.env, {CORRAL_SESSION:parent, CORRAL_SURFACE_ID:parent, CORRAL_SOCKET:'test'});
const sent = [], hooks = [], api = new Map(), waits = []; let tool;
globalThis.socket = {on(){return this},setTimeout(){return this},end(text){hooks.push(JSON.parse(text))}};
const module = source.replace('import net from "node:net"', 'const net = { createConnection: () => globalThis.socket }')
  .replace(/^import \* as runtime .*$/m, 'const runtime = {VERSION:"1.8.0"}')
  .replace(/^import \{ Type \} .*$/m, 'const Type = new Proxy({}, {get: () => () => ({})})');
const {default: install} = await import('data:text/javascript;base64,' + Buffer.from(stripTypeScriptTypes(module)).toString('base64'));
install({on:(k,f)=>api.set(k,f), registerTool:t=>tool=t, sendMessage:(m,o)=>sent.push([m,o]), exec:async (_,args,{signal})=>{
  if(args[0]==='spawn') return {stdout:JSON.stringify({ok:true,session:{id,parent}})};
  assert.deepEqual(args.slice(0,3),['wait',id,'--json']);
  return new Promise(resolve=>waits.push({signal,finish:state=>resolve({stdout:JSON.stringify({ok:true,session:{id,state},result:'untrusted child text'})})}));
}});
const ctx={cwd:'/project'}; for(const ev of ['agent_start','ui_prompt_start','ui_prompt_end','agent_settled']) api.get(ev)({title:'Install?\nprivate command'},ctx);
assert.deepEqual(hooks.map(h=>h.event),['agent_start','needs_input','agent_start','agent_end']);assert.equal(hooks[1].payload.message,'Install?');assert(!api.has('agent_end'));
const spawn=()=>tool.execute('',{prompt:'review'},new AbortController().signal,null,ctx); await spawn();
for(const state of ['needs_input','needs_permission','done']) {waits.shift().finish(state);await new Promise(setImmediate);assert.equal(sent.at(-1)[0].content,`Corral child ${id}: ${state}.`);assert.equal(sent.at(-1)[1].triggerTurn,true)}
assert.equal(waits.length,0); await spawn();api.get('session_shutdown')({},ctx);assert(waits[0].signal.aborted);waits[0].finish('done');await new Promise(setImmediate);assert.equal(sent.length,3);console.log('Pi prompt, settled, spawn, repeated attention, final callback, shutdown: passed');
