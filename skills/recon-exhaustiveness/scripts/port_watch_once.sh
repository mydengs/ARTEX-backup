#!/bin/bash
# 静默看门狗：目标处于端口跳变/敲门（SPA）防护时，等窗口出现。
#
# 用法： port_watch_once.sh <目标IP> [日志路径]
# 挂法： no_agent 定时任务（建议每 10 分钟）——空输出 = 不打扰用户。
#
# 四条硬要求（不照做会刷屏用户 / 把目标打痛）：
#   1. 无变动零输出；
#   2. 全 65535 扫描只在一小时一次（date +%M < 10 门控），其余轮次只探历史端口；
#   3. 报警只一行（端口 + 日志路径），细节落盘；
#   4. TCP 握手成功绝不等于可用：开放的那个端口还要再打一次 HTTP/TLS。
set -uo pipefail

T="${1:?用法: $0 <目标IP> [日志路径]}"
LOG="${2:-/tmp/port_watch_${T}.log}"
SEED="${PORT_WATCH_SEED:-}"   # 首次部署时把已知高位端口写进来，之后由日志累积
FOUND=""

# 历史见过的高位端口（排除基线 80/443）
EXTRA=$(grep -oE 'SCAN [0-9]+/tcp' "$LOG" 2>/dev/null | awk '{print $2}' | cut -d/ -f1 \
        | grep -vE '^(80|443)$' | sort -un | tr '\n' ' ')

for p in $SEED $EXTRA; do
  if timeout 3 bash -c "echo > /dev/tcp/$T/$p" 2>/dev/null; then
    ts=$(date '+%F %T')
    echo "[$ts] PORT $p OPEN" >> "$LOG"
    for scheme in http https; do
      code=$(curl -sk -m 8 -o /dev/null -w '%{http_code}:%{size_download}' "$scheme://$T:$p/" 2>/dev/null)
      echo "[$ts] $scheme $p -> $code" >> "$LOG"
    done
    FOUND="$FOUND $p"
  fi
done

if [ "$(date +%M)" -lt 10 ]; then
  OUT=$(nmap -Pn -n -p- --min-rate 5000 --max-retries 1 -T4 "$T" 2>/dev/null | grep '^[0-9]*/tcp *open')
  echo "$OUT" | sed "s|^|[$(date '+%F %T')] SCAN |" >> "$LOG"
  NEW=$(echo "$OUT" | awk '{print $1}' | cut -d/ -f1 | grep -vE '^(80|443)$' | sort -un | tr '\n' ' ')
  [ -n "$NEW" ] && FOUND="$FOUND 全扫:$NEW"
fi

[ -n "$FOUND" ] && echo "$T 有动静：$FOUND （详见 $LOG）"
exit 0
