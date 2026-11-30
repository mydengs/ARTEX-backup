#!/usr/bin/env bash
# proxyretry.sh — 请求目标，被 IP 拦截时自动切换代理 IP 重试，直到拿到内容。
#
# 设计给 ARTEX / 任意 agent 的 shell 工具直接调用，只依赖 curl + jq。
# 代理来自本机 ProxyPool（http://127.0.0.1:39733），池内 60~120 个全球代理。
#
# 用法：
#   proxyretry.sh URL                        # 直连优先，被拦自动换代理
#   proxyretry.sh URL --prefer cn            # 优先大陆出口
#   proxyretry.sh URL --prefer other         # 优先非目标所在国
#   proxyretry.sh URL --no-direct            # 跳过直连直接代理
#   proxyretry.sh URL --max 15               # 最多试 15 个代理
#   proxyretry.sh URL -o /tmp/out.html       # 保存响应体
#   proxyretry.sh URL --json                 # 机器可读结果
#
# 退出码：0 成功  2 全失败  3 参数错  4 代理池不可用
set -uo pipefail

POOL="${PROXY_POOL_URL:-http://127.0.0.1:39733}"
BURN_DIR="${BURN_DIR:-/tmp/.proxyretry}"
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
TMO=15
MAXP=12
DIRECT=1
PREF="same"
REGION=""
OUT=""
JSONOUT=0
METHOD="GET"
DATA=""
EXTRA_HDR=()

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 3; }

URL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-direct) DIRECT=0 ;;
    --prefer) PREF="$2"; shift ;;
    --region) REGION="$2"; shift ;;
    --max) MAXP="$2"; shift ;;
    --timeout) TMO="$2"; shift ;;
    --method) METHOD="$2"; shift ;;
    --data) DATA="$2"; shift ;;
    -H|--header) EXTRA_HDR+=(-H "$2"); shift ;;
    -o|--output) OUT="$2"; shift ;;
    --json) JSONOUT=1 ;;
    -h|--help) usage ;;
    -*) echo "未知参数: $1" >&2; exit 3 ;;
    *) [ -z "$URL" ] && URL="$1" || { echo "多余参数: $1" >&2; exit 3; } ;;
  esac
  shift
done
[ -z "$URL" ] && usage
mkdir -p "$BURN_DIR"

HOST=$(printf '%s' "$URL" | sed -E 's#^[a-z]+://##; s#/.*$##; s#:.*$##')
BURN_FILE="$BURN_DIR/$(printf '%s' "$HOST" | tr -c 'a-zA-Z0-9.-' '_')"
touch "$BURN_FILE"

log() { echo "[proxyretry] $*" >&2; }

# ---- JSON 输出 --------------------------------------------------------------
print_json() {
  local rc="$1"
  local att_json="["
  local first=1
  for a in "${ATTEMPTS[@]}"; do
    IFS='|' read -r st px cd vd rs ms <<< "$a"
    [ $first -eq 0 ] && att_json+=","
    first=0
    att_json+=$(jq -nc --arg stage "$st" --arg proxy "$px" --arg code "$cd" \
      --arg verdict "$vd" --arg reason "$rs" --argjson ms "${ms:-0}" \
      '{stage:$stage,proxy:(if $proxy=="" then null else $proxy end),
        status:(if $code=="" then null else ($code|tonumber? // null) end),
        verdict:$verdict,reason:$reason,ms:$ms}')
  done
  att_json+="]"
  jq -nc --arg url "$URL" --arg via "$VIA" --arg proxy "$USED" \
     --arg reason "$FINAL_REASON" --argjson blocked "$BLOCKED" \
     --argjson dead "$DEAD" --argjson attempts "$att_json" --argjson rc "$rc" \
     '{url:$url, ok:($rc==0), via:(if $via=="" then null else $via end),
       proxy:(if $proxy=="" then null else $proxy end),
       blocked_count:$blocked, dead_count:$dead,
       final_reason:$reason, attempts:$attempts}'
}

# ---- 判定：ok / blocked / dead / empty --------------------------------------
# 结果写入全局 VERDICT / REASON（不用 echo 返回，避免子 shell 丢变量）
classify() {
  local code="$1" bodyfile="$2" err="$3"
  REASON=""
  if [ -n "$err" ]; then
    # curl 失败基本都是代理侧问题（免费代理存活率极低）
    REASON="$err"; VERDICT="dead"; return
  fi
  case "$code" in
    401|403|406|407|429|451|503) REASON="HTTP $code"; VERDICT="blocked"; return ;;
    000) REASON="无响应"; VERDICT="dead"; return ;;
  esac
  local size; size=$(wc -c < "$bodyfile" 2>/dev/null || echo 0)
  if [ "$size" -lt 12 ]; then REASON="HTTP $code 仅 ${size}B"; VERDICT="empty"; return; fi

  # 页面级拦截特征（只匹配拦截页专属短语，避免正常页面误判）
  local hit
  hit=$(grep -o -i -m1 -E \
    'access denied|403 forbidden|not available in your (country|region)|unavailable in your region|your access has been blocked|request blocked|you have been blocked|has been blocked|permission denied|cf-error|cloudflare ray id|attention required|just a moment|checking your browser|are you a robot|unusual traffic from your|too many requests|rate limit exceeded|verify you are human|complete the captcha|solve the captcha|please complete the security check|访问受限|访问被拒绝|禁止访问|拒绝访问|无权限访问|仅限中国大陆|仅限大陆|中国大陆地区|该地区不可用|该内容在当前地区不可用|请求过于频繁|访问过于频繁|人机验证|安全验证|请完成验证|疑似异常流量|非法请求|已被拦截|访问被拦截' \
    "$bodyfile" 2>/dev/null | head -1)
  if [ -n "$hit" ]; then REASON="页面特征「$hit」"; VERDICT="blocked"; return; fi

  VERDICT="ok"
  REASON="HTTP $code ${size}B"
}

# ---- 单次请求 ---------------------------------------------------------------
# 参数：proxy("" 表示直连)  输出：全局 VERDICT / REASON / CODE / BODYFILE
do_req() {
  local proxy="$1"
  BODYFILE=$(mktemp "$BURN_DIR/body.XXXXXX")
  local -a args=(-s -o "$BODYFILE" -w '%{http_code}' --max-time "$TMO"
                 -A "$UA" -k -L)
  [ ${#EXTRA_HDR[@]} -gt 0 ] && args+=("${EXTRA_HDR[@]}")
  [ "$METHOD" != "GET" ] && args+=(-X "$METHOD")
  [ -n "$DATA" ] && args+=(--data "$DATA")
  [ -n "$proxy" ] && args+=(-x "http://$proxy")

  local code err=""
  code=$(curl "${args[@]}" "$URL" 2>"$BURN_DIR/err") || err="curl_exit_$?"
  if [ -n "$err" ] && [ "$code" = "000" ]; then err="连接失败/超时"; fi
  CODE="$code"
  classify "$code" "$BODYFILE" "$err"
}

burned() { grep -qxF "$1" "$BURN_FILE" 2>/dev/null; }
burn()   { echo "$1" >> "$BURN_FILE"; }

# ---- 目标地区（用于同区优选）------------------------------------------------
target_cc() {
  local ip cc
  ip=$(getent hosts "$HOST" 2>/dev/null | awk '{print $1; exit}')
  [ -z "$ip" ] && { echo ""; return; }
  cc=$(curl -s --max-time 6 "http://ip-api.com/json/$ip?fields=status,countryCode" 2>/dev/null \
       | jq -r 'if .status=="success" then .countryCode else "" end' 2>/dev/null)
  echo "$cc"
}

# ---- 候选代理列表 -----------------------------------------------------------
# 输出每行 "proxy region"，按 prefer 策略排序
build_candidates() {
  local all cc
  all=$(curl -s --max-time 10 "$POOL/all/" 2>/dev/null)
  if [ -z "$all" ] || ! printf '%s' "$all" | jq -e 'type=="array"' >/dev/null 2>&1; then
    log "代理池不可用（$POOL/all/）"
    exit 4
  fi
  printf '%s' "$all" | jq -r '.[] | "\(.proxy) \(.region // "??")"' > "$BURN_DIR/cand.all"

  # 剔除已烧毁
  : > "$BURN_DIR/cand.avail"
  while read -r p r; do
    burned "$p" || echo "$p $r" >> "$BURN_DIR/cand.avail"
  done < "$BURN_DIR/cand.all"

  local n_avail; n_avail=$(wc -l < "$BURN_DIR/cand.avail")
  [ "$n_avail" -eq 0 ] && { log "所有代理已烧毁，清空重来"; : > "$BURN_FILE"; cp "$BURN_DIR/cand.all" "$BURN_DIR/cand.avail"; }

  # 显式 --region 压过 --prefer
  if [ -n "$REGION" ]; then
    { awk -v R="$REGION" 'toupper($2)==toupper(R)' "$BURN_DIR/cand.avail" | shuf
      awk -v R="$REGION" 'toupper($2)!=toupper(R)' "$BURN_DIR/cand.avail" | shuf; }
    return
  fi

  if [ "$PREF" = "random" ]; then shuf "$BURN_DIR/cand.avail"; return; fi

  cc=$(target_cc)
  log "目标地区: ${cc:-未知}  (策略: $PREF)"
  if [ -z "$cc" ]; then shuf "$BURN_DIR/cand.avail"; return; fi

  local same other cn
  same=$(awk -v R="$cc" 'toupper($2)==toupper(R)' "$BURN_DIR/cand.avail" | shuf)
  cn=$(awk 'toupper($2)=="CN"' "$BURN_DIR/cand.avail" | shuf)
  other=$(awk -v R="$cc" 'toupper($2)!=toupper(R) && toupper($2)!="CN"' "$BURN_DIR/cand.avail" | shuf)

  case "$PREF" in
    same)  { [ -n "$same" ] && printf '%s\n' "$same"; [ -n "$other" ] && printf '%s\n' "$other"; [ -n "$cn" ] && printf '%s\n' "$cn"; } ;;
    other) { [ -n "$other" ] && printf '%s\n' "$other"; [ -n "$same" ] && printf '%s\n' "$same"; [ -n "$cn" ] && printf '%s\n' "$cn"; } ;;
    cn)    { [ -n "$cn" ] && printf '%s\n' "$cn"; [ -n "$same" ] && printf '%s\n' "$same"; [ -n "$other" ] && printf '%s\n' "$other"; } ;;
    *)     shuf "$BURN_DIR/cand.avail" ;;
  esac
}

# ---- 主流程 -----------------------------------------------------------------
ATTEMPTS=()   # "stage|proxy|code|verdict|reason|ms"
BLOCKED=0
DEAD=0
VIA=""; USED=""; FINAL_REASON=""

now_ms() { date +%s%3N; }

if [ "$DIRECT" -eq 1 ]; then
  t0=$(now_ms); do_req ""; t1=$(now_ms); ms=$((t1-t0))
  corr=$BODYFILE
  ATTEMPTS+=("direct||${CODE}|${VERDICT}|${REASON}|${ms}")
  log "直连 → ${VERDICT}: ${REASON} [${ms}ms]"
  if [ "$VERDICT" = "ok" ]; then
    VIA="direct"; FINAL_REASON="$REASON"
    [ -n "$OUT" ] && cp "$corr" "$OUT"
    [ -n "$OUT" ] || cat "$corr"
    [ "$JSONOUT" -eq 1 ] && print_json 0
    exit 0
  fi
  [ "$VERDICT" = "blocked" ] && BLOCKED=$((BLOCKED+1))
  [ "$VERDICT" = "dead" ] && DEAD=$((DEAD+1))
  rm -f "$corr"
fi

TRIED=0
BEST=""; BEST_REASON=""
for round in 1 2; do
  build_candidates > "$BURN_DIR/order"
  while read -r p r; do
    [ -z "$p" ] && continue
    [ "$TRIED" -ge $((MAXP * round)) ] && break
    TRIED=$((TRIED+1))
    t0=$(now_ms); do_req "$p"; t1=$(now_ms); ms=$((t1-t0))
    ATTEMPTS+=("proxy|${p}|${CODE}|${VERDICT}|${REASON}|${ms}")
    log "代理 $p (${r}) → ${VERDICT}: ${REASON} [${ms}ms]"
    if [ "$VERDICT" = "ok" ]; then
      VIA="proxy"; USED="$p"; FINAL_REASON="$REASON"
      [ -n "$OUT" ] && cp "$BODYFILE" "$OUT"
      [ -n "$OUT" ] || cat "$BODYFILE"
      [ "$JSONOUT" -eq 1 ] && print_json 0
      rm -f "$BODYFILE"
      exit 0
    fi
    if [ "$VERDICT" = "blocked" ]; then
      BLOCKED=$((BLOCKED+1)); burn "$p"
    elif [ "$VERDICT" = "dead" ]; then
      DEAD=$((DEAD+1))
      # 失效代理也记入烧毁，避免本轮重复试（代理池 scheduler 会自己剔除）
      burn "$p"
    else
      BEST="$BODYFILE"; BEST_REASON="$REASON"
    fi
    rm -f "$BODYFILE"
  done < "$BURN_DIR/order"
  [ "$TRIED" -ge "$MAXP" ] && [ $round -eq 1 ] && { log "本批代理用尽，重新取池再试…"; continue; }
  break
done

FINAL_REASON="全部失败（被拦 ${BLOCKED} 次，代理失效 ${DEAD} 次）"
log "$FINAL_REASON"
if [ -n "$BEST" ] && [ -f "$BEST" ]; then
  [ -n "$OUT" ] && cp "$BEST" "$OUT" || cat "$BEST"
fi
[ "$JSONOUT" -eq 1 ] && print_json 2
exit 2
