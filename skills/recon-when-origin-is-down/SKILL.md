---
name: recon-when-origin-is-down
description: "Use when a Cloudflare target flips 522/5xx."
---

# Recon when the origin is flapping

A 522/523/524 behind Cloudflare means CF reached the edge but not the origin — the target is
intermittently up, and every path probe becomes a coin flip.

## What works

- **Poll, do not conclude.** One 522 is not "site down": 2 of 5 probes returning 200 on the same
  URL is normal. Retry each path until it lands (10–12 tries, 3–5 s apart) and persist each page to
  disk the moment it succeeds, so a later stall costs nothing.
- **Do not open a new HTTP client per probe.** One `requests.Session()` with a real mobile UA and
  `Accept-Language: zh-CN` lands far more 200s than fresh `curl` invocations.
- **Background the long loop.** A 30-path sweep across a flapping origin outlives a foreground tool
  budget. Run a retry-until-success loop, log to a file, read the file.
- Treat 5xx as "not yet"; only then fall through to a 404/403 verdict.
- Redirect a long-running result file out of a pipe (`> log 2>&1`, no `| tee`) — buffered pipes
  swallow progress that a poll would otherwise show.

## Which verdicts are worthless while the origin flaps

- `404 / 9 bytes / 0 bytes` from one probe per path — a 404 needs a second confirmation once a
  known-good path returns 200 in the same round.
- "parameter not accepted" from a single request. In PHPWind, `loadthread.php` echoes the SQL only
  when the parameter is *empty* (`?authorid=`) and returns a generic page otherwise; a single
  `?authorid=1` probe reads as "no injection" and is simply wrong.
- Any "nothing here" line written before at least one full round completed.

## Fingerprinting that survives flapping

Static assets and headers come back on the first 200: `<meta name="generator" content="7.3.2">`
plus `PHPWind V7.3.2` in `/wap/` and a PHPWind `robots.txt` identify PHPWind 7.x from one fetch.
`GET /ck.php` returning a few-hundred-byte PNG is the captcha endpoint.

## A WAF sits between CF and origin

A ~1200-byte GBK page titled `网站防火墙` (SafeDog-style) on requests carrying obvious injection
syntax is the origin's own WAF, not CF. Distinguish it from a CF block page (English, CF-branded).
Encode the payload accordingly, and compare against the same request without the payload before
concluding a feature is absent.
