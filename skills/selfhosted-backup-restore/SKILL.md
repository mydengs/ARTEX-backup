---
name: selfhosted-backup-restore
description: "Use when backing up or restoring a self-hosted project."
---

# 自托管项目的备份与可恢复性验证

适用：用户说「把某个端口的项目打包备份一下」「清理旧备份」——本机跑着多个
自托管项目（Docker Compose 的、systemd 目录型的），每个的备份内容和验证方式都不同。

**核心原则：备份的产出不是一个 tar，而是「一份被证明能恢复的归档 + 恢复步骤」。**
只打包不验证等于没有备份 —— 真正需要它的时候才发现缺东西。

## 第 1 步：先定位目标，端口号不认口述

用户口述的端口号**经常多一位或少一位**，也可能把两个项目的端口记混。
永远不要按口述的端口去建目录、写脚本。

```bash
ss -ltnp                                   # 监听事实：谁在、谁不在
systemctl list-units --all --type=service,timer | grep -iE "<关键词>"
docker ps --format '{{.Names}}\t{{.Ports}}'  # docker 项目的端口映射
systemctl cat <unit>.service                # ExecStart / WorkingDirectory / Description
```

**判定以监听事实为准。** 全系统 grep 数字只作辅助：无关依赖的内嵌数据里
也会出现同样的数字串（实测某个 Go 模块的词表文件里就有那个「端口号」），
照着 grep 命中去找项目会找错方向。

定位完成后，向用户**报出真实端口 + 工作目录 + 单元名**三者，再开始备。

本机的项目清单与各自的备份内容见 `references/server-project-inventory.md`
（清单会过期，每次先按上面的命令重新实查）。

## 耦合的项目必须识别成一组，打成一个包

用户说「这个项目是和另一个配合使用的」时，**先证实耦合，再定打包范围**。
耦合项目分开备份，恢复后会出现「服务都在跑、但登录掉线 / 控制台功能失效」这类**不报错**的故障。

证实耦合看三处，任一命中就是强耦合：

```bash
# 1) 跨项目写死的路径 / 端口 / 服务名
grep -rnE "/opt/<另一个项目>|:[0-9]{5}|restart .*<另一个服务名>" <项目A>/*.py <项目A>/*.sh | head
# 2) 同步/桥接脚本的 docstring —— 通常直接写明共享了什么、为什么必须成对
head -30 <项目A>/sync_*.py
# 3) 甲方是否会重启乙方
grep -rn "systemctl restart" <项目A>/ | head
```

实测的耦合形态：两项目共享**同一套会轮换的凭据**（谁刷新，另一个的旧 token 立刻作废），
桥接脚本双向同步，且每日任务跑完会 `systemctl restart` 另一个服务。
→ 打成一个包、同机恢复，且恢复脚本末尾要**主动跑一次同步命令验证链路通了**，
而不是只看「两个服务都 active」。

### 探测别人持有的锁：用 flock -n / -w，别用 while 循环

并发互斥（如 `flock /var/lock/<任务>.lock`）**只在单机有效**：两台同时跑会各自轮换
同一套凭据 → 双方交替掉登录。所以备份前先探测那把锁，避开「轮换到一半」的瞬间：

```bash
exec 9>/var/lock/<锁文件>
if flock -n 9; then echo "无任务在跑，状态稳定"
else echo "在跑，最多等 180s"; flock -w 180 9 || echo "超时，继续（下次任务会自动对齐）"; fi
flock -u 9; exec 9>&-
```

**别写 `while flock -n 9; do :; done`** —— 同一个 fd 上重复 `flock` 恒成功，会死循环把脚本挂死。
判断用 `flock -n`，等待用 `flock -w N`，用完 `flock -u` 显式释放。

## 先查项目自带的打包/迁移工具 —— 有就复用，别自己写脚本

项目里往往已经躺着一份「打包 → 校验收据 → 一键恢复」的迁移工具
（`ops/migration/backup.sh` + `restore.sh` + `migration-tools.py` 这类组合，
通常是上一次换机时写的）。**优先级：项目自带工具 > 现写脚本。**

```bash
ls -la <项目根>/ops/migration/ 2>/dev/null
grep -rln "migration\|restore" <项目根> --include=*.sh --include=*.py | head
ls -la <已有的交付目录>/        # 命名、目录布局、附带文档 = 格式样板
```

自建脚本的代价是产出的包**只有你自己知道怎么恢复**；复用项目工具则恢复脚本、
manifest、逐表行数基线都是现成的。**先找**，找不到再按第 2 步自建。

### 产物落盘：对齐已有交付目录，不自创格式

交付目录里通常就三样：`<项目>-migration-<ts>.tar.gz` + `.tar.gz.sha256` + 说明文档。
**宁可少一个文件，不要多一个用户没预期的**。
**打包过程产生的解包目录是副产物 —— 校验通过后删掉**，别留在交付目录里（能省一半空间）。

说明文档用中文名（`交接文档.md`），对齐已有交付目录的命名。

### 一键恢复脚本是交付物本体，必须包内自带，且要能自己把 restore.sh 从归档里抽出来

用户要的是「在新机上一条命令恢复」，不是一个 tar。所以每个包都必须带可执行的恢复脚本：

- **包内放一份**（解压后直接可用），**交付目录也留一份副本**
- **投入给用户的入口脚本要能从归档里自取 `restore.sh`**：交付时用户手上通常只有
  `tar.gz` + `.tar.gz.sha256` + `一键恢复.sh` 三件，**没有**单独一份 `restore.sh`。
  入口脚本假设旁边有它就会直接报「缺少 restore.sh」而使恢复当场停住。
  包里本来就有 `restore.sh`，抽一份到临时目录再用即可（不要因此多要求用户传一个文件）。
  找它的优先级：同目录 → 包目录（已解包）→ `tar -xzf <包> --wildcards '*/restore.sh'` 抽出。
- 入口脚本要能在旁边**只有 tar.gz** 时自己解包
- 分阶段：`--stage-only` 只还原文件不起服务（先演练）/ `--activate` 再起服务 / 无参数一次到位
- 覆盖前把已存在的目标目录 `mv` 成 `.bak.<ts>`，**不要直接删**
- 末尾自己跑验收（端口监听、健康端点、凭据数量、进程版本），不靠人肉确认

### 自动探测「对外地址」：`hostname -I` 的首项往往不是公网 IP

入口脚本要把 `PUBLIC_URL` 探出来打给用户确认（甚至写进恢复后的配置），
而 `hostname -I` 在云主机上常先给**内网/VPC 地址或 Docker 网段**（实测给的是
`10.0.x.x`，而用户实际访问的是另一个公网 IP）。拿它拼出的地址复制给用户会**直接打不开**，
而症状看起来像「恢复后服务不可访问」——会往错的方向查。

按顺序探：① `curl -fsS https://api.ipify.org`（失败再试 `https://ifconfig.me/ip`）→
② 退路：从 `hostname -I` 里**跳过回环与私有网段**筛第一个候选 → ③ 最后才用首项。
探测结果**先打印出来让人过目**，对不上就 Ctrl+C。

### 复用现成工具时仍要做的前置检查

这类脚本通常内含「短暂停写 → 快照 → 恢复服务」步骤，跑之前先确认停得起：

```bash
df -Pk <目标盘> | awk '{print $4}'   # 脚本常有最低空间要求，别跑到一半满盘
# 目标项目的前置文件是否齐（compose / .env / restore.sh / 工具脚本）
# 业务侧：确认没有「进行中的事务」，否则停写会把它卡死（例：下注单 PENDING/SENDING 必须为 0）
```

跑完**必须确认服务已自动恢复**（容器 healthy / 端口有响应）—— 脚本会拉回来，
但别假定它成功。

## 验证归档/镜像内容：两条会给出「假阴性」的错法

**① 容器里没有 `unzip`。** 在 `eclipse-temurin` 这类镜像内 `unzip -p … | grep` 会全部返回
「缺失」，看起来像构建没生效。把 jar/前端产物拷出来验：

```bash
docker run --rm -v /tmp/imgcheck:/out --entrypoint sh <IMAGE> -c "cp /app/core-api.jar /out/"
python3 -c "import zipfile; z=zipfile.ZipFile('/tmp/imgcheck/core-api.jar'); \
  print(b'LIVE_API168' in z.read('BOOT-INF/classes/.../LotteryFetchService.class'))"
```

**② 不要用 `strings <class>` 搜特征串。** 编译产物的常量池是压缩的，
`strings X.class | grep -c 'DISTINCT ON'` 得到 **0 并不代表代码没进去** ——
实测据此误判过一次「修复没上线」，又去重发了一次版。
判定「镜像里的代码是新版」只有一个可靠办法：解出 jar、按路径 `z.read(...)` 后断言字节串；
注解归属类的问题用 `javap -p -v`。前端 hash 则可以
`docker run --rm --entrypoint sh <IMAGE> -c \
"grep -oE 'index-[A-Za-z0-9_-]+\.js' /usr/share/nginx/html/index.html"`。

## 验脚本时不要在管道里用 `head` 截断输出

`bash 脚本 | head -N` 会在 `head` 退出后给脚本发 **SIGPIPE**，把恢复/打包过程当场掐断 ——
退出码看起来像脚本自己失败，日志停在中间，**与真实故障极难区分**（实测因此白查了一轮）。
验证时把输出重定向到日志文件再 `grep`：

```bash
bash 一键恢复.sh > /tmp/run.log 2>&1; echo "退出码=$?"; grep -E '关键行' /tmp/run.log
```

## 端口沿用，防火墙必须显式处理

用户会问两个必答问题，都要用实查结果回答，不能凭印象：

**「恢复时会不会重新交互设置端口？」** —— 不会。端口写在项目自身配置里，恢复脚本原样沿用、
无人值守、不询问也不改：

| 部署形态 | 端口写在哪 |
|---|---|
| Docker Compose | `compose.yaml` 的 ports 映射 |
| 二进制/脚本服务 | 配置文件里的 `listen` |
| systemd 目录型 | 单元里的 `Environment=PORT=` |

先证实「脚本不交互」再回答，而不是靠读代码感觉：

```bash
grep -nE "^\s*read\s|whiptail|dialog |--interactive" restore.sh   # 命中 0 处 = 无人值守
```

要换端口就靠环境变量覆盖（如 `PORT=9090 BIND_ADDRESS=0.0.0.0`），不要让用户手改恢复后的 compose。

**「脚本会自动放行防火墙端口吗？」** —— 默认**不碰**。这一条是交付质量的硬要求：

- 恢复脚本要达到「目标机 ufw/firewalld 默认拒绝入站也不踩坑」的标准。若脚本完全不管防火墙，
  新机恢复完的症状是 **服务 active ✓ + 本机 curl 通 ✓ + 外网访问不了 ✗** ——
  最容易被误判成「迁移失败」，而实际只是端口没放行。
- 放行要**显式开关**触发（`--open-ports [端口列表]`），默认不动，避免覆盖新机已有安全策略。
- 放行必须**幂等**：先查再加（`ufw status | grep -qE "^${p}/tcp\b"` 命中就跳过），重复执行不产生重复规则。
- 持久性按后端**如实说明**，不做笼统承诺：ufw 规则本身持久（`/etc/ufw/user.rules`）且服务
  enabled → 重启仍生效；firewalld 要 `--permanent` + `--reload`；**裸 iptables 不持久**，
  有 netfilter-persistent 才说得上持久，没有就明确告警并打印持久化命令。
- `BIND_ADDRESS=127.0.0.1` 时跳过（回环地址本就不对外）。
- **零监听端口的服务不要加防火墙逻辑。** 长轮询拉取上游的网关可以完全没有 LISTEN fd
  （先 `ss -ltnp | grep "pid=<PID>"` 确认），给它加放行是误导。

完整实现（多后端分支 + 持久化对照表 + 只读自测方法）见
`references/firewall-and-ports.md`。

## 第 2 步：按项目形态决定备份内容

### Docker Compose 项目

```
db dump（多种格式） + 数据卷 tar + 源码（含 .env） + 镜像 tar + MANIFEST + SHA256SUMS
```

数据卷里那些**丢了就要人工重建**的东西必须单独收：登录会话卷（丢了要重新短信登录）、
凭据目录。数据库卷尤其不能漏。

### systemd / 目录型项目

```
整个项目目录 tar + 全部 systemd 单元 + 脱敏配置结构 + 运行态快照 + 依赖清单
```

**铁律：一个项目可能不止一个 systemd 单元。**
先按名字前缀把所有相关单元捞全，再逐个 `systemctl cat` + `is-active` + `is-enabled`：

```bash
systemctl list-units --all --type=service,timer | grep -i "<项目名前缀>"
```

实测一个项目是 `console.service`（Web 控制台）+ `daily.service`（主任务）+ `daily.timer`（定时）
三个单元 —— **只备 console 单元，恢复后控制台在、定时任务永远不跑**，
而且这种缺失不报错、不告警，几个月后才发现。带 timer 的项目还要在备份里记录
`list-timers` 的下次触发时间，用于恢复后比对。

### 两种形态都要收录的

- **凭据 / 密钥 / 登录会话** —— 这是备份的核心价值，丢了要人工重建
- **虚拟环境或二进制** —— 能整体打包就整体打包，别只留 `requirements.txt`
  （前者可直接跑，后者要联网重建，版本漂移会变行为）
- **运行日志** —— 小，但排障时是唯一线索

## 第 3 步：验证可恢复性（不是「打包完成」就算完）

逐项做，用数字断言，不要用「看着没问题」：

1. **校验和全通过**：
   ```bash
   cd "$BK"
   sha256sum -c SHA256SUMS | grep -c ': OK$'      # 必须等于条目总数
   sha256sum -c SHA256SUMS 2>&1 | grep -v ': OK$'  # 必须为空
   ```
   报出「N/N 通过、0 失败」，N 要对得上清单条数。
2. **归档可读 + 关键条目存在**：逐个解列出归档条目，确认凭据文件、会话文件、
   虚拟环境、日志目录都在里面，不能只看 tar 退出码。
3. **指纹比对现场，不是比对另一个备份**：把归档里的可执行文件/脚本求指纹，
   与**当前正在跑的进程**对（`sha256sum` vs `ps` 指向的路径），一致才算这份包
   反映的是线上真实版本。
4. **归档里的运行时真跑一次**：例如 `.venv/bin/python -V`。
   **文件齐全 ≠ 可用** —— 符号链接、权限、架构任一缺失都会让恢复失败。
   服务型二进制（网关/控制台）要更进一步：解到临时目录，**把配置复制一份改成别的端口**
   真起一次，确认能加载凭据、能监听、健康端点返回正常 —— 全程不碰线上实例，
   跑完停掉并复查线上仍在监听。后台起服务用工具的后台模式（`&` / `nohup` / `setsid` 会被拒），
   就绪检查放到随后单独一条命令里做。
5. **容器镜像归档必须真加载一遍**：`docker load -i <images.tar.gz>` 要能载出**全部**
   镜像，并逐一核对 `Repository:Tag` 与清单条数。**只看文件大小或 tag 时间戳不算验证**
   —— 层数据缺失时大小照样好看，到恢复现场才炸。
6. **备份后确认服务仍正常**：`systemctl is-active` / 端口有 HTTP 响应 / 容器 healthy。
   备份过程本身不该影响线上。
7. **数据库 dump 要做可读性验证**，不要只看文件大小：`pg_restore -l` 能列出对象、
   表数量对得上。dump 落在 stdin 上会读不出内容 —— 用挂载目录的方式读。

完整可重跑的校验脚本：`scripts/verify-backup.sh`。

## 第 4 步：MANIFEST 必须写恢复步骤

备份包**没有恢复步骤就等于半年后没人敢用**。MANIFEST 里至少写清：

- 每个归档解开到哪里（精确路径）
- 单元文件拷到哪、要 `systemctl daemon-reload` + 哪些 `enable` / `start`
- Docker 项目：compose 怎么起、镜像 tag 是哪个、数据卷怎么恢复
- 凭据从哪来、哪些文件权限要复位（`chmod 600`）
- 恢复后怎么验证（健康检查端点、凭据指纹、表数量）

### 交接文档：按当前真实状态写，不要抄通用模板

用户要的说明文档是「给下一台服务器的人看的东西」，每次都得重新生成：
组件与端口、**打包那一刻的真实数据量**、当前生效的配置、数据卷的重要性、
恢复步骤与验收清单、以及**已知问题如实写明**。这些逐次都在变，抄不来。
与包内通用的 `RESTORE_README` 分工：通用手册讲怎么恢复，交接文档讲这一份包里的
真实状态。

**包里没写恢复步骤就等于半年后没人敢用。**

### 恢复脚本必须提醒「先停旧机」

迁移类交付最容易翻车的地方是**新旧两台同时跑**：双跑会互相抢资源、抢轮询、轮换凭据，
且症状是「随机丢消息/重复回复/交替掉登录」，极难排查。`restore.sh` 结尾必须显式打印
旧机上要停的单元名与命令。恢复前也应主动停掉目标机上可能已在运行的同类服务。

**同 token 的两台 Hermes 会互踢**（比「随机丢消息」更硬的故障）：Telegram 只允许一个
`getUpdates` 消费者，两台同时长轮询同一个 bot 时被踢的一方报
`Conflict: terminated by other getUpdates request`；适配器重试耗尽后判致命 → 网关整体退出 →
systemd 再拉起 → **每 40~60 秒一轮的重启循环**，期间连正常推理请求都会被 `context canceled`
打断（用户看到的是「API 超时 / Connection error」，误以为模型坏了）。

判定：本机只有一个网关进程、却持续报 conflict，就是**对面在抢**。证据链：

```bash
ps -eo pid,cmd | grep -E '[h]ermes.*gateway'                 # 本机消费者只有一个？
ss -tnp | grep '149.154.166.110'                             # 谁真的连着 Telegram
TOK=$(grep -aoE '^TELEGRAM_BOT_TOKEN=.*' $HERMES_HOME/.env | head -1 | cut -d= -f2-)
curl -s "https://api.telegram.org/bot$TOK/getMe"             # 确认是哪只 bot
curl -s "https://api.telegram.org/bot$TOK/getWebhookInfo"   # url 空 = 纯 polling 对撞，不是 webhook
grep -a 'polling conflict' $HERMES_HOME/logs/gateway.log | grep -aoE '^[0-9-]+ [0-9:]+' | tail
systemctl --user show hermes-gateway -p NRestarts -p ActiveEnterTimestamp
grep -a HEALTH /dev/null   # 占位：健康行形如 "polling confirmed healthy: getUpdates progressing (generation N)"，generation 持续爬升=在循环
```

**别拿 `getUpdates?offset=-1` 去探测** —— 它会确认更早的 update、有副作用，可能吃掉在跑那侧的待处理消息。
只读证据用 `getMe` + `getWebhookInfo` + 本机进程/连接枚举。

处理只有两条路：**停远端那份，或给远端换独立 bot token**；两台共用同一 token 没有别的解法。
交接文档要把这条写成显式步骤（不只是「旧机服务要停」，而是「旧机的 bot 轮询必须先停」）。

### 同一形态也发生在「项目自己的登录会话卷」上（不是只有 Hermes 会遇到）

被迁移的项目若带一个「登录会话」数据卷（每账号一份 session 文件），**这份文件等于设备凭证**：
两台机同时用它连上游服务，上游直接拒服务。实测日志形态：

```
Server closed the connection: 0 bytes read on a total of 8 expected bytes
Error executing high-level request after reconnect: <AuthKeyDuplicatedError>:
  the authorization key (session file) was used under two different IP addresses simultaneously
```

**最坑的一点：所有健康指标都还是绿的** —— 健康端点 `{"status":"UP","configured":true}`、
容器 `healthy`、数据库里的账号状态仍是 `READY`，只是**消息收发随机失败、下游业务（自动发送）悄悄停掉**。
于是用户看到的往往是「服务好好的，就是不干活了」，而排查会先去怀疑代码。

规则：**从包恢复出来的会话卷必然带着旧机的会话**，所以换机的正确顺序永远是
「先停旧机的对应进程 → 再起新机的」，不是两边都留着。
排查手法是先确认「同一会话文件同时只被一台用」：

```bash
docker ps --format '{{.Names}} {{.Status}}' | grep -i worker   # 本机几个消费者
docker logs --since 10m <worker容器> 2>&1 | grep -c AuthKeyDuplicated
```

冲突反复出现时必须**重新登录该账号**（重建会话）；长期双跑会让上游要求重新授权。
交接文档要把「旧机的会话使用者先停」和「旧机的 bot 轮询先停」并列写清。

## 交付类任务的汇报方式（用户会问「现在怎么样了」）

用户会敲一句「备份包完整弄好了吗？」—— **当场重新实测再答**，不要复述上一轮结论：
跑一次校验和、数一遍归档成员、确认生产仍健康，然后按固定顺序给：
产物清单 → 完整性证据（校验和 / 条数 / 关键成员逐个 ✓）→ 是否影响生产 → 下一步命令。
最后把**尚未定的小事**单独一行（例如「要不要再复制一份到别处」），别埋在段落里。

### 后台任务通知会晚到且乱序 —— 先判断它是历史一步还是当前状态

打包/演练这类长任务会有多条通知陆续回来，**顺序不等于执行顺序**：可能先收到
「演练成功」，再收到几十分钟前那次「构建成功」，甚至收到一次中途失败的 exit 1。
收到任何一条旧通知时：

1. **不要按通知内容改结论**，也不要当成新任务重新开工。
2. 对**最终产物**重跑一次全量校验（`sha256sum -c` + 解出包内清单逐条验），
   以此判定当前状态。
3. 失败通知要定位**失败在哪一步**：失败发生在工序链靠后位置、且发生在产出归档
   之前时，它**没有产出过任何产物**，对当前交付物零影响 —— 但要主动说明这一点，
   否则用户会以为手上这份包来自那次失败。

一条容易误判的收尾：`sha256sum -c <包>.sha256` **必须在包所在目录内执行**（或用绝对路径）。
在别的目录跑会得到 `No such file or directory` / `FAILED open or read`，
看着像包坏了，实际只是相对路径没对上 —— 别急着宣布备份损坏。

### 交互式提示里的「占位符」会被读成「该填什么」—— 必顶解析要容错

实测：`read -r -p "New public URL (http://NEW_IP:8088): "` 这个提示，用户读成了
「这里填端口」，直接敲了 `8088`。而下游 `validate_url` 把 `8088` 解析成 path，
报 `Use an http(s) origin without credentials.` —— **报错跟真实原因完全对不上**，
用户只会认为「包坏了」，然后来投诉“备份无法恢复”。

两条都要做，缺一不可：

1. **提示里不要出现占位符**。改成先把本机 IP 猜出来当**默认值**显示，并明确写：
   `直接回车 = 用 http://<本机IP>:端口`；`只填端口号也可以，会自动补全`。
2. **解析端容错**，而不是只靠提示：纯数字 → 自动补 `http://<本机首个非回环IP>:端口`；
   没有协议头的 `host:port` → 补 `http://`；报错要**带上用户实际输入的值**。

第 2 条还能救「已经解压的旧包」—— 脚本巳经在目标机上了，改提示救不了它，
改包内的 `migration-tools.py` 才能。所以修这类 bug 要把**库函数**和**提示**一起改。

对应的实现坑：修补丁的脚本**不能把补丁自己的目录当成目标包**。补丁目录里正好也有
`migration-tools.py` + `restore.sh` 同名文件，会被探测逻辑误命中，输出「已是修复版，
无需重复打补丁」然后什么都不做。修法：补丁文件改名成 `*.new`，补丁脚本只认这两个新名字。

## 恢复脚本要同时兼容 Debian 12 与 Debian 13（Compose 双实现 + 装依赖要能退化）

目标机是 Debian 13 (trixie) 时，原脚本会在两个地方死掉 —— 都是**默认写死 `docker compose`** 造成的：

```
Debian 13 仓库里没有 docker-compose-plugin（只有独立二进制 docker-compose）
Debian 13 采用 usr-merge，/usr/local/bin 的 compose shim 可能不生效
```

实测事实（用真实源查，别靠记忆）：
```
Debian trixie  : docker-compose 2.26.1 + docker.io 26.1.5      ← 都在发行版仓库里
Debian bookworm: docker-compose 1.29.2 + docker.io             ← 都在
Docker 官方源  : dists/{bookworm,trixie}/Release 都是 200；binary-amd64/Packages 里
                 两个代号**都有** docker-compose-plugin 条目
```

所以三条都要做，缺一条就在某代系统上炸：

1. **Compose 入口双探测**，别写死：先 `docker-compose`（独立二进制）→ 再 `docker compose`（插件）。
   把选中的实现存进数组变量（`DC=(docker-compose)`），全脚本只经 `dc()` 调它；
   收尾再打印一行「Compose 实现：…」，否则出事时看不出走的哪条。
2. **装依赖要能退化**：先试 Docker 官方 apt 源（装 docker-ce + 插件），**失败返回非 0**，
   调用方捕获后退化到发行版仓库 `docker.io` + `docker-compose`。
   千万别把官方源的安装写成 `|| die` —— Debian 13 上会直接卡死。
3. 已有 docker 只缺 compose 时，安装顺序是 `docker-compose` → `docker-compose-v2` → `docker-compose-plugin`
   （发行版仓库优先，插件兜底），同样不能只试插件。

分支配对要在真实源上核对，不要只在装好的机器上试 —— 本机就有的实现证明不了另一条分支可用。
可复现的隔离测试法：造一个假的 `docker-compose` shim 放进临时 PATH，验证会选中它；
再用故意写错的 URL 让 `curl` 返回非 0，验证官方源分支确实会退化。

## 交付通道：复用旧机已在跑的 nginx 目录，并实测下载字节

包打到 300MB+ 时 Telegram 传不动（Bot API 上限约 20MB，超了直接失败）。**不要临时起上传服务**，
先看旧机上是不是已经有一个对外可下载的目录 —— 用户历次都是这么拿包的：

```bash
grep -rE "server_name|root |listen " /www/server/panel/vhost/nginx/*.conf /etc/nginx/conf.d/*.conf
ls -la /www/wwwroot/*/                  # 常见落点：bt 面板按 <IP>_<端口> 命名的站点目录
```

放进去（`chown www:www`、`chmod 644`，目录本身别设 700 否则 nginx 读不到），
然后**必须把下载回来的字节重算一遍 sha256 跟本地比** —— 200 OK 和 Content-Length 对不代表字节对：

```bash
curl -s http://127.0.0.1:<端口>/<包名> | sha256sum
cut -d' ' -f1 <包名>.sha256
```

**顺手做一件事**：目录里会有用户自己打的包（随机后缀），别当成自己的产物去清、去改 ——
先记下名字/大小/属主，连同这一批一起在汇报里说明。

## 交付目录里的 restore.sh 与包内的必须一起改

交付目录那份 `restore.sh` 有**自解包引导**：检测到没有 `migration-tools.py` 时就解包，
然后 `exec` **包内**的 `restore.sh`。所以只改交付目录那份、不改包内的，用户第一次跑
看着是新版，实际执行的是包内的旧版 —— 局部修复被静默回退。

交付目录那份副本是**冗余保险**，不是必需：用户手上常只有
`tar.gz` + `.tar.gz.sha256` + 入口脚本（如 `一键恢复.sh`）三件。
所以包内那份是必需的，且入口脚本要能自取（见「一键恢复脚本是交付物本体」），
交付目录里再放一份副本只是为了「用户直接解压手跑」这条路径也能用。

判定「三处一致」的方法（生产目录 / 包内 / 交付目录副本）：

```bash
sha256sum <包内>/restore.sh <交付目录>/restore.sh <项目目录>/restore.sh   # 三个哈希必须相同
```

改完包内文件后必须重算 `SHA256SUMS` 并**重打归档**（顺序：改文件 → 重算清单 →
删旧归档 → 重打 → 生成新 .sha256 → 最后再校验一次）。

## 报「数据被改坏 / 被重置 / 被吃掉」之前必须交叉对账

运营类系统里**一条看着反常的记录不是证据**。看到一条「本周期共 1 期」（明显偏小）
就断言「重启把计数重置了」，把结论写进给用户的报告，代价是用户按假前提做决策；
逐条对账后往往发现那是**真实触发**，而更正的成本远高于当初的不说话。

**三个来源交叉验证，缺一个都不算结论**：

```
1) 底层事实表按时间排出的完整事件序列（谁在什么时候发生了什么）
2) 状态表当前的计数 / 锚点 / 金额
3) 业务日志表里写下的判定记录
```

把 (1) 按**两种候选口径各推一遍**，能推出 (2) 的当前值，就不是缺陷。
结论方向也对称：没跑过实测、没 grep 过代码（例如确认调度器里确实没有
`@PostConstruct` / 启动钩子），就不要断言「重启会重置 / 会丢失」。
**能证明「没有这个缺陷」和能证明「有这个缺陷」一样重要** —— 前者省掉一整轮无效修复。

### 用户报的现象有多种解释时：先用数据算清楚，再让他选

「配了 X 但没生效」这类反馈通常有多个互斥的合理解释（没在跑 / 阈值不可达 /
判定口径与人理解不同）。做法是**把候选各算一遍再问**，不要挑一个直接改代码 ——
先动手，改的往往是另一件事。

一次问齐所有待定项（同一表单 2~3 个问题，用户会一次答完）：口径 / 显示样式 /
这轮改哪些与怎么验证。选项要给推荐项并写清后果（「改成这个口径 → 你圈的那几行就会触发」）。

## 敏感内容处理

备份包里必然有密钥和会话。

- 权限收紧到 `600`；目录不要放在**可被外部访问**的位置，并提醒用户考虑迁出本机
- 「脱敏结构文件」只记**键名 + 长度**，绝不记值 —— 既证明配置齐全，又不泄露
- 密钥、口令、token 一律不进日志、不进聊天、不进总结（写 `[REDACTED]`）

### 写了排除不等于排除了 —— `tar --exclude` 不匹配时静默照搬

`tar` 的 `--exclude` 模式不匹配时**不报错、不警告**，直接照搬。两个必踩的点：

1. **`-C <dir> <子目录>` 时成员名以 `<子目录>/` 开头，不以 `./` 开头** ——
   写 `--exclude='./auths'` 一条都匹配不上（`./` 形式只在你 `-C` 进目录后打 `.` 时才出现）。
   正确写法：**`--exclude` 放在归档名之前，模式不带 `./`**。
2. **打完立刻回读验证**，不要等目标机上 grep 才发现：

```bash
tar -tzf <包>.tar.gz | grep -E '凭据路径|令牌库名|console\.env|\.venv/|/runs/' \
  && echo "❌ 敏感条目漏进包了，重打" || echo "✅ 干净"
```

同一条也适用于 venv：搬过去的 `venv/bin/python3 -> /usr/bin/python3` 会指向目标机的
**系统 python**，版本与搬来的 site-packages 对不上；`pip install` 又写进另一套路径，
症状是 `ModuleNotFoundError: No module named 'requests'` 而 `pip list` 看着有包。
**venv 要在目标机重建**；目标机 python 缺 `ensurepip` 时用 Hermes 自带的 uv
（`~/.hermes/tools/uv-*/uv venv --python 3.13` + `uv pip install --python <venv>/bin/python`）。

漏运的代价不是「多几个文件」：账号 refreshToken（等同账号控制权）会一起过去，
两台机各自轮换同一批凭据还会互踢掉登录。发现后应 `shred -u` 目标机上的多余凭据、
清掉误建的令牌库，并复查源机仍能用。

### 只导凭据的包（不是整项目备份）也要走同一套验证

用户说「把账号的 token 文件打包发我」时，交付的还是「被验证过的归档」：

- 打包前只打印**字段名与类型**（或值长度/后缀）证明结构完整，**绝不打印值**；
- **从包内回读校验**，不要只数文件个数 —— 空文件同样计入个数：
  解包内每个凭据文件，断言关键字段非空（如 `accessToken` / `refreshToken` 都存在），
  报「N/N 文件含 …」这个数字。
- 四件套一起报：绝对路径、字节数、sha256、回读结论；`unzip -t` 全项 OK 也要跑。
- 包里是明文长期凭据，交付时**主动说明它等同账号控制权**，并给出可选动作
  （加密包 / 只导停用账号 / 加每日快照留几份）让用户勾，而不是默默发一个明文包。
- 交付目录固定用一处（如 `/root/deliverables/`），发送用 `MEDIA:<绝对路径>`。

## 清理旧备份

顺序不可颠倒：

1. **先校验要保留的那份完好**（重新跑一次第 3 步），**再**删别的。
   反过来一旦删完发现保留的那份坏的，就回不去了。
2. **先 dry-run**：列清单、算可释放空间，边界项单独问用户。
   不要按「除了今天以外的都删」一把梭 —— 那条指令的边界通常比字面复杂。
3. **「看起来像备份」的非备份数据不要删**。典型：
   - 被删除业务对象的数据快照（json）—— 内容本身就是数据，删了不可再生
   - **其他系统**（比如 agent 自己的记忆/技能）的备份 —— 不属于本次清理范围
   - 备份脚本的运行日志 —— 很小，是追溯线索
4. **清理范围不限于用户提到的那一个目录**：项目备份包可能散在主备份目录之外
   （迁移包目录、旧的交付目录）。按「项目备份包」去找，别按目录找。
5. 删完复查：要保留的仍在、服务仍健康、能回滚的 tag/镜像仍可解析。
6. **区分「迁移包的整套镜像 tag」与「历史发版 tag」**：已交付过的迁移包，其整套镜像 tag 不能删
   （包内 `manifest.json` / `compose.source.json` 与历次 `docker load` 复核引用的就是那批 tag）。
   按时间戳**整套**保留（`{postgres,redis,core-api,admin-web,telegram-worker}:<迁移包时间戳>`），
   不要用「当前/上一个」的通用清单去筛 —— 那样必然漏掉 postgres/redis/worker
   这类不常改的组件，而漏掉的是**已交付物的可复核性**，不是多余的镜像。

   反过来，**没被任何已交付包引用的中间 tag**（连续几次试发版产生的 `0920-0648` /
   `0920-0658` / `0920-0810` 这种）可以整套删掉，只留在跑的当前 tag + 能回滚的上一 tag。
   判定方法是拿交付脚本与包内 manifest 里出现过的 tag 集合去减，不要凭印象。
7. **构建阶段用到的基础镜像不要顺手删**：`eclipse-temurin:21-jdk-jammy`（670MB）之类是
   Dockerfile 里 `FROM` 的对象，删了下次构建要重拉。删不删要**先 grep Dockerfile 的 `FROM`**
   再连同代价一起给用户选。
8. **交付目录里出现你没创建的文件，先问、别当成异常去清理。**
   用户可能自己把整套产物重新打了一个包（实测出现一个 `<目录名>_<随机串>.tar.gz`，
   属主不是 root、装的就是你刚生成的 tar + 校验和 + restore.sh + 文档）。
   凡是**不是你写进去的**文件，都不在你该清理的范围里 —— 报出文件名/大小/属主/内容顶层
   问一句即可。反过来也一样：自己产生的临时解包目录、探针文件要清干净，
   避免和用户的东西混在一起说不清。

### 删迁移包之前，先把每个包里的数据库 dump 抽出来集中留存

**每个迁移包/全量备份里的 `migration-data/postgres.dump` 是不同时点的快照，不是重复文件**
（实测同一项目的 6 个包，dump 大小 580K / 1.8M / 4.5M / 6.8M / 7.1M / 7.4M 各不相同）。
所以「另一个包里有同一份库」这个前提不成立 —— 删包会**不可逆地丢掉那个时点的库**。

先抽取、再删包，成本极低（抽出后每包只有几 MB，总量远小于包本身）：

```bash
SNAP=/root/<项目>-db-snapshots
copy_dump() {   # $1=含 migration-data 的目录  $2=时点标签
  mkdir -p "$SNAP/$2"
  cp -a "$1/migration-data/postgres.dump" "$1/migration-data/manifest.json" "$SNAP/$2/" 2>/dev/null
}
# 只有 .tar.gz、没有展开目录时直接从归档里取一份：
tar xzf <包>.tar.gz -C /tmp --wildcards '*/migration-data/postgres.dump' '*/migration-data/manifest.json'
```

全量备份目录（`{db,images,src,volumes}/` 那种布局）同理：把整个 `db/` 目录（含
`*.dump` + schema + `row-counts.txt` + 凭据指纹文件）拷进快照目录。
抽取后**逐条列出快照清单**（标签 + 大小 + 内含文件）再动手删包，并把这个清单写进汇报。

### docker 构建缓存必须 `-a` 才真的释放

`docker builder prune -f` **只清「悬空」那部分** —— 实测只释放 328MB，
而 `docker system df` 里的 Build Cache 仍显示 4.07GB 一动不动，看起来像「清完了但没减」。
必须加 `-a`：

```bash
docker builder prune -a -f      # 真正清掉全部构建缓存（本项目实测 4.07GB）
docker image prune -f            # 悬空镜像
```

代价是下次构建要重新拉依赖层（Maven 类构建会慢几分钟），**清之前先跟用户说清这个代价**。

### 其他几处「清完还是不降」的正常现象

- **`journalctl --vacuum-size=200M` 可能释放 0B** —— 日志总共才 98M、没超阈值，
  输出 `Vacuuming done, freed 0B` 是**正常**，不是失败。
- **`apt-get clean`** 清 `/var/cache/apt/archives`（实测 685 个 `.deb` / 796MB），
  已装好的包删了不影响任何东西。
- **语言包管理器缓存**（`~/.cache/go-build` / `~/.cache/pip` / `~/.cache/uv` / `~/.npm`）
  纯缓存、零风险，但清完下次构建要重下。**分档给用户选**，不要默认全清。
- **浏览器内核缓存（如 `ms-playwright`）不在清理范围**，删了自动化工具直接废掉。

### 磁盘清理这项任务的交付方式

用户会直接问「确认一下有哪些是垃圾需要清除的」—— 交付物是**分档清单 + 实测数字**，
不是立刻开删：

1. 先量：`df -h /` + `du -sh /*` + `du -sh <可疑目录>/*` + `docker system df`
   （**`docker system df` 的 RECLAIMABLE 为 0 不代表没东西可清** —— 有共享引用时就是这样）。
2. 分三档：**确定是垃圾（可立刻清、零信息损失）** / **需你确认（重复备份、历史快照）** /
   **绝对不能动（在跑的项目、构建基础镜像、自动化工具的内核缓存）**。
3. 大文件去重靠**实测 sha256 + 大小**，不靠文件名推测「这两个包是同一份」。
   实测确实存在「一个 `.tar.gz` 与另一个目录是同一份包（一压一展开）」的情况 ——
   但也要实测才能认定，反过来「看着一样大的两个 dump」实际是不同时点。
4. 每项都写清**释放多少**与**代价是什么**，让用户勾选，再执行。

执行后按「发版后验证」那套复查：容器仍健康、健康端点 UP、业务表仍在增长、
回滚镜像 tag 仍可解析、前端资源 hash 未变。

### 区分「发版用的部署备份」与「完整项目备份」

频繁发版的项目会有一类小体积部署备份（几个 KB 到十几 MB：源码 + 配置 + 单元文件），
**每次发版都新增一个**，几天就能积到几百 MB。两者用途不同，不可互换：

| | 用途 | 能恢复什么 |
|---|---|---|
| 部署备份 | 回滚一次发版 | 只够回退源码与镜像 tag，**不能重建库和会话** |
| 完整项目备份 | 灾难恢复 | 库 + 数据卷 + 源码 + 镜像，换机可重建 |

清理时两类一起看：部署备份只留最近几个，完整备份按上面第 1 条先验证再删。

## 发版前先证明「生产没被改脏」——双份源码项目的硬纪律

有一类项目**开发目录与生产目录各存一份完整源码，生产那份不在 git 里**
（靠从 dev `cp` 同步）。对这类项目，「用绝对路径改代码」是高风险动作：
路径写错一个字母就把半成品写进了生产。用户会直接质问
「开发环境和生产已经对不上了吧，重构到生产的时候是不是就乱套了」。

### 三条纪律

1. **所有源码补丁只写 dev 目录**，生产只在发版时做一次**单向整体覆盖**
   （`cp -a dev/src/. prod/src/`），绝不在生产目录里做增量编辑。
2. **补丁脚本开头做路径自检**：命中生产路径就报错退出，别让它跑到一半。
   一旦「执行到一半才出错」正好是最糟的形态 —— 部分改动留在生产。
3. **发版前后各做一次全量核对**，结果写进发版记录：

```bash
# 以「上次发版提交」为基准导出，与生产逐文件比
cd <dev目录> && rm -rf /tmp/deployed && mkdir -p /tmp/deployed
git archive <上次发版的提交> | tar -x -C /tmp/deployed
for d in <各源码子目录>; do
  diff -rq "/tmp/deployed/$d" "<prod目录>/$d" || echo "  ↑ $d 有差异"
done
```

**差异必须恰好等于「本次要发版的新功能」**；多出来的文件就是污染。
用**发版提交**作基准，不要用 `HEAD` —— HEAD 一旦前移到本次新改动，
diff 就变成「新功能 vs 生产」，完全失去「生产是否干净」的判断力（实测因此白跑一轮）。

### 直接查库反证：写没写过，库里说了算

若曾误把**迁移文件**写进生产路径，用数据库反向证明它从未执行：

```sql
-- 迁移版本停在哪个号
SELECT max(version) FROM flyway_schema_history WHERE success;
-- 它应该新增的列，真的存在吗
SELECT count(*) FROM information_schema.columns
 WHERE table_name='<表>' AND column_name='<迁移新增的列>';
```

库版本没前进 + 目标列不存在 = **该迁移从未在生产执行过**。
这比「看文件时间戳」硬得多 —— 文件可能是同步进来的，但库里的痕迹伪造不了。

### 历史遗留的空目录会造成假差异

`resources/static`、`resources/templates` 这类空目录常在两侧都存在但被 git 忽略，
`diff -rq` 会报 `Only in ...`。判定时先看一眼是不是**空目录 / 两边都有的正常结构**，
不要把它当成污染去报到用户面前。

## 改唯一索引必须同步所有 `ON CONFLICT` 目标（发版级故障）

为了支持「同一业务键 + 变体」共存（如给某表加 `variant` 列），把唯一索引
从 `(a, b)` 改成 `(a, b, variant)` 时，**代码里每一处 `ON CONFLICT` 目标都得同步改**。
漏改的症状是运行时报错、而**不是**启动失败：

```
ERROR: there is no unique or exclusion constraint matching the ON CONFLICT specification
→ run() 里抛 DataIntegrityViolationException → 告警「模型对比失败（不影响主结果）」
```

所以：

- 先 `grep -n "ON CONFLICT" <文件>` **数一遍有几处**，再逐个改。
- 改完核对**每一处的列数 == 占位符数**。实测漏一个参数会报
  `No value specified for parameter N`（只差一个 `, cModel`）。
- 同步路径上还有：迁移里的 `DROP INDEX` / `CREATE UNIQUE INDEX` 顺序 ——
  **必须先 `ADD COLUMN` 再建引用该列的索引**，反了直接启动失败
  （`column "x" does not exist`），因为 Flyway 是逐语句执行的。

### 同一表多个 INSERT 路径要一起改

一张表通常有「成功 / 降级 / 失败」多条 INSERT（各自带自己的 `ON CONFLICT`）。
改了唯一索引后只改其中一条，另一条会在**降级或失败路径上**才炸 ——
平时测不出来，直到接口真出问题时才暴露。改这类列/约束时，
`grep "INSERT INTO <表>"` 把所有路径列出来逐条过。

## 发版后主动打包（不要等用户开口）

用户的工作方式：**发完版希望顺手做一个完整备份**，而不是被要求才做。
把这一步当成发版收尾的固定环节 —— 发版完、验证过，接着打包并逐项验证，再一起汇报。

### 用户说「每次发版都要做 X」时：固化成 ops/ 脚本，且顺序写死在一次调用里

这类要求（例：「每次发版就按当前状态重新起算某个统计周期」）不能停在口头流程，
要落成 `ops/migration/release.sh <TAG>` —— 一条命令走完「改 tag → 重启 → 等健康检查
→ 执行后置步骤」，把用户要的动作绑死在发版上，避免下次漏做。

**顺序不可颠倒：先起服务、再改数据。** 反向的话，重启窗口内产出的新行会落在
新边界之外（例：重启后又排出的单，重算周期时不算在内）。也不要用
「停服 → 改数据 → 起服」—— 应用冷启动常达数十秒，停服期间的上报失败往往**无重试、即丢**，
停机窗口越短越好。

后置步骤自身要满足三条（用户会反复执行它）：

- **只动状态字段与标记位**，不动金额/单据、不删任何行；要清理历史时用标记而非 `DELETE`
- **幂等** —— 重复执行结果一致，实测两次（第二次应显示更新 0 行）
- 执行前后各打印一次关键状态，让人一眼看出锚点从哪变到哪

**边界清理是这一步最容易漏的一环**：状态机若靠「未消费标记」逐条推进，
重启窗口里刚好落进的那条属于**上一轮**，不清掉会被算进新一轮 ——
新周期的区间会从当前期**倒着**包含更早的期。

要求是「完整」：镜像 + 源码 + 数据 + 环境（含 `.env`）+ 详细文档，
**目录结构与命名对齐上一批**（上一批是 `<名>back<日期>`，本批就是 `<名>back<日期>-2`）。
交付目录里保留三样：`<项目>-migration-<ts>.tar.gz` + `.tar.gz.sha256` + 交接文档。

### 先「读」上一批，再动手：`tar -tzf` 列成员清单，不是只看目录列表

用户的要求原话是「**方式照 `<上一批目录>` 一样**」—— 这是指**归档内部的成员布局**，
而不只是交付目录里放几个文件。

```bash
ls -la /opt/<上一批目录>/                    # 交付目录层：几个文件、什么命名
find /opt/<上一批目录> -maxdepth 2           # 它是「单 tar.gz」还是「按目录分层」
tar -tzf /opt/<上一批>/<上一批>.tar.gz | head -40
tar -tzf /opt/<上一批>/<上一批>.tar.gz | awk -F/ '{print $1"/"$2}' | sort -u   # 顶层构成
```

**这一步不能省**：同一台机上常同时存在两种格式 ——「按目录分层」的旧脚本产物
（`{db,volumes,src,images}/`）和「单个 tar.gz」的迁移批次。看着都是「备份」，
结构完全不同，照错样板用户会立刻发现不对版。

### 交接文档必须写「本批相对上一批的变化」

恢复者最需要、也最容易漏的一段：

```
镜像 tag：      上一批 core-api:<旧> / admin-web:<旧>   →   本批 <新>
数据库迁移：    V20 → V26（逐条列出新增列/表的意义）
功能变更：      条目式，每条一句话说清改了什么
```

镜像 tag 的前后值**从 `compose.yaml` 的当前值与上一批的 `compose.source.json`
（或上一批归档里的 compose.yaml）对比得来**，不要凭记忆写。
迁移区间从 `flyway-history.txt` 取。

### compose 快照必须带 profile，否则静默漏服务

`docker compose config --services`（不带 profile）**只输出不带 profile 的服务**，
漏掉挂在 profile 下的组件；而 `docker compose ps --services --status running`
不受影响（已运行的容器照列）。两者混用会让快照/清单少一个服务，
恢复端拿它做校验时直接拒绝（`Unexpected service set.`）。

凡是要「全部服务」的文法一律带 profile：

```bash
docker compose --profile <名> config --format json > migration-data/compose.source.json
```

并把「快照里的服务集合 == manifest/images.list 里的服务集合」当作硬断言跑一遍。

### 镜像清单从运行时生成，不要手写 tag

手写 tag 必然出错：漏掉不常改的组件（worker / postgres / redis），或写上已过期的 tag。

```bash
IMAGES=$(docker ps --format '{{.Image}}' | grep -E '^<仓库前缀>/' | sort -u)
echo "$IMAGES" | tee migration-data/images.list
docker save $IMAGES | gzip -1 > migration-data/images.tar.gz
```

用**一次 `docker save` 打包全部**（逐个 save 慢且容易漏），随后用
`docker load -i` 验证能全部载出、且 `images.list` 与 `docker ps` 的去重集合一致。

### 生成≠完成：交付前逐项实测（用户会真的靠它恢复）

脚本打印「成功」只说明命令没报错，**归档可能缺东西或损坏**。逐条验证：

```bash
sha256sum -c <包>.tar.gz.sha256            # 校验和
tar -tzf <包>.tar.gz | wc -l              # 归档可读，清单条数合理
# 关键成员逐个确认存在（不是只看 tar 退出码）
for p in restore.sh SHA256SUMS manifest.json migration-tools.py \
         migration-data/<dump> migration-data/images.tar.gz \
         migration-data/<session卷> .env compose.yaml 交接文档.md; do
  n=$(tar -tzf <包>.tar.gz | grep -c "$p$"); [ "$n" = "1" ] && echo "✓ $p" || echo "✗ $p"
done
# 最关键的一条：证明 dump 真能恢复
docker run --rm -v "$PWD/<dump>":/d.dump postgres:16-alpine pg_restore -l /d.dump | head
```

**最前四样（恢复脚本自己 / 清单 / manifest / 工具脚本）是「可一键恢复」的硬门槛，
也最容易被漏检**：缺任一件时恢复端直接拒绝整个包（`Incomplete migration package`），
而包本身看起来又大又完整 —— `ls -la` 完全看不出问题。所以关键成员确认必须在
**归档内部**做（`tar -tzf`），不能只看交付目录。

还要核两件事：**镜像清单与运行中的容器一致**（`docker ps` 的 image 去重集合 vs `images.list`）、
**文档齐全**（改动记录一份不少）。

### 别让生成物覆盖了原有的通用手册

包内已有通用恢复手册（如 `MIGRATION_README.md` / `RESTORE_README`）时，
**不要用新生成的中文交接文档去覆盖它** —— 两者分工不同（一个讲这一份包的真实状态，
一个讲怎么恢复），都要留。

### 交付时主动说敏感内容

包内含凭据文件与登录会话卷 —— **拿到会话卷等于能登录那个账号**。
交付时主动说明：传输注意目标机权限（`600` / 不放在可被外部访问的位置）、
**恢复后建议轮换凭据**。这属于交付内容的一部分，别等用户问。

### 自己重算 SHA256SUMS 时必须排除它自己

需要改包内某个文件（如更新 restore.sh）后重算清单时，**不能**用
`find . -type f | xargs sha256sum > SHA256SUMS` —— 重算前的旧 `SHA256SUMS` 会被自己
算进去，结果 `sha256sum -c` 报 `./SHA256SUMS: FAILED`。必须排除：

```bash
find . -type f ! -path './SHA256SUMS' -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
```

同一条规则也适用于「改完要重打归档」：重打包前删掉旧 tar.gz/sha256 再生成，
否则 `tar -czf` 可能把上一版归档包进自己（体积翻倍）。

### 重打归档会改变归档自身 sha256 —— 一切校验都要在最终一次重打之后做

本批踩到：先验证了归档 sha256 → 又更新了包内文件并重打 → 旧校验和立刻失效。
**最后一道工序必须是「重打归档 + 生成 .sha256 + 校验」**，之后不再改任何文件。

### 照抄的样板本身可能是坏包 —— 先验证样板完整

「对齐上一批」指的是**归档内部的成员布局**，但上一批可能是失败产物：
备份脚本若在最后「校验与打包」阶段出错，只会留下解包目录与 tar，
**缺 restore.sh / SHA256SUMS / manifest.json / migration-tools.py** ——
这种包永远无法一键恢复，照它抄就把缺陷一起抄下来了。

```bash
for p in restore.sh SHA256SUMS manifest.json migration-tools.py; do
  tar -tzf <上一批>.tar.gz | grep -q "$p$" && echo "样板有 $p" || echo "样板缺 $p ← 别照抄"
done
```

样板缺这四样时，从**更早那份能用的包**取结构样板（同机通常还在），只从坏批
借鉴交付目录的命名与文档格式。发现样板是坏包要**主动告诉用户** —— 他们很可能
一直以为那份备份能用。

### 隔离演练：用 PROJECT_NAME / 端口 / 目录三维覆盖证明包能恢复

不要等新服务器上才发现包有问题。本机就能做完整演练，因为恢复脚本支持三个维度覆盖：

```bash
# 生产：tg-crm      /opt/tg-crm      8088
PROJECT_NAME=tgcrmdrill PORT=18088 bash restore.sh --stage-only /opt/tgcrm-drill http://127.0.0.1:18088
```

实测要点：
- **内存要算**：演练会多起一套容器。参考占用：core-api 390MB、postgres 126MB、worker 85MB、
  redis 11MB、admin-web 6MB —— 3.8G 的小机器上刚好够，但比生产多了近 600MB。
- **演练后行数比对的基准是包内 `manifest.table_counts`，不是当前生产库**：
  生产库在下注/抓取，每轮都在涨，拿它当基准会看到一堆「不一致」而误判恢复失败。
  实测演练库里多出的行（`lottery_bets`/`lottery_draws`/`lottery_fetch_runs`）时间戳都晚于
  `.migration-restored` 的写入时刻 —— 那是**演练实例自己恢复完就开始跑调度**写进去的，属正常。
  要断言就对 manifest；要跟生产比，只比**不增长的表**（账号/规则/模板/客户）。
- 演练完**三处都要清**：① `docker compose -p <演练项目> down -v`（容器+网络+卷）；
  ② **演练目标目录本身**（`down -v` 不删它）；③ 临时解包目录。
  `down -v` 只清容器/卷，目标目录会留在盘上，是个「看起来像生产项目」的完整副本 ——
  下次排查时极易与真项目混淆。
- **清完临时目录后，后续命令一律显式带 `workdir`**：终端会话的 cwd 若指向已删除的
  目录，之后**每条**命令都会以 `cd: <旧目录>: No such file or directory` 失败
  （退出码 126），看起来像脚本/工具坏了，实际只是 shell 自己站不住了。- 演练里也能顺手验证**保护逻辑**：目标目录已存在、同名项目已存在、包被篡改，三种情况都要被拒。
- 验收要包括：HTTP 健康、前端资源 hash 与生产一致、**能用原账号登录**、
  **演练库 vs 生产库逐表行数一致**、凭据指纹一致、TG 会话文件数一致、
  stage-only **不会**启动 worker（`docker ps` 里应为 `Created`，8090 无监听）。

### 恢复后的验收必须包含「业务闸门」—— 健康全绿也可能是死的

「HTTP 200 + 容器 healthy + 行数对齐」只证明**部署成立**，不证明**业务在跑**。
运营类系统普遍有一堆静默闸门（全局开关、规则级开关、资源必须未停用、账号必须 READY），
任何一个关着时调度器都是 `return`，**一条日志都不打**。实测踩到：恢复后健康全绿、
行数与基线一致，用户却发现「自动下注停了」；根因只是某个账号处于停用态。

所以验收的最后一步是**从数据表观察一轮真实业务**，不是再看一次接口：

```bash
# 1) 业务面闸门一次拉平（示例：规则 → 归属对象 → 被绑资源）
SQL: SELECT r.name, r.enabled, r.<业务开关列>, c.name, a.status
     FROM <规则表> r LEFT JOIN <对象表> c ON c.id = r.<归属外键>
     LEFT JOIN <资源表> a ON a.id = c.<资源外键>;
# 2) 等一个调度周期，看业务表是否真的新增行（不是看日志就算）
SELECT max(created_at) FROM <业务表>;
```

**排查顺序：先业务闸门、再代码。** 「服务在跑但不干活」的首要解释永远是某个开关或
某个资源的停用态，尤其是**查的时候要顺着关联走两跳**——
只看资源表会以为资源是好的，停用的往往是没被注意到的那一个。

同样重要：**清点历史遗留的失败记录，别把它们当成当前故障**。
成串的失败行（同额、时间连续、间隔正好等于一个业务周期）通常是过去某段时间
依赖不可用留下的，判据是看其 `max(created_at)` 是否停在很久以前。

### 恢复脚本默认「不碰防火墙」会把「没放行」说出来

`--open-ports [端口,列表]` 默认关闭。不带它时要主动打印
「防火墙未改动。若外网打不开，用 --open-ports 重跑（幂等）」。

实现上注意两个坑：
- 端口列表参数是**可选**的：`--open-ports` 后面若跟的不是纯数字（如位置参数 `/opt/tg-crm`），
  不能吞掉，否则目标目录被当成端口。用正则判断 `^[0-9]{1,5}(,[0-9]{1,5})*$`。
- 检测 ufw 是否 active 不要写 `ufw status | grep -q '^Status: active'`：
  **非 root 时 ufw 打印 `ERROR: You need to be root to run this script`**，
  用 `[[ -n "$(ufw status 2>/dev/null | awk 'NR>1 {print; exit}')" ]]`
  并在 `command -v ufw` 后加 `&&` 串联，避免非 root 下的误判。

### 目标服务被刻意停掉时，备份脚本不能「必须 running」才开工

用户为迁移会先停 `telegram-worker`（避免恢复期间新消息只落一边）。若脚本第一步就断言
「SERVICES 全部 running」，此时会直接退出——**用户看到的是「打包失败」，实际是脚本假设错**。

两处都要改（只改一处仍会失败在别处）：

1. 前置校验从 `dc ps --services --status running` 改为 `dc ps -a --services`（**已创建**即可），
   但恢复服务时仍只 `dc start` 那份 running 子集（不要把刻意停掉的服务拉起来）。
2. 镜像快照分支：容器在跑 → `docker commit --pause=false`；容器已停 → `docker image tag
   <现场镜像> tgcrm-migration/<svc>:<release>`。否则本批 tag 会缺一个，破坏「整套 tag 齐全」
   （已交付包的可复核性依赖它）。

验证「包内镜像 == 现场代码」不要只比 `Config.Entrypoint/Cmd`（容器里几乎必然相同、会给出
假阳性）：从本批镜像里 `cp` 出文件与现场容器 `docker cp` 出的同路径文件比 **sha256**
（jar、`app/main.py`、前端 `index-*.js`）。

### 演练要真跑一次 dump 恢复，而不是只看 `pg_restore -l`

`pg_restore -l` 只证明归档可读，**不证明能恢复**。在打包机本机就能做完整体验：
用包内镜像起一个独立 postgres 容器（独立容器名/网络/卷，不映射端口），把 `postgres.dump`
`pg_restore --single-transaction --exit-on-error` 灌进去，再逐表比对 manifest 基线。
实测一次只花约 10~20 秒，能把「dump 坏了 / 权限对象不对 / 版本不兼容」这类问题在本地拦掉。

**等新卷上的 postgres 就绪：要等日志，不要用 `pg_isready` 的首次成功当判据。**
空卷首启要跑 initdb，`pg_isready` 在监听建立前会打印 `rejecting connections` 并以非 0 退出；
用一个 `for … docker exec … pg_isready && break; sleep 2` 的循环可能整轮都拿不到成功，
`set -e` 又会让 `pg_restore` 的失败直接终止脚本，**留下一个看着像「包坏了」的失败记录**
（实际只是容器还没就绪，重跑就好）。稳的写法是其中任一条：

```bash
# 判据用日志（initdb 完成后必打这行）
for i in $(seq 1 60); do
  docker logs "$PG" 2>&1 | grep -q 'database system is ready to accept connections' && break
  sleep 2
done
# 或：把就绪判定和恢复写成重试（pg_restore 失败 → sleep 3 → 最多重试 5 次）
```

同一容器里顺手可查凭据是否真在库：
`select count(*) from system_settings where setting_key in ('telegram_api_id','telegram_api_hash')
 and length(setting_value::text) > 6` → 期望等于凭据条数。

### 演练同机做时：`restore.sh --stage-only` 也可用，但要记得三处清

```bash
PROJECT_NAME=tgcrmdrill3 PORT=18088 SOURCE_STOPPED=no bash restore.sh --stage-only /opt/tgcrm-drill3 http://127.0.0.1:18088
```

验收按顺序（成功日志不代表可用）：`curl /actuator/health` = UP → 前端 `index-*.js`
与生产一致 → 用原账号**真登录**拿到 token → 演练库行数 = 包内 `manifest.table_counts`
→ 生产容器仍 healthy。

清**四处**，不是三处 —— 最后一处最容易忘：

1. `docker compose -p <演练名> down -v`（容器 + 网络 + 卷）
2. **演练目标目录本身**（`down -v` 不删它，会留一个「看起来像生产」的完整副本）
3. 临时解包目录 / 临时探针文件
4. **演练时放行的防火墙规则**：演练常带 `--open-ports <演练端口>`，这会往**生产机**的
   ufw 里写持久规则（`/etc/ufw/user.rules`，重启仍生效）。删时 v4/v6 各一条：

```bash
ufw status numbered | grep <演练端口>      # 找编号
ufw --force delete <n>                     # v4 那条
ufw --force delete <v6 编号>               # (v6) 那条，编号会变，重查
```

清完 `docker ps -a` / `docker volume ls` / `ufw status` 三处都 grep 确认无残留；
误删事故的善后也同理（残留网络会让下一次 `restore.sh` 报
`Compose project <name> already has networks.`，要先 `docker network rm` 再重跑）。

### 包内 compose.yaml 与 manifest 的 tag 各司其职（别以为写错了）

- 包内 `compose.yaml`：保留**现场 tag**（如 `core-api:0920-0810`）——它是「这份包反映的线上状态」
- `manifest.json.images`：写**本批 tag**（`<svc>:<release>`）——恢复时 `migration-tools.py prepare`
  用它把 compose 里的 image 改写成包内镜像

看到两者不一致不要「修正」，那是设计。

## 把新包换到「已经部署着旧版本」的机器上（替换式重部署）

场景：目标机上已经跑着同一个项目（同端口），要用新包重装。`restore.sh` 会拒绝已存在的
目标目录与同名 compose 项目，所以必须先清旧部署。**这类「先清后装」的脚本是本类任务里
唯一造成过生产中断的操作** —— 下面每条都是硬约束。

### 清理的破坏性是「按项目名」的，所以项目名与目录必须自洽才允许动手

docker 的容器/卷/网络清理都是 `--filter label=com.docker.compose.project=<名>`，
**不依赖目录**。于是「目录参数写错」不会让脚本失败，反而会让它把**另一个部署**
（按项目名匹配到的那套）删掉。实测事故：测试脚本时传了一个不存在的目标目录，
项目名被自动探测填成真实生产，结果生产的容器与两个数据卷被删。

两道闸必须写在清理**之前**（任一不通过就 `die`，一条容器一条卷都不碰）：

```bash
existing_cids="$(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT_NAME")"
if [[ -n "$existing_cids" ]]; then
  wd="$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' \
        $existing_cids | sort -u | head -1)"
  [[ -z "$wd" || "$wd" = "$TARGET_DIR" ]] ||
    die "项目名 $PROJECT_NAME 的容器实际部署在 $wd，而你指定 $TARGET_DIR —— 拒绝清理"
fi
[[ ! -e "$TARGET_DIR" || -f "$TARGET_DIR/compose.yaml" || -z "$existing_cids" ]] ||
  die "$TARGET_DIR 没有 compose.yaml，但项目 $PROJECT_NAME 有容器 —— 拒绝继续"
```

**自动探测出来的项目名/目录只能当「建议」，不能当授权**：要么打印出来让人确认，
要么强制「探测值与显式值不一致就退出」。绝不允许探测值单独驱动删除。

### 验证破坏性脚本：造一套假项目，绝不在真机上试

`SKIP_RESTORE=1`（只校验+清旧+让目录）**不是安全模式** —— 它照样执行清理。
连「验证安全闸本身」都会真删：闸通过之后紧接着就是 `down -v`。

证明脚本可用的正确做法：先造一套一次性的假部署，用假项目名走完整流程。

```bash
FAKE=/opt/fake-old; mkdir -p $FAKE
printf 'name: fakeold\nservices:\n  postgres:\n    image: postgres:16-alpine\n    environment: {POSTGRES_USER: fake, POSTGRES_PASSWORD: fake, POSTGRES_DB: fake}\n    volumes: [postgres-data:/var/lib/postgresql/data]\nvolumes:\n  postgres-data: {}\n' > $FAKE/compose.yaml
(cd $FAKE && docker compose up -d --no-build --pull never)
# 再让替换脚本以 TARGET_DIR=$FAKE PROJECT_NAME=fakeold 跑一遍（恢复阶段端口换开，如 19099）
```

验收：假项目的容器/卷为 0、旧目录改名成 `.old.<ts>`、原目录让出、演练实例 HTTP UP、
演练实例 worker 停在 `Created`。跑完清三处（`down -v`、改名目录、临时解包目录）。

**永远不要把本机的生产项目名/目录当作演练参数**，也不要只传一个不存在的目录、
指望「它不会动真东西」—— 探测逻辑会把真项目名补回来。

如果误删已经发生：包还在就能原地救 —— 把残目录改名保留、清掉残留网络与卷，
再用同一个包跑 `restore.sh` 恢复，最后逐表行数与包内 `manifest.table_counts` 对齐、
用原账号真登录一次，并**如实报出「恢复点与事故点之间那段时间的新数据丢失」**。

### 给用户的交付形态：一条命令、零参数

用户明确抱怨过「为什么这么复杂」。带一长串 `TARGET_DIR=… PROJECT_NAME=… PORT=…`
的调用在手机上粘贴极易出错（实测用户把 `cd /opt/tg` 和后面的命令写成一行 →
`cd: too many arguments`，结果一条都没执行）。所以：

- 入口脚本只有一个（如 `一键恢复.sh`），**所有参数在脚本内部探测**，探测结果先逐行打印再执行：
  部署目录 / 项目名 / 端口 / 对外地址 / Compose 实现。
- 探测**只信实况**：运行中容器的 `com.docker.compose.project.working_dir` 标签、
  包内 compose 的 `name` 与 `ports`。
- 需要覆盖时才用环境变量；**一旦显式给出，`TARGET_DIR` 与 `PROJECT_NAME` 必须成对给** ——
  只给一个会被探测的另一个带偏（这正是误删的成因）。
- 给用户的命令**一行一条**，不要把 `cd <目录>` 和后续命令并在一行；
  环境变量必须写在同一行命令的最前面。
- **多步流程一次给完**（「第1步…第2步…」全部列出），不要先给两步、等他回输出再给下一步 ——
  实测用户会直接问「第三步是什么」并追问为什么这么复杂。先给完整序列，再在同一段里说
  「第 N 步的输出发我、我帮你确认」，既不影响他往下走，也不需要来回。
- 每一步都写清「看到什么算成功」（`OK` / `✅ 恢复成功` / `UP`），否则用户不知道要不要继续。
- 用彩色/分段的可读输出（`[一键恢复] 1/4 校验…` 这类），用户看的是终端滚动输出，
  不是你的解释段落。

### 包所在目录不能在目标恢复目录内部

`restore.sh` 会拒绝「包目录位于目标目录之内」（报 `Extract the package outside the
target directory`）。实测用户把 tar.gz + 脚本直接放进 `/opt/tg`，又想把项目恢复进
`/opt/tg` —— 必然失败。交付时就要把包与脚本放在**目标目录之外**（如 `/root/pkg`），
并在说明里写明这一点；若用户已经放进去了，先 `mv` 到外部目录再跑。

### 重复恢复时残留会让 `restore.sh` 直接拒绝

上一次失败/中断的恢复会留下 compose 网络与卷，再次恢复时报
`Compose project <name> already has networks.`。先清再跑：

```bash
docker network rm ${PROJECT_NAME}_backend ${PROJECT_NAME}_default 2>/dev/null
docker volume rm ${PROJECT_NAME}_telegram-session-data ${PROJECT_NAME}_postgres-data ${PROJECT_NAME}_redis-data 2>/dev/null
```

另外 `restore.sh` 的 `--open-ports` 必须放在**位置参数之前**：
`bash restore.sh --open-ports 8088 /opt/tg-crm http://IP:8088`；
写在后面会得到 `ERROR: Too many arguments; run --help.`（解析只从前往后扫）。

可直接复制改造的完整脚本：`templates/redeploy-replace.sh`。

### 清理阶段最容易出的四类错（逐条都真出过）

- 删迁移包之前不先抽出里面的数据库 dump（每个包的 dump 是不同时点的快照，删了不可逆）
- 用 `docker builder prune -f` 就宣布构建缓存清完了（只清悬空那 328MB，4GB 的主缓存要 `-a`）
- 看到 `journalctl --vacuum-size` 释放 0B 就当成清理失败（日志本就未超阈值，正常）
- 把语言包管理器缓存、浏览器内核缓存与迁移包一起默认清掉（前者有重下代价、后者是自动化工具的命脉）
- 用文件名/大小推测两个备份包是同一份（要 sha256 实测；反过来「大小相近的两个 dump」常是不同时点）
- 磁盘清理只给一句「可以清这些」而不是分档清单 + 每项释放量 + 代价（用户要勾选，不要你替他决定）
- 清理后不复查容器健康 / 健康端点 / 业务表增长 / 回滚 tag 可解析

## 反面清单

- 按用户口述的端口建目录、写脚本（端口差一位就备错项目）
- 只备一个 systemd 单元，漏掉 timer 和伴生服务
- 项目里已有迁移工具却自己手写备份脚本（产出的包只有自己知道怎么恢复）
- 用文件大小或 tag 时间戳判断镜像归档完整（**不真 `docker load` 就不算验证**）
- 打包完只 `ls -la` 看一眼大小就宣布完成（没回读 `tar -tzf` 验证排除项真的生效）
- 用 `-C <dir> <子目录>` 打包时把 `--exclude` 写成 `./xxx`（成员名不以 `./` 开头，排除静默失效）
- 把源机的 venv 搬给目标机（`bin/python3` 指回系统 python，依赖“装了却导不进来”）
- 把打包副产物（解包目录）留在交付目录里，用户拿到的不是他要的布局
- 交叉验证用「另一份备份」而不是与现场运行的进程比对
- 只留依赖清单不留虚拟环境，指望恢复时联网重建
- 删除前不校验保留项；按字面范围一把梭删
- 用户提示「这个项目和另一个配合使用」却仍分开备（耦合项目拆包 = 不报错的掉登录）
- 用 `while flock -n <fd>` 探测别人的锁（同 fd 重复 flock 恒成功，死循环挂死脚本）
- 恢复脚本不管防火墙，或自称「已放行」却不区分是否持久（新机默认拒绝入站 →
  服务 active 但外网不通，被误判成迁移失败）
- 放行端口前不先查重（重复添加规则 / 同一端口被检查两次）
- 给一个服务加防火墙放行前，不先确认它到底有没有监听端口
- 服务型二进制只做 `-V`/`--version` 就算验证过（要改端口真起一次，确认能加载凭据）
- 把用户自己放进交付目录的文件当成异常产物去查、去清（不是你写进去的就不在你范围内，先问）
- 只按上一批目录就照抄结构，不验证那份样板是否完整 —— 缺恢复四件套的坏包会把缺陷遗传下去
- 演练只 `down -v` 就以为清干净了（演练目标目录还在，是个假的生产项目副本；
  演练时放行的 ufw 端口规则也留在生产机上）
- 生成 compose 快照时不带 profile（快照静默少服务，恢复端才报 `Unexpected service set.`）
- 发完版就收工，不主动打包备份（用户期望这步是发版收尾的固定环节）
- 只信脚本打印的「打包成功」就交付，不逐项验证归档内容与 dump 可读性
- 只看上一批目录里放了几个文件，不 `tar -tzf` 看它归档内部的成员布局（照错样板）
- 镜像清单手写 tag，不从 `docker ps` 生成（漏组件 / 写成过期 tag）
- 交接文档不写「本批相对上一批的变化」（镜像 tag 前后值 + 迁移区间）
- 用户问「弄好了吗」时凭记忆答，不重新实测一遍（包可能已被后续重打包改变）
- 恢复后只验收「健康端点 + 行数」，不验业务闸门 —— 健康全绿但某个开关/资源停用，业务静默不动
- 查「服务在跑但不干活」时先怀疑代码，而不是先把关联链上的开关与停用态拉平（要跳两跳查）
- 换机后两台同时使用同一份登录会话（会话文件 = 设备凭证）—— 健康指标全绿、业务随机失败
- 把业务表里历史遗留的成串失败记录当成当前故障（先看 `max(created_at)`）
- 把晚到的后台通知当成当前状态（乱序到达；失败通知可能属于已被后续工序覆盖的那一次）
- 在别的目录跑 `sha256sum -c <包>.sha256`，把 `No such file or directory` 当成包损坏
- 现象有多个可能解释时先改代码，而不是把候选各算一遍交用户选
- 用「不存在的目标目录 + 自动探测到的真项目名」跑清理脚本（探测值会把真名补回来 → 删掉真部署）
- 把 `SKIP_RESTORE=1` 当成「安全演练」（它照样执行清理与改名）
- 验证安全闸本身时让它真的往下走（闸通过后紧接着就是 `down -v`）
- 让用户粘贴一长串带多个环境变量的命令（并在同一行会 `cd: too many arguments`，一条都不执行）
- 多步操作先给两步、等回输出再给下一步（用户会直接问「第三步是什么」，体感是你在挤牙膏）
- `--open-ports` 写在位置参数之后（解析只从前往后扫，报 `Too many arguments`）
- 用 `strings <class文件>` 搜特征串判断镜像里代码是否新版（压缩常量池 → 假阴性 0，实测据此误判“修复没上线”又重发一次版，改用解包 `z.read()` 断言）
- 验证时用 `bash 脚本 | head -N` 截断输出（head 退出后 SIGPIPE 把恢复/打包当场掐断，退出码与日志看起来都像脚本自身失败）
- 交付的入口脚本假设旁边有 `restore.sh`（用户手上只有三件，会当场报「缺少 restore.sh」而停住；包里本就有，应自取）
- 用 `hostname -I` 首项拼 `PUBLIC_URL` 打给用户（云主机常先给内网/VPC 地址，给出去的地址打不开）
- 在「开发/生产各一份源码」的项目里，用绝对路径把源码补丁写进生产目录（且脚本跑一半才报错）
- 拿 `HEAD` 而非「上次发版提交」当基准去 diff 生产（HEAD 已含本次新改动，diff 失去判断力）
- 改唯一索引不同步全部 `ON CONFLICT` 目标 / 不同步「先加列后建索引」的顺序
- 同一表只改了一条 INSERT 路径，降级/失败路径留在旧写法上

## 支持文件

- `references/server-project-inventory.md` —— 本机项目清单与各自的备份内容（会过期，先实查）。

- `references/hermes-agent-self-migration.md` —— 迁移 Hermes Agent 自身：要收的六处位置、
  venv 是 editable 安装导致换路径必须重绑定、用户级 systemd + linger、SQLite 在线快照。
- `references/firewall-and-ports.md` —— 恢复脚本的端口沿用规则、ufw/firewalld/iptables
  放行与持久化对照表、只读自测放行逻辑的方法。
- `templates/redeploy-replace.sh` —— 「替换式重部署」入口脚本模板（零参数自动探测 +
  项目名/目录自洽闸 + 旧目录改名保留 + 恢复后自检），给已部署旧版本的机器换新包时复制改造。
- `scripts/verify-backup.sh` —— 可重跑的校验脚本。
