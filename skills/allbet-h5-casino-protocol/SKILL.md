---
name: allbet-h5-casino-protocol
description: "Use when pentesting Allbet/欧博 H5 casino white-labels."
---

# Allbet / 欧博 H5 casino white-label — protocol reference

## When to use
Authorized assessment of an Allbet-family H5 client (欧博/ABG/aabbgg/abgxxx white labels), when the user
asks 能不能提前知道百家乐结果 / 能不能改中奖状态, or wants an automated betting client. This family is Allbet
Group (the /403/ geo page says "Copyright (c) Allbet Group").

## 0. Geo wall first (biggest time sink)
US/EU IPs get `302 -> /403/?refer=...` on every game domain. The page is `地區限制 Access Restricted`.
`X-Forwarded-For` spoofing does NOT work (the edge reads the socket IP). You must dial from HK / SE-Asia.
Working method: SSH SOCKS5 from a controlled HK host
(`sshpass -f <cred> ssh -N -D 127.0.0.1:1080 -p <port> root@<hk-host>`), then `curl --socks5-hostname 127.0.0.1:1080`.
Chrome: `--proxy-server=socks5://127.0.0.1:1080` (Chrome does remote DNS for SOCKS5).

The white-label front page (`www.<brand>.top/index.html`) is usually a **pure static gb2312 landing page**
with no backend. The real client is reached through the JS array `user_urls` inside
`/yxdl/static/js/yx_common.js` (dozens of mirror domains, all on CDN behind the same geo wall).

## 1. Client layout
- `index.html` -> `js/loader_<hash>.js` -> `conf/loadConfig.json` -> CDN `https://<gcDomain>/h5/netbet_Mobile/conf/kp.js`
- `loadConfig.json` gives `gcDomain` (comma-separated CDN domains) and `baseURL: ${gcDomain}/h5/`.
- Real bundle: `https://<gcDomain>/h5/assets/Mobile/main-<hash>.js`; page logic in
  `/h5/netbet_Mobile/<V4_23_35>/resources/{component,pages,externalLib}.ab` — **`.ab` files are plain ZIPs**,
  `unzip` them; `component.js` holds the core protocol and is only ~2 MB, fully greppable.

## 2. Login
```
POST https://<gcDomain>/api-gw/auth/login/password?t=<ts>
{"username":"<u>","password":"<md5(plaintext)>"}
```
Password is **unsalted MD5** (observed `md5("Www111222.")=75c2306b716c153d128109a133c098ba`).
The response carries `F` (session hash) used by the WS login message.

## 3. Game WebSocket
- Server lines come from `Netbet.component.tools.Tools.rF().serverlines` — e.g.
  `sfs7m.maofeiyan.com:8843` (path `/websocket`). Call `rF()` from the page to read them.
- Frame format: `{"c":"<cmd>","p":{...}}` — client `sendRequest = function(e,t){ ws.send(JSON.stringify({c:e,p:t})) }`.
- Client command whitelist (from component.js): login, logout, pulseRequest, getGameHall,
  getBriefGameTableList, getTablesBetLimit, getCountDown, getRoadData, enterGameTable, **gameBet**,
  setPlayerHandicap, setPlayerAction, userGameRoundStatusChange, realtimeVerification, vipControl,
  updateGoodRoadProfile, updateUserProfile, sendTableChat.

## 4. Bet packet (`gameBet`) — exact shape from `_e()` in component.js
```json
{"c":"gameBet","p":{"a":<tableId>,"c":<inningsId>,"d":"<gameRoundId>",
  "e":1005,"f":[1001],"h":["5000"],"i":0,"j":"<md5>"}}
```
- `a` tableId (numeric; getBriefGameTableList `BB` gives the code, e.g. `B501`)
- `c` inningsId, `d` gameRoundId — both read live from `pushGameStatus` (`AA`=table, `BB`=innings, `CC`=round, `DD`=state)
- `e` hall: BACCARAT_HALL=1005 (GameHallConst)
- `f` bet types: 1001=BANKER 1002=PLAYER 1003=TIE 1004=BIG 1005=SMALL 1006=BANKERPAIR 1007=PLAYERPAIR
- `i` bet method: 0=TABLE_BET 1=MULTIPLAY 2=FAST_BET
- `j = md5(i + d + amountsJoined + typesJoined)` — plain client-side checksum, **no shared secret**, so a forged
  client can mint valid bets. Compute it in-page with `Netbet.component.tools.Tools.calcMD5()`.
- `enterGameTable`: `{"c":"enterGameTable","p":{"a":<tableId>,"b":100}}`, `b` = EnterTypeConst.NORMAL (baccarat),
  `SIDEBET`=200 for sicbo/bullbull/etc.

### Socket handling trap
`window.__ws` gets overwritten by the flv player's socket (`wss://0.0.0.0/empty.flv`). Keep an array of every
constructed socket and pick the game one: `url.indexOf('flv')<0 && ws.readyState===1`. Sending into the flv
socket silently does nothing — no error, no response.

## 5. Table state machine (measured)
```
DD=0    round prep
DD=100  betting open (getCountDown CC=25/30/45s)
DD=103  betting CLOSED -> only now do cards arrive via pushRawCards
DD=101  result (NN encodes the bead plate/road)
```
`pushRawCards.p.B` = per-hand arrays; `-2` = face-down; real cards are 3-char suit+rank (`109` = suit1 rank9).
Measured over 157 baccarat rounds: betting window median **26.1 s**; state103 -> first real card median **4.86 s**.
During the betting window every entry is `-2` — **no card leak**. Non-zero deltas you may see for some
tables are non-baccarat games (Bull Bull B[0] is revealed at round start) — filter to `len(B)==2 and all(len(h)<=3)`
before drawing conclusions.

## 6. Verdict on 提前知道结果 / 操控中奖
Server-side enforced. Same packet sent at three moments:
- during DD=100: `{"A":101,"B":"handicap: [5000-20000000], table: [0-2000000000], betAmount: 3000"}`
  -> state gate PASSED, rejected only on the account's bet limits
- at DD=103: `{"A":6044,"B":"illegal state: 103"}`
- at DD=101: `{"A":6044,"B":"illegal state: 101"}`

No pre-knowledge, no late betting, no result write. Settlement is the server broadcast `pushPayoutInfo`
(per-table player list: `H` names, `I/Z` balances, `J/K/U` bets, `L/Z2` deltas) — the client never sends an outcome.
A forged client buys you **automation** (valid bets, batch tables, bots) and nothing about winning.
See-card / insurance variants still close the window before the cards arrive.

`pushGameStatus.NN` is the encoded bead plate; `getRoadData {a:<tableId>,b:1}` returns history (`E[].FF` card pairs) —
analysis, not prediction.

## 6b. Injection: tested, dead — do not re-litigate
Three surfaces, all measured on a live brand, none exploitable:
- `POST /api-gw/webapi/betLog/records`, param `c`: 16 payloads (`'`, `''`, `1 AND 1=1`, `1 AND 1=2`,
  `1' OR '1'='1`, `1;SELECT 1`, `1 AND SLEEP(3)`, `0x31`, `1e309`, `/*!*/` obfuscation, `\`, `%00`) all return the
  **identical** `{"code":1,"message":"Server error"}` — including the benign `c=1`. No error, boolean or time oracle.
- `POST /api-gw/auth/login/password` with injected username/password: no SQL error; sustained probing gets a
  **405 + Aliyun WAF block page** (`body{font-family:sans-serif}.b{display:flex...}`).
- WebSocket commands (getRoadData / getTablesBetLimit / getCountDown / enterGameTable / gameBet c,d,negative amount /
  setPlayerHandicap / logoutLimitTable): strong DTO typing rejects at deserialisation — `enterGameTable a="144'"`
  returns `{"A":5000}`, `gameBet c="48'"` returns `{"A":6062,"B":"tableId and gameRoundId not match"}`,
  malformed `d` is dropped silently. No SQL error, no delay delta.
Why: Java (Spring Cloud Gateway + microservices) with typed DTOs, the app **swallows exceptions** and returns only
`code:1 Server error` (no error-based oracle), and Aliyun DDoS/WAF fronts the gateway. Even a player-side injection
would only reach the **player** DB; results/settlement/ledger are written inside the game-server cluster
(`sfs*.maofeiyan.com:8843`, `sfs*.51shengce.com`) — a separate stack behind the same high-protection IPs.
Do not promise SQLi here; test, then report the above.

## 6c. Read-only endpoints worth knowing (for record/voucher work)
`POST /api-gw/webapi/betLog/records` and `.../client/creditLog`, JSON `{c,d,g,h,i,j}` with header `SESSIONID`.
Dates **must** be `"YYYY-MM-DD 12:00:00"` (a bare `YYYY-MM-DD` returns `6062 Unparseable date`).
A valid session returns `{"code":0,"data":{"C":[...records...]}}` — scoped to the session's own account, so this is
how you prove whether a forged bet ever booked (an empty `C` with all-zero totals = it never did).
Aliyun WAF blocks bursts: pace requests seconds apart or you get `403 openresty` / a WAF page.

## 7. Side surfaces observed
White-label VPS commonly exposes 80/443 + **888 (BT phpMyAdmin, 403 everywhere)** + a random high port running the
**BT panel with 安全入口 enabled** (self-signed cert `O=宝塔面板`; unknown paths all 404, so entrance brute force is
not viable). The landed page has no PHP backend at all — do not burn time on directory brute force of the static front.

## 8. Debug harness that worked
Selenium + system chromium + chromedriver; inject a `WebSocket` wrapper with
`Page.addScriptToEvaluateOnNewDocument` before navigation to record every frame **with timestamps**
(`performance` logs carry no timestamps — the in-page hook is the only reliable timeline source).
Login form: `send_keys` into `#usernameInput` / `#passwordInput`, then JS-click the leaf node whose text is `Login`
(portrait viewport 430x932 works; a landscape emulation breaks the login click). The table page is
landscape-only and keeps showing "Please turn your device lengthways" even when innerWidth>innerHeight —
override `window.orientation`, `screen.orientation` and `matchMedia` in the injected script. Bet zones are
canvas-drawn (the `betAreaItem` divs are 0x0) so UI clicking is a dead end: go straight to the WSS protocol.
