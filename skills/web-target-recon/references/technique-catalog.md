# Technique Catalog

Concrete probes and verification traps, by task. Extend in place; keep entries as rules plus the command, not incident narratives.

---

## Asset expansion: certificates reveal what DNS hides

The single highest-yield recon move against a domain whose live surface looks small. Historical certificate transparency entries keep subdomains that were later removed from DNS.

```bash
# certspotter — reliable JSON, no parsing traps
curl -s 'https://api.certspotter.com/v1/issuances?domain=<domain>&include_subdomains=true&expand=dns_names'

# crt.sh — send a User-Agent, and parse names in Python, never shell-pipe the JSON
curl -s -H 'User-Agent: Mozilla/5.0' 'https://crt.sh/?q=<domain>&output=json' -o /tmp/crt.json
python3 - <<'EOF'
import json
d = json.load(open('/tmp/crt.json'))
names = {n.strip() for e in d for n in e.get('name_value','').split('\n') if n.strip()}
cns   = {e.get('common_name','') for e in d}
print('\n'.join(sorted(names | cns)))
EOF
```

- Parse `common_name` **and** `name_value`. A shared certificate exposes sibling domains belonging to the same operator; the SAN list is the operator's footprint.
- Resolve the harvested list against a public resolver (`dig +short @8.8.8.8 <name> A`) — the local resolver's cache can report NXDOMAIN for a name that is live.
- Removed-from-DNS subdomains are still intelligence: they name past products (`fpadmin`, `fiapi`, `zf` — admin, API, payment) and tell you what to hunt for on the live hosts.

## Virtual host enumeration needs a negative control

`ffuf` with `-H 'Host: FUZZ.<domain>'` reports **every** candidate as a hit when the default server answers whatever Host it is given. That is a false-positive generator, and it is not distinguishable from real vhosts by the result list alone.

Confirm before believing: request one deliberately nonsense host and compare.

```bash
curl -sk -o /dev/null -w '%{http_code} %{size_download}\n' -H 'Host: <real-host>'  https://<ip>/
curl -sk -o /dev/null -w '%{http_code} %{size_download}\n' -H 'Host: asdfghjkl.<domain>' https://<ip>/
```

Identical code and size across both means the server has no vhost discrimination and the whole ffuf result is noise. Only differing responses are real.

## Masscan/fast-port false positives

`nmap --min-rate 2000 -p-` invents open ports when it gives up on retransmission. Its own `Warning: giving up on port because retransmission cap hit` is the tell. Re-verify every unknown port with `-sV` before writing it into a report; on this class of target the "twenty open ports" collapsed to the four that `--top-ports` had already found.

## Unauthenticated order/object reads

Payment and order flows frequently guard the account pages but not the receipt pages. Probe the object endpoints **without any cookie** and compare against an account endpoint as the control:

```bash
curl -sk 'https://<host>/cashier1.php?trade_no=<id>' -H 'User-Agent: ...'   # often 200, full detail
curl -sk 'https://<host>/user.php?tab=orders'                               # control: 302 to login
```

A 302 on the account page plus a 200 on the object page is a confirmed IDOR. Also test both `trade_no` and `out_trade_no` — controllers commonly accept either, and one may skip a check the other applies.

Order identifiers built as `YYYYMMDDHHMMSS` + counter are enumerable; say so in the report, since it converts "can read an order" into "can read every order in a window".

## UA gates

A response body like "open this inside the app" is a hint, not a wall. Set the platform UA and retry — an OAuth redirect usually follows.

```bash
curl -sk -o /dev/null -D- 'https://<host>/submit_pay.php?trade_no=<id>' \
  -H 'User-Agent: Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 MicroMessenger/8.0.40'
```

## Uncaught-exception probing

Feeding a type the code does not expect — an array where a string is required (`param[]=x`), or a value far past the column width — surfaces unhandled framework errors. Useful output:

- absolute filesystem path of the application
- source line numbers (which tells you the filter order: `trim()` on a line above the query explains why injection fails)
- database column names and engine errors

```bash
curl -sk -X POST 'https://<host>/<endpoint>' -d 'param[]=x'                     # trim()/string-type warning + path + line
curl -sk -X POST 'https://<host>/<endpoint>' -d "field=$(python3 -c 'print("A"*100)')"  # PDO 22001 data-too-long + column name
```

Treat it as information disclosure (low/medium) and say so accurately — it does not bypass authentication by itself.

## Upload paths: prove where bytes land before theorising

The suffix control and the storage location are independent facts. Test them separately, and read the saved path back from the app rather than assuming it from the request.

```bash
# 1. send a real minimal file, then read the profile page and extract the stored value
#    -> a rewrite appears (uploads/u_<md5>.png), which is the actual stored path
# 2. GET that stored path; a 200 with your bytes proves storage
# 3. to test suffix filtering, attempt the same bytes under each suffix and compare
#    whether a stored value changed at all
```

Findings worth stating precisely: a suffix whitelist that refuses `.php`, `.phtml`, and `.PHP` but accepts `.php.png`/`.gif`; no content validation; storage on the web path with enumerable names. That is disclosure plus a latent RCE if the server config ever routes those suffixes to the interpreter — it is **not** current RCE. Do not upgrade it.

## Requesting an abnormal Host shape

An endpoint that emits a redirect (OAuth, payment handoff) builds the `Location` from the incoming request. Send a Host that looks like `host:port/api.php` and inspect the raw `Location` — the emitted URL reveals the internal route the backend actually serves, which plain path probing never shows.

## Verify client-side rendering before reporting XSS

Server-side escaping rules differ by output context. A payload inside an HTML **attribute value** (`src="..."`, `value="..."`) is only character-reference decoded; entities there do not reopen tags. The same bytes in a text node behave differently.

Do not reason about this — load the page and read the parsed DOM:

```python
# via the browser helper
js("""(() => {
  const el = document.querySelector('img.u-avatar');
  return JSON.stringify({
    outer: el.outerHTML,
    childElementCount: el.childElementCount,
    childTags: [...el.children].map(c => c.tagName)
  });
})()""")
```

`childElementCount: 0` and no injected tag in the child list means the markup never became elements: the escaping holds and there is no XSS. Report accordingly and retract any earlier claim. The inverse also applies — a duplicated `&quot;&gt;&lt;` fragment in the raw HTML is not by itself proof of anything.

## Brute force accounting

- Measure throughput and run the rate math before starting a large list; report the ETA to the user and let them choose the scale.
- Enumerate usernames first via response differentials; only the account whose message differs is real.
- Once you have an account, testing its credentials is not a hit — report only *other* users' credentials as findings.
- Watch for a hand-launched probe and a background batch competing for the same bandwidth; that halves your rate and misreports it. Reap duplicate workers before measuring.

## Attribution discipline

Two contact identities on sibling pages, a service domain that turns out to belong to an unrelated operator (a theme with its own branding and an unrelated contact), or a dead domain in an old string — none of these are confirmed ownership. Record what is observed, and state the evidence grade next to it.
