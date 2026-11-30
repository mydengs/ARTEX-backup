#!/usr/bin/env bash
# 备份包可恢复性验证 —— 通用、可重跑。
#
# 用法：
#   verify-backup.sh <备份目录> [选项]
#
# 选项：
#   --archive <相对路径>        指定项目归档（默认自动找唯一的 .tar.gz/.tgz/.tar）
#   --expect <模式>             归档里必须存在的条目（可多次；支持 grep -E 的写法）
#                     例：--expect 'console\.py$' --expect '\.venv/bin/python'
#   --running-binary <路径>     与归档里的同名文件比对指纹（取 ps 指向的真实进程路径）
#   --archive-member <路径>     上面比对指纹时，文件在归档内的路径
#   --container <名字>          检查容器健康（可多次）
#   --systemd <单元>            检查 systemd 单元 active（可多次）
#   --http <url>                检查 HTTP 有响应
#
# 任一项失败 → 退出码 1，并在结尾汇总。全部通过 → 0。
#
# 设计要点：
#   - 校验和断言用「计数」而不是肉眼看输出，N 必须等于清单条数
#   - 归档必须真解开看条目，不能只看 tar 退出码
#   - 指纹与**现场运行的进程**比对，不是与另一个备份比对
#   - 整体不改动线上任何东西（只读）
set -uo pipefail

BK="${1:-}"; shift || true
[ -n "$BK" ] && [ -d "$BK" ] || { echo "用法: $0 <备份目录> [选项...]" >&2; exit 2; }

ARCHIVE=""; RUNBIN=""; RUNMEMBER=""
EXPECT=(); CONTAINERS=(); UNITS=(); URLS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --archive)        ARCHIVE="$2"; shift 2;;
    --expect)         EXPECT+=("$2"); shift 2;;
    --running-binary) RUNBIN="$2"; shift 2;;
    --archive-member) RUNMEMBER="$2"; shift 2;;
    --container)      CONTAINERS+=("$2"); shift 2;;
    --systemd)        UNITS+=("$2"); shift 2;;
    --http)           URLS+=("$2"); shift 2;;
    *) echo "未知选项: $1" >&2; exit 2;;
  esac
done

FAIL=0
ok()   { echo "  [OK]   $*"; }
bad()  { echo "  [FAIL] $*"; FAIL=1; }

cd "$BK" || exit 2
echo "备份目录: $BK"
echo "总大小:   $(du -sh . | cut -f1)"

# ---------- 1) 校验和 ----------
echo
echo "== 1) SHA256SUMS =="
if [ -f SHA256SUMS ]; then
  TOTAL=$(grep -c ' ' SHA256SUMS)
  PASS=$(sha256sum -c SHA256SUMS 2>/dev/null | grep -c ': OK$')
  if [ "$PASS" = "$TOTAL" ] && [ "$TOTAL" -gt 0 ]; then
    ok "校验和 $PASS/$TOTAL 全部通过，0 失败"
  else
    bad "校验和 $PASS/$TOTAL 通过（期望 $TOTAL）—— 逐条失败项："
    sha256sum -c SHA256SUMS 2>&1 | grep -v ': OK$' | sed 's/^/         /'
  fi
else
  bad "没有 SHA256SUMS（备份不可验证）"
fi

# ---------- 2) 归档条目 ----------
echo
echo "== 2) 归档内容 =="
if [ -z "$ARCHIVE" ]; then
  ARCHIVE=$(find . -maxdepth 2 \( -name '*.tar.gz' -o -name '*.tgz' -o -name '*.tar' \) | head -1)
fi
if [ -z "$ARCHIVE" ]; then
  bad "找不到项目归档"
else
  LIST=$(tar tf "$ARCHIVE" 2>/dev/null)
  if [ -z "$LIST" ]; then
    bad "归档读不出内容: $ARCHIVE"
  else
    ok "$ARCHIVE 可读，$(printf '%s\n' "$LIST" | wc -l) 个条目"
    for pat in "${EXPECT[@]:-}"; do
      [ -n "$pat" ] || continue
      n=$(printf '%s\n' "$LIST" | grep -cE "$pat")
      [ "$n" -gt 0 ] && ok "关键条目存在 ($n): $pat" || bad "缺少关键条目: $pat"
    done
  fi
fi

# ---------- 3) 指纹比对现场进程 ----------
echo
echo "== 3) 指纹 vs 现场运行进程 =="
if [ -n "$RUNBIN" ] && [ -n "$RUNMEMBER" ]; then
  if [ ! -f "$RUNBIN" ]; then
    bad "现场文件不存在: $RUNBIN（进程是否已换路径？用 ps 确认真实路径）"
  else
    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    if tar xf "$ARCHIVE" -C "$TMP" "$RUNMEMBER" 2>/dev/null; then
      A=$(sha256sum "$TMP/$RUNMEMBER" | cut -c1-16)
      B=$(sha256sum "$RUNBIN"        | cut -c1-16)
      [ "$A" = "$B" ] && ok "指纹一致 $A（归档反映线上真实版本）" \
                      || bad "指纹不同 归档=$A 现场=$B（归档不是线上版本！）"
    else
      bad "归档里找不到 $RUNMEMBER"
    fi
  fi
  if [ -n "$ARCHIVE" ] && printf '%s\n' "${EXPECT[@]:-}" | grep -q '\.venv'; then
    TMP2=$(mktemp -d)
    if tar xf "$ARCHIVE" -C "$TMP2" 2>/dev/null && \
       [ -x "$TMP2/.venv/bin/python" ] && PYV=$("$TMP2/.venv/bin/python" -V 2>&1); then
      ok "归档内虚拟环境可真跑: $PYV（文件齐全 ≠ 可用）"
    else
      bad "归档内虚拟环境跑不起来（符号链接/权限可能没打进包）"
    fi
    rm -rf "$TMP2"
  fi
else
  ok "（未指定 --running-binary/--archive-member，跳过）"
fi

# ---------- 4) 服务仍在 ----------
echo
echo "== 4) 服务仍正常（备份不应影响线上）=="
for u in "${UNITS[@]:-}"; do
  [ -n "$u" ] || continue
  s=$(systemctl is-active "$u" 2>/dev/null)
  [ "$s" = active ] && ok "$u → active" || bad "$u → $s"
done
for c in "${CONTAINERS[@]:-}"; do
  [ -n "$c" ] || continue
  s=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
  case "$s" in *running*|*healthy*) ok "$c → $s";; *) bad "$c → $s";; esac
done
for u in "${URLS[@]:-}"; do
  [ -n "$u" ] || continue
  code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' "$u" 2>/dev/null)
  case "$code" in 2*|3*) ok "$u → HTTP $code";; *) bad "$u → HTTP $code";; esac
done

# ---------- 汇总 ----------
echo
echo "== 汇总 =="
[ "$FAIL" = 0 ] && echo "全部通过 —— 这份包可以恢复。" || echo "存在失败项 —— 修好之前不要删任何旧备份。"
exit "$FAIL"
