#!/bin/bash
# sweep-dual.sh —— SSH 机群双通道可达性探测
#
# 用法：
#   ./sweep-dual.sh "alias1 alias2 alias3" [跳板 socks 端口]
#   例：./sweep-dual.sh "$(awk '/^Host /{print $2}' ~/.ssh/config | grep -v '\*' | tr '\n' ' ')" 127.0.0.1:1084
#
# 设计要点（别改掉）：
#   1. 每个 host × 每个通道写独立结果文件，绝不并行打印 —— 输出交错无法核对
#   2. 通道三条：cfg(按 config 原样) / direct(ProxyCommand=none) / hop(经 SOCKS5)
#   3. 回显命令保持单条，不塞 | 和 $(...) —— 否则目标机上被当第二条命令执行
#   4. 末尾打印 文件数/期望数，不相等就必须补测
#   5. 限流并发，避免把本机 fd 或出口打满
set -u

HOSTS="${1:?需要传入 host 列表}"
HOP="${2:-}"
OUT="${OUT:-/root/.hermes/cache/scratch/fleet_sweep_$(date +%s)}"
MAXJOBS=12
mkdir -p "$OUT"; rm -f "$OUT"/*.txt

OPTS="-o BatchMode=yes -o ConnectTimeout=12 -o StrictHostKeyChecking=no \
-o UserKnownHostsFile=/dev/null -o NumberOfPasswordPrompts=0"
CMD='hostname; id -un'          # 单条、无管道

run() {
  local h=$1 mode=$2 extra=""
  case "$mode" in
    direct) extra="-o ProxyCommand=none" ;;
    hop)    [ -n "$HOP" ] && extra="-o ProxyCommand=nc -X 5 -x $HOP %h %p" || return 0 ;;
    cfg)    extra="" ;;
  esac
  local res
  res=$(timeout 30 ssh $OPTS $extra "$h" "$CMD" 2>&1)
  printf 'HOST=%s\nMODE=%s\n---\n%s\n' "$h" "$mode" "$res" > "$OUT/${h}__${mode}.txt"
}

for h in $HOSTS; do
  run "$h" cfg &
  run "$h" direct &
  [ -n "$HOP" ] && run "$h" hop &
  while [ "$(jobs -r | wc -l)" -ge $MAXJOBS ]; do wait -n; done
done
wait

# ---- 自归类：注意 command not found 代表成功登录 ----
for f in "$OUT"/*.txt; do
  h=$(sed -n 's/^HOST=//p' "$f" | head -1); m=$(sed -n 's/^MODE=//p' "$f" | head -1)
  b=$(sed '1,4d' "$f")
  case "$b" in
    *"command not found"*|*"未找到命令"*) st="OK(登录成功)" ;;
    *refused*)                          st="REFUSED(机器活,端口未开)" ;;
    *"Permission denied"*)              st="KEY_DENIED(机器活,密钥错)" ;;
    *"timed out"*|*unreachable*)        st="TIMEOUT" ;;
    *)                                  st="OTHER: $(echo "$b" | head -1 | cut -c1-70)" ;;
  esac
  printf '%-16s %-7s %s\n' "$h" "$m" "$st"
done | sort
echo "results: $(ls "$OUT"/*.txt 2>/dev/null | wc -l)  dir=$OUT"
