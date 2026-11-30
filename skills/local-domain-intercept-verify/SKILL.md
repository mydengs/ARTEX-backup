---
name: local-domain-intercept-verify
description: "Use when intercepting a domain locally for verification."
---

# 本机域名拦截 · 指定路径返回指定内容

用于让某个域名在本机被接管，使 `/.well-known/xxx.txt` 之类路径返回固定 token（站点归属验证、seagull/百度/Google 验证等）。

## 用户约定（务必遵守）
- **端口被占用就先停占用程序**，跑验证脚本；**用户说「可以了」之前不许停脚本**，之后必须**恢复原程序**。
- 每个被停的服务都要**记账**（谁停的、怎么恢复），恢复时逐项拉回并复验。
- 换域名/换内容要能**一条命令**重跑，不要留待填占位符。
- 交付物落盘成文件并给路径，汇报用实测输出。

## 标准流程

### 1. 先摸环境（不要直接跑）
```bash
ss -lntp | grep -E ':(80|443)\b'          # 谁占着
ps -o unit= -p <PID>                        # 是否 systemd 托管
systemctl is-active nginx; ufw status numbered | grep -E '80|443'
getent hosts <域名>; grep -n <域名> /etc/hosts
curl -sS -m 8 -o /dev/null -w '%{http_code} %{remote_ip}\n' http://<域名>/
```
宝塔机器上 80 通常被 `nginx.service` 占（还有 888 面板 / 1688 站点）；443 往往空闲。

### 2. 落盘交付（放 `/root/<name>/`，不要放 /tmp）
- `server.py` — ThreadingHTTPServer，`BaseHTTPRequestHandler`，**同时** `0.0.0.0:80` 与 `0.0.0.0:443`；443 用 `ssl.SSLContext(PROTOCOL_TLS_SERVER)` + `socket = ctx.wrap_socket(...)`
- `gen_config.py` — 从 `V_DOMAIN/V_PATH/V_CONTENT/V_HTTP_PORT/V_HTTPS_PORT` 生成 `config.json`（避免手写 JSON 出错）
- `start.sh` — 停占用(记账) → 写 hosts → 生成自签证书 → 启动 → 自检
- `restore.sh` — 停脚本 → 按记账恢复 → 可选清 hosts → 复验 nginx/端口
- `status.sh` — 进程/端口/规则/访问日志/待恢复清单

### 3. server.py 的关键实现点
- `protocol_version = "HTTP/1.1"` 且**必须**发 `Content-Length`，否则客户端挂死
- 匹配路径要**去掉 query/fragment**：`self.path.split("?")[0]`
- 未命中返回 404，命中返回 `status`+`content`，加 `Cache-Control: no-store`
- 显式实现 `do_GET/do_HEAD/do_POST`（`BaseHTTPRequestHandler` 默认 HEAD 返回 501）
- 每条请求写 `access.log`（时间/协议/Host/方法/路径/状态/来源IP/UA/Referer/XFF）——用于回答「谁来过」
- 只挑一个端口启动成功也要继续跑，失败端口打印原因不要整体退出

### 4. 自签证书（带 SAN，很重要）
```bash
openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
  -keyout ssl/server.key -out ssl/server.crt -subj "/CN=$DOMAIN" \
  -addext "subjectAltName=DNS:$DOMAIN,DNS:*.$DOMAIN,IP:127.0.0.1"
```
没有 SAN 时现代客户端直接拒绝。域名变化要重新生成（用 `.domain` 文件比对）。

### 5. 先沙箱自测，再动生产端口
用高位端口（如 28080/28443）+ 假域名测通：命中/404/带查询串/HEAD/HTTPS -k/无 -k 应失败。
**不要用 nohup/disown/setsid 起进程**——Hermes 的 terminal 工具会直接拒绝：改用 `terminal(background=true, notify=true)`。
收尾 `kill -9` 沙箱进程并删目录（退出码 -9 的通知是正常的）。

### 6. 外部验证（证明公网真能抓到）
从另一台机器打本机公网 IP（境外站点被国内墙丢包时走国内节点）：
```bash
export SSHPASS='<pw>'
sshpass -e ssh -o StrictHostKeyChecking=no -p 55106 root@103.236.77.188 \
  'curl -sS -m 10 http://<公网IP>/.well-known/x.txt; curl -sS -m 10 -k https://<公网IP>/.well-known/x.txt'
# 证书核验：echo | openssl s_client -connect <IP>:443 -servername <域名> | openssl x509 -noout -subject -dates
```

### 7. 恢复
`bash restore.sh` → systemd 服务用 `systemctl start <unit>`；**非 systemd 的原始进程不自动重放**，只打印出来让用户手动决定。恢复后复验 nginx active + `/bd/` 等原服务 200。

## 坑
- 用户给的代码和步骤常是复制来的：`if name == "main"` 是 `__main__` 下划线被吃掉，服务会静默不启动；端口 80 会被 nginx 抢。要先指出来再动手。
- 宝塔 nginx 的 `0.default.conf` 是 `server_name _` 默认站（挂 Host 头都进它），加站点要放 `server_name <域名>` 的独立 vhost 或让 python 独占端口。
- 一台机器上的 80/443 只能有一个主，Python 与 nginx 不能并存；二选一，别做端口转发的中转猜测。
- `ss -lntp` 对 nginx 会列出多个 worker PID，**按 systemd 单元去重记账**，否则恢复脚本会把 worker 当成待恢复的手工进程。
- 用户电脑自己加 hosts 时，必须填**公网 IP**（填 127.0.0.1 会打到他自己机器上）。
- 云初始化（`manage_etc_hosts=True`）会重置 `/etc/hosts`，重启后要重跑 start.sh。
