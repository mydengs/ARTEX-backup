#!/bin/bash
# sweep.sh —— 遍历 ~/.ssh/config 的所有 Host 别名，并行探测 ssh 可用性
# 用法: sweep.sh [config路径] [并发数]
# 输出: 每行 PASS|FAIL|别名|详情 ；末尾打印 结果数/总数
# 关键: 每个 host 写独立结果文件，避免 xargs 输出交错与超时丢行

CFG="${1:-$HOME/.ssh/config}"
PAR="${2:-12}"
TIMEOUT=22

WORK=$(mktemp -d /tmp/.ssh_sweep.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

awk '/^[[:space:]]*Host[[:space:]]/{for(i=2;i<=NF;i++) print $i}' "$CFG" \
  | grep -v '^\*$' | sort -u > "$WORK/hosts.txt"

if [ ! -s "$WORK/hosts.txt" ]; then
  echo "no Host entries in $CFG" >&2
  exit 1
fi

probe() {
  h="$1"
  out=$(timeout "$TIMEOUT" ssh \
          -o ProxyCommand=none \
          -o BatchMode=yes \
          -o ConnectTimeout=10 \
          -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null \
          -o NumberOfPasswordPrompts=0 \
          "$h" 'echo OK_$(hostname)' 2>&1)
  if echo "$out" | grep -q '^OK_'; then
    printf 'PASS|%s|%s\n' "$h" "$(echo "$out" | tr -d '\r' | grep '^OK_' | tail -1)" > "$WORK/res_$h"
  else
    printf 'FAIL|%s|%s\n' "$h" "$(echo "$out" | tr -d '\r' | grep -v '^Warning' | tail -1 | cut -c1-100)" > "$WORK/res_$h"
  fi
}
export -f probe

xargs -P "$PAR" -n 1 bash -c 'probe "$0"' < "$WORK/hosts.txt"

cat "$WORK"/res_* 2>/dev/null | sort

total=$(wc -l < "$WORK/hosts.txt")
got=$(ls "$WORK"/res_* 2>/dev/null | wc -l)
echo "--- $got / $total 已测"
[ "$got" -eq "$total" ] || echo "WARN: 有 host 未返回结果，需补测"
