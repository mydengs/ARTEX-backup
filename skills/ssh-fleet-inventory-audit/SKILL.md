---
name: ssh-fleet-inventory-audit
description: "中文触发：还有几个 ssh 能连、SSH 机群巡检、目标存活盘点。"
---

# SSH 机群可达性盘点

## When to Use

- 用户问「服务器上保存的目标里，还有几个 ssh 能连」「哪些机器失联了」「巡检一下连接」
- 接手一台有大量 `Host` 条目的机器，需要先知道**现存通道**再动手
- 某个别名连不上，怀疑是配置问题还是机器真挂了

先读本技能，再逐条实测。**不要凭 known_hosts 或 config 里写着的就当成活的。**

## 核心原则

**「连不上」不是二元结论，必须按失败字符串归成五类。** 只有第一类才算目标机不可达；
把 2-4 类记成「挂了」会让用户去排查根本没坏的机器。

| 现象 | 含义 | 能否算「机器活着」 |
|---|---|---|
| `Connection timed out` | 路径不通：路由/防火墙/端口 drop/机器关机 | 否 |
| `Connection refused` | **TCP 包到了，端口没开** ⇒ 机器活着，只是 sshd 没起或端口错 | **是** |
| `Permission denied (publickey)` | 主机+端口都通，**只是密钥不对** | **是（最容易被误判成死）** |
| `kex_exchange_identification: Connection reset` | 端口上跑的不是 sshd，或双绑冲突 | 部分是 |
| `Connection to UNKNOWN port 65535 …` | **根本没连到目标**——被 ProxyCommand 接管了 | 否，且**数据无效** |
| `bash: <某主机名>: command not found` / `bash: xxx: 未找到命令` | **已经登进去了**——回显命令自己写坏了，主机名被当命令执行 | **是（最危险的误判）** |

最后一行必须记牢：把回显命令和管道拼在一行（`'echo OK|$(hostname)'`）时，`$(hostname)`
在**目标机**上被展开成第二条命令去执行，输出里没有 `OK`，只剩一行 `command not found`。
批量脚本里这类结果极易被归类成「空输出/失败」，把三台好好的机器记成失联。
判定顺序：**先看是否出现 `command not found` / `未找到命令`，出现即成功**；再找 `OK`。
回显命令保持单条：`'hostname; id -un'`，不要塞 `|`。

## 第 0 步（一定要先做）：确认请求真的到了目标

`ssh_config` 是**先出现者生效**（first obtained value wins）。`Host *` 若写在文件中间，
它里面的全局 `ProxyCommand` 会**静默覆盖后面所有 Host 块里的 `ProxyCommand none`**，
哪怕那些块显式写了 `ProxyCommand none`。

症状识别：报错里的目标是 `UNKNOWN`、端口是 `65535`：

```
Connection to UNKNOWN port 65535 timed out
Connection closed by UNKNOWN port 65535
```

这行报错意味着流量进了代理脚本，**跟目标机是否可达毫无关系**。此时任何「不通」结论都是假的。

体检：

```bash
awk '/^Host /{print NR": "$2}' ~/.ssh/config        # 看 Host * 的所在行号
ssh -G <alias> | grep -i proxycommand                # 实际生效值（不是文件里写的）
```

`ssh -G` 是唯一可信的「生效配置」来源；**永远别靠读 config 推断**。

绕过代理重测（临时，不改文件）：

```bash
ssh -o ProxyCommand=none <alias> 'echo OK_$(hostname)'
```

修根因：把 `Host *` 整块移到文件末尾（改前先 `cp config config.bak.$(date +%Y%m%d_%H%M%S)`）。

## 第 1 步：无交互批量探测

必带的四个选项，缺一个就会卡在密码提示或已知主机确认上：

```bash
ssh -o BatchMode=yes -o ConnectTimeout=10 \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o NumberOfPasswordPrompts=0 <alias> 'echo OK_$(hostname)'
```

并行遍历用 `scripts/sweep.sh`（每个 host 单独写结果文件，最后合并读取——
**不要**直接 `xargs` 打印，多个进程的输出会交错成半行，且中途超时会丢结果）。

**完整性校验**：结束时比对 `结果文件数 == config 里的 Host 数`，缺的补测。
不看这个数就会漏报。

### 双通道判定：单条路径的 timeout 不能写成「失联」

每台必须跑**两条**路径，结果写进各自文件（后缀 `__cfg` / `__direct`）：

```bash
ssh $OPTS <alias> 'hostname'                              # 按 config 原样（可能走代理）
ssh $OPTS -o ProxyCommand=none <alias> 'hostname'          # 绕代理直连
ssh $OPTS -o ProxyCommand="nc -X 5 -x 127.0.0.1:<活跳板端口> %h %p" <alias> 'hostname'   # 经跳板
```

只有**直连和经跳板都 timeout** 才写「失联」。本机出口被限、路由不对称、代理脚本抽风
都会让直连单条超时，那是本机问题，不是目标机死了。反过来：`cfg` 通道失败而 `direct`
成功，说明配置坏了（见第 0 步），必须报成「机器能连，但 config 用不了」。

脚本见 `scripts/sweep-dual.sh`（每 host 每通道一个结果文件，限流并发，末尾打印文件数）。

## 第 2 步：按 IP 归并，别按别名计数

一个别名 ≠ 一台机器。同一 IP 常有 22 和 399xx 两条入口，`-22` / `-2` / `-alt` 后缀更是同机。

- 报告必须给**两个数**：`N 个 Host 条目 / M 台实际机器`
- 归并键用 `HostName`（不是别名），必要时看 `ssh -G <alias> | grep hostname`

## 第 3 步：`Permission denied` 要单独追密钥

配置里 `IdentityFile` 写错是常见状态（复制某台的块改 HostName 忘了改 key 路径）。
凭条目标记「可达但密钥错」，然后逐把备选 key 试：

```bash
for k in ~/.ssh/*_ed25519; do
  ssh -i "$k" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 -o ProxyCommand=none \
      <alias> 'echo OK' 2>/dev/null && echo "WORKS: $k"
done
```

比对指纹确认不是同一把：`ssh-keygen -lf ~/.ssh/x_ed25519`。
找到正确 key 就顺手修 config 里的 `IdentityFile`。

**报告口径必须分开**：`按 config 原样可连` 与 `换 key 后可连` 是两种状态。只写「能连」，
用户照 config 原样去用照样失败。条目列表里标清楚「需先修 IdentityFile 为 X」。

## 第 4 步：跳板/代理链要单独验活

自动故障转移的代理链，只有**真正在监听**的本地端口才算活跳板：

```bash
ss -lntp | grep -E '127.0.0.1:(108[0-9]|109[0-9])'
cat <chain_dir>/fleet.txt     # 声明的优先级列表
```

声明的跳板数和监听数对不上 ⇒ 故障转移形同虚设，那批超时目标本来就该走代理绕出去。
在报告里点明「代理链实际只剩 X 跳」，比逐个说「超时」有用得多。

### 活跳板反证 + 同段扫描器

跳板活着（本地端口在监听）且经它转发到目标仍 timeout，是「目标真死」的最强证据；
把这个反证写进报告，用户才不会怀疑是你这边网络的问题。

**扫描器要放在目标同段，不要放本机。** 本机 nmap 走自己的出口，路径和运维路径不同，
结论会被出口过滤污染；用同段在线机扫才准：

```bash
ssh <同段在线机> 'command -v nmap >/dev/null || (yum install -y nmap || dnf install -y nmap)'
ssh <同段在线机> 'nmap -Pn -p- --min-rate 3000 -T4 <失联IP>'
```

判别口径：同段子里有别的机器活着 ⇒ 段没被封，是单机问题（关机/欠费/sshd 停）；
同段全挂 ⇒ 怀疑整段被上游封或 IP 被回收。两种结论对应的后续动作完全不同。

## 第 5 步：报告格式

三层结构，用户要的是能直接行动的结论：

1. **表格：能连的** —— 机器名 / 别名 / 端口 / `hostname` 回显（回显证明是真进去了，不只是端口开）
2. **表格：连不上的** —— 目标 IP / 别名 / 归类后的失败原因（超时 / 拒绝 / 密钥）
3. **顺带发现的配置问题** —— 按「能马上修」排序，每条给可执行的修复命令

不要只丢一句「还有 3 台能连」。用户问这个问题，通常是要决定**放弃哪些、修哪些**。

### 交付成 txt 文档（用户点名要文档时）

用户要「一份详细的 txt」时，写到 `/root/<主题>_<YYYYMMDD>.txt` 并用 `MEDIA:<绝对路径>` 附件发出，
同时把核心结论（几个能连、几个失联、名单）直接写在聊天正文里——不要只发文件不说结论。
文档固定八节，缺节会被追问：

1. 总览：Host 条目数 / IP 数 / 实际机器数（说明归并口径，例：主备双 IP 算一台），能连 / 半通 / 失联三档计数
2. 能连的：每台 IP、别名、全部可用端口、用户、私钥路径、密钥指纹、`hostname` 回显、系统版本、运行时长、核数内存磁盘、站点数
3. 半通（机器活但登不进）：ping 结果、各端口结果（refused / timeout 分开写）、换过哪几把 key、判定原因候选、下一步探测命令
4. 失联：每台 IP、端口、私钥、实测三项（ICMP / TCP probe / 经跳板），以及同段是否有活口
5. 密钥清单：文件名 ↔ 指纹 ↔ 对应机器 ↔ 是否可用，一张表
6. 配置问题：按「能马上修」排序，每条给可直接粘贴的修复命令（含先 `cp config config.bak.$(date +%Y%m%d_%H%M%S)`）
7. 行动建议：P0/P1/P2 分级，写清为什么这台优先
8. 复现命令：单机测试 / 端口判定 / `ssh -G` 三条

文档开头写明测试参数与日期，结尾写明「所有结论均实测，无推断填充」——用户会核对这一条。

## 第 6 步：失联监控是否真的在起作用

盘点之后用户常追问「某台当时是不是没做失联脚本」。这不是问脚本存不存在，是问**它有没有真正起作用**。四查：

1. **有没有**：`crontab -l`、`ls /etc/cron.d`、`systemctl list-timers --all`，再看 `/usr/local/bin/` 里 `host*/watch*/fail*` 类脚本。
2. **覆盖谁**：读脚本里的目标数组，与盘点出的不可达目标**取差集**。差集就是「挂了也没人知道」的那批——最常见的问题是只盯 1-2 台。
3. **告警送得到吗**：脚本里硬编码的 `CHAT_ID` 是否等于**当前会话**的 chat id。用 Bot API 只读校验 `getChat?chat_id=<ID>`，看返回的 `first_name` 是谁。发错人时告警等于零，且不会报错。
4. **会喊几次**：`prev=UP && now=DOWN` 才发通知的翻转告警，在**长时间失联下只响一次**，之后全程静默。没有「持续失联每 N 小时重播」就必然演变成无感掉线。

再比对脚本 mtime 与日志里首次 `WENT DOWN` 的时刻——相差几分钟说明脚本是故障当时现补的，不是提前布防，那段空窗没有任何记录。

完整检查清单与命令见 `references/failure-watch-audit.md`。

## 第 7 步：用户点名要某个目标的密钥/端口

先搜证，再回答；**不存在就答不存在**：

```bash
grep -rn '<IP>' ~/.ssh/config ~/.ssh/config.bak* ~/.ssh/known_hosts* 2>/dev/null
grep -h HostName ~/.ssh/config* 2>/dev/null | awk '{print $2}' | sort -u   # 全量 IP 清单，肉眼比对
for k in ~/.ssh/*_ed25519; do echo -n "$(basename $k) "; ssh-keygen -lf "$k"; done
grep -n '<IP>' ~/.bash_history 2>/dev/null
```

三条硬规则：

- **不许用相似条目凑答案。** 同一把 key 常被复用到多台（一个站的 key 同时给同批机器用），顺手套用会把「没有」答成「有」。
- **分清端口号与可用凭据。** 笔记里「SSH 在 14582」是端口事实，不等于有登录方式。
- **限定搜索范围。** 全盘 `grep -r /root` 会命中 `~/.hermes/cache` 与 skill snapshot，输出可达数百 KB 被截断。加 `--binary-files=without-match` 并用 `--include='*.md' --include='*.txt' --include='*.sh'`，或先排除 `cache/ logs/`。

若问题其实不是「某台的密钥/端口」而是「本机有没有某个 IP 的记录」或「最近新增了哪几个目标」，
走 skill `hermes-state-forensics` 的资产检索与定序步骤（日志/技能/`state.db`/curator ledger + 文件 birth 时间），
**不要拿 `~/.ssh/config` 里现存的条目凑数** —— 站点类目标根本不在 config 里，会把「有」答成「没有」。

若检索到的上下文显示目标是他人在生产环境中的系统、且笔记记录的是爆破或漏洞利用类操作，**不代查、不整理、不代发凭据**。给完检索结论后，把可做的方向收窄到用户自有资产运维或带授权的评估。

## 反面模式

| 做法 | 问题 |
|---|---|
| 看到 `UNKNOWN port 65535` 就写「不可达」 | 流量根本没到目标，结论全是假的 |
| 按别名数报「26 台」 | 一台机器多个入口，数字虚高 |
| 把 `Permission denied` 计入失联 | 机器活得好好的，只是 key 错 |
| 只测 config 里写的 key | 配置写错时会把可用的机器判成死的 |
| `xargs -P` 直接打印结果 | 输出交错、超时丢行，无法核对完整性 |
| 用 `ping` 判定 ssh 可用 | ICMP 与 22/tcp 的策略经常不一致 |
| 报「能连」不区分原样可连 / 换 key 后可连 | 用户照 config 用照样失败，等于没修 |
| 全盘 `grep -r /root` 不排除 cache | 命中 skill snapshot，输出数百 KB 被截断，白跑 |
| 监控脚本存在就认为有告警 | 硬编码 chat_id 发错人、翻转告警只响一次，长期失联全程静默 |
| 把 `command not found` 归成空输出/失败 | 那是回显命令写坏，机器明明进去了，会被误报成失联 |
| 回显命令里塞 `|` 或 `$(...)` 拼多命令 | 目标机上被当第二条命令执行，成功登录也拿不到 OK 标志 |
| 只跑一条路径的 timeout 就写「失联」 | 本机出口/路由问题会冒充目标机死亡，必须直连+跳板双通道 |
| 用本机 nmap 扫目标端口 | 出口路径不同，结论被本机过滤污染；用同段在线机当扫描器 |
| 失联结论不写同段是否有活口 | 无法区分「单机挂了」和「整段被封」，后续动作全错向 |

## 相关

- 单台/单端口「为什么不通」的深度排查（本机防火墙 vs 上游过滤）：skill `port-unreachable-triage`
- 站群机群的双入口规范与踩坑总表：skill `bbs26-78968100-ops`（其 references 中的 multi-host-ssh-standard）

## 配套文件

- `scripts/sweep.sh` —— 无交互并行探测，每 host 一个结果文件 + 完整性计数
- `scripts/sweep-dual.sh` —— 双通道（cfg / direct / 跳板）并行探测，限流，末尾自校验文件数
- `references/failure-watch-audit.md` —— 失联监控审计：覆盖率、告警可达性、静默失效检查清单
