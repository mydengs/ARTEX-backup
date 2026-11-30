#!/usr/bin/env bash
# ============================================================
#  替换式重部署模板：把目标机上已部署的旧版本换成一份新的迁移包
#  用法（在放包的那个目录里，root）：
#      bash redeploy-replace.sh
#  参数全部自动探测；要覆盖时用环境变量（TARGET_DIR 与 PROJECT_NAME 必须成对给）：
#      TARGET_DIR=/opt/myapp PROJECT_NAME=myapp PORT=8088 OPEN_PORTS=8088
#      OPEN_PORTS=        空 = 不动防火墙
#      SKIP_RESTORE=1     只做「校验 + 清旧 + 让出目录」，不恢复（注意：它照样执行清理）
# ============================================================
set -Eeuo pipefail
umask 077
say() { printf '\n\033[1m[redeploy] %s\033[0m\n' "$*"; }
die() { printf '\n[redeploy] 出错：%s\n' "$*" >&2; exit 1; }

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PKG_DIR="${PKG_DIR:-$DIR}"
PKG_DIR="$(cd "$PKG_DIR" && pwd -P)"
# 包名按项目实际前缀调整：
archive="$(find "$PKG_DIR" -maxdepth 1 -name 'app-migration-*.tar.gz' -print -quit 2>/dev/null)"
[[ -n "$archive" ]] || die "$PKG_DIR 里没有 app-migration-*.tar.gz"
[[ -f "$archive.sha256" ]] || die "缺少 $(basename "$archive").sha256（已停止，未改动任何东西）"

if command -v docker-compose >/dev/null 2>&1; then DC=(docker-compose)
elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then DC=(docker compose)
else DC=(); fi

PORT="${PORT:-}"; PROJECT_NAME="${PROJECT_NAME:-}"; TARGET_DIR="${TARGET_DIR:-}"
probe="$(python3 - "$archive" <<'PY' 2>/dev/null || true
import sys, tarfile, json
with tarfile.open(sys.argv[1]) as t:
    m = next((m for m in t.getmembers() if m.name.endswith('/compose.yaml') or m.name == 'compose.yaml'), None)
    d = json.loads(t.extractfile(m).read().decode())
    port = ''
    for s in d.get('services', {}).values():
        for p in (s.get('ports') or []):
            port = p.get('published') or p.get('target') or ''
            break
        if port: break
    print(d.get('name') or ''); print(port or 8080)
PY
)"
PKG_NAME="$(printf '%s\n' "$probe" | sed -n 1p)"; PKG_PORT="$(printf '%s\n' "$probe" | sed -n 2p)"
[[ -n "$PORT" ]] || PORT="${PKG_PORT:-8080}"
if [[ -z "$PROJECT_NAME" ]]; then
  PROJECT_NAME="$(docker ps -a --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null \
    | grep -vE '^$' | sort | uniq -c | sort -rn | awk '{print $2; exit}')"
fi
[[ -n "$PROJECT_NAME" ]] || PROJECT_NAME="${PKG_NAME:-app}"
if [[ -z "$TARGET_DIR" ]]; then
  TARGET_DIR="$(docker ps -a --format '{{.Label "com.docker.compose.project.working_dir"}}' 2>/dev/null \
    | grep -E '^/opt/' | sort -u | head -1)"
fi
[[ -n "$TARGET_DIR" ]] || TARGET_DIR="/opt/$PROJECT_NAME"
PUBLIC_URL="${PUBLIC_URL:-}"
if [[ -z "$PUBLIC_URL" ]]; then
  ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | grep -v '^127\.' | head -1 || true)"
  PUBLIC_URL="http://${ip:-127.0.0.1}:$PORT"
fi
OPEN_PORTS="${OPEN_PORTS-$PORT}"        # 空字符串 = 不动防火墙
BIND_ADDRESS="${BIND_ADDRESS:-0.0.0.0}"
SKIP_RESTORE="${SKIP_RESTORE:-0}"

# ---- 安全闸：项目名与目标目录必须指向同一套部署，否则一条容器一条卷都不碰 ----
existing_cids="$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME" 2>/dev/null || true)"
if [[ -n "$existing_cids" ]]; then
  wd="$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' \
        $existing_cids 2>/dev/null | sort -u | head -1)"
  [[ -z "$wd" || "$wd" = "$TARGET_DIR" ]] || die \
    "项目名 $PROJECT_NAME 对应的容器实际部署在 $wd，而你指定的目标是 $TARGET_DIR —— 不匹配，已拒绝清理（防止误删别的部署）。请把 TARGET_DIR 改成 $wd。"
fi
[[ ! -e "$TARGET_DIR" || -f "$TARGET_DIR/compose.yaml" || -z "$existing_cids" ]] || die \
  "$TARGET_DIR 里没有 compose.yaml，但项目 $PROJECT_NAME 有正在运行的容器 —— 拒绝继续（防止误删）。"

say "将要这样恢复："
printf '  备份包   : %s\n  部署目录 : %s\n  项目名   : %s\n  端口     : %s\n  对外地址 : %s\n  Compose  : %s\n' \
  "$(basename "$archive")" "$TARGET_DIR" "$PROJECT_NAME" "$PORT" "$PUBLIC_URL" "${DC[*]:-未检测到（恢复时自动安装）}"

say "1/4 校验备份包…"
( cd "$PKG_DIR" && sha256sum -c "$(basename "$archive").sha256" --quiet ) || die "包校验失败，请重新传输（没动任何东西）"

say "2/4 停掉并清理旧部署…"
if [[ -f "$TARGET_DIR/compose.yaml" && ${#DC[@]} -gt 0 ]]; then
  "${DC[@]}" --project-directory "$TARGET_DIR" -f "$TARGET_DIR/compose.yaml" \
    --profile telegram down -v --remove-orphans < /dev/null >/dev/null 2>&1 || true
fi
cids="$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME" 2>/dev/null || true)"
[[ -n "$cids" ]] && docker rm -f $cids >/dev/null 2>&1 || true
for v in postgres-data redis-data telegram-session-data; do
  docker volume inspect "${PROJECT_NAME}_${v}" >/dev/null 2>&1 && \
    docker volume rm "${PROJECT_NAME}_${v}" >/dev/null 2>&1 && printf '  删卷 %s\n' "${PROJECT_NAME}_${v}" || true
done
for n in "${PROJECT_NAME}_backend" "${PROJECT_NAME}_default"; do
  docker network rm "$n" >/dev/null 2>&1 && printf '  删网络 %s\n' "$n" || true
done
if [[ -e "$TARGET_DIR" ]]; then
  bak="${TARGET_DIR}.old.$(date +%Y%m%d-%H%M%S)"
  mv "$TARGET_DIR" "$bak" && printf '  旧目录改名保留：%s\n' "$bak"
fi

say "3/4 确认目录与端口已让出…"
[[ -e "$TARGET_DIR" ]] && die "$TARGET_DIR 仍存在"
ss -ltn "( sport = :$PORT )" 2>/dev/null | grep -q LISTEN && die "端口 $PORT 仍被占用"
printf '  %s 空闲 ✓\n' "$PORT"
if [[ "$SKIP_RESTORE" = 1 ]]; then say "SKIP_RESTORE=1：到此为止（注意：清理已真实执行）"; exit 0; fi

say "4/4 开始恢复…"
restore="$PKG_DIR/restore.sh"; [[ -f "$restore" ]] || die "缺少 restore.sh（要和包放同一目录）"
args=( "$TARGET_DIR" "$PUBLIC_URL" )
[[ -n "$OPEN_PORTS" ]] && args=( --open-ports "$OPEN_PORTS" "${args[@]}" )  # --open-ports 必须在位置参数之前
PROJECT_NAME="$PROJECT_NAME" PORT="$PORT" BIND_ADDRESS="$BIND_ADDRESS" bash "$restore" "${args[@]}"

say "自检…"
ok=0
for i in $(seq 1 30); do
  curl -fsS --max-time 3 "http://127.0.0.1:$PORT/actuator/health" 2>/dev/null |
    python3 -c 'import json,sys; assert json.load(sys.stdin)["status"]=="UP"' 2>/dev/null && { ok=1; break; }
  sleep 5
done
[[ "$ok" = 1 ]] || die "健康检查未通过；旧目录仍在 ${TARGET_DIR}.old.*，可回退"
say "✅ 恢复成功：$PUBLIC_URL"
cat <<EOF

还剩两件事要确认：
  1) 旧机/别处的 worker 必须停着（同一上游账号只能一个消费者），再启用本机：
       sudo SOURCE_STOPPED=yes bash $PKG_DIR/restore.sh --activate $TARGET_DIR
  2) 浏览器打开 $PUBLIC_URL 用原账号登录并发一条测试消息。

回退用：${TARGET_DIR}.old.*
EOF
