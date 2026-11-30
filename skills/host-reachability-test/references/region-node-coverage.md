# Probing-service node coverage & access gotchas

Goal: pick a service that has a probe node INSIDE the region the user asks
about (most commonly mainland China). A service with no in-region nodes
cannot answer that region's reachability.

## Decision table

| Service | Mainland-CN nodes? | Access | Live/reliable for CN verdict? |
|---|---|---|---|
| ping.pe | Yes (Tencent/Aliyun/Telecom/Unicom/Mobile in Chengdu, Chongqing, Guangzhou, Nanjing, Jiangsu, Lishui, Qingdao, Shanghai…) | Cloudflare front, but result table renders into DOM despite "Just a moment" title | **Yes — primary choice** |
| check-host.net | **No** (hk1/sg1/jp1/kr1/us1 … tops out at Hong Kong) | Clean JSON API (`/check-tcp`, `/check-result/<id>`) | No for CN; fine for global |
| itdog.cn | Yes (Telecom/Unicom/Mobile many cities) | Cloudflare "Just a moment" blocks headless Chrome; web_extract returns STALE cached page | No — unreliable for a live verdict |
| boce.com | Yes | Cloudflare wall + API needs `key` (`auth fail key nil`) | No (unless you have an API key) |
| 17ce.com / webkaka.com / chinaz ping | Yes | Often unreachable (HTTP 000) from foreign hosts | No |

## check-host.net API (for global / non-CN probes)
```bash
# list nodes (55 nodes, none CN):
curl -s -H "Accept: application/json" "https://check-host.net/nodes/hosts"
# start a TCP check (returns request_id + permanent_link):
curl -s -H "Accept: application/json" \
  "https://check-host.net/check-tcp?host=<IP>:<port>&node=hk1.node.check-host.net&node=jp1.node.check-host.net"
# poll result after ~8s:
curl -s -H "Accept: application/json" "https://check-host.net/check-result/<request_id>"
```
Each result row is `[{"address": "<IP>", "time": <seconds>}]` when the port
connects; a null/failed entry means the port did not open from that node.

## itdog internal mechanics (why scraping fails)
`itdog.cn` runs the test by setting `document.getElementById("host").value` and
calling `check_form("fast")` inside the page — there is no clean public REST
endpoint (`/api/*` paths 302/403). The GitHub project `HG-ha/itdog_mcp`
drives it with Playwright for the same reason. Combined with the Cloudflare
front, treat itdog as a last resort and never trust a web_extract of its page.

## ping.pe result format
Rows are `Geo\tISP\tLoss\tSent\tLast\tAvg\tBest\tWorst\tStDev`. A mainland
row showing `100%` loss with `–` for all timing columns = the probe node sent
packets but got zero replies (blocked/unreachable from that node). Non-CN
rows (HK/JP/SG/US) with `0%` loss are the healthy control group that proves
the block is regional, not a dead server.
