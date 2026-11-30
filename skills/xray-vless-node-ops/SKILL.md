---
name: xray-vless-node-ops
description: "Use when deploying or verifying an Xray/VLESS node."
---

# Xray / VLESS Node Operations

Deploy, repair, and verify self-hosted Xray VLESS+TLS nodes. The deliverable is
always a node proven to pass real traffic, not just an `active` systemd unit.

## Standing rules for this user

- Never hardcode a port. When asked for an installer, **auto-select a free port**
  — probe candidates, then random above 20000, then prompt — and keep `-p` as an
  optional override that is *validated*, never silently ignored.
- Optimize for both mainland-China and overseas hosts from one script. Assume
  github.com, api.github.com, raw.githubusercontent.com, get.acme.sh and
  api.ipify.org are all unreachable on CN hosts.
- Report real command output. Never claim a node works from `systemctl is-active`
  alone — run the verification script.

## Procedure

### 1. Before touching anything: read the existing state

```bash
systemctl is-active xray; systemctl is-enabled xray
ss -lntp | grep -E ":<port>\b"
xray run -test -config /usr/local/etc/xray/config.json
journalctl -u xray -n 30 --no-pager
ls -ld /var/log/xray /usr/local/etc/xray /usr/local/etc/xray/cert
```

`systemctl is-enabled` returning `not-found` while `.service.d/` drop-ins still
exist means the unit file itself is gone — the service cannot start, and the
host will not survive a reboot. Rebuild the unit before any other diagnosis.

### 2. Install / reinstall

Prefer a self-contained installer that downloads the release zip directly
(`Xray-linux-<arch>.zip` from `github.com/XTLS/Xray-core/releases/download/<ver>/`)
rather than chaining through `install-release.sh`, which adds a second download
that can fail independently. See `references/installer-patterns.md` for the
mirror-probing, version-resolution and port-selection patterns and the
full architecture→asset table.

### 2b. Pick the port from the firewall's ALLOWED set — do not open a new hole first

When the user says "use an idle port", the cheapest correct answer is a free
port that is **already reachable from outside**, so no firewall/security-group
change is needed at all. Enumerate the allowlist before choosing:

```bash
ss -lntu | awk 'NR>1{print $5}' | sed 's/.*://' | sort -n -u   # what is listened on
# ufw as configured on disk — `ufw status` refuses to run from a SUID/hijacked
# shell or any non-root-restored context ("ERROR: this script should not be SUID")
grep -E '^(### tuple|-A)' /etc/ufw/user.rules | grep -oE '(--dport|dports) [0-9:]+' | sort -u
```

Then choose a free port inside an allowed single port or range (e.g. a wide
`39000:40000` range is a free parking lot) instead of adding a rule. Verify
reachability from OUTSIDE with a control, so a blocked port is not confused
with an unreachable host:

```bash
for P in <known-open> <candidate>; do
  timeout 6 bash -c "echo >/dev/tcp/<public_ip>/$P" 2>/dev/null \
    && echo "$P OPEN" || echo "$P BLOCKED"
done
```

A candidate that is free per `ss` but BLOCKED externally while the control port
is OPEN means the firewall, not the daemon — move the port, do not debug Xray.

### 2c. VLESS + Reality when there is no domain and no cert

No domain, no ACME, no self-signed cert: use **VLESS + Reality** (TCP, mimic a
real third-party TLS site). It needs no certificate files at all, so step 3
(directory ownership for certs) and step 5 (certificates) do not apply.

```bash
xray x25519     # -> PrivateKey + Password(PublicKey); server keeps PrivateKey, link uses PublicKey
xray uuid       # -> client id
```

Reality's `dest`/`serverNames` must be a real, TLS1.3 + H2 site reachable from
the node and *not* one you host (`www.cloudflare.com:443` works and is the safe
default). Keep one empty `shortIds` entry plus one random 16-hex id. Xray logs
`REALITY: Listening on non-443 ports will increase the likelihood of your
server's IP being blocked` — state this tradeoff when 443 is already taken by
nginx/panel, rather than silently choosing 443 and breaking the site.

Full config, share-link format and the throwaway-client verify config:
`references/reality-vless.md`.

The deliverable the user actually wants is an importable `vless://` link for
v2rayN, not a config dump — build the link with every parameter the client
needs (`security=reality`, `sni`, `fp`, `pbk`, `sid`, `flow`, `type=tcp`) and
then prove it works before handing it over.

### 3. Service user and directory ownership — the #1 startup failure

`failed to create server > app/log: failed to initialize access logger > open
/var/log/xray/access.log: permission denied` (exit status 23) means the service
user cannot write the log dir. Xray initialises the access logger before the
TLS layer, so a root-owned `/var/log/xray` with `User=nobody` fails instantly.

The fix is ordering, not chmod-ing one file: **create the dirs, chown them to
the service user, then start.** A dedicated system account is safer than
`nobody` (systemd also warns `Special user nobody configured, this is not safe!`):

```bash
useradd --system --no-create-home --shell /usr/sbin/nologin xray
mkdir -p /var/log/xray /usr/local/etc/xray /usr/local/share/xray
chown -R xray:xray /var/log/xray /usr/local/etc/xray /usr/local/share/xray
chmod 600 /usr/local/etc/xray/cert/privkey.pem
```

Belt-and-braces in the unit, so a recreated log dir self-heals:

```ini
User=xray
Group=xray
ExecStartPre=/bin/mkdir -p /var/log/xray
ExecStartPre=/bin/chown -R xray:xray /var/log/xray
```

If the service already runs as `nobody`, matching `chown -R nobody:nogroup` on
log/cert/dat dirs is the compatible fix; do not leave dirs root-owned.

### 4. Verify — always run the script, never eyeball the port

```bash
bash scripts/verify-vless-node.sh --port 12445 --uuid <uuid> [--sni <name>]
```

It checks service state, unit presence, listen socket, `-test` config, cert
dates/SAN, a real TLS handshake, a **full tunnel round-trip** through a
throwaway Xray client (exports the public IP via the node) and a **negative
test** with a bogus UUID. Only report success when the tunnel fetches data and
the bogus UUID is rejected.

### 5. Certificates

- Domain: acme.sh with `--standalone` on 80, falling back to `--webroot` when
  80 is taken (nginx/BT Panel), then `--alpn` only when the node holds 443.
  Install with `--install-cert --ecc --fullchain-file --key-file --reloadcmd`.
- IP-only: self-signed EC P-256, 10 years, `-addext "subjectAltName=IP:<public_ip>"`
  so clients can pin by SNI=IP.
- Public IP detection must fall back across several endpoints; ipify alone is
  blocked on CN hosts.

## Pitfalls

- **`allowInsecure` was removed in Xray 26.x.** Clients must use
  `"pinnedPeerCertSha256": "<hex>"` — a **single string, hex encoded**, not an
  array and not base64 (base64 errors with `encoding/hex: invalid byte`).
  Compute it with
  `openssl x509 -in fullchain.pem -outform der | openssl dgst -sha256 -hex`.
- **Automatic port selection is not enough — the firewall must follow.** ufw /
  firewalld / iptables rules are script-managed, but cloud security groups are
  not. Pick a port inside an already-allowed range whenever one exists (see
  step 2b); otherwise print the chosen port and tell the user to open it in the
  console, or the node is `active` and unreachable.
- **Verify the tunnel's egress IP, not just the port.** Start a throwaway client
  (socks inbound + the node as sole outbound), fetch `https://ipinfo.io/json`
  through it, and compare with the direct fetch: the exit IP/ASN must be the
  node's. A listening port plus `Configuration OK` still proves nothing about
  the handshake or the client parameters.
- **Port-in-use checks need three layers**, because any single one lies:
  `ss -lntH` (or `/proc/net/tcp` hex match on minimal images), a real
  `/dev/tcp` connect, and an actual `bind()` test to catch non-listening
  holders. Rejecting a busy `-p` with the occupier printed beats silently
  overriding it.
- **Never run a `--remove` / destructive branch to test an installer against
  production paths.** A cleanup branch that hardcodes `/etc/systemd/system/xray.service`
  instead of `$SERVICE_NAME` deletes the live unit even when every other path is
  redirected into a sandbox. Before exercising one, `grep -n '/etc/\|/usr/local/\|/var/' <script>`
  and confirm each hit is variable-driven, or copy the script and rewrite those
  paths. Otherwise testing the installer takes the user's node offline.
- **A stopped service is not a broken config.** `xray run -test` passing while
  the port refuses connections means systemd/unit/enable is the fault, so fix
  the unit rather than rewriting an already-valid `config.json`. Back up
  `config.json` before any rewrite and leave the existing UUID in place.
- Use `RestartPreventExitStatus=23` so a config/permission error does not loop
  restart forever and bury the real message in the journal.

## References

- `references/installer-patterns.md` — CN-safe mirror probing and fallback
  chains, version resolution, port auto-selection, arch→asset map, installer CLI shape.
- `references/reality-vless.md` — VLESS+Reality server config, x25519/uuid
  generation, `vless://` v2rayN share link format, throwaway-client verify config.
- `scripts/verify-vless-node.sh` — end-to-end node verification (TLS + real
  tunnel traffic + auth negative test).
