#!/bin/bash
# 高位端口观察器：开放即抓 HTTP/HTTPS banner；定期全端口快扫找新端口。
# 用法: bash port_watch.sh <IP> "<port1 port2 ...>" [轮数] [间隔秒]
T="${1:?usage: port_watch.sh <IP> \"<ports>\" [rounds] [interval]"}
PORTS="${2:?need port list}"
ROUNDS="${3:-40}"
GAP="${4:-25}"
OUT="port_watch_${T//[.:]/_}.log"
echo "=== watch start $(date '+%F %T') target=$T ports=$PORTS ===" >> "$OUT"
for i in $(seq 1 "$ROUNDS"); do
  ts=$(date '+%H:%M:%S')
  for p in $PORTS; do
    if timeout 3 bash -c "echo > /dev/tcp/$T/$p" 2>/dev/null; then
      echo "[$ts] PORT $p OPEN" >> "$OUT"
      for scheme in http https; do
        code=$(curl -sk -m 8 -o "/tmp/pw_${p}.${scheme}" -D "/tmp/ph_${p}.${scheme}" -w '%{http_code}:%{size_download}' "$scheme://$T:$p/" 2>/dev/null)
        echo "[$ts] $scheme://$T:$p/ -> $code" >> "$OUT"
      done
      echo "[$ts] banner:" >> "$OUT"
      head -c 400 "/tmp/pw_${p}.http" >> "$OUT" 2>/dev/null; echo >> "$OUT"
      grep -iE '^(server|location|x-powered-by)' "/tmp/ph_${p}.http" "/tmp/ph_${p}.https" >> "$OUT" 2>/dev/null
    fi
  done
  if [ $((i % 5)) -eq 0 ]; then
    nmap -Pn -n -p- --min-rate 5000 --max-retries 1 -T4 "$T" 2>/dev/null | grep '^[0-9]*/tcp *open' | sed "s/^/[$ts] SCAN /" >> "$OUT"
  fi
  sleep "$GAP"
done
echo "=== watch done $(date '+%F %T') ===" >> "$OUT"
