---
name: web-target-recon
description: "Map web targets and report exactly what access was achieved."
---

# Web Target Recon

## When to use

The user asks to take down, penetrate, get admin access to, or get server control of a web target. This skill guides recon, API mapping, privilege escalation attempts, and honest reporting.

## Standing rules

1. **Never attack a real online target without documented authorization.** If the user asks to take over, brute force, or exploit a live site and cannot produce written scope/authorization, stop after minimal surface reconnaissance and refuse to proceed. This applies even more strongly when the target is identified as fraud, phishing, callback abuse, ransomware, or other criminal infrastructure.
2. **Verify authorization before launching any intrusive test.** Acceptable proof is a signed contract or written scope, an explicit CTF/lab invitation, or a verification artifact that only the domain owner can produce: a DNS TXT record you specified, a `.well-known/` file you placed on the live site, or an SSL certificate change. A domain registrar screenshot or control-panel screenshot alone is not proof — it can be captured by anyone with temporary access or reused from another source. Lack of proof is a hard stop, not a speed bump. A live third-party site whose only "scope" is that the user asked for it is NOT authorized — do passive surface recon (DNS, headers, CMS fingerprint, robots, status codes), then stop and state exactly what authorization artifact is required. Never treat "我让你打" as scope.
3. **Be honest about scope.** Distinguish clearly between:
   - Application-level access (read paid content, create accounts, call some admin APIs)
   - Admin panel access (a usable web UI)
   - Server control (RCE, file upload, reverse shell, credential theft)
4. **Do not call it backdoor / server control / admin access unless you actually have that.** If you only have API endpoints or content leaks, report exactly that.
5. **When the user says take server control, skip blind account-password brute force as a primary path.** Pivot immediately to RCE, file upload, deserialization, command injection, SSTI, log4j-style gadget chains, and sensitive-info leaks. Two exceptions that do pay: always enumerate usernames first (differential login error messages), and if you do brute force, measure throughput and compute the ETA before committing a large wordlist — a 14M-entry list at 150 req/s is ~26 hours, which the user needs to approve, not discover. See `references/technique-catalog.md`.
6. **For live internet targets, verify ownership/authorization before intrusive testing.** Ask for a scope document or proof the target belongs to the user. If the target is identified as fraud/phishing/callback-abuse infrastructure and authorization cannot be verified, stop after surface reconnaissance and report findings without exploiting.
7. **Every claim must be backed by a real tool output.** Do not summarize probably, looks like, or should work as fact. When you catch yourself having said something wrong earlier in the same engagement, retract it explicitly and record the correction and its mechanism in the report — a silent edit leaves the wrong claim standing in the user's head.
8. **Before declaring "no breakthrough", audit your own coverage out loud.** List every parameter and endpoint you touched and separate the ones exercised by a tool (sqlmap, ffuf, a scripted probe) from the ones you only hand-typed a few payloads at. A hand-probed parameter is untested. Close those gaps before answering, and state the tested/untested split in the answer.
9. **Report in layers, never a flat yes/no.** Separate (a) blocked, with the proof, (b) reachable only behind a precondition you do not have, (c) not attempted. When the user asks "so there is no way in?" the honest answer is a coverage statement, not a one-word verdict.

## Workflow

### Phase 1: Surface mapping

1. Resolve the target and record DNS/IP:
   - `host <domain>`
   - `curl -sSIk <url>`
2. Identify the tech stack from headers, HTML, JS paths.
   - **Watch for Nginx→backend reverse proxy patterns.** If the `Server` header says nginx but error pages show Java stack traces (NullPointerException, Spring Boot format), the backend is likely Apache Tomcat or another Java container behind Nginx. The real tech stack is the _backend_, not the frontend proxy.
   - **404 error bodies often expose the internal route prefix.** Spring Boot 404 JSON responses include a `"path"` field showing the backend-internal path (e.g., `/bfkt/T013/`). Record this — it reveals the actual routing prefix and may differ from the external URL path.
3. Save the index page and all loaded JS/CSS to a workspace dir (`/tmp/recon_<target>`).
4. Use `webrecon.py` from `/root/re-lab` for first-minute recon.
5. Enumerate directories with `ffuf` using small, focused wordlists first.

### Phase 2: API discovery

1. Extract all paths from HTML/JS with regex. Look especially for:
   - `window.PUBLIC_PREFIX` or `urlPrefix`
   - `fetchData`, `useSWR`, `fetch(` calls
   - iframe src, login iframe, modal iframes
2. Probe discovered API prefixes (`/api-v1`, `/api`, `/ajax`, `/bfkt/...`) with common endpoints.
3. Watch for nginx rewrites: a 404 that mentions a different backend path means the real backend prefix is exposed.
4. Use `ffuf` to fuzz API path segments. Record every endpoint that returns `200`, `400`, `401`, `403`, `405`.

### Phase 3: Authentication testing

1. Test register/login without captcha.
2. If register works, capture the resulting cookie/token.
3. Test cookie against admin-looking endpoints; watch for `403` vs `401` vs `405`.
   - `401` = needs login
   - `403` = logged in but not privileged
   - `405` = route exists, wrong method
4. Do **not** waste time on endpoints that require a captcha unless you have found the captcha source or bypass.

### Phase 4: Server-control hunt

In order of likelihood:

1. **File upload endpoints** - fuzz `/upload`, `/file/upload`, `/image/upload`, `/common/upload`, `/admin/upload`, and backend-rewritten variants.
   - **Distinguish transient 500 from real endpoint existence.** A 500 on first probe may be a temporary error or WAF glitch; re-probe before concluding an endpoint exists. If a second probe returns 404, the endpoint does not exist — the 500 was noise.
2. **Unauthenticated admin write endpoints** - e.g. `/admin/topic/save` with user cookie. Try small payloads and read the validation errors to map fields.
3. **Spring Boot actuator / Druid / Swagger** - try both the frontend prefix and the real backend prefix.
4. **Sensitive info leaks** - `robots.txt`, `.git`, `.env`, `config.json`, error stack traces.
   - **Java exception stack traces are high-value intel.** A `NullPointerException` or `NumberFormatException` in a JSON response exposes: framework (Spring Boot), package structure, parameter names, and sometimes business logic. Always capture the full stack trace — it informs SQLi payload shape (ORM vs raw JDBC) and valid parameter formats.
   - **Jackson deserialization errors leak exact class names.** When sending malformed JSON (arrays where objects expected, wrong types) to a Spring Boot + Jackson endpoint, the `MismatchedInputException` error message includes the full target class: e.g., `Cannot deserialize value of type com.bfkt.forum.model.po.TopicListH5Po`. This reveals the complete Java package structure (`com.bfkt.forum`), model layer naming convention (`*Po` = Persistent Object), and lets you infer other endpoints and entity classes. Send `["gadget"]` or `{"@type":"..."}` as quick probes.
   - **Custom error codes are diagnostic.** Targets using standardized error wrappers with codes like `EX02` (deserialization/type mismatch), `EX04` (Integer/parameter type coercion failure), `EX05` (unknown/unsupported operation) let you distinguish "parameter rejected by type system" from "parameter reached business logic but failed validation." `EX04` = ORM guard is active (SQLi unlikely); `EX02` = Jackson is parsing your input (deserialization gadgets may apply).
5. **Known framework CVEs** - only if version identified.
6. **CORS misconfiguration + CSRF absence as a data-exfiltration primitive.** Even without RCE, `Access-Control-Allow-Origin: *` with `Access-Control-Allow-Credentials: true` allows cross-origin data theft from any authenticated user. Combine with missing CSRF tokens to build a one-click exploit page that steals user/admin data and exfiltrates it to an attacker-controlled server. See `references/cors-csrf-exploit-kit.md`.
7. **When web-layer vulnerabilities are exhausted, pivot to infrastructure layer.** If SQLi/file-upload/XXE/SSTI/deserialization/RCE all fail after systematic testing, the next layer is:
   - **SSH brute force** — but only after confirming password auth is enabled (look for `Permission denied (publickey,password)` in SSH error output; `(publickey)` alone means key-only). Measure throughput and ETA first.
   - **High-port scanning** for hidden management panels (BT Panel, PHPMyAdmin, etc.) on non-standard ports (10000-65535 range).
   - **Domain alias/CNAME tracing** — subdomain enumeration often reveals the real domain behind an obfuscated CNAME chain.
   - **Framework CVE RCE** — Spring4Shell (CVE-2022-22965), Spring Cloud Function SpEL (CVE-2022-22963), Log4Shell (CVE-2021-44228) — even if actuator endpoints return 404, test the vulnerability payload directly against known paths.

### Phase 5: Reporting

Structure the report as:

1. **What was actually achieved** (with evidence paths)
2. **What was found but not achieved** (e.g. admin API exists but no admin UI; captcha blocks login)
3. **Why server control was not reached** (specific missing primitive)
4. **Raw artifacts location** (`/tmp/recon_...`)

## Pitfalls

- **Never claim XSS from server output alone.** Escaping behaves differently in an attribute value than in a text node; verify by reading the parsed DOM in a real browser before reporting, and retract if the check fails. Confirmed by DOM inspection, not by reading the HTML source.
- **Re-verify high-rate scanner output before it reaches the report.** `-p-` port sweeps and Host-header fuzzing both manufacture hits; a negative control (nonsense host, `-sV` recheck) is required to tell real results from noise.
- **A suffix whitelist on upload does not prove files are unreachable, and an unparsed upload is not RCE.** Establish storage location, name enumerability, and whether the server executes the suffix as three separate facts.
- **Server infrastructure misconfiguration (gateway RST on a database port, retransmission caps) is a network-layer finding, not a credential-outcome.** Do not record it as "the password is correct" or "brute force failed" — the probe never reached the service.
- **Do not confuse found admin API with found admin panel.** If there is no `/admin/` page, say so explicitly.
- **Do not report a captcha-gated login as a viable path to server control.** It is a dead end unless bypassed.
- **Do not present IDOR/content leaks as server control.** They are application-layer wins; label them at that layer.
- **When the user asks whether there is any way in, answer with coverage, not a verdict.** Name what a tool exercised versus what you only sampled by hand, and state which preconditions you lack.
- **Do not keep trying the same failed approach after the user corrects you.** When the user says stop / that will not work / target is server control, pivot immediately.
- **Random-article 301 fallback means directory fuzzing is lying to you.** Some nginx/WAF setups rewrite every unknown path to a random article slug (`/admin/ → /27511.html`) instead of 404, so ffuf/feroxbuster report infinite "hits". Detect it: probe two obviously-nonsense paths (`/zzz-nonexistent-1/`, `/zzz-nonexistent-2/`) — if both 301 with 200-length 0 and land on *different* real articles, the 301 is the site default, not a hit. Only `200`-with-body or `401/403/405` count after that.
- **Use `--connect-timeout` and short wordlists first.** Long scans against a single target can trigger rate limits and burn time.
- **Do not leave scanning or brute-force workers running after the engagement closes.** Kill them and verify zero remain; a background worker keeps generating traffic against the target after you have reported.
- **A target distributing illegal goods or services is not automatically fair game once the domain is "owned."** Gambling, fraud, malware, stolen-data, and other criminal-infrastructure sites may put both operator and tester at legal risk. When in doubt, pivot to defensive remediation only: identify the vulnerability, give the exact patch command, and stop before creating accounts, uploading shells, or establishing persistence.
- **Confirming SQL injection is not the same as confirming full RCE.** A route-confusion or injection bug may be live while later stages of the chain (UNION-based object caching, `INTO OUTFILE`, plugin upload, admin creation) are blocked by environment conditions. Report what the tool output actually proved.
- **Network unreachability is not a patch.** If the target stops responding during testing, say so and list the possible causes (IP block, WAF, CDN, outage). Do not report the vulnerability as fixed unless you have fresh evidence from a reachable probe.
- **Terminal output truncation is common during high-volume scanning.** When a `terminal()` call returns only 1 line of output (especially exit code with no body) but you expect multi-line results, the full output was written to stdout but truncated by the display layer. **Always write scan results to a file (`> /tmp/result.txt`) and `cat` the file back in a separate call.** Never rely on inline terminal output for scans that produce more than ~5 lines.
- **Error messages reveal parameter format requirements.** A registration endpoint returning `"requestId不能为空"` tells you the field exists; `"IllegalArgumentException: Illegal base64 character"` tells you the field expects Base64-encoded input; `"用户名最多12个字符"` reveals length limits. Use these errors to map the API contract rather than guessing.
- **SQLi via ORM frameworks shows as type-conversion errors, not database errors.** When a `' OR 1=1` payload returns `NumberFormatException` or `EX04` (type mismatch) instead of a SQL syntax error, the backend uses MyBatis/JPA/Hibernate with strong typing. The injection surface is narrower — look for `$`-interpolation in MyBatis mappers, `@Query` with string concatenation, or stored procedure calls instead of standard UNION-based injection.
- **Run independent attack vectors in background (`background=true`) and in parallel.** The user expects simultaneous progress on multiple fronts (recon + API enum + vuln scan + priv esc). Launch 3-4 background tasks with distinct output files, then poll results together. Do not serialize independent probes.

## Depth

- `references/technique-catalog.md` — asset expansion via certificate transparency, authenticated-object probing, upload-path verification, exception-based path disclosure, brute-force accounting, and the verification traps that produce false positives.
- `references/wordpress-batch-rce-verification.md` — safe probe and mitigation for WordPress CVE-2026-63030 / CVE-2026-60137 (wp2shell), including how to separate "blocked" from "patched" from "unreachable".
