---
name: cloudflare-origin-troubleshooting
description: "Use when a CF site 521/522/525s, redirect-loops, or ACME fails."
---

# Cloudflare 代理站点打不开 — 回源故障诊断与修复

## When to Use
- 用户说「CF 已经解析了这个 IP，但访问不了」「打不开」「一直转圈」。
- 浏览器/curl 看到 Cloudflare 的 **521 / 522 / 525 / 526** 错误页。
- 域名访问提示「重定向过多 / redirect loop」，或 `curl -L` 报 `maximum redirects`。
- 宝塔申请 Let's Encrypt 证书时报 `redirect loop detected` / `Fetching https://.../.well-known/acme-challenge/...` 失败。
- 需要判断是「解析错了」还是「源站没配好」，并直接修好源站。

这类问题几乎**不是 DNS 问题**。解析已经指向 CF 的 IP（`104.21.x` / `172.67.x`）
就说明解析生效、走的是橙色云代理；错误码才是真正线索。

## 错误码 → 根因（先记住这张表）

| 码 | 含义 | 根因（最常见） |
|----|------|----------------|
| 521 | CF 无法连接源站 | 源站 **443 没监听**（CF 用 HTTPS 回源） |
| 522 | 连接源站超时 | 源站防火墙挡了 CF 回源 IP，或服务卡死 |
| 525 | SSL 握手失败 | 源站 443 开着但证书/协议不对 |
| 526 | 证书无效 | 源站证书域名不匹配或过期 |

**521 是最常见的**：用户只开 80、忘开 443，CF 的 SSL 模式默认 Full/Strict
就用 443 回源 → 连不上 → 521。这不是 DNS 问题，别再查解析。

## 诊断流程（按顺序）

### 1. 确认解析是否已指向 CF
```bash
getent ahosts <域名>        # 或 dig +short <域名> A
```
出现 `104.21.x.x` / `172.67.x.x` = 已走 CF 代理（正常）。

### 2. 直接测源站（绕过 CF）—— 必须带正确的 Host 头
```bash
curl -sS -o /dev/null -w "%{http_code}\n" -H "Host: <域名>" http://<源站IP>/
curl -sSk -o /dev/null -w "%{http_code}\n" -H "Host: <域名>" https://<源站IP>/
```
**Pitfall**: 不带 `Host` 头直接 curl IP 会命中宝塔默认 server（`server_name _;`
`return 400`），得到 400，会让你误判「站点配置坏了」。必须显式 `-H "Host: 域名"`。

### 3. 看源站实际监听了哪些端口
```bash
ss -tlnp | grep -E ':(80|443)\b'
```
80 开、443 没有 → 就是 521 的根因。

### 4. 走 CF 测域名，读错误码
```bash
curl -sS -o /dev/null -w "%{http_code}\n" https://<域名>/
curl -sS -D - -o /dev/null https://<域名>/ | head   # 看 server: cloudflare + 码
```
`server: cloudflare` + 521/522/525 = 确认是 CF 回源阶段失败，源站责任。

## 修复（宝塔面板 + nginx）

### 1. 装 certbot 并用 webroot 发证书（走 80 验证，已在跑的 80 正好够用）
```bash
apt-get install -y certbot
certbot certonly --webroot -w /www/wwwroot/<站点目录> \
  -d <域名> -d www.<域名> --non-interactive --agree-tos -m admin@<域名>
```
证书落到 `/etc/letsencrypt/live/<域名>/fullchain.pem` + `privkey.pem`，自动续期已配。

### 2. 备份并改宝塔 vhost 配置
```bash
cp -a /www/server/panel/vhost/nginx/<域名>.conf{,.bak}
```
`server` 块内：
- `listen 80;` 下面加 `listen 443 ssl http2;`
- SSL 标记段内加证书路径 + `ssl_protocols TLSv1.2 TLSv1.3;`
- 加 80→https 跳转**必须对 CF 回源放行**，绝不能无条件 `301`（见下方「重定向死循环」pitfall）：
  ```nginx
  # 仅当请求不是从 CF 来的（CF 会带 CF-Connecting-IP）才跳转
  if ($http_cf_connecting_ip = "") { return 301 https://$host$request_uri; }
  ```

### 3. 测试并热载
```bash
/www/server/nginx/sbin/nginx -t      # 语法检查
/www/server/nginx/sbin/nginx -s reload
```
`listen ... http2` 弃用警告可忽略（新写法是单独 `http2 on;`）。

### 4. 验证闭环
```bash
curl -sSk -o /dev/null -w "%{http_code}\n" -H "Host: <域名>" https://<源站IP>/   # 期望 200
curl -sS -o /dev/null -w "%{http_code}\n" https://<域名>/                          # 期望 200
```
源站 200 且域名 200 = 修好。

## Pitfalls（通用规则）
- **黄金律：CF 代理的站点，源站不能做无条件 HTTPS 跳转。** `if ($ssl_protocol = "") { return 301 https://...; }` 在 CF 面前是死循环制造机：CF 用 HTTP 回源 → 源站 301 → CF 跟到 https → 源站 443 缺配/证书 SNI 不匹配 → CF 回落 HTTP → 再 301。表现为浏览器「重定向过多」、`curl -L` 报 `maximum redirects`、以及宝塔申请证书报 `Fetching https://域名/.well-known/acme-challenge/xxx: redirect loop detected`。**记住：CF 后面的站点，HTTPS 强制在 CF 面板 → SSL/TLS → Edge Certificates → Always Use HTTPS 开**；源站只保留「非 CF 来源才跳」的兜底。Flexible 模式更是必然踩这个坑（CF↔源站永远是 http）。
- **`redirect loop detected` 是 ACME 报错，根因在跳转不在 DNS/防火墙**。验证 bot 取 `.well-known/acme-challenge/<token>` 时被 301 链困住。先 `curl -s -o /dev/null -D - -H "Host: 域名" -H "CF-Connecting-IP: 1.2.3.4" http://127.0.0.1/` 看带 CF 头时是否还 301（应为 200），再 `curl -L -w "%{num_redirects}"` 走域名确认 0 次跳转。
- **443 可能被别的 vhost 抢答，不是站点坏了**。宝塔同一台机多站时，若目标站的 vhost 里没有 `listen 443 ssl`，443 会由任意一个带 443 的 server 兜底，返回别人的证书（典型：`CN=<别的域名>` 且 `subjectAltName does not match hostname`）。判据：`echo | openssl s_client -connect 127.0.0.1:443 -servername <域名> 2>/dev/null | openssl x509 -noout -subject -dates` —— 看 subject 是不是本站。修法是给本站 vhost 补 `listen 443 ssl; http2 on;` + 自己的证书路径，而不是去动那个兜底站。
- **改完 vhost 用 ACME staging 实测一遍再让用户点按钮**，别只说「应该能签了」：`/root/.acme.sh/acme.sh --issue -d 域名 -d www.域名 --webroot /www/wwwroot/<目录> --staging --force --server letsencrypt`，出证书即证明 `.well-known` 链路打通；随后 `--remove -d 域名 --ecc && rm -rf /root/.acme.sh/<域名>_ecc` 清掉 staging 产物，**不要**拿 staging 证书覆盖线上正式证书。
- **本地文件链路要单独验**：写个探针 `echo probe > /www/wwwroot/<目录>/.well-known/acme-challenge/probe`，分别用源站直连和走 CF 的 https/http 各取一次，三处都 200 才能断定可达。宝塔新版用 lua 读 `well-known/<域名>.conf` 直接返回文件（`set_by_lua_block`），所以目录权限和 nginx reload 都要到位。
- **「灵活 Flexible 模式 + 源站 IP 正确 + 源站 80 全球可达」仍稳定 521** —— 别急着信面板显示的模式。521 可能因为：SSL 模式改动未生效/有缓存、或 CF 里设了 Origin Rules 强制回源 443、或该域名有多个 zone 看错了页。**决定性判据**：看源站 nginx access log 里有没有 CF 回源请求到达（CF 回源 IP 段 `104.x / 162.158.x / 172.6x.x / 173.245.x`）——到达过=回源走通了、是间歇/模式问题；从未到达=CF 根本连的是别的地址/端口。**一劳永逸的消歧**：直接把源站 443 也开起来（装 CF Origin 证书最省事，15 年有效），CF 走 80 通、走 443 也通，521 必然消失。
- **宝塔防火墙是与 ufw 独立的第二层**：`ufw status` 只反映 ufw，宝塔防火墙的规则在 ipset（`IN_BT_*` / `in_bt_user_drop_ipset` / `in_bt_user_accept_ipset`）和 iptables 的 `IN_BT` 链里。查源站端口被拦要 `iptables -L IN_BT_ip -n` + `ipset list` + `cat /www/server/panel/data/ipsetdata` 一起看，单看 ufw 会漏。
- **521 别去查 DNS**——它只在 CF↔源站这一跳失败；先 `ss` 看 443，再 `curl` 带 Host 头直连源站。
- **curl 源站 IP 必须带 `-H "Host: 域名"`**，否则命中宝塔默认 `return 400` 的 server，误判站点损坏。
- **`server: cloudflare` 出现在响应头 = 请求已到 CF 边缘**；错误码是 CF 回源阶段的诊断码，责任在源站不在 DNS。
- **宝塔默认 server 是 `server_name _; return 400;`**，不是站点坏了，是没匹配到 server_name 的正常兜底。
- **certbot webroot 验证走 80**：只要 80 在跑且站点可访问，就能发证书，无需先开 443。
- 发完证书、开完 443 后，若 CF SSL 模式之前为应付故障改成了 Flexible，应提醒用户改回 **Full (Strict)**，让 CF↔源站也加密。
- 反向验证 SSL 模式：`curl -s -o /dev/null -w "%{http_code} %{redirect_url}" http://域名/` —— 走 CF 返回 200（不跳 https）说明不是 Flexible；Flexible 下源站强制 https 会立刻形成循环。
