---
name: host-reachability-test
description: "Use when testing reachability of a host/IP from a region."
---

# Host / IP Reachability Testing (multi-region, incl. mainland China)

## When to Use
- User asks whether a server IP/host/port is reachable from a specific
  region — most commonly "can mainland China reach it?"
- User wants to know if a foreign hosting IP is blocked/throttled on the
  mainland leg, or needs latency/packet-loss from a target region.
- NOT for: fetching a blocked *web page* (see `blocked-page-recovery`), or
  local port/process checks on the host itself.

Answer "can region X reach my server IP/port?" — especially "can mainland
China reach it?" — with a probing service that has nodes INSIDE that region.
A generic global ping cannot answer the mainland question.

## Procedure (in order)

### 1. Identify the host's public IP and location first
```bash
curl -s https://api.ipify.io            # public egress IP
curl -s https://ipinfo.io/json          # geo + ASN + hosting flag
```
Note the IP and whether it's a hosting/cloud range. Foreign hosting IPs
(Korea/JP/US/…) are frequently blocked or throttled on the mainland leg —
that is the expected explanation for a "China can't reach it" verdict, not
a server fault.

### 2. Pick a probing service that actually has nodes in the target region
See `references/region-node-coverage.md` for the decision table. Quick rule:
- Mainland-China nodes → `ping.pe` (Tencent/Aliyun/Telecom/Unicom/Mobile in
  real mainland cities).
- Global-only (no CN) → `check-host.net` API is fine, but it CANNOT answer
the mainland question.
- `itdog.cn` has mainland nodes but is Cloudflare-walled and its scraped page
is stale — avoid as primary.

### 3. Run a LIVE probe and read the RENDERED result (ping.pe)
ping.pe is a JS app behind Cloudflare; `document.title` shows "Just a moment…"
but the result table still renders into the DOM. Use the browser tool in a
FRESH named session, wait ~15s, then read `document.body.innerText`:
```python
# browser_exec, session=<unique name> — never reuse a session that hit a CF wall
new_tab("https://ping.pe/<IP>")
wait_for_load()
import time; time.sleep(15)
txt = js("document.body.innerText")
print(txt)   # grep for "China, <city>" rows and their Loss% column
```
Verdict: `100%` loss on every CN row while HK/JP/US rows are `0%` = mainland
blocked/not reachable (线路被墙/被限). `0%` on CN rows = reachable.

### 4. Verify the probe is about YOUR target — reject stale/cached data
A probe page (itdog via web_extract, or any cached copy) can return a
plausible table whose "响应 IP" is a DIFFERENT address (an old Aliyun HK IP,
not your target). Before concluding, confirm the reported response IP equals
your host's IP; if it doesn't, the data is stale and must be discarded.

### 5. Corroborate with the reverse direction from the server itself
```bash
for h in 223.5.5.5:53 119.29.29.29:53 180.101.50.242:443; do
  ip=${h%:*}; p=${h#*:}
  timeout 5 bash -c "echo > /dev/tcp/$ip/$p" 2>/dev/null && echo "$h 通" || echo "$h 不通/超时"
done
```
DNS ports (53) to mainland resolvers usually stay reachable even when the
target is blocked; high ports to mainland web hosts timing out corroborates
a partial block in BOTH directions.

## Pitfalls
- **check-host.net has zero mainland-China nodes** (its node list tops out at
hk1/sg1/jp1/us1). It proves global reachability but never the mainland
answer — do not run it and then claim anything about China.
- **itdog.cn / boce.com sit behind Cloudflare "Just a moment"** that headless
Chrome either can't pass or hangs on; and web_extract returns a STALE cached
result whose response IP is a different host. Treat itdog-as-scraped as
unreliable for a live verdict.
- **A headless-browser session that hits a Cloudflare wall can wedge the
daemon** — later `Runtime.evaluate`/`Page.navigate` time out. Recover by
opening a NEW named `session=` instead of retrying the stuck one.
- **ping.pe's Cloudflare title lies about emptiness** — the page height grows
and `innerText` carries the real result rows. Read the DOM; don't judge by
`document.title`.
- **Always confirm the probe's response IP == your target IP** before
reporting; a "China blocked" verdict is only valid if the probe actually
targeted your address.

## Support files
- `references/region-node-coverage.md` — which probing services have mainland-China nodes and their access gotchas.
