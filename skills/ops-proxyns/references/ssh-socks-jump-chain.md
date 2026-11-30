# SSH / 全工具走跳板（SOCKS5 出口链）

目标：让目标服务器日志里只出现跳板机 IP，不出现本机真实出口。
适用于 `ssh` / `curl` / `nmap -sT` / 任意能读 `$http_proxy` 或 `ProxyCommand` 的工具。

**这不是 proxy-ns 的替代品** —— proxy-ns 用网络命名空间强制全流量，本方案用 SSH 动态转发。
区别：本方案对**静态/Go 二进制**无效（它们不读 `ProxyCommand`），只对显式支持 SOCKS 的工具有效。
需要全流量强制时仍然用 proxy-ns。

## 架构

```
本机 ──autossh 加密隧道──> 跳板机 ──> 目标
      SOCKS5 127.0.0.1:1080       目标日志记录的是跳板 IP
```

代理**只监听 127.0.0.1**，不开公网端口 —— 否则等于给跳板机加了一个开放代理。

## 建立

```bash
command -v autossh || apt-get install -y autossh netcat-openbsd

# 单跳
autossh -M 0 -N -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes -D 127.0.0.1:1080 <跳板别名>

# 二级跳：本机 → A → B，出口在 B（目标侧看不到 A 的 IP）
autossh -M 0 -N -J <A> -D 127.0.0.1:1080 <B>
```

`-M 0` 关掉 autossh 自己的 echo 端口（防火墙常封 65535，会误判为隧道失败）。
`AUTOSSH_GATETIME=0` 让启动失败也重试，而不是直接退出。

用 systemd `--user` 守护，`Restart=always` + `RestartSec=5`，开机自启。

## 让 ssh 走这条链

```
Host <目标别名>
    ProxyCommand nc -X 5 -x 127.0.0.1:1080 %h %p
```

**`nc` 必须是 netcat-openbsd 或 ncat —— 传统 netcat 没有 `-X`/`-x`。**
症状是 `nc: invalid option -- 'X'` 后接 `Connection closed by UNKNOWN port 65535`，
极易被误读成「目标拒绝连接」，实际是本地 nc 版本不对。三种实现对应写法：

```
nc (openbsd)   nc -X 5 -x 127.0.0.1:1080 %h %p
ncat           ncat --proxy 127.0.0.1:1080 --proxy-type socks5 %h %p
socat          socat - SOCKS4A:127.0.0.1:%h:%p,socksport=1080
```

其他工具：

```bash
curl --socks5-hostname 127.0.0.1:1080 https://目标/
# proxychains 用于不认环境变量的程序
proxychains4 nmap -sT -Pn 目标IP
```

`--socks5-hostname` 让 DNS 也在代理侧解析，防 DNS 泄漏；`--socks5` 是本地解析，会泄漏。

## 验证：唯一可信的证据在目标的 auth 日志里

**`curl ifconfig.me` 只证明本机出口变了，不证明目标侧记录的是新 IP。**
两者是不同的事（中间可能有别的出口、跳板机自己也可能再 NAT）。

登录后在目标机上读自己的登录记录：

```bash
ssh <目标> "grep -a 'Accepted publickey' /var/log/secure | tail -3"
```

期望看到跳板机 IP 而不是本机 IP。实测形态：

```
Oct 28 09:48:40 sshd[...]: Accepted publickey for root from <本机IP>     ← 走代理前
Oct 28 14:37:49 sshd[...]: Accepted publickey for root from <跳板IP>     ← 走代理后
```

CentOS/RHEL 用 `/var/log/secure`，Debian/Ubuntu 用 `/var/log/auth.log`。
`grep` 报「匹配到二进制文件」时加 `-a`（日志里有控制字符）。

## 选跳板的三条原则

1. **跳板与目标不同 ASN / 不同机房**。同网段的两台在被控机互打，等于告诉对方
   「这个网段里还有另一台你们的机器」，比暴露本机 IP 更糟。
2. **不要用业务目标机当跳板**去打它的姊妹机（同站群同 IP 段是常态）。
3. 跳板本身要稳（长期不重启）。临时用得少的机器优先，别押在频繁 panic 的宿主上。

## 溯源面：哪些痕迹能消，哪些消不掉

接入前就该知道，别事后补救。

| 痕迹 | 位置 | 能否消除 |
|---|---|---|
| 登录源 IP | 目标 `/var/log/secure`、`wtmp` | 走代理后**新增的不再是本机 IP**；已写入的改不掉 |
| 公钥指纹 | 同一条 `Accepted publickey` 行 | **消不掉** —— 即使删了 `authorized_keys`，指纹仍在日志里，能关联到同一操作者 |
| 交互命令 | `~/.bash_history` | `ssh host 'cmd'` 非交互执行不写 history；`ssh host` 后交互敲的会写 |
| 我传的脚本文件 | `/tmp/*.sh`、自定义目录 | 可删，但删除动作本身（mtime、大小变化）也是痕迹 |
| systemd unit / 自建 sshd | `/etc/systemd/system/`、`/usr/local/etc/` | 同上 |
| 集中日志 / 云审计 / 流量镜像 | 不在机器上 | **无权改，也改不了** |
| 文件系统残留 | 已删文件的 inode | `shred` 在 SSD/虚拟磁盘上不可靠 |

**结论：日志不要清。** 清日志的行为（`/var/log/secure` 的 mtime 突变、体积骤降、
`last` 输出变空）比日志本身更可疑，而且对端往往另有集中日志，本地清了别处还有。
正确的降痕迹手段是**从一开始就走代理链**，不是事后擦。

汇报「会不会留痕」时按上面这张表逐项给实测输出（`ls -l`、`grep` 结果），
不要凭印象说「有一点」或「没有」——用户问这个就是要一份可核对的清单。
