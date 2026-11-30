---
name: proxy-pool
description: "Use when 需要代理IP/绕过地区限制/代理存活验证. 拉取分钟级代理池并实测存活."
---

# 代理池拉取与存活验证

当任务目标限制访问来源地区（如仅大陆可访问，而本机在境外），或需要切换出口 IP 时，使用本技能。

## 核心工具

`/root/proxy_pool.py` — 基于 `186.241.81.80:60031/get` 的代理池工具。

### 拉取代理
```bash
# 拉取（默认不验证，直接返回）
python3 /root/proxy_pool.py get --proto http --count 5

# 拉取并立即实测存活（分钟级代理强烈建议）
python3 /root/proxy_pool.py get --proto http --count 5 --verify --out /tmp/alive.txt

# 协议可选: http / socks5 / socks4
python3 /root/proxy_pool.py get --proto socks5 --count 5 --verify
```

### 拉取并实测（test 子命令）
```bash
python3 /root/proxy_pool.py test --proto socks5 --count 3
```

## 关键坑（必须遵守）

1. **代理是分钟级时效** —— 拉到手的代理可能几秒/几分钟后就失效。因此：
   - 每次任务使用前，**必须 `--verify` 实测存活**，只用过滤后的活口。
   - 不要复用上一次任务缓存的代理（大概率已死）。
2. **verify 的检测方式**：通过代理访问 `http://api.ipify.org`，对比返回的出口 IP。返回空/非 IP 即判定已死。
3. **api 返回字段**：`proxy`（形如 `socks5://ip:port`）、`exit_ip`、`latency_ms`、`anonymity`（高匿/匿名）、`tls_trusted`。`verified:true` 只是 API 端标记，不可全信，仍要本地实测。
4. **接口参数**：`count`（数量，必传）、`proto`（http/socks5/socks4）、`https`（1=要求支持https）。

## 用代理发起请求

```bash
# http 代理
curl -s -x http://ip:port http://目标

# socks5 代理
curl -s --socks5-hostname ip:port http://目标
```

## SSH 跳板链（自有机器做出口，比免费池可靠得多）

免费池存活率低且 IP 被大量滥用；有已控主机时优先用 **SSH 动态转发做跳板**，
多跳 + 自动故障转移 + 全挂回退直连。完整设计、脚本与踩坑见
`references/ssh-jump-chain.md`（`/root/proxy-fleet.sh` + `~/.proxy-chain/proxy-chain-pc.py`）。

最小验证：改完出口后，**在目标机上看 `ss -tnp | grep :<port>` 的来源 IP**，
不要只看 `/var/log/secure`——自定义 sshd 实例（非系统 sshd）可能根本不写系统 auth 日志。

## 备用来源（不推荐，免费代理存活率极低）

`/root/ip3366.py` — ip3366.net 的逆向脚本。免费代理页抓取存活率约 0%，付费 API 需订单号。仅当 186.241.81.80:60031 接口失效时考虑。
