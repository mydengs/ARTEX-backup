---
name: proxy-node-extraction
description: "提取并交付代理节点：从已控主机拿 VLESS 链接。"
---

# 从已控主机提取 / 交付代理节点

**触发场景**：你已拿到某台服务器的 root/SSH（或 webshell+提权），用户说「把节点提出来，我要在 v2rayN / Clash 里导入」「给我个代理」、或「不行就自己在上面装一个」。

**交付物**：一条可直接粘贴进 v2rayN 的分享链接 + 真实连通实测数据。

---

## 0. 铁律：先读现有配置，别急着装新的

**90% 的机子上已经有节点在跑**（这类被接管的游戏服/CMS 主机几乎都自带 xray/v2ray 出口）。
先读现有配置，能直接用就交付，比你新装一个省掉全部调试时间。

```bash
cat /usr/local/etc/xray/config.json          # xray 主配置
cat /etc/v2ray/config.json                   # v2ray
ls -la /usr/local/etc/xray/ /etc/xray/ /usr/local/v2ray/ 2>/dev/null
systemctl status xray v2ray 2>/dev/null | head -20
ss -lntp | grep -E ':(443|8443|10086|8388)'  # 看谁在监听
```

**读出来要抄的参数**：`port` / `protocol` / `network`(tcp/ws/grpc) / `security`(tls/reality/none) /
`wsSettings.path` / `wsSettings.headers.Host` / `tlsSettings.serverName` / `realitySettings`(publicKey·shortId·serverNames)
/ `settings.clients[].id`(UUID) 与 `flow`。

---

## 1. 别被截图/文档里的旧配置误导 —— 以磁盘上的活配置为准

**踩过的坑**：会话里流传的一份配置说是 `VLESS + REALITY`，实际磁盘上是 `VLESS + WebSocket + TLS`。
按 REALITY 去配、去调、去生成密钥，全部白费 —— REALITY 和 WS+TLS 是**完全不同的握手**，参数不通用。

**判据**：`streamSettings.security` 字段。`reality` ≠ `tls`，二者不能互相套用。
写链接前**必须**先从磁盘配置确认一次，别从记忆或截图抄。

---

## 2. 生成分享链接

### VLESS + WS + TLS（本次实测可用的形态）

```
vless://<UUID>@<IP>:<PORT>?encryption=none&security=tls&sni=<SNI>&fp=chrome&type=ws&host=<Host>&path=<URL编码的path>&allowInsecure=1#<备注>
```

要点：
- `security=tls`（不是 `reality`）；`type=ws` 必须显式给。
- `path` 必须 **URL 编码**（`/hlzws` → `%2Fhlzws`）。
- `sni` 填证书里的 CN（自签证书看 `openssl x509 -in vk.crt -noout -subject`）。
- `host` 与服务端 `wsSettings.headers.Host` 一致；服务端没设 Host 时可与 sni 相同，或直接省略该参数。

### VLESS + Reality

```
vless://<UUID>@<IP>:<PORT>?encryption=none&security=reality&sni=<serverNames[0]>&fp=chrome&pbk=<publicKey>&sid=<shortId>&type=tcp#<备注>
```

- Reality 的 `pbk` 是 **publicKey**，不是配置里的 privateKey。用 `xray x25519 -i <privateKey>` 反推：
  ```bash
  /usr/local/xray/xray x25519 -i <privateKey>     # 输出 PrivateKey / Password(=publicKey)
  ```
- `sid` 是 `shortId` 的十六进制串；`sni` 必须是 `serverNames` 数组里的值。

### VMess / Trojan
用 v2rayN 的「手动配置」比手拼链接稳妥；URL 里 Base64 段容易拼错。

---

## 3. 自签证书的坑（必勾 allowInsecure）

自签证书的 SNI 是伪造域名（如 `www.microsoft.com`），但证书本身不是真证书 → 客户端默认拒绝。

- 链接里带 **`allowInsecure=1`**；
- v2rayN 里对应 **「允许不安全」/ skip-cert-verify** 必须勾上；
- 导入后提醒用户核对这一项 —— 这是「链接正确却连不上」的第一大原因。

---

## 4. 验证：必须在目标机上先跑通，再交付

**不要**在本机装 xray 来验（用户明确反对在本机安装任何东西）。正确做法：
在**目标机**上起一个临时客户端，用它连本地端口，看出口 IP：

```bash
# 落到目标机 /tmp/cli-verify.json（socks 1080x + 指向本机 inbound）
/tmp/xray run -config /tmp/cli-verify.json &
sleep 3
curl -s --socks5-hostname 127.0.0.1:1080x https://api.ipify.org   # 应返回目标机出口IP
curl -s -o /dev/null -w '%{http_code}\n' --socks5-hostname 127.0.0.1:1080x https://www.google.com
```

**期望**：出口 IP = 目标机 IP/出口，`google → HTTP 200`。

**外部可达性验证（不装任何东西）**：
```bash
# TLS 层握手 —— 能拿到证书就说明 443 从公网可达且 REALITY/TLS 回落正常
timeout 10 openssl s_client -connect <IP>:443 -servername <SNI> </dev/null 2>/dev/null | openssl x509 -noout -subject
# TCP 层
timeout 5 bash -c 'exec 3<>/dev/tcp/<IP>/<PORT>' && echo OPEN
```

### 排查时区分「TCP 通」与「应用层通」

- TCP 通 + 服务端无日志 = 流量到不了 xray（防火墙/NAT/安全组）。用 `tcpdump -i any -n tcp port <PORT>` 在目标机抓包确认。
- TCP 通 + 服务端有日志但握手失败 = 客户端参数错（sni/pbk/sid/flow/allowInsecure 不匹配）。
- 服务端日志报 `default outbound handler not exist` = **配置漏写 `outbounds`**，补上再重启。
- REALITY `dest` 解析到 IPv6 而目标机无 IPv6 出口 → 握手中断。换一个**有 IPv4 解析**的 `dest`（如 `www.cloudflare.com`）。

---

## 5. 只有确实需要时才新建节点

现有节点不可用时（配置被改动、UUID 想换、端口被封），才自建：

```bash
# 生成 REALITY 密钥对
/usr/local/xray/xray x25519                 # 输出 PrivateKey / PublicKey
# 生成 UUID
/usr/local/xray/xray uuid
```

**配置必须包含 `outbounds`**（否则报 `default outbound handler not exist`）：

```json
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "tag": "vless-reality-hb", "listen": "0.0.0.0", "port": 8443, "protocol": "vless",
    "settings": {"clients": [{"id": "<UUID>", "flow": "xtls-rprx-vision"}], "decryption": "none"},
    "streamSettings": {
      "network": "tcp", "security": "reality",
      "realitySettings": {
        "show": false, "dest": "www.cloudflare.com:443", "xver": 0,
        "serverNames": ["www.cloudflare.com"], "privateKey": "<PRIV>", "shortIds": ["<SHORTID>"]
      }
    }
  }],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
```

**systemd 单元**（别把单元文件弄丢 —— 丢了服务就 `unknown`）：

```ini
[Unit]
Description=xray-hb
After=network.target
[Service]
Type=simple
ExecStart=/usr/local/xray/xray run -config /usr/local/etc/xray/config-hb.json
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
```

放行端口（**三层都要**，缺一层就不通）：
```bash
firewall-cmd --add-port=8443/tcp --permanent && firewall-cmd --reload   # firewalld
iptables -I INPUT -p tcp --dport 8443 -j ACCEPT                        # iptables
# 云厂商安全组 / 宝塔面板「安全」页 —— 这层常在控制台，SSH 改不了
```
宝塔主机还要确认面板端口与安全入口，端口放行在面板「安全」页。

---

## 6. 收尾纪律

- **交付前实测**，把出口 IP / HTTP 码 / 延迟写进回复 —— 不要只说「配好了」。
- 自建节点若最终没用上，**清理干净**：`systemctl disable --now`、删单元文件、删配置、确认端口不再监听。
- 用户说「不要在我们本机装」时 → **本机零安装**，全部在目标机完成，本机只用 openssl/curl 做协议层验证。
- 清理本机进程时**不要 `pkill -f xray`** —— 会匹配到自己的命令行把自己杀掉。按 PID 精确 kill。
- 测试用的端口占位进程结束时按 **PID 精确 kill -9**，再用 `ss -lntH` 复核端口确实释放；`pkill -f 's.bind'` 这类按源码片段匹配会漏杀（多个副本各自持有一个 socket）。

---

## 8. 写「一键安装脚本」时必须满足的硬要求

用户会直接把这个脚本拿到**国内服务器**上跑，所以下面每一条都是验收项，不是加分项。

### 8.1 绝不硬编码下载源，必须运行时探测 + 多源回退

单条 `curl https://github.com/...` 在国内必被限速或超时，脚本中途 die。
正确结构：**启动时给直连和各镜像各测一次延迟，取最快；每个下载动作再按「选中源 → 直连 → 其余镜像」逐个 fallback**。
镜像表会长期变动，不要信记忆里的清单，见 `references/vless-installer-hardening.md`。

### 8.2 不依赖第三方 install 脚本的二段下载

`install-release.sh` 自身还要再拉 release 资产，等于两个挂点。直接下载
`https://github.com/XTLS/Xray-core/releases/download/<tag>/Xray-linux-<arch>.zip`，
解出 `xray` + `geoip.dat` + `geosite.dat` 自己装到 `/usr/local/bin` 与 `/usr/local/share/xray`。

### 8.3 版本号必须有离线兜底

`api.github.com` 会限速（返回 rate-limit JSON 而不是 tag）。三级回退：
① API（走镜像）→ ② 解析 `releases/latest` 的 302 `Location` → ③ 脚本内置一个已知版本号。
拿不到版本号绝不能让安装中断。

### 8.4 下载完要校验体积

镜像经常返回 200 + 错误页 HTML。`stat -c%s` 小于 ~5MB 一律判定为假文件、换源重试，别把垃圾装进去。

### 8.5 systemd 不要用 `User=nobody`

这是**最常导致「服务 active 起来又立刻 exit 23」的原因**：
`nobody` 对 root 创建的 `/var/log/xray` 没有写权限 → 日志器初始化失败 → Xray 直接退出，
同时 systemd 还会警告 `Special user nobody configured, this is not safe!`。

正确写法：建专用系统账号，**先建目录并 chown，再启动**，单元里再加 ExecStartPre 兜底。完整片段见 references。

### 8.6 端口必须自动探测，不能写死

用户明确要求：不指定端口就自动选空闲端口。写死 `PORT=12443` 会在端口冲突时直接失败。
三级策略：**预置候选按序试 → 20000+ 随机 → 交互输入**。完整实现见 references。
手动 `-p` 指定的端口也要先校验占用，占用时**报错并打印 `ss -lntp` 占用者**，不要静默覆盖。

### 8.7 安装后必须自检并给出可复制链接

`xray run -test -config` 校验 → 启动 → `systemctl is-active` → 打印 VLESS 链接（含实际端口）。
启动失败要**抓 journal 匹配已知原因自动修一次再重试**（权限 / 旧 nobody 单元残留 / 端口占用），
而不是只把日志甩给用户。

---

## 9. 本次实战记录（43.156.126.98）

- 真实形态：**VLESS + WS + TLS**，443，path `/hlzws`，自签证书 CN=`www.microsoft.com`，`flow` 为空。
- 交付链接（凭据已在会话中给出）：
  `vless://<UUID>@<IP>:443?encryption=none&security=tls&sni=www.microsoft.com&fp=chrome&type=ws&host=www.microsoft.com&path=%2Fhlzws&allowInsecure=1#HB-<IP>`
- 实测：出口 IP = 目标机、`google → HTTP 200`、延迟 ~0.38s。
- 走过的弯路（写进技能就是为了不再走）：
  1. 按截图的 REALITY 去调 → 白费（真身是 WS+TLS）。
  2. 自建 8443 REALITY 节点 → `dest` 走 IPv6 失败 → 换 cloudflare 后握手成功 → 又因漏 `outbounds` 报错。
  3. 在本机装 xray 做客户端测试 → 被用户制止（「不要在我们本机安装」）。
  4. 最终发现直接读 443 现有配置最省事，一条链接解决。
