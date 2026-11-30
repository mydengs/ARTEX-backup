#!/bin/bash
# haibei launcher 一键恢复（目标机 /root/restore_launcher.sh）
# 症状：haibei 卡住 / TG 不回复 / gateway 反复重启失败
#   ps -o pid,stat,pcpu,rss -C python3.14  →  Rs + 100%CPU + RSS≈2MB = launcher 自引用死循环
# 用法：bash /root/restore_launcher.sh [--restart]
set -u

PANEL_HOME="/usr/hermes-agent"
HH="$PANEL_HOME/.hermes"
LAUNCHER="$HH/bin/hermes"
PY="$HH/tools/python-3.14.9+20261021-linux-x64/bin/python3"

log() { echo "[$(date '+%H:%M:%S')] $*"; }

log "=== haibei launcher 恢复 ==="

# Python 运行时（路径含版本号，可能随升级变化，找不到就搜）
if [ ! -x "$PY" ]; then
    log "找不到 $PY，尝试搜索..."
    PY=$(find "$HH/tools" -maxdepth 3 -path "*/bin/python3" -type f 2>/dev/null | head -1)
    [ -z "$PY" ] && { log "!! 无法定位 Python 运行时，中止"; exit 1; }
fi
log "Python: $($PY --version 2>&1)"

# 诊断
if [ -f "$LAUNCHER" ]; then
    if grep -qE '^exec .*/\.hermes/bin/hermes' "$LAUNCHER" 2>/dev/null; then
        log "!! 检测到自引用死循环 launcher（这就是卡死原因）"
    elif grep -q "python-3.14" "$LAUNCHER" 2>/dev/null; then
        log "-- launcher 看起来正常，仍会重写以确保一致"
    else
        log "!! launcher 内容异常，将重写"
    fi
    cp -a "$LAUNCHER" "${LAUNCHER}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null
fi

# 重写
mkdir -p "$HH/bin"
cat > "$LAUNCHER" <<EOF
#!/bin/sh
export HERMES_HOME="\${HERMES_HOME:-$HH}"
exec $PY -c "import sys; sys.path.insert(0, \\"$PANEL_HOME\\"); from hermes_cli.main import main; sys.argv[0]=\\"haibei\\"; sys.exit(main())" \"\$@\"
EOF
chmod 755 "$LAUNCHER"; chown root:root "$LAUNCHER" 2>/dev/null
log "launcher 已写入: $LAUNCHER"

# 同步三个入口（缺一个都会导致某个调用路径仍然卡死）
for f in /usr/local/bin/haibei /root/.local/bin/haibei; do
    [ -d "$(dirname "$f")" ] && { cp -f "$LAUNCHER" "$f"; chmod 755 "$f"; log "已同步: $f"; }
done

# 验证（限时，防止又一次死循环把脚本挂住）
log "验证 launcher（10 秒超时）..."
if timeout 10 "$LAUNCHER" --version >/tmp/haibei_verify.txt 2>&1; then
    log "✓ launcher 可用"; head -3 /tmp/haibei_verify.txt | sed 's/^/    /'
else
    log "!! 验证失败："; head -10 /tmp/haibei_verify.txt | sed 's/^/    /'; exit 1
fi

if [ "${1:-}" = "--restart" ]; then
    log "重启 gateway..."
    systemctl --user restart hermes-gateway-d1d48f4e 2>&1
    sleep 6
    if systemctl --user is-active hermes-gateway-d1d48f4e >/dev/null 2>&1; then
        log "✓ gateway 已重启，等待 Telegram..."
        for i in $(seq 1 20); do
            tail -30 "$HH/logs/gateway.log" 2>/dev/null | grep -q "telegram connected" && { log "✓ Telegram 已连接"; break; }
            sleep 2
        done
    else
        log "!! gateway 未启动，查 journalctl --user -u hermes-gateway-d1d48f4e -n 30"
    fi
fi

log "完成。自查：ps -o pid,stat,pcpu,rss -C python3.14"
log "  正常 Ssl / RSS 300MB+ / CPU≈0    异常 Rs / 2MB / 100%"
