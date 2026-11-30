#!/usr/bin/env bash
# proxy-fleet.sh -- multi-hop SOCKS fleet with automatic failover.
#
# Each hop runs its own autossh -D tunnel on 127.0.0.1:PORT_BASE+N.
# proxy-chain-pc.py (scripts/) walks those ports in order and falls back
# to direct when every hop is dead.
#
#   ./proxy-fleet.sh init      build hop list, start tunnels, wire ssh config
#   ./proxy-fleet.sh status    per-hop liveness
#   ./proxy-fleet.sh verify    per-hop exit IP + ASN
#   ./proxy-fleet.sh up|down|restart
#   ./proxy-fleet.sh add <alias> [port] / del <alias>
#   ./proxy-fleet.sh unwind    restore ~/.ssh/config
#
# Hop list lives in ~/.proxy-chain/fleet.txt as 'alias:localport', one per line,
# order = priority. Never hardcode hostnames in this script.

set -uo pipefail

CHAIN_DIR="$HOME/.proxy-chain"
FLEET_FILE="$CHAIN_DIR/fleet.txt"
PC_SCRIPT="$CHAIN_DIR/proxy-chain-pc.py"
UNIT_DIR="$HOME/.config/systemd/user"
PORT_BASE="${PORT_BASE:-1080}"

c_grn=$'\033[32m'; c_red=$'\033[31m'; c_yel=$'\033[33m'; c_rst=$'\033[0m'
ok(){   printf '%s[+]%s %s\n' "$c_grn" "$c_rst" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$c_yel" "$c_rst" "$*"; }
err(){  printf '%s[x]%s %s\n' "$c_red" "$c_rst" "$*" >&2; }
die(){ err "$*"; exit 1; }

mkdir -p "$CHAIN_DIR" "$UNIT_DIR"

read_fleet(){ [ -f "$FLEET_FILE" ] || return 0; grep -v '^\s*#' "$FLEET_FILE" | grep -v '^\s*$'; }
unit_for(){ echo "proxyhop-$(echo "$1" | tr '.' '_')"; }

guard_pc_script(){
  [ -f "$PC_SCRIPT" ] || die "missing $PC_SCRIPT — copy scripts/proxy-chain-pc.py there first"
  chmod +x "$PC_SCRIPT"
}

# Free a port held by a STALE process from a previous unit name.
# Symptom without this: you stop the new unit, the port stays LISTEN, and the
# failover test silently passes because traffic still flows through the old tunnel.
free_port(){
  local lport="$1"
  local pids
  pids=$(ss -lntp 2>/dev/null | grep ":${lport}\b" | grep -oP 'pid=\K[0-9]+' | sort -u)
  if [ -n "$pids" ]; then
    warn "127.0.0.1:${lport} still held by pid(s) $pids — killing stale tunnel"
    for p in $pids; do kill -9 "$p" 2>/dev/null; done
    sleep 1
  fi
}

start_hop(){
  local alias="$1" lport="$2" unit; unit=$(unit_for "$alias")
  cat > "$UNIT_DIR/$unit.service" <<UNIT
[Unit]
Description=SOCKS hop via ${alias} (127.0.0.1:${lport})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=AUTOSSH_GATETIME=0
Environment=AUTOSSH_PORT=0
ExecStart=/usr/bin/autossh -M 0 -N \\
  -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \\
  -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new \\
  -o TCPKeepAlive=yes -o Compression=no -o ConnectTimeout=10 \\
  -D 127.0.0.1:${lport} \\
  ${alias}
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
  systemctl --user daemon-reload 2>/dev/null
  systemctl --user enable --now "$unit" >/dev/null 2>&1 \
    || warn "unit $unit failed to start (journalctl --user -u $unit)"
}

stop_hop(){
  local alias="$1" unit; unit=$(unit_for "$alias")
  systemctl --user disable --now "$unit" >/dev/null 2>&1
  rm -f "$UNIT_DIR/$unit.service"
}

# Wire the global ProxyCommand AND exempt every hop alias with 'ProxyCommand none'.
# Without the exemption autossh connecting to a hop goes through ProxyCommand
# again -> it tries to reach the hop's SOCKS port, which does not exist yet ->
# infinite recursion / permanent startup failure.
wire_ssh_config(){
  guard_pc_script
  local cfg="$HOME/.ssh/config"
  local hops; hops=$(read_fleet | cut -d: -f1 | tr '\n' ' ')
  touch "$cfg"; chmod 600 "$cfg"
  [ -f "$cfg.before-proxy-fleet" ] || cp "$cfg" "$cfg.before-proxy-fleet"

  python3 - "$cfg" "$PC_SCRIPT" "$hops" <<'PY'
import re, sys
cfg, pc, hops = sys.argv[1], sys.argv[2], sys.argv[3].split()
s = open(cfg, encoding='utf-8', errors='replace').read()

# strip anything this tooling injected before (idempotent re-run)
s = re.sub(r"[ \t]*ProxyCommand\s+[^\n]*proxy-chain-pc\.py[^\n]*\n", "", s)
s = re.sub(r"[ \t]*ProxyCommand\s+none\s*\n", "", s)

# global injection
if "Host *" in s:
    s = s.replace("Host *\n", "Host *\n    ProxyCommand %s %%h %%p\n" % pc, 1)
else:
    s = "Host *\n    ProxyCommand %s %%h %%p\n\n" % pc + s

# per-hop exemption, inserted into the existing Host block
out, inserted = [], set()
for line in s.split("\n"):
    out.append(line)
    m = re.match(r"^\s*Host\s+(.+)$", line)
    if m:
        hit = [n for n in m.group(1).split() if n in hops and n not in inserted]
        if hit:
            out.append("    ProxyCommand none")
            inserted.update(hit)
s = "\n".join(out)

# hops listed but absent from config still need an exemption block
missing = [h for h in hops if h not in inserted]
if missing:
    s += "\n" + "".join("Host %s\n    ProxyCommand none\n" % h for h in missing)

open(cfg, 'w', encoding='utf-8').write(s)
print("exempt: %s" % " ".join(sorted(inserted)))
PY
  ok "global ProxyCommand wired; hop aliases exempted (no recursion)"
}

cmd_init(){
  guard_pc_script
  [ -f "$FLEET_FILE" ] || die "create $FLEET_FILE first: one 'alias:port' per line"
  while IFS=: read -r a p; do
    [ -n "${a:-}" ] || continue
    start_hop "$a" "$p"
    printf '   %-16s -> 127.0.0.1:%s\n' "$a" "$p"
  done <<< "$(read_fleet)"
  sleep 5
  wire_ssh_config
  echo; cmd_status
}

cmd_status(){
  local alive=0 total=0
  while IFS=: read -r a p; do
    [ -n "${a:-}" ] || continue
    total=$((total+1))
    if ss -lnt 2>/dev/null | grep -q ":${p}\b"; then
      alive=$((alive+1)); printf '  %s*%s %-16s :%s\n' "$c_grn" "$c_rst" "$a" "$p"
    else
      printf '  %s.%s %-16s :%s  (port not listening)\n' "$c_red" "$c_rst" "$a" "$p"
    fi
  done <<< "$(read_fleet)"
  echo
  [ "$alive" -gt 0 ] && ok "hops up $alive/$total" || warn "hops up 0/$total — everything falls back to direct"
}

cmd_verify(){
  printf 'direct: %s\n\n' "$(curl -s --max-time 8 https://api.ipify.org 2>/dev/null || echo N/A)"
  while IFS=: read -r a p; do
    [ -n "${a:-}" ] || continue
    local ip; ip=$(curl -s --max-time 12 --socks5-hostname "127.0.0.1:${p}" https://api.ipify.org 2>/dev/null | tr -d '\r\n ')
    if [ -n "$ip" ]; then
      printf '  %-16s %s  %s\n' "$a" "$ip" \
        "$(curl -s --max-time 8 "http://ip-api.com/json/${ip}?fields=country,city,as" 2>/dev/null)"
    else
      printf '  %-16s DOWN\n' "$a"
    fi
  done <<< "$(read_fleet)"
}

cmd_add(){
  local a="${1:-}" p="${2:-}"
  [ -n "$a" ] || die "usage: $0 add <ssh-alias> [local-port]"
  [ -f "$FLEET_FILE" ] || die "create $FLEET_FILE first"
  grep -q "^${a}:" "$FLEET_FILE" && { warn "$a already in fleet"; return 0; }
  [ -n "$p" ] || p=$(awk -F: 'NF&&$1!~/^#/{m=$2}END{print (m?m:1079)+1}' "$FLEET_FILE")
  printf '%s:%s\n' "$a" "$p" >> "$FLEET_FILE"
  start_hop "$a" "$p"; sleep 3
  wire_ssh_config
  ok "added $a -> 127.0.0.1:$p"
}

cmd_del(){
  local a="${1:-}"; [ -n "$a" ] || die "usage: $0 del <ssh-alias>"
  stop_hop "$a"
  python3 - "$FLEET_FILE" "$a" <<'PY'
import sys
f, a = sys.argv[1], sys.argv[2]
open(f, 'w').writelines(l for l in open(f) if not l.strip().startswith(a + ":"))
PY
  wire_ssh_config
  ok "removed $a"
}

cmd_unwind(){
  local cfg="$HOME/.ssh/config"
  python3 - "$cfg" <<'PY'
import re, sys
cfg = sys.argv[1]
s = open(cfg, encoding='utf-8', errors='replace').read()
s = re.sub(r"[ \t]*ProxyCommand[^\n]*proxy-chain-pc\.py[^\n]*\n", "", s)
s = re.sub(r"[ \t]*ProxyCommand\s+none\s*\n", "", s)
open(cfg, 'w', encoding='utf-8').write(s)
PY
  ok "~/.ssh/config restored to direct"
}

case "${1:-}" in
  init)    cmd_init ;;
  status)  cmd_status ;;
  verify)  cmd_verify ;;
  up)      while IFS=: read -r a p; do [ -n "${a:-}" ] && start_hop "$a" "$p"; done <<< "$(read_fleet)"; sleep 4; cmd_status ;;
  down)    while IFS=: read -r a p; do [ -n "${a:-}" ] && stop_hop "$a"; done <<< "$(read_fleet)"; ok "all hops stopped" ;;
  restart) "$0" down; sleep 1; "$0" up ;;
  add)     shift; cmd_add "$@" ;;
  del)     shift; cmd_del "$@" ;;
  unwind)  cmd_unwind ;;
  *)       sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
