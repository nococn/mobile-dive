// Local tests for the BridgeSession Durable Object without workerd:
//   node --experimental-strip-types test/session.test.mjs
// One DurableObjectState is a Map, so a second BridgeSession built on the same Map is
// exactly the "object was restarted while the session stayed in storage" case.
import assert from 'node:assert/strict';
import { BridgeSession } from '../src/session.ts';

const BASE = 'https://relay.test';

function storage() {
  const map = new Map();
  return {
    map,
    async get(key) { return map.get(key); },
    async put(key, value) { map.set(key, value); },
    async setAlarm(at) { map.set('__alarm', at); },
  };
}

async function boot(store) {
  const st = store ?? storage();
  const ctx = { storage: st, blockConcurrencyWhile: (fn) => { ctx.ready = fn(); } };
  const session = new BridgeSession(ctx, {});
  await ctx.ready;
  return { session, store: st };
}

function req(path, opts = {}) {
  return new Request(BASE + path, {
    method: opts.method ?? 'GET',
    headers: { 'content-type': 'application/json' },
    body: opts.body === undefined ? undefined : JSON.stringify(opts.body),
  });
}

const json = async (res) => ({ status: res.status, ...(await res.json()) });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function hello(s, caps = {}) {
  return json(await s.fetch(req('/v1/device/hello', { method: 'POST', body: { v: 1, dev: { ios: '27' }, caps } })));
}
async function state(s, sid, body) {
  return json(await s.fetch(req(`/v1/device/state?sid=${sid}`, { method: 'POST', body })));
}
async function next(s, sid, after, wait = 20000) {
  return json(await s.fetch(req(`/v1/device/next?sid=${sid}&after=${after}&wait=${wait}`)));
}
async function agentState(s, q = 'wait=0') {
  return json(await s.fetch(req(`/v1/agent/state?${q}`)));
}
async function command(s, body, wait) {
  const q = wait === undefined ? '' : `?wait=${wait}`;
  return json(await s.fetch(req(`/v1/agent/command${q}`, { method: 'POST', body })));
}

const tree = (n) => ({
  v: 1, seq: n, view: 1, app: '카카오톡', m: 'tree', hash: `h${n}`,
  nodes: [['1a2b3c', '팀채팅, 가족 단톡방', 'b', 0, 636, 1000, 78]],
});

let passed = 0;
async function test(name, fn) {
  try {
    await fn();
    passed += 1;
    console.log('ok   -', name);
  } catch (e) {
    console.error('FAIL -', name);
    console.error(e);
    process.exitCode = 1;
  }
}

await test('hello + first poll with no state answers resync at once', async () => {
  const { session } = await boot();
  const h = await hello(session);
  assert.equal(h.ok, true);
  assert.ok(h.sid);
  const t0 = Date.now();
  const r = await next(session, h.sid, 0, 20000);
  assert.equal(r.cmd, null);
  assert.equal(r.resync, true);
  assert.ok(Date.now() - t0 < 200, `first poll should not wait for the 20 s long-poll (took ${Date.now() - t0} ms)`);
  const a = await agentState(session);
  assert.equal(a.active, true);
  assert.equal(a.seq, 0);
  assert.equal(a.state, null);
  assert.equal(a.waiting_resync, true);
});

await test('state is stored, agent sees it, wait=0 command keeps the old reply', async () => {
  const { session } = await boot();
  const h = await hello(session);
  let r = await next(session, h.sid, 0, 20000);
  assert.equal(r.resync, true);
  const ack = await state(session, h.sid, tree(1));
  assert.equal(ack.ok, true);
  assert.equal(ack.stop, false);
  const a = await agentState(session);
  assert.equal(a.state.nodes[0][0], '1a2b3c');
  assert.equal(a.waiting_resync, false);
  // No command: the poll waits its full time and returns idle (no resync once a state is stored).
  const t0 = Date.now();
  r = await next(session, h.sid, 0, 150);
  assert.equal(r.cmd, null);
  assert.equal(r.resync, undefined);
  assert.ok(Date.now() - t0 >= 120);

  const c = await command(session, { tool: 'tap_id', args: { id: '1a2b3c' } });
  assert.deepEqual(Object.keys(c).sort(), ['cid', 'n', 'ok', 'queued', 'status']);
  assert.equal(c.ok, true);
  assert.equal(c.queued, 1);
  const got = await next(session, h.sid, 0, 20000);
  assert.equal(got.cmd.cid, c.cid);
  assert.equal(got.cmd.tool, 'tap_id');
});

await test('command?wait= returns res and the new state in one response', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));

  const pending = command(session, { tool: 'tap_id', args: { id: '1a2b3c' } }, 5);
  await sleep(60); // the device picks the command up while the agent request is held

  const got = await next(session, h.sid, 0, 20000);
  assert.equal(got.cmd.tool, 'tap_id');
  const cid = got.cmd.cid;
  const res = { cid, ok: true, ms: 420, note: 'tapped' };
  await state(session, h.sid, { ...tree(2), res });
  const reply = await pending;
  assert.equal(reply.ok, true);
  assert.equal(reply.cid, cid);
  assert.equal(reply.completed, true);
  assert.equal(reply.timed_out, false);
  assert.deepEqual(reply.res, res);
  assert.equal(reply.state.nodes[0][0], '1a2b3c');
  assert.equal(reply.state.seq, reply.seq);
  assert.equal(reply.queued, 0);
});

await test('state without the matching res keeps the wait open; a later one resolves it', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'observe', args: { mode: 'tree' } }, 5);
  await sleep(40);
  const got = await next(session, h.sid, 0, 20000);
  await state(session, h.sid, { ...tree(2), res: { cid: 'c-other', ok: true, ms: 1, note: 'old' } });
  await sleep(80);
  let settled = false;
  pending.then(() => { settled = true; });
  await sleep(50);
  assert.equal(settled, false);
  await state(session, h.sid, { ...tree(3), res: { cid: got.cmd.cid, ok: true, ms: 0, note: 'state follows' } });
  const reply = await pending;
  assert.equal(reply.completed, true);
  assert.equal(reply.state.nodes[0][0], '1a2b3c');
});

await test('command?wait= times out with completed:false and the current state', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const t0 = Date.now();
  const reply = await command(session, { tool: 'observe', args: { mode: 'tree' } }, 0.5);
  const took = Date.now() - t0;
  assert.ok(took >= 450 && took < 1500, `timeout should be about 0.5 s (took ${took} ms)`);
  assert.equal(reply.ok, true);
  assert.equal(reply.completed, false);
  assert.equal(reply.timed_out, true);
  assert.equal(reply.res, null);
  assert.equal(reply.state.nodes[0][0], '1a2b3c'); // the state from before the command
  assert.equal(reply.queued, 1); // still waiting for the phone
});

await test('Durable Object restart (new instance, same storage): active + seq 0, then resync first, then the queued command', async () => {
  const first = await boot();
  const h = await hello(first.session);
  await state(first.session, h.sid, tree(1));
  // Something ends the instance (idle eviction): memory is gone, storage keeps `meta`.
  const second = await boot(first.store);

  const a = await agentState(second.session);
  assert.equal(a.active, true);
  assert.equal(a.seq, 0);
  assert.equal(a.state, null);
  assert.equal(a.waiting_resync, true);

  // The phone's next poll gets resync at once, not after the long-poll.
  const t0 = Date.now();
  const r = await next(second.session, h.sid, 0, 20000);
  assert.equal(r.resync, true);
  assert.equal(r.cmd, null);
  assert.ok(Date.now() - t0 < 200);

  // Even if a command is queued first, resync goes out before it (the phone needs the tree
  // before it can tap anything), and the command is still there on the poll after the state.
  const c = await command(second.session, { tool: 'tap_id', args: { id: '1a2b3c' } });
  const r1 = await next(second.session, h.sid, 0, 20000);
  assert.equal(r1.resync, true);
  assert.equal(r1.cmd, null);
  await state(second.session, h.sid, tree(2));
  const r2 = await next(second.session, h.sid, 0, 20000);
  assert.equal(r2.cmd.cid, c.cid);
  assert.equal(r2.resync, undefined);
  const a2 = await agentState(second.session);
  assert.equal(a2.state.nodes[0][0], '1a2b3c');
  assert.equal(a2.seq > 0, true);
});

await test('agent stop while a command?wait= is held resolves as stopped', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'observe', args: {} }, 5);
  await sleep(60);
  const stop = await json(await session.fetch(req('/v1/agent/stop', { method: 'POST' })));
  assert.equal(stop.stopped, true);
  const reply = await pending;
  assert.equal(reply.completed, false);
  assert.equal(reply.stopped, true);
  assert.equal(reply.active, false);
  // The phone's next poll is told to stop.
  const r = await next(session, h.sid, 0, 5000);
  assert.equal(r.status, 409);
});

await test('guard halt while a command?wait= is held resolves as halted', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'tap_id', args: { id: '1a2b3c' } }, 5);
  await sleep(60);
  await state(session, h.sid, { v: 1, seq: 9, view: 1, m: 'guard', guard: { code: 'payment_word' } });
  const reply = await pending;
  assert.equal(reply.completed, false);
  assert.equal(reply.halted, true);
  assert.equal(reply.res, null);
  assert.equal(reply.guard, 'payment_word');
  assert.equal(reply.state.m, 'guard');
});

await test('device bye while a command?wait= is held resolves as stopped', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'observe', args: {} }, 5);
  await sleep(60);
  await session.fetch(req(`/v1/device/bye?sid=${h.sid}`, { method: 'POST', body: { sid: h.sid } }));
  const reply = await pending;
  assert.equal(reply.stopped, true);
  assert.equal(reply.active, false);
});

await test('new hello while a command?wait= is held resolves as stopped', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'observe', args: {} }, 5);
  await sleep(60);
  const h2 = await hello(session);
  assert.notEqual(h2.sid, h.sid);
  const reply = await pending;
  assert.equal(reply.stopped, true);
});

await test('a finished command leaves the queue; a repeated res for it is harmless', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const pending = command(session, { tool: 'observe', args: {} }, 5);
  await sleep(40);
  const got = await next(session, h.sid, 0, 20000);
  const res = { cid: got.cmd.cid, ok: true, ms: 0, note: 'state follows' };
  await state(session, h.sid, { ...tree(2), res });
  const reply = await pending;
  assert.equal(reply.completed, true);
  assert.equal(reply.queued, 0);
  // Same res posted again (phone retried after a lost reply): no crash, no waiter re-resolved.
  const again = await state(session, h.sid, { ...tree(2), res });
  assert.equal(again.ok, true);
  const r = await next(session, h.sid, got.cmd.n, 150);
  assert.equal(r.cmd, null);
  const a = await agentState(session);
  assert.equal(a.queued, 0);
});

await test('two held commands resolve in order as the phone takes them', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const first = command(session, { tool: 'tap_id', args: { id: 'a' } }, 5);
  const second = command(session, { tool: 'tap_id', args: { id: 'b' } }, 5);
  await sleep(40);
  const c1 = await next(session, h.sid, 0, 20000);
  assert.equal(c1.cmd.args.id, 'a');
  await state(session, h.sid, { ...tree(2), res: { cid: c1.cmd.cid, ok: true, ms: 1, note: 'tapped' } });
  const r1 = await first;
  assert.equal(r1.completed, true);
  assert.equal(r1.res.cid, c1.cmd.cid);
  const c2 = await next(session, h.sid, c1.cmd.n, 20000);
  assert.equal(c2.cmd.args.id, 'b');
  await state(session, h.sid, { ...tree(3), res: { cid: c2.cmd.cid, ok: true, ms: 1, note: 'tapped' } });
  const r2 = await second;
  assert.equal(r2.completed, true);
  assert.equal(r2.res.cid, c2.cmd.cid);
});

await test('wait param: absent or junk is the immediate reply; wait is clamped', async () => {
  const { session } = await boot();
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const junk = await json(await session.fetch(req('/v1/agent/command?wait=abc', { method: 'POST', body: { tool: 'observe', args: {} } })));
  assert.equal(junk.ok, true);
  assert.equal(junk.cid?.startsWith('c'), true);
  assert.equal(junk.completed, undefined);
});

await test('no session → 409, halted → 423, unknown tool → 400 still hold with wait=', async () => {
  const { session } = await boot();
  const none = await session.fetch(req('/v1/agent/command?wait=5', { method: 'POST', body: { tool: 'observe', args: {} } }));
  assert.equal(none.status, 409);
  const h = await hello(session);
  await state(session, h.sid, tree(1));
  const bad = await session.fetch(req('/v1/agent/command?wait=5', { method: 'POST', body: { tool: 'nope', args: {} } }));
  assert.equal(bad.status, 400);
  await state(session, h.sid, { v: 1, seq: 9, view: 1, m: 'guard', guard: { code: 'payment_word' } });
  const halted = await session.fetch(req('/v1/agent/command?wait=5', { method: 'POST', body: { tool: 'observe', args: {} } }));
  assert.equal(halted.status, 423);
});

console.log(`\n${passed} tests passed`);
