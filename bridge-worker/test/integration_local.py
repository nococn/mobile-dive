#!/usr/bin/env python3
"""End-to-end check against `wrangler dev` (local workerd, real Worker + Durable Object).

    DEVICE=devtest-device-token-abcdef0123456789 AGENT=devtest-agent-token-9876543210abcdef \
      python3 test/integration_local.py http://127.0.0.1:8787

The two test tokens' SHA-256 hashes go in `.dev.vars` (never committed); nothing here is a real token.
"""
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8787'
DEV = os.environ.get('DEVICE', 'devtest-device-token-abcdef0123456789')
AG = os.environ.get('AGENT', 'devtest-agent-token-9876543210abcdef')
fails = []


def check(name, cond, detail=''):
    print(('ok   - ' if cond else 'FAIL - ') + name + (f'  [{detail}]' if detail else ''))
    if not cond:
        fails.append(name)


def call(method, path, token=None, body=None, timeout=30):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if token:
        req.add_header('Authorization', 'Bearer ' + token)
    if data is not None:
        req.add_header('Content-Type', 'application/json')
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode())


st, h = call('GET', '/healthz')
check('healthz v3', st == 200 and h.get('v') == 3, str(h))
check('agent token refused on device path', call('POST', '/v1/device/hello', AG, {'v': 1})[0] == 401)
check('device token refused on agent path', call('GET', '/v1/agent/state?wait=0', DEV)[0] == 401)
check('missing token refused', call('GET', '/v1/agent/state?wait=0')[0] == 401)

st, h = call('POST', '/v1/device/hello', DEV, {'v': 1, 'dev': {'ios': '27'}, 'caps': {}})
check('hello', st == 200 and bool(h.get('sid')), str(h))
sid = h['sid']

t0 = time.time()
st, r = call('GET', f'/v1/device/next?sid={sid}&after=0&wait=20000', DEV)
took = time.time() - t0
check('first poll (no state) answers resync at once', st == 200 and r.get('resync') is True and r.get('cmd') is None and took < 1.0, f'{took:.3f}s {r}')

tree = {'v': 1, 'seq': 1, 'view': 1, 'app': '카카오톡', 'm': 'tree', 'hash': 'h1',
        'nodes': [['1a2b3c', '팀채팅, 가족 단톡방', 'b', 0, 636, 1000, 78]]}
st, r = call('POST', f'/v1/device/state?sid={sid}', DEV, tree)
check('state accepted', st == 200 and r.get('ok') is True and r.get('stop') is False, str(r))
st, a = call('GET', '/v1/agent/state?wait=0', AG)
check('agent state', st == 200 and a.get('active') is True and a['state']['nodes'][0][0] == '1a2b3c' and a.get('waiting_resync') is False, str(a)[:160])

# wait=0: the old reply shape
st, c = call('POST', '/v1/agent/command', AG, {'tool': 'observe', 'args': {'mode': 'tree'}})
check('command?wait=0 legacy reply', st == 200 and set(c.keys()) == {'ok', 'cid', 'n', 'queued'} and c['queued'] == 1, str(c))
st, g = call('GET', f'/v1/device/next?sid={sid}&after=0&wait=20000', DEV)
check('device takes the command', st == 200 and g['cmd']['cid'] == c['cid'] and g['cmd']['tool'] == 'observe', str(g)[:120])
call('POST', f'/v1/device/state?sid={sid}', DEV, {**tree, 'seq': 2, 'res': {'cid': c['cid'], 'ok': True, 'ms': 0, 'note': 'state follows'}})

# piggyback: a command queued while the phone only posts state rides back on the state ack
st, c2 = call('POST', '/v1/agent/command', AG, {'tool': 'tap_id', 'args': {'id': '1a2b3c'}})
check('command queued for piggyback', st == 200 and c2.get('queued') == 1, str(c2))
st, ack = call('POST', f'/v1/device/state?sid={sid}', DEV, {**tree, 'seq': 2})
check('state ack piggybacks the queued command',
      st == 200 and ack.get('has_cmd') is True and ack.get('cmd', {}).get('cid') == c2['cid']
      and ack.get('cmd', {}).get('tool') == 'tap_id' and ack.get('ok') is True and ack.get('stop') is False,
      str(ack)[:200])
st, a = call('GET', '/v1/agent/state?wait=0', AG)
check('piggybacked command stays queued until its res', a.get('queued') == 1, str(a)[:160])
st, ack2 = call('POST', f'/v1/device/state?sid={sid}', DEV,
                {**tree, 'seq': 3, 'res': {'cid': c2['cid'], 'ok': True, 'ms': 210, 'note': 'tapped'}})
check('res for the piggybacked command leaves nothing to piggyback',
      st == 200 and ack2.get('has_cmd') is False and ack2.get('cmd') is None, str(ack2)[:200])
st, a = call('GET', '/v1/agent/state?wait=0', AG)
check('queue empty after the piggyback res', a.get('queued') == 0, str(a)[:160])

# one round trip: command?wait=5 held while the phone picks it up and posts res + new tree
box = {}


def agent_call():
    t = time.time()
    st, body = call('POST', '/v1/agent/command?wait=5', AG, {'tool': 'tap_id', 'args': {'id': '1a2b3c'}})
    box.update(took=time.time() - t, status=st, body=body)


th = threading.Thread(target=agent_call)
th.start()
time.sleep(0.05)
st, g = call('GET', f'/v1/device/next?sid={sid}&after={c["n"]}&wait=20000', DEV)
check('device gets the held command', st == 200 and g.get('cmd', {}).get('tool') == 'tap_id', str(g)[:120])
newtree = {'v': 1, 'seq': 3, 'view': 1, 'app': '카카오톡', 'm': 'tree', 'hash': 'h2',
           'nodes': [['abc123', '메시지 입력', 'b', 0, 900, 1000, 60]]}
time.sleep(0.25)
st, r = call('POST', f'/v1/device/state?sid={sid}', DEV, {**newtree, 'res': {'cid': g['cmd']['cid'], 'ok': True, 'ms': 310, 'note': 'tapped'}})
check('state with res accepted', st == 200, str(r))
th.join()
b = box['body']
check('command?wait= returns res + new state in one response',
      box['status'] == 200 and b.get('completed') is True and b.get('res', {}).get('note') == 'tapped'
      and b['state']['nodes'][0][0] == 'abc123' and b.get('queued') == 0 and b['res']['cid'] == g['cmd']['cid'],
      f"{box['took']:.3f}s completed={b.get('completed')} res={b.get('res')} queued={b.get('queued')}")

# timeout: no phone answer
t0 = time.time()
st, r = call('POST', '/v1/agent/command?wait=1', AG, {'tool': 'observe', 'args': {}})
took = time.time() - t0
check('command?wait=1 times out honestly',
      st == 200 and r.get('completed') is False and r.get('timed_out') is True and r.get('res') is None
      and r['state']['nodes'][0][0] == 'abc123' and r.get('queued') == 1 and 0.9 < took < 2.5,
      f'{took:.2f}s {str(r)[:120]}')

# held wait + agent stop → resolves at once as stopped
box2 = {}
th2 = threading.Thread(target=lambda: box2.update(res=call('POST', '/v1/agent/command?wait=5', AG, {'tool': 'observe', 'args': {}})))
th2.start()
time.sleep(0.1)
t0 = time.time()
call('POST', '/v1/agent/stop', AG, {})
th2.join()
took = time.time() - t0
b2 = box2['res'][1]
check('agent stop resolves a held command as stopped', b2.get('stopped') is True and b2.get('completed') is False and took < 2.0, f'{took:.2f}s {str(b2)[:120]}')
st, a = call('GET', '/v1/agent/state?wait=0', AG)
check('session closed after stop', a.get('active') is False and a.get('state') is None, str(a)[:120])
check('device next after stop → 409 (phone ends its loop)', call('GET', f'/v1/device/next?sid={sid}&after=0&wait=500', DEV)[0] == 409)

print('\n' + ('ALL PASSED' if not fails else f'FAILED: {fails}'))
sys.exit(1 if fails else 0)
