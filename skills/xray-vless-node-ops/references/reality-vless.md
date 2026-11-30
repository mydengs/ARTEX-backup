# VLESS + Reality node (no domain, no cert)

Reality needs no certificate: it borrows the TLS handshake of a real website and
authenticates clients against a keypair. Use it whenever the host has no domain,
ACME is blocked, or a self-signed cert would force client-side pinning.

## 1. Material

```bash
xray x25519   # PrivateKey (server) / Password=PublicKey (client), plus Hash32 for the link
xray uuid     # client id
python3 -c "import secrets;print(secrets.token_hex(8))"   # shortId, 16 hex chars
```

Server keeps `PrivateKey`; the share link carries `PublicKey` as `pbk`.

## 2. Server config `/usr/local/etc/xray/config.json`

```json
{
  "log": {"loglevel": "warning", "access": "/var/log/xray/access.log", "error": "/var/log/xray/error.log"},
  "inbounds": [{
    "listen": "0.0.0.0",
    "port": 39741,
    "protocol": "vless",
    "tag": "vless-reality",
    "settings": {
      "clients": [{"id": "<UUID>", "flow": "xtls-rprx-vision"}],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false,
        "dest": "www.cloudflare.com:443",
        "xver": 0,
        "serverNames": ["www.cloudflare.com"],
        "privateKey": "<PRIVATE_KEY>",
        "shortIds": ["", "<16_HEX>"],
        "spiderX": "/"
      }
    },
    "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
  }],
  "outbounds": [
    {"protocol": "freedom", "tag": "direct"},
    {"protocol": "blackhole", "tag": "block"}
  ],
  "routing": {"rules": [{"type": "field", "ip": ["geoip:private"], "outboundTag": "block"}]}
}
```

`dest` must be TLS1.3 + H2, reachable from the node, and NOT a site you host —
a mimicked site that lives on the same box fingerprints the node. `xray -test -c
<cfg>` must print `Configuration OK` before restart.

## 3. Share link for v2rayN / v2rayNG / Shadowrocket

```
vless://<UUID>@<IP>:<PORT>?encryption=none&flow=xtls-rprx-vision&security=reality&sni=<SNI>&fp=chrome&pbk=<PUBLIC_KEY>&sid=<SHORT_ID>&type=tcp&headerType=none#<LABEL>
```

`fp` (uTLS fingerprint) is required — `chrome` / `firefox` / `safari` are all
accepted. `sid` must be one of the server's `shortIds` (empty `sid` is valid
because an empty entry is in the list). Emit one link per public IP when the
host is multi-homed, and URL-encode nothing that is already token-safe so the
labels stay readable.

## 4. Throwaway client (proves real traffic, on the operator's box)

```json
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"listen": "127.0.0.1", "port": 18080, "protocol": "socks", "settings": {"udp": true}}],
  "outbounds": [{
    "protocol": "vless",
    "settings": {"vnext": [{"address": "<IP>", "port": 39741, "users": [
      {"id": "<UUID>", "encryption": "none", "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
      "serverName": "<SNI>", "fingerprint": "chrome", "publicKey": "<PUBLIC_KEY>",
      "shortId": "<SHORT_ID>", "spiderX": "/"}}
  }]
}
```

```bash
curl -s -m 25 --socks5-hostname 127.0.0.1:18080 https://ipinfo.io/json
curl -s -m 15 https://ipinfo.io/ip      # direct, for contrast
pkill -f <client-config.json>           # leave no listener behind
```

The proxied response must show the node's IP/ASN and differ from the direct one.
Deleting the file and matching the process by config path with `pkill -f` keeps
the cleanup honest; do not leave a socks port listening on the workstation.

## 5. systemd unit

```ini
[Unit]
Description=Xray Service
After=network.target nss-lookup.target

[Service]
User=root
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
```

`RestartPreventExitStatus=23` keeps a config/permission error from restart-looping
the real message out of the journal, then
`systemctl daemon-reload && systemctl enable --now xray` and confirm
`is-enabled=enabled` so the node survives a reboot.
