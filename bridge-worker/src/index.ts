/**
 * Mobile Dive ↔ Pickle bridge relay — Worker entry point.
 *
 * Two parties talk through one Durable Object (`BridgeSession`, SQLite storage):
 *   device  — the patched Mobile Dive app on the owner's iPhone (outbound HTTPS only)
 *   agent   — Pickle, or any client holding the agent token
 *
 * The Worker only authenticates and routes. Every request is one fetch to the
 * DO, which keeps the session in memory and persists only what must survive an
 * eviction (see session.ts).
 *
 * Auth: `Authorization: Bearer <token>`, where the Worker holds only the
 * SHA-256 hex of each token (secrets DEVICE_TOKEN_SHA256 / AGENT_TOKEN_SHA256).
 * A device token cannot read /v1/agent/* and the other way round.
 *
 * Nothing here logs a request body or a state message.
 */
import { BridgeSession } from './session';

export { BridgeSession };

export interface Env {
  SESSION: DurableObjectNamespace;
  /** 64 hex chars, lowercase: sha256(device token). Set with `wrangler secret put`. */
  DEVICE_TOKEN_SHA256: string;
  /** 64 hex chars, lowercase: sha256(agent token). */
  AGENT_TOKEN_SHA256: string;
}

// 3: state ack piggybacks a queued command (`cmd`, `has_cmd`); older apps ignore the fields.
const VERSION = 3;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  });
}

function fail(status: number, code: string, message: string): Response {
  return json({ ok: false, code, message }, status);
}

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

/** Same length and no character differs: constant time over the hex digest. */
function sameHex(a: string, b: string): boolean {
  if (!a || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function bearer(req: Request): string | null {
  const header = req.headers.get('authorization') ?? '';
  const match = /^Bearer[ ]+([\x21-\x7e]{16,300})$/.exec(header);
  return match ? match[1] : null;
}

async function allowed(req: Request, expectedHex: string | undefined): Promise<boolean> {
  const token = bearer(req);
  if (!token || !expectedHex) return false;
  return sameHex(await sha256Hex(token), expectedHex.trim().toLowerCase());
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const path = url.pathname;

    if (path === '/healthz') return json({ ok: true, service: 'mobile-dive-pickle-bridge', v: VERSION });

    let role: 'device' | 'agent' | null = null;
    if (path.startsWith('/v1/device/')) role = 'device';
    else if (path.startsWith('/v1/agent/')) role = 'agent';
    if (!role) return fail(404, 'E_NOT_FOUND', 'No such endpoint.');

    const expected = role === 'device' ? env.DEVICE_TOKEN_SHA256 : env.AGENT_TOKEN_SHA256;
    if (!expected) return fail(503, 'E_CONFIG', 'The bridge is not configured: set the token hash secrets.');
    if (!(await allowed(req, expected))) return fail(401, 'E_AUTH', 'Missing or wrong bearer token.');

    // One phone, one session: a single Durable Object per deployment.
    const stub = env.SESSION.get(env.SESSION.idFromName('device'));
    return stub.fetch(req);
  },
};
