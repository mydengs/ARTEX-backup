#!/usr/bin/env bash
# End-to-end verification of a local Xray/VLESS node.
# Proves real traffic passes; never trust `systemctl is-active` alone.
#
#   bash verify-vless-node.sh --port 12445 --uuid <uuid> [--sni <name>] [--host <ip>]
#
# Exit 0 only when: service active, port listening, config valid, TLS handshake OK,
# a throwaway client tunnels real HTTP through the node, and a bogus UUID is rejected.
set -uo pipefail

PORT=""; UUID_IN=""; SNI=""; HOST="127.0.0.1"
CONF=/usr/local/etc/xray/config.json
CERT=/usr/local/etc/xray/cert/fullchain.pem
SVC=${XRAY_SERVICE:-xray}

while [ $# -gt 0 ]; do
  case "$1" in
    --port) [ $# -ge 2 ] || { echo "--port needs a value"; exit 2; }; PORT="$2"; shift 2 ;;
    --uuid) [ $# -ge 2 ] || { echo "--uuid needs a value"; exit 2; }; UUID_IN="$2"; shift 2 ;;
    --sni)  [ $# -ge 2 ] || { echo "--sni needs a value"; exit 2; };  SNI="$2";  shift 2 ;;
    --host) [ $# -ge 2 ] || { echo "--host needs a value"; exit 2; }; HOST="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1"; exit 2 ;;
  esac
done
[ -n "$PORT" ] || { echo "need --port"; exit 2; }

PASS=0; FAIL=0
chk() { # chk <label> <0=ok> [detail]
  if [ "$2" = "0" ]; then printf '  \033[32m[PASS]\033[0m %s %s\n' "$1" "${3:-}"; PASS=$((PASS+1))
  else printf '  \033[31m[FAIL]\033[0m %s %s\n' "$1" "${3:-}"; FAIL=$((FAIL+1)); fi
}

# Read UUID / SNI out of the live config when not supplied
if [ -z "$UUID_IN" ] && [ -r "$CONF" ]; then
  UUID_IN=$(grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONF" | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
fi
if [ -z "$SNI" ] && [ -r "$CONF" ]; then
  SNI=$(openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null \
        | grep -oE 'IP Address:[0-9.]+' | head -1 | cut -d: -f2)
fi
[ -n "$SNI" ] || SNI="$HOST"

echo "== 1. service state =="
A=$(systemctl is-active "$SVC" 2>/dev/null);  chk "systemctl is-active=$A" "$([ "$A" = active ] || echo 1)"
E=$(systemctl is-enabled "$SVC" 2>/dev/null); chk "systemctl is-enabled=$E" "$([ "$E" = enabled ] || echo 1)"
if [ -f "/etc/systemd/system/${SVC}.service" ]; then chk "unit file present" 0
else chk "unit file present" 1 "(gone -> will not survive reboot; rebuild it)"; fi

echo "== 2. listen socket =="
ss -lntH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${PORT}\$"
chk "port $PORT listening" "$?"

# ports must be reachable from outside too
if timeout 3 bash -c "exec 3<>/dev/tcp/${HOST}/${PORT}" 2>/dev/null; then chk "TCP connect ${HOST}:${PORT}" 0
else chk "TCP connect ${HOST}:${PORT}" 1 "(refused — service down or firewall)"; fi

echo "== 3. config validity =="
if [ -x /usr/local/bin/xray ]; then
  OUT=$(/usr/local/bin/xray run -test -config "$CONF" 2>&1)
  echo "$OUT" | grep -q "Configuration OK"; chk "xray run -test" "$?"
else chk "xray binary" 1 "(/usr/local/bin/xray missing)"; fi

echo "== 4. certificate =="
if [ -r "$CERT" ]; then
  openssl x509 -in "$CERT" -noout -dates | sed 's/^/    /'
  openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null | sed 's/^/    /'
  openssl x509 -in "$CERT" -checkend 604800 >/dev/null 2>&1; chk "cert valid >7d" "$?"
  PIN=$(openssl x509 -in "$CERT" -outform der | openssl dgst -sha256 -hex | awk '{print $NF}')
  echo "    pinnedPeerCertSha256 (hex): $PIN"
else chk "cert file" 1 "($CERT unreadable)"; fi

echo "== 5. TLS handshake =="
HS=$(timeout 10 openssl s_client -connect "${HOST}:${PORT}" -servername "$SNI" </dev/null 2>&1)
echo "$HS" | grep -qE "Cipher is" ; chk "TLS handshake" "$?"
echo "$HS" | grep -E "Protocol|Cipher is|subject=" | sed 's/^/    /' | head -3

if [ -z "$UUID_IN" ]; then
  echo "!! no UUID available; skipping traffic tests"; echo "PASS=$PASS FAIL=$FAIL"; exit 1
fi

# ============ 6/7. real traffic via throwaway client ============
TD=$(mktemp -d); SP=11099; BP=11098
cleanup() { kill -9 $(jobs -p) 2>/dev/null; rm -rf "$TD"; }
trap cleanup EXIT

mk() { # mk <file> <socks_port> <uuid>
  cat > "$1" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag":"s","listen":"127.0.0.1","port":$2,"protocol":"socks","settings":{"udp":true}}],
  "outbounds": [{
    "tag":"p","protocol":"vless",
    "settings":{"vnext":[{"address":"$HOST","port":$PORT,"users":[{"id":"$3","encryption":"none","flow":""}]}]},
    "streamSettings":{"network":"tcp","security":"tls","tlsSettings":{"serverName":"$SNI","pinnedPeerCertSha256":"$PIN"}}
  }]
}
EOF
}

mk "$TD/ok.json" "$SP" "$UUID_IN"
if /usr/local/bin/xray run -test -config "$TD/ok.json" >/dev/null 2>&1; then
  /usr/local/bin/xray run -config "$TD/ok.json" >"$TD/ok.log" 2>&1 &
  sleep 3
  if ss -lntH 2>/dev/null | grep -qE ":${SP}\$"; then
    IP=$(curl -s --max-time 15 --socks5-hostname 127.0.0.1:$SP https://api.ipify.org 2>/dev/null)
    if [ -n "$IP" ]; then chk "tunnel egress (exit IP)" 0 "$IP"
    else chk "tunnel egress (exit IP)" 1 "(no response)"; fi
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
           --socks5-hostname 127.0.0.1:$SP https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    [ "$CODE" = 200 ] && chk "tunnel HTTPS" 0 "HTTP $CODE" || chk "tunnel HTTPS" 1 "HTTP $CODE"
  else chk "throwaway client start" 1; fi
else chk "throwaway client config" 1 "(pinnedPeerCertSha256 must be a single hex string)"; fi

# negative test: bogus UUID must be rejected server-side
mk "$TD/bad.json" "$BP" "00000000-0000-0000-0000-000000000000"
/usr/local/bin/xray run -config "$TD/bad.json" >"$TD/bad.log" 2>&1 &
sleep 2
curl -s --max-time 8 --socks5-hostname 127.0.0.1:$BP https://api.ipify.org >/dev/null 2>&1
if journalctl -u "$SVC" -n 40 --no-pager 2>/dev/null | grep -q "invalid request user id" \
   || tail -40 /var/log/xray/access.log 2>/dev/null | grep -q "invalid request user id"; then
  chk "bogus UUID rejected" 0
else chk "bogus UUID rejected" 1 "(no rejection logged — auth may be misconfigured)"; fi

echo "---------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
