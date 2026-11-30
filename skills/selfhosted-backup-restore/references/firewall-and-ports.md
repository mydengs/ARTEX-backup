# 恢复脚本的端口与防火墙处理

迁移类交付里，端口和防火墙是两个必答问题，也是最容易让用户误判「迁移失败」的地方。

## 端口：沿用项目自身配置，不交互重设

恢复脚本应当**无人值守**——端口来自项目配置，脚本不询问、不改写：

| 部署形态 | 端口写在哪 |
|---|---|
| Docker Compose | `compose.yaml` 的 `ports:` 映射 |
| 二进制 / 脚本服务 | 配置文件的 `listen` 字段 |
| systemd 目录型 | 单元里的 `Environment=PORT=` |

证实「不交互」的方法（别靠读代码感觉）：

```bash
grep -nE "^\s*read\s|whiptail|dialog |--interactive" restore.sh   # 命中 0 处 = 无人值守
```

要换端口用环境变量覆盖（`PORT=9090 BIND_ADDRESS=0.0.0.0 sudo bash restore.sh ...`），
不要让用户手改恢复后的 compose —— 那样下次恢复又回到原端口。

## 为什么必须处理防火墙

目标机若开着 ufw/firewalld 且默认 `deny (incoming)`，脚本恢复完的表现是：

```
服务 active ✓     本机 curl 通 ✓     外网访问不了 ✗
```

这**看着像迁移失败，实际只是端口没放行**。用户会先怀疑备份、怀疑镜像、怀疑数据，
排查半天才发现是防火墙。所以恢复脚本要么放行，要么明确提示 —— 不能沉默。

同时：**默认不要动防火墙**。新机可能已有既定的安全策略，脚本擅自改是越权。
设计成显式开关：

```bash
sudo bash restore.sh --open-ports                # 放行本项目端口
sudo bash restore.sh --open-ports 8088,9090      # 放行指定列表
```

## 参数解析：给了列表就以列表为准

```bash
OPEN_PORTS=0; EXTRA_PORTS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --open-ports)
      OPEN_PORTS=1; shift
      [[ "${1:-}" =~ ^[0-9]+(,[0-9]+)*$ ]] && { EXTRA_PORTS="$1"; shift; }
      ;;
  esac
  shift
done
```

**踩过的坑**：最初写成 `ports=("$PORT"); [[ -n "$EXTRA_PORTS" ]] && ports+=($EXTRA_PORTS)`，
于是 `--open-ports 8088,60021` 会把默认端口 `8088` 检查两遍。
正确写法是二选一，不叠加：

```bash
local ports=()
if [[ -n "$EXTRA_PORTS" ]]; then
  local IFS=,; ports=($EXTRA_PORTS)   # 显式列表 = 完整列表
else
  ports=("$PORT")                      # 没给就用脚本自身端口
fi
```

## 多后端放行 + 持久性对照

| 环境 | 命令 | 持久性 |
|---|---|---|
| **ufw** | `ufw allow <port>/tcp`（先 `ufw status \| grep -qE "^<port>/tcp\b"` 查重） | **持久**：规则在 `/etc/ufw/user.rules`，ufw 服务 enabled 即重启仍生效 |
| **firewalld** | `firewall-cmd --permanent --add-port=<port>/tcp` + `--reload` | **持久** |
| firewalld 已装未运行 | 不要放行（未运行的防火墙不拦流量） | — |
| 裸 iptables | `iptables -C INPUT -p tcp --dport <p> -j ACCEPT` 查重后 `-I INPUT 1` | **不持久**；有 `netfilter-persistent` 才 `save` 落盘 |
| 都没有 | 提示无需放行 | — |

核心实现（含幂等与诚实告警）：

```bash
open_firewall() {
  (( OPEN_PORTS )) || { log "Firewall: skipped (pass --open-ports to allow $PORT/tcp)."; return 0; }
  [[ "$BIND_ADDRESS" = 0.0.0.0 ]] || { log "loopback-only; nothing to open."; return 0; }

  local ports=()
  if [[ -n "$EXTRA_PORTS" ]]; then local IFS=,; ports=($EXTRA_PORTS); else ports=("$PORT"); fi

  if command -v ufw >/dev/null 2>&1; then
    for p in "${ports[@]}"; do
      ufw status | grep -qE "^${p}/tcp\b" && log "  $p/tcp already allowed." \
        || ufw allow "$p/tcp" comment 'restore'
    done
    log "ufw: rules persist across reboot (ufw enabled)."
  elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    for p in "${ports[@]}"; do firewall-cmd --permanent --add-port="$p/tcp" >/dev/null; done
    firewall-cmd --reload >/dev/null
  elif command -v firewall-cmd >/dev/null 2>&1; then
    log "firewalld installed but NOT running; nothing to open."
  elif command -v iptables >/dev/null 2>&1; then
    for p in "${ports[@]}"; do
      iptables -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null \
        || iptables -I INPUT 1 -p tcp --dport "$p" -j ACCEPT
    done
    command -v netfilter-persistent >/dev/null 2>&1 \
      && netfilter-persistent save \
      || log "! raw iptables rules are LOST on reboot: apt install iptables-persistent && netfilter-persistent save"
  fi
  log "NOTE: behind a cloud provider, also allow the port in its security group."
}
```

**持久性必须如实说明**：能持久的说持久，不能持久的明确告警并给出持久化命令。
笼统一句「已放行」等于给用户埋雷。

云厂商的**安全组**在服务器外部，脚本改不了 —— 输出里必须提醒，别让用户以为脚本已全包。

## 别忘了有的服务根本没有入站端口

给服务加防火墙逻辑前，先确认它是否真的监听端口：

```bash
ss -ltnp | grep "pid=$(systemctl show <unit> -p MainPID --value)"   # 空 = 没有 LISTEN
```

实测：一个跑 Telegram 长轮询的网关进程有 13 个 socket fd 但**没有任何 LISTEN 端口**
（全部出站），它的迁移包不需要防火墙逻辑 —— 加了反而是误导。

## 怎么验证放行逻辑（不真的改规则）

放行逻辑会改系统状态，所以用**隔离 harness** 测：把函数从脚本里切出来，
只 stub 掉 `log`/`info`/`ok`，然后喂几组变量跑真实系统的只读分支：

```bash
python3 - <<'PY'
import pathlib
src = pathlib.Path('restore.sh').read_text()
i = src.index('open_firewall() {'); j = src.index('\n}\n', i) + 3
harness = '#!/usr/bin/env bash\nset -Eeuo pipefail\nlog(){ printf "%s\\n" "$*"; }\n' + src[i:j] + '''
echo "--- 1) 未传参数（应跳过）---";   OPEN_PORTS=0 EXTRA_PORTS=""; open_firewall
echo "--- 2) 无列表用默认端口 ---";    OPEN_PORTS=1 EXTRA_PORTS=""; open_firewall
echo "--- 3) 显式列表 ---";             EXTRA_PORTS="8088,60021"; open_firewall
echo "--- 4) 回环绑定（应跳过）---";    BIND_ADDRESS=127.0.0.1; open_firewall
'''
pathlib.Path('/tmp/fw-test.sh').write_text(harness)
PY
bash /tmp/fw-test.sh
ufw status numbered | grep -c '^\['   # 前后对比规则数，应不变
```

关键：**测试前后对比规则条数**，证明幂等分支真的没改动系统。
把「已放行」的端口喂进去，走的就是查重分支，因此不需要真的新增规则也能验证逻辑。

## 交付时要一起更新的东西

改了 `restore.sh` 就必须同步这三样，否则包内包外不一致：

1. 交付目录里的 `restore.sh` 副本
2. 包内那份 `restore.sh`
3. `SHA256SUMS` 重算 —— 但**恢复脚本本身若已被哈希覆盖，必须先重算再重打**，
   否则包自校验（`sha256sum -c SHA256SUMS`）会在恢复现场失败

重打顺序：解包 → 替换文件 → 重算 `SHA256SUMS` → 重新打包 → 更新外层 `.tar.gz.sha256`。
改完复查两条校验：外层 `sha256sum -c *.sha256` 与包内 `sha256sum -c SHA256SUMS` 都要 OK。
