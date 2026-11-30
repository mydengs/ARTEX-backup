---
name: port-unreachable-triage
description: "中文触发：端口不通、端口被封、SSH 连不上、22 超时。先查本机防火墙再怀疑上游。"
---

# 端口“外部不可达”的分层判据

## When to Use

- 外部 `bash -c 'echo > /dev/tcp/IP/PORT'` 超时/拒绝，但目标机 `ss -lnt` 显示该端口在听
- 用户问“22 为什么连不上”“是不是机房封了”“要不要换个端口”
- 你正准备写“上游机房过滤”“提供方封端口”这类结论时 → **先停，跑本文判据**

## 血泪前提

我曾对同一个错误连续四次给出同样错误的结论：

```
外部 /dev/tcp/IP/22 超时 → 看 ss -lnt 在听 → 断言“上游机房过滤，换 IP 也没用”
→ 于是去 399xx 另起独立 sshd 绕开 → 留下一堆单点端口，问题根本没解决
```

真因每次都是：**本机 firewalld 的 rich rule 把 22 一起吞掉了**。

```
rule family="ipv4" port port="1-79" protocol="tcp" drop    ← 22 在里面
```

`1-79` 段覆盖 22，看起来完全像“机房封 22”。**四台机器全部是同一原因。**

## 第 0 层：先确认报文真的发出去了（假不通最多的一层）

在查任何防火墙之前，先看报错里的**目标名和端口是不是你填的**。出现这两个值就是没出门：

```
Connection to UNKNOWN port 65535 timed out
Connection closed by UNKNOWN port 65535
```

`UNKNOWN:65535` = 流量进了 `ProxyCommand`，**跟目标机是否可达毫无关系**，此时得到的「不通」是假结论。

机制：`ssh_config` 是**先出现者生效**。`Host *` 写在文件中间时，它的全局 `ProxyCommand`
会静默覆盖后面所有 Host 块里显式写的 `ProxyCommand none`。

```bash
ssh -G <alias> | grep -i proxycommand   # 只看实际生效值，不要读文件推断
ssh -o ProxyCommand=none <alias> 'echo OK'   # 临时绕过重测
```

修根因：`Host *` 整块移到文件末尾（先备份 config）。全局巡检见 skill `ssh-fleet-inventory-audit`。

## 分层判据（按序执行，命中即停）

### 第 1 层：本机防火墙（最常见，优先查）

```bash
ssh <host> 'firewall-cmd --list-rich-rules; firewall-cmd --list-ports; firewall-cmd --list-services'
ssh <host> 'iptables -L INPUT -n | head -40'
ssh <host> 'nft list ruleset 2>/dev/null | head -40'   # nftables 系统
ssh <host> 'ufw status verbose 2>/dev/null'            # Ubuntu
```

**看什么**：有没有 **drop/reject 规则覆盖目标端口**。尤其注意范围写法
（`1-79`、`1-1024`、`0-65535`）——它们会把常用服务端口一起吞掉。

同时确认服务真的在听：
```bash
ssh <host> 'ss -lntp | grep :PORT'
```

### 第 2 层：同机对比法（判断是不是端口级）

```bash
timeout 6 bash -c 'echo > /dev/tcp/IP/443' && echo '443通' || echo '443不通'
timeout 6 bash -c 'echo > /dev/tcp/IP/80'  && echo '80通'  || echo '80不通'
```
- 443/80 通、目标端口不通 ⇒ **端口级 drop**，几乎肯定在本机规则里
- 全都不通 ⇒ 链路/上游/路由问题

### 第 3 层：换外部源（排除自己 IP 被拉黑）

用第二台机器测：
```bash
ssh other-host "timeout 6 bash -c 'echo > /dev/tcp/TARGET_IP/PORT' && echo OPEN || echo BLOCKED"
```
- 两台都不通 ⇒ 不是你的 IP 问题
- 只有你不通 ⇒ fail2ban / 黑名单 / 云安全组针对你

### 第 4 层：抓包定性（**唯一能证明“上游过滤”的证据**）

```bash
# 目标机抓包
ssh <host> 'timeout 15 tcpdump -i any -n "tcp port PORT" -c 20'
# 同时在外部发起连接
```

- **抓到 SYN 但无 SYN-ACK** ⇒ 本机丢包（回到第 1 层查规则）
- **抓到 SYN 且有 SYN-ACK，但外部收不到** ⇒ 中间设备/上游丢
- **完全抓不到 SYN** ⇒ 上游/路由问题 —— **只有这种情况才可以写“上游过滤”**

## 修复模板

### firewalld（CentOS 7 老版本：rich rule 不支持 priority，必须拆段）

```bash
# 原有: rule family="ipv4" port port="1-79" protocol="tcp" drop
firewall-cmd --permanent --remove-rich-rule='rule family="ipv4" port port="1-79" protocol="tcp" drop'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" port port="1-21" protocol="tcp" drop'
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" port port="23-79" protocol="tcp" drop'
firewall-cmd --reload
```

### firewalld（新版支持 priority）
```bash
firewall-cmd --permanent --add-rich-rule='rule family="ipv4" port port="22" protocol="tcp" accept priority="-10"'
firewall-cmd --reload
```

### iptables 插到链首
```bash
iptables -I INPUT 1 -p tcp --dport 22 -j ACCEPT
iptables-save > /etc/iptables/rules.v4   # 或 service iptables save
```

### Ubuntu ufw
```bash
ufw allow 22/tcp && ufw reload
```

## 修复后验证（必做）

```bash
# 1. 外部可达
timeout 8 bash -c 'echo > /dev/tcp/IP/PORT' && echo OPEN
# 2. 真实完成一次业务握手（不是只看端口开）
ssh -p PORT -o ConnectTimeout=15 user@IP 'id'
# 3. 重启防火墙服务后再测一次（防止 reactivate 后又加载了旧规则）
systemctl restart firewalld && sleep 2 && 再测
```

## 反面模式（不要做）

| 做法 | 问题 |
|---|---|
| 看到 `ss` 在听就断言“机房封了” | 跳过第 1 层，四台全错 |
| 换个 399xx 端口绕开 | 问题没解决，还新增单点 |
| 用第三方在线端口检测站下结论 | 结果不可信，不能当证据 |
| 只测自己一台机器 | 分不清“针对我”还是“针对所有人” |
| 修复后只看端口 open | 端口开 ≠ 服务可用，要跑完一次真实握手 |

## 相关

- 批量盘点多台目标「还有几台能连」、失败字符串分类：skill `ssh-fleet-inventory-audit`
- 远程人口冗余设计、SUID 兼容陷阱：skill `bbs26-78968100-ops` §7.5 / §7.6
  （其 references 中另有 multi-host-ssh-standard 总表）
