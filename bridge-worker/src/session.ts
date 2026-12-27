/**
 * BridgeSession — one Durable Object (SQLite storage) per deployment.
 *
 * What lives where (Workers Free budget, verified 2026-12-27):
 *   · Worker requests 100,000 / day, DO requests 100,000 / day, DO duration
 *     13,000 GB-s / day (128 MB) ≈ 28 hours of active wall clock; SQLite rows
 *     written 100,000 / day. One bridge step is 4 requests (state, next,
 *     agent state, command); a 15-minute session at one step per 1.5 s is
 *     about 2,400 requests and 115 GB-s.
 *   · The command queue, the latest state and the waiters are IN MEMORY.
 *   · Durable storage is written only on hello, a hard-stop change, /bye and
 *     stop: 3–5 rows per session. No KV namespace at all (KV's 1,000 writes /
 *     day and eventual consistency would not suit this).
 *   · Long-poll waits are capped at 20 s, one waiter per side; when nobody is
 *     waiting the object is idle and not billed for duration.
 *   · Sequence numbers are wall-clock milliseconds (monotonic across evictions),
 *     so they never need to be persisted for the cursors `after` to stay sane.
 *
 * State machine (single session):
 *   hello ──▶ active ──(state from device: ack + any queued cmd)──▶ stateMsg / agent waiters woken
 *     ▲         │  ▲
 *     │         │  └─(agent command)─▶ command queue ─▶ device waiter woken
 *     │         ├──(guard state)──▶ halted (agent commands 423 E_HALTED)
 *     │         └──(stop / bye / TTL / 180 s without a device request)──▶ idle
 */
import type { Env } from './index';

const SESSION_TTL_MS = 30 * 60 * 1000; // hard cap, same as BridgeLimits.hardTTL
const IDLE_MS = 180 * 1000;            // no device request at all for this long
const WAIT_MAX_MS = 20_000;
const CMD_WAIT_MAX_MS = 25_000;         // `POST /v1/agent/command?wait=` (one round trip)
const MAX_STATE_BYTES = 1_600_000;     // a 540 px JPEG state is ~30–90 KB base64
const MAX_CMD_BYTES = 32_768;
const MAX_PENDING_COMMANDS = 16;

/** Tools the phone can run. tap_id / tap_name / paste / observe / macro / end are the bridge's own; the rest are PhoneMove's. */
const TOOLS = new Set([
  'observe', 'tap_id', 'tap_name', 'paste', 'macro', 'end',
  'tap', 'press_and_hold', 'scroll', 'type_text', 'open_app', 'press', 'drag', 'wait', 'reply', 'confirm', 'hang_up', 'ignore',
]);

interface Command {
  n: number;    // cursor the device passes back as `after`
  cid: string;  // "c<n>" — the device puts it in res.cid
  tool: string;
  args: Record<string, unknown>;
  at: number;
}

type DeviceOutcome = { kind: 'command'; cmd: Command } | { kind: 'stop' } | { kind: 'idle' };
type AgentOutcome = { kind: 'state' } | { kind: 'stopped' } | { kind: 'idle' };

/** What a `command?wait=` request is waiting for: the state that carries this cid's `res`. */
type CommandOutcome =
  | { kind: 'done'; state: Record<string, unknown>; res: Record<string, unknown> }
  | { kind: 'halted'; state: Record<string, unknown> }
  | { kind: 'stopped' }
  | { kind: 'timeout' };

interface DeviceWaiter { resolve: (v: DeviceOutcome) => void }
interface AgentWaiter { resolve: (v: AgentOutcome) => void }
interface CommandWaiter { cid: string; resolve: (v: CommandOutcome) => void }

interface Meta {
  sid: string | null;
  createdAt: number;
  expiresAt: number;
  halted: boolean;
  stoppedAt: number;
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  });
}

function fail(status: number, code: string, message: string): Response {
  return json({ ok: false, code, message }, status);
}

async function readJson(req: Request, max: number): Promise<Record<string, unknown> | null> {
  const text = await req.text();
  if (text.length > max) return null;
  try {
    const parsed = JSON.parse(text);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

function randomId(): string {
  const bytes = new Uint8Array(4);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

function numberParam(url: URL, name: string, fallback: number): number {
  const raw = url.searchParams.get(name);
  const n = raw === null ? NaN : Number(raw);
  return Number.isFinite(n) ? n : fallback;
}

export class BridgeSession {
  private ctx: DurableObjectState;
  private env: Env;

  private sid: string | null = null;
  private createdAt = 0;
  private expiresAt = 0;
  private lastDeviceAt = 0;
  private lastAgentAt = 0;
  private stoppedAt = 0;

  private seq = 0;          // wall-clock ms of the last accepted state (global, never reset)
  private cmdSeq = 0;       // wall-clock ms of the last command
  private deviceSeq = 0;    // the device's own message counter, informational
  private commands: Command[] = [];
  private stateMsg: Record<string, unknown> | null = null;
  private stateAt = 0;
  private halted = false;
  private guardCode: string | null = null;

  private deviceWaiters: DeviceWaiter[] = [];
  private agentWaiters: AgentWaiter[] = [];
  private commandWaiters: CommandWaiter[] = [];

  constructor(ctx: DurableObjectState, env: Env) {
    this.ctx = ctx;
    this.env = env;
    ctx.blockConcurrencyWhile(async () => {
      const meta = (await ctx.storage.get<Meta>('meta')) ?? null;
      if (!meta) return;
      this.sid = meta.sid;
      this.createdAt = meta.createdAt;
      this.expiresAt = meta.expiresAt;
      this.halted = meta.halted;
      this.stoppedAt = meta.stoppedAt;
      // After an eviction the in-memory state is gone; the device is told to resend (`resync`).
      if (this.sid) this.lastDeviceAt = Date.now();
    });
  }

  // MARK: - Entry

  async fetch(req: Request): Promise<Response> {
    const url = new URL(req.url);
    const path = url.pathname;
    const now = Date.now();
    this.expireIfNeeded(now);
    try {
      if (path === '/v1/device/hello' && req.method === 'POST') return await this.hello(req, now);
      if (path === '/v1/device/next' && req.method === 'GET') return await this.nextForDevice(url, now);
      if (path === '/v1/device/state' && req.method === 'POST') return await this.stateFromDevice(url, req, now);
      if (path === '/v1/device/bye' && req.method === 'POST') return await this.byeFromDevice(url, now);
      if (path === '/v1/agent/state' && req.method === 'GET') return await this.stateForAgent(url, now);
      if (path === '/v1/agent/command' && req.method === 'POST') return await this.commandFromAgent(url, req, now);
      if (path === '/v1/agent/stop' && req.method === 'POST') return await this.stopFromAgent(now);
      return fail(404, 'E_NOT_FOUND', 'No such endpoint.');
    } catch {
      return fail(500, 'E_INTERNAL', 'The bridge failed on its side.');
    }
  }

  async alarm(): Promise<void> {
    const now = Date.now();
    if (!this.sid) return;
    if (now >= this.expiresAt) {
      this.end('expired');
      await this.persist();
    } else {
      await this.ctx.storage.setAlarm(this.expiresAt);
    }
  }

  // MARK: - Device side

  private async hello(req: Request, now: number): Promise<Response> {
    const body = await readJson(req, 4096);
    if (!body || body.v !== 1) return fail(400, 'E_BODY', 'Expected {"v":1}.');
    this.stopCommandWaiters();
    this.sid = randomId();
    this.createdAt = now;
    this.expiresAt = now + SESSION_TTL_MS;
    this.lastDeviceAt = now;
    this.commands = [];
    this.stateMsg = null;
    this.stateAt = 0;
    this.halted = false;
    this.guardCode = null;
    this.deviceSeq = 0;
    this.stoppedAt = 0;
    await this.persist();
    await this.ctx.storage.setAlarm(this.expiresAt);
    this.wakeAgents({ kind: 'state' }); // an agent waiting for a phone to start gets active:true
    return json({
      ok: true,
      sid: this.sid,
      ttl_s: SESSION_TTL_MS / 1000,
      idle_s: IDLE_MS / 1000,
      poll_max_ms: WAIT_MAX_MS,
    });
  }

  private async nextForDevice(url: URL, now: number): Promise<Response> {
    const sid = url.searchParams.get('sid') ?? '';
    if (!this.sid || sid !== this.sid) return fail(409, 'E_NO_SESSION', 'This session is not open.');
    const after = numberParam(url, 'after', 0);
    const wait = Math.min(Math.max(numberParam(url, 'wait', WAIT_MAX_MS), 0), WAIT_MAX_MS);
    this.lastDeviceAt = now;

    // Commands the device has already taken (n <= after) leave the queue here.
    this.commands = this.commands.filter((c) => c.n > after);

    // No state in memory — the first poll after hello, or the object was restarted while
    // the session stayed open in storage (`active: true, seq: 0, state: null`). Answer at
    // once with `resync` instead of holding the phone in a long-poll that leaves seq at 0:
    // the phone then sends the whole tree back right away.
    if (this.stateMsg === null) return json({ ok: true, cmd: null, resync: true });

    const ready = this.commands[0];
    if (ready) return json({ ok: true, cmd: ready });

    let outcome: DeviceOutcome = { kind: 'idle' };
    if (wait > 0) outcome = await this.waitDevice(wait);

    if (outcome.kind === 'command') return json({ ok: true, cmd: outcome.cmd });
    if (outcome.kind === 'stop') return json({ ok: true, stop: true });
    return json({ ok: true, cmd: null, ...(this.stateMsg === null ? { resync: true } : {}) });
  }

  private async stateFromDevice(url: URL, req: Request, now: number): Promise<Response> {
    const sid = url.searchParams.get('sid') ?? '';
    if (!this.sid || sid !== this.sid) return fail(409, 'E_NO_SESSION', 'This session is not open.');
    const body = await readJson(req, MAX_STATE_BYTES);
    if (!body) return fail(413, 'E_BODY', 'The state message is too large or not JSON.');

    this.lastDeviceAt = now;
    this.seq = this.nextSeq();
    const stored: Record<string, unknown> = { ...body, seq: this.seq, dseq: body.seq ?? null, agent_ts: now };
    this.stateMsg = stored;
    this.stateAt = now;
    if (typeof body.seq === 'number') this.deviceSeq = body.seq;

    const mode = typeof body.m === 'string' ? body.m : '';
    const guard = body.guard && typeof body.guard === 'object' ? (body.guard as { code?: unknown }) : null;
    if (mode === 'guard') {
      if (!this.halted) {
        this.halted = true;
        this.guardCode = typeof guard?.code === 'string' ? guard.code : 'guard';
        this.commands = [];
        await this.persist();
      }
    } else if (this.halted) {
      // The owner tapped Allow on the phone for this screen: commands are open again.
      this.halted = false;
      this.guardCode = null;
      await this.persist();
    }
    this.wakeAgents({ kind: 'state' });

    // A command is finished when its result arrives: that state message carries `res` and
    // the screen the command produced. A wait= request for this cid gets it at once.
    const res = stored.res;
    if (res && typeof res === 'object' && !Array.isArray(res)) {
      const cid = (res as { cid?: unknown }).cid;
      if (typeof cid === 'string' && cid) this.finishCommandWaiters(cid, stored, res as Record<string, unknown>);
    }
    if (this.halted) this.haltCommandWaiters(stored);

    // Piggyback: a command waiting in the queue rides back on the state ack. A phone whose
    // screen keeps moving (or that is busy re-sending state) must never starve on
    // /v1/device/next, so every accepted state hands it the next command directly.
    // The state just stored is not a resync (`stateMsg` is set), so there is no resync here.
    // Older apps ignore these two fields and still take the command from /next as before.
    const ready = this.halted ? undefined : this.commands[0];
    return json({
      ok: true,
      ack: this.seq,
      seq: this.seq,
      stop: false,
      cmd: ready ?? null,
      has_cmd: !!ready,
    });
  }

  private async byeFromDevice(url: URL, now: number): Promise<Response> {
    const sid = url.searchParams.get('sid') ?? '';
    if (this.sid && sid === this.sid) {
      this.end('bye');
      await this.persist();
    }
    return json({ ok: true, ended: true });
  }

  // MARK: - Agent side

  private async stateForAgent(url: URL, now: number): Promise<Response> {
    const after = numberParam(url, 'after', 0);
    const wait = Math.min(Math.max(numberParam(url, 'wait', WAIT_MAX_MS), 0), WAIT_MAX_MS);
    this.lastAgentAt = now;

    if (this.sid && this.stateMsg !== null && this.seq > after) return this.agentState(now);
    if (wait > 0) {
      const outcome = await this.waitAgent(wait);
      if (outcome.kind === 'state' && this.sid) return this.agentState(Date.now());
      if (outcome.kind === 'stopped') return json({ ok: true, active: false, stopped: true });
    }
    return json({
      ok: true,
      active: !!this.sid,
      sid: this.sid,
      seq: this.seq,
      halted: this.halted,
      guard: this.halted ? this.guardCode : null,
      queued: this.commands.length,
      age_ms: this.stateAt ? now - this.stateAt : null,
      ttl_left_s: this.sid ? Math.max(0, Math.ceil((this.expiresAt - now) / 1000)) : 0,
      // The session is open but its state is not in memory: the phone resends it on its next poll.
      waiting_resync: !!this.sid && this.stateMsg === null,
      state: null,
    });
  }

  private agentState(now: number): Response {
    return json({
      ok: true,
      active: true,
      sid: this.sid,
      seq: this.seq,
      halted: this.halted,
      guard: this.halted ? this.guardCode : null,
      queued: this.commands.length,
      age_ms: this.stateAt ? now - this.stateAt : null,
      ttl_left_s: Math.max(0, Math.ceil((this.expiresAt - now) / 1000)),
      waiting_resync: false,
      state: this.stateMsg,
    });
  }

  private async commandFromAgent(url: URL, req: Request, now: number): Promise<Response> {
    const body = await readJson(req, MAX_CMD_BYTES);
    if (!body) return fail(400, 'E_BODY', 'Expected a JSON object {"tool":…,"args":{…}}.');
    const tool = typeof body.tool === 'string' ? body.tool : '';
    if (!TOOLS.has(tool)) return fail(400, 'E_TOOL', 'No such tool.');
    const rawArgs = body.args;
    const args = rawArgs && typeof rawArgs === 'object' && !Array.isArray(rawArgs) ? (rawArgs as Record<string, unknown>) : {};

    this.lastAgentAt = now;
    if (!this.sid) return fail(409, 'E_NO_SESSION', 'No bridge session is open. Start one on the phone.');
    if (this.halted) return fail(423, 'E_HALTED', 'A hard stop is waiting for the owner on the phone.');
    if (this.commands.length >= MAX_PENDING_COMMANDS) {
      return fail(429, 'E_QUEUE_FULL', 'The phone has not taken the last commands yet.');
    }

    const n = this.nextCmd();
    const cmd: Command = { n, cid: 'c' + n, tool, args, at: now };
    this.commands.push(cmd);
    this.wakeDevices({ kind: 'command', cmd });

    // wait=0 (the default) is the original reply: the command is queued, nothing more.
    const wait = Math.min(Math.max(numberParam(url, 'wait', 0), 0), CMD_WAIT_MAX_MS / 1000) * 1000;
    if (wait <= 0) return json({ ok: true, cid: cmd.cid, n, queued: this.commands.length });

    // One round trip: hold the request until the phone's next state carries this cid's `res`,
    // then return the result and the screen it produced together.
    const outcome = await this.waitCommand(cmd.cid, wait);
    return this.commandReply(cmd, outcome);
  }

  /** The reply to a `command?wait=` request once the wait ended (done, halted, stopped or timeout). */
  private commandReply(cmd: Command, outcome: CommandOutcome): Response {
    const now = Date.now();
    const base = {
      ok: true,
      cid: cmd.cid,
      n: cmd.n,
      queued: this.commands.length,
      active: !!this.sid,
      sid: this.sid,
      seq: this.seq,
      halted: this.halted,
      guard: this.halted ? this.guardCode : null,
      age_ms: this.stateAt ? now - this.stateAt : null,
      ttl_left_s: this.sid ? Math.max(0, Math.ceil((this.expiresAt - now) / 1000)) : 0,
    };
    if (outcome.kind === 'done') {
      return json({ ...base, completed: true, timed_out: false, res: outcome.res, state: outcome.state });
    }
    if (outcome.kind === 'halted') {
      return json({ ...base, completed: false, timed_out: false, halted: true, res: null, state: outcome.state });
    }
    if (outcome.kind === 'stopped') {
      return json({ ...base, active: false, completed: false, timed_out: false, stopped: true, res: null, state: null });
    }
    // Timed out: the command may still run. `state` is whatever the relay holds now, not
    // necessarily the screen after this command — check `completed` before trusting it.
    return json({ ...base, completed: false, timed_out: true, res: null, state: this.stateMsg });
  }

  private async stopFromAgent(now: number): Promise<Response> {
    const had = !!this.sid;
    this.stopCommandWaiters();
    this.sid = null;
    this.commands = [];
    this.stateMsg = null;
    this.stateAt = 0;
    this.halted = false;
    this.guardCode = null;
    this.stoppedAt = now;
    await this.persist();
    this.wakeDevices({ kind: 'stop' });
    this.wakeAgents({ kind: 'stopped' });
    return json({ ok: true, stopped: true, was_active: had });
  }

  // MARK: - Session life

  private end(reason: 'expired' | 'bye'): void {
    this.stopCommandWaiters();
    this.sid = null;
    this.commands = [];
    this.stateMsg = null;
    this.stateAt = 0;
    this.halted = false;
    this.guardCode = null;
    this.wakeDevices({ kind: 'stop' });
    this.wakeAgents({ kind: 'stopped' });
  }

  private expireIfNeeded(now: number): void {
    if (!this.sid) return;
    if (now >= this.expiresAt || (this.lastDeviceAt > 0 && now - this.lastDeviceAt > IDLE_MS)) {
      this.end('expired');
    }
  }

  private async persist(): Promise<void> {
    const meta: Meta = {
      sid: this.sid,
      createdAt: this.createdAt,
      expiresAt: this.expiresAt,
      halted: this.halted,
      stoppedAt: this.stoppedAt,
    };
    await this.ctx.storage.put('meta', meta);
  }

  private nextSeq(): number {
    const t = Date.now();
    this.seq = t > this.seq ? t : this.seq + 1;
    return this.seq;
  }

  private nextCmd(): number {
    const t = Date.now();
    this.cmdSeq = t > this.cmdSeq ? t : this.cmdSeq + 1;
    return this.cmdSeq;
  }

  // MARK: - Waiters (in memory; a request ends when they resolve or time out)

  private waitDevice(ms: number): Promise<DeviceOutcome> {
    return new Promise<DeviceOutcome>((resolve) => {
      const waiter: DeviceWaiter = { resolve: () => undefined };
      const timer = setTimeout(() => {
        this.deviceWaiters = this.deviceWaiters.filter((w) => w !== waiter);
        resolve({ kind: 'idle' });
      }, ms);
      waiter.resolve = (value) => {
        clearTimeout(timer);
        resolve(value);
      };
      this.deviceWaiters.push(waiter);
    });
  }

  private wakeDevices(value: DeviceOutcome): void {
    const all = this.deviceWaiters;
    this.deviceWaiters = [];
    for (const w of all) w.resolve(value);
  }

  private waitAgent(ms: number): Promise<AgentOutcome> {
    return new Promise<AgentOutcome>((resolve) => {
      const waiter: AgentWaiter = { resolve: () => undefined };
      const timer = setTimeout(() => {
        this.agentWaiters = this.agentWaiters.filter((w) => w !== waiter);
        resolve({ kind: 'idle' });
      }, ms);
      waiter.resolve = (value) => {
        clearTimeout(timer);
        resolve(value);
      };
      this.agentWaiters.push(waiter);
    });
  }

  private wakeAgents(value: AgentOutcome): void {
    const all = this.agentWaiters;
    this.agentWaiters = [];
    for (const w of all) w.resolve(value);
  }

  // MARK: - Command waiters (`POST /v1/agent/command?wait=`)

  private waitCommand(cid: string, ms: number): Promise<CommandOutcome> {
    return new Promise<CommandOutcome>((resolve) => {
      const waiter: CommandWaiter = { cid, resolve: () => undefined };
      const timer = setTimeout(() => {
        this.commandWaiters = this.commandWaiters.filter((w) => w !== waiter);
        resolve({ kind: 'timeout' });
      }, ms);
      waiter.resolve = (value) => {
        clearTimeout(timer);
        resolve(value);
      };
      this.commandWaiters.push(waiter);
    });
  }

  private finishCommandWaiters(cid: string, state: Record<string, unknown>, res: Record<string, unknown>): void {
    this.commands = this.commands.filter((c) => c.cid !== cid);
    const hit = this.commandWaiters.filter((w) => w.cid === cid);
    this.commandWaiters = this.commandWaiters.filter((w) => w.cid !== cid);
    for (const w of hit) w.resolve({ kind: 'done', state, res });
  }

  private haltCommandWaiters(state: Record<string, unknown>): void {
    const all = this.commandWaiters;
    this.commandWaiters = [];
    for (const w of all) w.resolve({ kind: 'halted', state });
  }

  private stopCommandWaiters(): void {
    const all = this.commandWaiters;
    this.commandWaiters = [];
    for (const w of all) w.resolve({ kind: 'stopped' });
  }
}
