#!/bin/bash
# haibei 健康监控（cron 每 20 分钟）
# 检测四类故障并自动修复：launcher 死循环 / 进程空转 / 服务未运行 / Telegram 掉线
# 部署位置：目标机 /root/haibei_monitor.sh，cron 条目 /etc/cron.d/haibei-monitor
# 日志：/var/log/haibei-monitor.log（正常时为空，只在发现问题/修复时写）
set -u

LAUNCHER="/usr/hermes-agent/.hermes/bin/hermes"
LOGFILE="/var/log/haibei-monitor.log"
SERVICE="hermes-gateway-d1d48f4e"
RESTORE="/root/restore_launcher.sh"
LOCK="/run/haibei-monitor.lock"

TS=$(date '+%Y-%m-%d %H:%M:%S')
log() { echo "[$TS] $*" >> "$LOGFILE"; }

# 防并发
 exec 9>"$LOCK"
if ! flock -n 9; then exit 0; fi

# ---- 检测 1: launcher 自引用死循环 ----
if grep -qE '^exec .*/\.hermes/bin/hermes' "$LAUNCHER" 2>/dev/null; then
    log "ALERT launcher 变成自引用死循环，开始修复"
    if [ -x "$RESTORE" ]; then
        bash "$RESTORE" >> "$LOGFILE" 2>&1
        log "FIXED launcher 已通过 restore_launcher.sh 修复"
    else
        log "ERROR 找不到 $RESTORE，无法自动修复"
    fi
    NEED_RESTART=1
fi

# ---- 检测 2: 进程空转（Rs + RSS<10MB + 运行>120s）----
BAD_PID=""
for pid in $(pgrep -f "gateway run" 2>/dev/null); do
    if ! grep -q python "/proc/$pid/cmdline" 2>/dev/null; then
        STAT=$(ps -o stat= -p "$pid" 2>/dev/null | tr -d ' ')
        RSS=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ')
        ELAPSED=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
        if [ "${STAT#R}" != "$STAT" ] && [ -n "$RSS" ] && [ "$RSS" -lt 10240 ] \
           && [ -n "$ELAPSED" ] && [ "$ELAPSED" -gt 120 ]; then
            BAD_PID="$pid"
            log "ALERT 进程 $pid 疑似死循环 (stat=$STAT rss=${RSS}KB elapsed=${ELAPSED}s)"
        fi
    fi
done

# ---- 检测 3: 服务未运行 ----
if ! systemctl --user is-active "$SERVICE" >/dev/null 2>&1; then
    log "ALERT gateway 服务未运行"
    NEED_RESTART=1
fi

# ---- 检测 4: Telegram 掉线（重启次数异常且近期无连接记录）----
if systemctl --user is-active "$SERVICE" >/dev/null 2>&1; then
    if [ -n "$(find /usr/hermes-agent/.hermes/logs/gateway.log -mmin -25 2>/dev/null)" ]; then
        if ! tail -200 /usr/hermes-agent/.hermes/logs/gateway.log 2>/dev/null | grep -q "telegram connected"; then
            RC=$(systemctl --user show "$SERVICE" -p NRestarts --value 2>/dev/null | tr -d ' ')
            if [ -n "$RC" ] && [ "$RC" -gt 3 ]; then
                log "ALERT 重启次数异常 ($RC) 且近期无 Telegram 连接"
                NEED_RESTART=1
            fi
        fi
    fi
fi

# ---- 修复 ----
if [ -n "${NEED_RESTART:-}" ] || [ -n "$BAD_PID" ]; then
    if [ -n "$BAD_PID" ]; then
        log "FIX 杀掉死循环进程 $BAD_PID"
        kill -9 "$BAD_PID" 2>/dev/null
        sleep 2
    fi
    log "FIX 重启 gateway 服务"
    systemctl --user reset-failed "$SERVICE" 2>/dev/null
    systemctl --user restart "$SERVICE" 2>&1 | while read -r l; do log "  $l"; done
    sleep 8
    if systemctl --user is-active "$SERVICE" >/dev/null 2>&1; then
        log "OK gateway 已恢复运行"
        for i in $(seq 1 15); do
            if tail -50 /usr/hermes-agent/.hermes/logs/gateway.log 2>/dev/null | grep -q "telegram connected"; then
                log "OK Telegram 已重新连接"; break
            fi
            sleep 2
        done
    else
        log "ERROR gateway 重启后仍未运行，需人工介入"
    fi
fi

# ---- 日志轮转 ----
if [ -f "$LOGFILE" ]; then
    SIZE=$(stat -c%s "$LOGFILE" 2>/dev/null || echo 0)
    if [ "$SIZE" -gt 2097152 ]; then
        tail -500 "$LOGFILE" > "${LOGFILE}.tmp" && mv "${LOGFILE}.tmp" "$LOGFILE"
        log "日志已轮转"
    fi
fi

exit 0
