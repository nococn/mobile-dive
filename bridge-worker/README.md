# mobile-dive-pickle-bridge — Cloudflare Worker 릴레이 (초안)

폰(개조 Mobile Dive)과 외부 에이전트(피클 등) 사이를 잇는 단일 Worker + Durable Object.
무료 플랜(Workers Free, SQLite Durable Object) 안에서만 동작하도록 설계했다. KV는 쓰지 않는다.

```
bridge-worker/
  wrangler.toml      바인딩·마이그레이션(new_sqlite_classes)
  package.json       wrangler / typescript / workers-types (dev)
  tsconfig.json
  src/index.ts       인증(Bearer → SHA-256 상수시간 비교) + 라우팅
  src/session.ts     BridgeSession Durable Object (세션·명령 큐·상태·long-poll·가드)
```

로컬 확인:

```sh
npm i
npm run typecheck
node --experimental-strip-types test/session.test.mjs        # DO 단위 테스트 (네트워크 없음)
# worker 경계까지: .dev.vars 에 테스트 토큰의 SHA-256 두 개를 두고
#   DEVICE_TOKEN_SHA256=… / AGENT_TOKEN_SHA256=…
npx wrangler dev --port 8787
python3 test/integration_local.py http://127.0.0.1:8787
```

`.dev.vars`·`node_modules/`·`.wrangler/`는 커밋하지 않는다.

## 배포 (5분, 무료)

```sh
cd bridge-worker
npm i
npx wrangler login                                   # 또는 CLOUDFLARE_API_TOKEN 환경변수

# 1) 토큰 두 개를 각각 32바이트 난수로 만든다. 평문은 폰(BridgePage)과 에이전트 보관함에만 둔다.
DEVICE=$(openssl rand -hex 32)
AGENT=$(openssl rand -hex 32)
printf '%s' "$DEVICE" | shasum -a 256 | cut -d' ' -f1    # Linux: sha256sum
printf '%s' "$AGENT"  | shasum -a 256 | cut -d' ' -f1

# 2) 해시만 Worker 시크릿으로 넣는다. 평문을 wrangler.toml·저장소에 넣지 않는다.
npx wrangler secret put DEVICE_TOKEN_SHA256
npx wrangler secret put AGENT_TOKEN_SHA256

npx wrangler deploy
# → https://mobile-dive-pickle-bridge.<subdomain>.workers.dev
curl https://mobile-dive-pickle-bridge.<subdomain>.workers.dev/healthz
```

폰: Mobile Dive → 설정 → Your AI → **Pickle Bridge** → 주소와 `DEVICE` 평문 저장.

## 엔드포인트

인증: `Authorization: Bearer <token>`. `/v1/device/*`는 device 토큰, `/v1/agent/*`는 agent 토큰만.
모든 응답은 JSON. `ok:false`이면 `{ "ok":false, "code":"E_…", "message":"…" }`.

| 메서드 | 경로 | 누가 | 무엇을 |
|---|---|---|---|
| GET | `/healthz` | 없음 | `{ok,service,v}` |
| POST | `/v1/device/hello` | 폰 | 세션 시작. `{v:1, dev:{…}, caps:{…}}` → `{sid, ttl_s, idle_s, poll_max_ms}` |
| GET | `/v1/device/next?sid&after&wait` | 폰 | long-poll(≤20 s). `{cmd:{n,cid,tool,args}}` 또는 `{cmd:null}`·`{resync:true}`·`{stop:true}` |
| POST | `/v1/device/state?sid` | 폰 | 화면 상태(트리/디프/이미지/가드) + 직전 명령 결과 `res`. ≤1.6 MB. 응답 `{ok,ack,seq,stop,cmd,has_cmd}` — 대기 명령이 있으면 `cmd`로 함께 내려줌(piggyback) |
| POST | `/v1/device/bye?sid` | 폰 | 세션 종료 알림 |
| GET | `/v1/agent/state?after&wait` | 에이전트 | long-poll. 최신 상태(또는 `state:null`), `halted`, `guard`, `ttl_left_s` |
| POST | `/v1/agent/command?wait=<sec>` | 에이전트 | `{tool,args}` → `{cid,n,queued}`. 가드 중 423, 세션 없음 409. `wait`는 0~25 s, 기본 0 |
| POST | `/v1/agent/stop` | 에이전트 | 킬 스위치: 세션 즉시 종료, 대기열 비움, 폰은 다음 poll에서 `{stop:true}` |

### 한 번의 왕복 — `POST /v1/agent/command?wait=<sec>`

`wait`를 주면(0~25 s, 기본 0 = 기존 응답 그대로) 명령을 큐에 넣고 **그 `cid`의 결과 `res`와 직후 상태가
실린 상태 메시지가 도착할 때까지** 요청을 붙잡는다. 도착하면 결과와 새 화면을 한 응답으로 돌려준다.

```jsonc
// completed: true — 폰이 명령을 실행하고 그 결과와 바뀐 화면을 함께 보냈다
{"ok":true,"cid":"c1798…","n":1798,"queued":0,"completed":true,"timed_out":false,
 "res":{"cid":"c1798…","ok":true,"ms":420,"note":"tapped"},
 "state":{"v":1,"seq":1798…,"view":1,"app":"카카오톡","m":"tree","hash":"…","nodes":[…],"res":{…}}}
// timed_out: true — 제한 시간 안에 결과가 오지 않음. state 는 명령 전 화면일 수 있다
{"ok":true,"cid":"c1798…","n":1798,"queued":1,"completed":false,"timed_out":true,"res":null,"state":{…}}
// halted: true — 하드 스톱 상태 메시지가 먼저 와서 멈춤
{"ok":true,…, "completed":false,"timed_out":false,"halted":true,"guard":"payment_word","res":null,"state":{…}}
// stopped: true — 그 사이 세션이 끝났다(에이전트 stop · 폰 bye · TTL · 새 hello)
{"ok":true,…, "completed":false,"timed_out":false,"stopped":true,"active":false,"res":null,"state":null}
```

- 명령은 `state.res.cid === cid` 인 상태 메시지가 저장되는 순간 완료로 보고 큐에서 빠진다.
- `completed:false` 면 명령이 아직 실행됐을 수 있다 — `GET /v1/agent/state?after=<seq>` 로 확인한다.
- `wait>0` 요청이 붙잡혀 있는 동안 DO 는 유휴로 내려가지 않는다.

### 상태 응답에 명령 동시 반환 (piggyback)

`POST /v1/device/state`의 응답은 저장된 상태의 ack와 함께 **큐에 대기 중인 첫 명령**을
`cmd`로 싣는다(없으면 `cmd: null, has_cmd: false`). 폰이 화면 변화(`ScreenMoved`)나 상태 재전송으로
`GET /v1/device/next`에 들어가지 못해도 명령이 굶지 않게 하기 위해서다.

```jsonc
// 명령이 대기 중일 때
{"ok":true,"ack":1798…,"seq":1798…,"stop":false,
 "cmd":{"n":1798…,"cid":"c1798…","tool":"tap_id","args":{"id":"1a2b3c"},"at":1798…},"has_cmd":true}
// 대기 명령 없음 (구버전 응답에 필드만 추가된 형태)
{"ok":true,"ack":1798…,"seq":1798…,"stop":false,"cmd":null,"has_cmd":false}
```

- 명령은 그 `cid`의 `res`가 실린 상태가 올 때까지 큐에 남는다. `res`를 보낸 상태의 ack는 그 명령을
  큐에서 빼고 **다음 대기 명령**을 바로 내려준다.
- `m:"guard"`로 세션이 멈추면 큐가 비므로 piggyback 도 없다. 상태가 막 저장된 뒤의 응답이므로
  `resync` 우선순위와는 충돌하지 않는다(상태가 없는 세션의 첫 `next`는 그대로 즉시 `resync`).
- v2/v3 앱은 새 필드를 무시하고 이전처럼 `GET /next`로 명령을 가져간다(그 명령은 `res` 전까지
  큐에 있으므로 중복 실행 없음). v4 앱은 `cmd`가 있으면 `next` 없이 바로 실행한다.

### 선택 필드 `dbg` — 민감 정보 없는 진단 숫자

각 상태 메시지에 폰이 고정 카운터만 붙인다(화면 텍스트·라벨·명령 인자·토큰 없음).

```jsonc
"dbg":{"net":0,"state-retry":0,"perform-timeout":0,"resync":0,"moved":2,"guard":0,
       "piggy":1,"last_dseq":4,"last_tool":"tap_id","last_ok":1}
```

`moved`는 `ScreenMoved`로 중단된 poll 수, `piggy`는 상태 ack로 받은 명령 수,
`last_ok`는 최근 도구 결과(-1 없음, 0 실패, 1 성공).

### `resync` — 상태를 잃은 DO 의 복구

DO 메모리(명령 큐·최신 상태)는 유휴 재기동 때 사라진다. 저장소의 `meta`(sid)만 남으므로 에이전트에게는
`active:true, seq:0, state:null, waiting_resync:true` 로 보인다. 이때 폰의 다음 `GET /v1/device/next` 는
**long-poll 없이 즉시** `{ok:true, cmd:null, resync:true}` 를 받고(큐에 명령이 있어도 그보다 `resync` 가 먼저),
전체 트리를 다시 보낸다. 같은 poll 에서 명령을 주지 않으므로 폰은 트리(id)를 먼저 채운 뒤 다음 poll 에서
명령을 받는다.

### 상태 메시지 (폰 → 릴레이 → 에이전트)

```jsonc
// 첫 화면·큰 변화: 트리 전체
{"v":1,"m":"tree","seq":12,"view":3,"app":"카카오톡","hash":"a1b2cd",
 "nodes":[["ccc3ff","뒤로","<",10,40,80,50],["3c59a7","검색","b",850,40,80,50], …]}
// 변화 없음 (약 43바이트 ≈ 12토큰)
{"v":1,"seq":13,"view":3,"app":"카카오톡","hash":"a1b2cd","m":"none"}
// 일부만 바뀜
{"v":1,"seq":14,"view":3,"app":"카카오톡","hash":"10cfae","m":"diff",
 "add":[["c86034","읽음","b",800,430,60,30]],"set":[],"del":[]}
// 최후 폴백: 540 px JPEG q50 (crop=[x0,y0,x1,y1] 가능)
{"v":1,"seq":15,"view":3,"app":"지도","m":"img","img":{"w":540,"h":1170,"q":50,"b64":"/9j/…"}}
// 하드 스톱 (라벨 없음, 코드만)
{"v":1,"seq":16,"view":3,"m":"guard","guard":{"code":"payment_word"}}
// 명령 결과는 어느 모드에나 붙는다
{"res":{"cid":"c1735280000123","ok":true,"ms":180,"note":"tapped"}}
```

- 노드: `[id, label, role, left, top, wide, tall]` (화면 대비 1/1000 정수). role `b` 버튼/링크/필드, `s` 스위치(+`0|1`), `c` 선택됨, `<` 뒤로, `t` 텍스트. 터치점이 프레임 중앙에서 30‰ 넘게 벗어나면 끝에 `[x,y]`를 덧붙인다.
- 선택 필드 `dbg`(v4 앱): 민감 정보 없는 진단 카운터. 아래 「선택 필드 `dbg`」 참고.
- `seq`는 릴레이가 붙이는 전역 단조 번호(밀리초). `dseq`는 폰 자체 번호.
- `part:1`은 iOS가 이름을 다 읽지 못했다는 표시, `rot:1`은 화면 방향 불일치.
- `say`는 폰에서 사장이 직접 쓴 답장(에이전트에게 전달).
- 가드가 풀리면(폰에서 사용자가 Allow) 다음 상태는 `m:"tree"`로 온다. `halted`는 릴레이가 자동 해제.

### 명령 메시지 (에이전트 → 릴레이 → 폰)

`tool`은 두 종류:

| tool | args | 하는 일 |
|---|---|---|
| `observe` | `{mode?: "tree"\|"detail"\|"image", crop?:[x0,y0,x1,y1]}` | 다음 상태를 요청. `detail`은 정적 텍스트 포함 최대 80노드, `image`는 사진 강제 |
| `tap_id` | `{id}` | 직전 상태의 노드 id를 탭 (좌표 계산 0토큰) |
| `tap_name` | `{name}` | iOS 컨트롤 이름이 유일하게 하나 일치하면 탭 (`ControlNames.named`) |
| `paste` | `{text, submit?:bool, field?:id}` | 한글·긴 글을 한 스텝으로: 페이스트보드 주입 + ⌘V (`rr_device_paste`), 실패 시 길게 눌러 메뉴의 Paste |
| `macro` | `{steps:[{tool,args},…]}` ≤20 | 폰 안에서 연속 실행(왕복 1회). 가드·실패 시 중단 |
| `end` | `{}` | 에이전트가 세션 종료 |
| 나머지 | PhoneMove 형식 그대로 | `tap{x,y}`, `press_and_hold`, `scroll`, `type_text`, `open_app`, `press`, `drag`, `wait`, `reply`, `confirm`, `hang_up`(원격 거부), `ignore` — 좌표는 0…1000 |

```sh
A="Authorization: Bearer $AGENT"
B=https://mobile-dive-pickle-bridge.<subdomain>.workers.dev

curl -s -H "$A" "$B/v1/agent/state?after=0&wait=20000" | jq
curl -s -H "$A" -H 'content-type: application/json' -d '{"tool":"tap_id","args":{"id":"3c59a7"}}' "$B/v1/agent/command" | jq
curl -s -H "$A" -H 'content-type: application/json' -d '{"tool":"paste","args":{"text":"내일 6시에 시간 돼?","submit":true}}' "$B/v1/agent/command" | jq
curl -s -H "$A" -X POST "$B/v1/agent/stop" | jq
```

### 오류 코드

| HTTP | code | 뜻 |
|---|---|---|
| 400 | `E_BODY` / `E_TOOL` | JSON 아님 / 모르는 tool |
| 401 | `E_AUTH` | Bearer 없음·불일치 |
| 409 | `E_NO_SESSION` | 폰에서 브리지 세션이 열려 있지 않음(또는 sid 불일치) |
| 413 | `E_BODY` | 상태 > 1.6 MB / 명령 > 32 KB |
| 423 | `E_HALTED` | 하드 스톱 대기 중(폰에서 사장이 Allow/Don't) |
| 429 | `E_QUEUE_FULL` | 폰이 아직 안 받은 명령 16개 |
| 500 | `E_INTERNAL` | DO 내부 오류 |
| 503 | `E_CONFIG` | 시크릿(토큰 해시) 미설정 |

## 무료 한도 계산 (2026-12-27 docs 기준)

| 항목 | Workers Free | 이 설계의 사용 |
|---|---|---|
| 요청 | 100,000 /일 | 1스텝 = 4요청(device state, device next, agent state, agent command). 1.5초/스텝 15분 세션 ≈ 2,400요청 → 하루 40세션 |
| DO 요청 | 100,000 /일 | 위와 동일(요청마다 DO fetch 1) |
| DO duration | 13,000 GB-s /일 (128 MB) | 활성 대기·long-poll 시간만 과금: 15분 세션 ≈ 900 s × 0.128 GB = 115 GB-s → 약 110세션. 대기자 없으면 0 |
| SQLite 쓰기 | 100,000 행 /일 | hello·가드 변화·bye·stop에만 `meta` 1행 → 세션당 3–5행 |
| SQLite 읽기 | 5,000,000 행 /일 | 콜드 스타트 1행 |
| KV | (100k 읽기 / 1,000 쓰기) | **사용 안 함** |

- long-poll 상한 20초, 한쪽당 대기자 1개. 폰은 화면이 바뀌면 그 대기를 스스로 끊고 상태를 보낸다(최대 지연 0.12 s).
- 세션 하드 캡 30분, 폰 요청이 180초 없으면 만료(`alarm()`으로 정리).
- 상태·명령 본문은 로그로 남기지 않는다. 저장소에는 `meta`(sid·시각·가드 여부)만.

## 보안 메모

- Worker는 토큰의 **SHA-256만** 갖는다(`DEVICE_TOKEN_SHA256`/`AGENT_TOKEN_SHA256`). 토큰 평문은 폰 Keychain과 에이전트 보관함에만.
- device 토큰으로 `/v1/agent/*`에 접근할 수 없고 그 반대도 마찬가지(경로 접두사로 역할 분리).
- 가드(`halted`)는 폰이 보낸 `m:"guard"` 상태로만 켜지고, 폰이 정상 상태를 보내야만(사장이 폰에서 Allow) 꺼진다. 에이전트가 원격으로 풀 수 있는 엔드포인트는 없다.
- 킬 스위치 `/v1/agent/stop`은 즉시 세션을 닫고 폰의 다음 poll에 `stop`을 보낸다. 폰은 세션을 닫고 공유를 중지한다.
