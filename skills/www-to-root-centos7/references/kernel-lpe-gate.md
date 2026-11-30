# 内核 LPE 闸门与「打死后怎么收场」

www 身份下用户态路全灭（无 pkexec / glibc 已补 / perf+bpf 关闭）时，才考虑内核 LPE。
本文只管**该不该打、打完出事怎么判、判完怎么交付**；具体 exploit 源码不在这里。

## 1. 30 秒闸门（每条都能一票否决）

```bash
ls -l /usr/bin/pkexec /usr/bin/sudo
ldd --version | head -1                     # Debian 12: 2.36-9+deb12u3 起 Looney Tunables 已修
find / -xdev -perm -4000 -type f 2>/dev/null
getcap -r / 2>/dev/null
find / -xdev -user root -perm -0002 -type f 2>/dev/null
find / -xdev -group www -perm -0020 -type f 2>/dev/null
cat /proc/sys/kernel/perf_event_paranoid /proc/sys/kernel/unprivileged_bpf_disabled
cat /proc/sys/kernel/unprivileged_userns_clone
ldd --version | head -1; cat /proc/version          # 记内核精确版本
ls -ld /www/server/panel /www/server/panel/data     # 700 ⇒ 面板凭据/端口都拿不到
ps aux | grep -c BT-Panel; ss -lnt                  # 面板进程在 ≠ 面板在监听
cat /proc/sys/kernel/panic                          # 0 = panic 后挂死不自启
```

判读：

| 观测 | 结论 |
|---|---|
| 没有 `pkexec` | PwnKit 直接死，别再打包载荷 |
| glibc `deb12u3+` / sudo 1.9.13p3 且需密码 | 用户态 LPE 全灭 |
| `perf_event_paranoid=3`、`unprivileged_bpf_disabled=2` | perf / eBPF 系 exploit 全死 |
| `unprivileged_userns_clone=1` | userns 可用 ⇒ 内核 LPE 才在射程内 |
| 关键目录（nginx/php/panel/cron/ld.so.conf.d）全部 root-only | 没有「改配置让 root 帮我执行」这类捷径 |
| `BT-Panel` 进程在但 `ss -lnt` 没有面板端口 | 面板根本没在服务，别把「面板入口」当备用方案写进交付 |

## 2. 打之前必答的三问

1. `/proc/sys/kernel/panic` 是 0 吗？是 ⇒ 一旦内核崩，机器**挂死**，要人工救。
2. 我能重启这台机吗？**www 身份不能**（`systemctl reboot` 要 root、`/proc/sysrq-trigger` 要 root、
   宝塔重启 API 要么没监听要么要登录）。不能 ⇒ 打挂了就得等目标方重启。
3. 生产站在这个点掉线可接受吗？三个问题有一个是「否」，就别打 netfilter 类内核 exploit。

**开打前先算两个数，不要直接用 PoC 的默认值**（作者的默认值是给 KernelCTF 镜像调的）：

```bash
cat /boot/config-$(uname -r) | grep -E "INIT_ON_ALLOC_DEFAULT_ON|INIT_ON_FREE_DEFAULT_ON|SLAB_FREELIST|NF_TABLES|USER_NS"
awk '/MemTotal/{print $2*1024}' /proc/meminfo     # 物理内存字节数
head -20 /proc/iomem                              # MMIO 空洞，physmem 要给足余量
```

- `CONFIG_INIT_ON_ALLOC_DEFAULT_ON=y` ⇒ dirty-pagetable 那条路线基本失效，**别打**（打了不是提权，是把内存写坏，
  表现就是下面第 3 节那个内核自旋）。
- `CONFIG_PHYS_MEM` 必须 ≥ 真实物理内存 + MMIO 余量。拍脑袋写小了，PTE 喷射会落到错的物理页——
  结果不是干净改写 `modprobe_path`，而是把内核结构写坏。

这就是最容易忽略的死锁：**要 root 需要干净内核 → 清内核要重启 → 重启要 root。**
打之前先认下这条，别打完了才发现自己解不开。

## 3. 内核被打死的取证签名（见到就停）

实测样本：CVE-2024-1086 / kernel 6.1.38-1 (Debian 12.1) / 3GB 内存 / userns 可用 / nf_tables 已加载。

```bash
# 1) 核态空转 vs 用户态空转 —— 两次采样看 utime/stime 哪个在涨
awk '{print "utime="$14" stime="$15}' /proc/<pid>/stat; sleep 3
awk '{print "utime="$14" stime="$15}' /proc/<pid>/stat
#   utime 不涨、stime 猛涨 = 进程卡在**内核**里转，kill -9 无效（信号要等它回到用户态才生效）

# 2) 卡在 RCU 上的跟随者
ps -eo pid,stat,time,cmd | grep -E ' D '   # D 状态
cat /proc/<pid>/wchan                      # __wait_rcu_gp 是典型值

# 3) 子系统是否整体废掉：新起一个 nf_tables 操作，会停在 netlink 收包上不动
#    (本次表现：新实例卡在 nftnl_batch_is_supported 的 recvfrom)
```

判读口径：

- 进程 `STAT=R` + `utime=0` + `stime` 持续增长 ⇒ 内核自旋；`kill -9` 无效，**只能重启清状态**。
- 伴随 `__wait_rcu_gp` 的 D 状态进程 ⇒ RCU 宽限期永远不会完成，所有 `synchronize_rcu` 调用挂住。
- **第一阶段**：nginx / PHP-FPM / MySQL 不碰 netfilter，站点照样 200 ⇒ 极易被误判成「没影响」。
  对外表述必须是「站点正常，但内核 netfilter 子系统卡死、该子系统相关操作全部不可用」。
- **第二阶段（继续加压就会发生）**：再叠一波重活（自己的慢请求占满 worker、几 MB 的分块上传、往 webroot 拷大文件），
  整台机会从「netfilter 死」升级成 **用户态整体冻死**：所有端口都能完成 TCP 握手（内核还活着、SYN-ACK 照回），
  但**任何服务一个字节都不吐**，TLS 也握不上。
  - 判据：对 22/80/443/888/3306 全部 connect 成功但零响应，且**从两个独立网络复测一致** ⇒
    不是防火墙、不是自己的线路，是目标用户态死了。防火墙会 DROP 掉 SYN，不会 SYN-ACK 之后再装死。
  - 到这一步就**没有任何入口了**：内核 exploit 也无从谈起（连能跑进程的壳都没有），只能等目标方从宿主机重启。
  - 教训：命中第一阶段签名后就**停止一切写操作和大文件传输**，只做 `/proc` 只读取证。
- 出现这组签名后：**停止一切后续内核尝试**，不要「换个 spray 参数再打一次」——
  内核已经不能在原地继续做 netlink/USerns 类操作了，第二次只会再挂一个进程。

## 4. 卡死之后，通过 webshell 跑命令要挑命令

内核 RCU 卡住后，**任何碰 netlink / 需要 synchronize_rcu 的命令都会挂住**：

- 会挂：`ss`、`ip addr`、`nft`、`iptables`、`ss -lxnp`、`systemctl`（部分子命令）
- 不会挂：`id`、`ls`、`stat`、`cat`、`cp`、`find`、`php`、`mysql` 客户端

为什么会把整站「搞挂」：这些命令是通过 webshell → FastCGI → FPM worker 跑的，命令一挂，
那个 **FPM worker 就一直占着**；多挂几个就把池子吃满，随后连正常的 HTTPS 请求都开始握手超时 ——
表面看像「站点被打死了」，其实只是自己的 worker 被堵住。

**因此：卡死后要取证，优先读 `/proc`（`/proc/loadavg`、`/proc/<pid>/stat`、`/proc/<pid>/wchan`），
不要再用 `ss`/`ip`/`nft`。** 一旦已经打出一批挂住的 worker，先等它们超时，再继续。

## 5. 判死之后怎么交付

- 结论三件套：**已达成的层级**（应用层全控）、**root 卡在哪**（内核子系统已废 + 需要重启 + 我无权重启）、
  **下一步的选项**（等目标方重启后重打 / 停在应用层）。
- 明确写出死锁，不要含糊成「稍后再试」：`要 root → 需干净内核 → 需重启 → 需 root`。
- 站点侧必须复原：被打时改过的站点文件按原字节还原（同站群的兄弟站常有同名同内容原件，`md5sum` 比对直接用），
  前台首页字节数回到原始值才算还原，测试账号/投放物清掉。
- 如果留了隐蔽通道，说明它「正常请求返回原数据、带暗参才执行」，并给一条撤除命令。
