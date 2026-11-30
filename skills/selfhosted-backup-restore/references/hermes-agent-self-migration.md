# 迁移 Hermes Agent 自身到另一台服务器

场景：用户要「把 Hermes 打包，写个一键恢复脚本，方便迁到别的服务器」。

先确认版本与安装形态，再决定打包内容：

```bash
hermes --version                     # 版本 + install method（git / pip / 官方脚本）
ls -d <install_dir>/.git             # 有 .git = git 安装，可整目录搬运且版本可追溯
cat $(which hermes)                  # 启动器里的绝对路径 = install_dir 真值
cat <install_dir>/venv/pyvenv.cfg    # home / version_info → 目标机的 Python 要求
```

## 要收的六处位置（少一处就是隐蔽故障）

Hermes 不是「一个目录装完」的程序。只收 `~/.hermes` 会得到一个「全新 Hermes」；
只收安装目录会得到一个「没有身份的程序」。六处一起收：

| 位置 | 作用 | 缺失后果 |
|---|---|---|
| `<install_dir>`（含 venv、.git） | 程序本体 | 起不来 |
| `~/.hermes` | 配置/密钥/记忆/技能/会话/cron/看板 | 全部人设与历史丢失 |
| `~/.hermes/node`、`bin`、`lsp` | Node 运行时 + uv + LSP | TUI/工具/LSP 不可用 |
| `/usr/local/bin/hermes*` + node/npm/npx 软链 | 启动器 | 敲 `hermes` 找不到命令 |
| `~/.cua-driver` | computer_use 驱动 | 桌面/浏览器操作失效 |
| `~/.cache/ms-playwright` | 浏览器内核 | 浏览器自动化失效 |

**最后两处是最大的漏项**：它们在 `~/.hermes` **外面**，只看家目录打包的人一定漏。
交付前用 `du -sh` 把每处体积列出来，确认没有看起来「不该这么小」的卷。

`node` / `bin` / `lsp` 建议单独成卷：它们体积大（合计可占大半包），
目标是同架构同发行版时直搬即可，需要重装时也能单独跳过。

## 坑一（最致命）：venv 硬绑源机的 /usr/bin/python3.11，换发行版就断

包的 `venv/bin/python` 是**指向 `/usr/bin/python3.11` 的软链**，`pyvenv.cfg` 里 `home = /usr/bin`。
打包机是 Debian 12（仓库里正好有 python3.11）所以打包时看不出问题；目标机若是
Debian 13 / Ubuntu 24.04 之类，仓库候选是 `python3.13`/`python3.12`——脚本里那句
`[ -x /usr/bin/python3.11 ] || need+=(python3.11)` 会让 `apt-get install python3.11` 抛
`E: Unable to locate package python3.11`，**恢复在第 1 步就死了**，跟网络、权限都无关。

**恢复脚本不能要求发行版仓库里有特定小版本 Python。** 正确做法是「找到任意一个
CPython 3.11，然后把 venv 的两处指向它」：

```bash
# 1) 挑解释器：环境变量 HERMES_PY → /usr/bin/python3.11 → 包内自带 → uv 下载
# 2) 改两处（缺一不可）
ln -sfn "$PY" "$VENV/bin/python"; ln -sfn "$PY" "$VENV/bin/python3"; ln -sfn "$PY" "$VENV/bin/python3.11"
sed -i "s|^home = .*|home = $(dirname "$PY")|" "$VENV/pyvenv.cfg"      # home 指向**解释器目录**
```

解释器只是**软链/dirname** 指向的，所以可以是任意路径（`~/.hermes/python/cpython-3.11*/`也行）；
venv 里的 2000+ 个 `cpython-311` 扩展**不链接 libpython**，换 3.11.x 小版本无影响。

### 打包时就把解释器打进包 —— 离线自包含才是正解

只靠 uv 联网下载不可靠（目标机常在内网/无 DNS）。打包阶段顺手做一份：

```bash
# uv 装的独立解释器真实目录名带小版本，顶层那个短名是**软链**，别打包错了 tar -czf python-runtime.tar.gz <真实目录>          # 30 MB 左右，塞进 payload/ 或包根都行
```

**软链坑**：uv 在 `python/` 下同时放 `cpython-3.11-linux-x86_64-gnu`（软链）和
`cpython-3.11.16-linux-x86_64-gnu`（真实目录）。打包软链只会得到一个 **145 字节的空包**。

检查「包内解释器到底有没有用」的唯一可信办法，是把包解开、把 venv 指过去、真导入一次：

```bash
$VENV/bin/python -c "import hermes_cli; print(hermes_cli.__file__)"
HOME=... HERMES_HOME=... $VENV/bin/python $INSTALL/hermes --version
```

### 别的地方也硬编码了源机绝对路径

`pyvenv.cfg` / venv 内 2000+ 文本文件（editable finder 的 `MAPPING` 是绝对路径）之外，
**启动器脚本本身**也写死了：`exec "/usr/local/lib/hermes-agent/venv/bin/python" ...`。
换 install-dir / hermes-home 时都要 sed（包括 `/usr/local/bin/node|npm|npx` 这几条
指向 `~/.hermes/node/bin/*` 的软链，换家目录必须重建）。

## 坑二：venv 是 editable 安装，导入路径是绝对路径

git 安装的 venv 里，`hermes_cli`、`agent`、`gateway`、`tools` 等全部模块的导入映射
写在 finder 里，值是写死的绝对路径：

```
venv/.../__editable___hermes_agent_<ver>_finder.py
  MAPPING = {'hermes_cli': '<install_dir>/hermes_cli', 'agent': '<install_dir>/agent', ...}
```

**后果：换安装路径时不改它，`import` 依然会去加载旧路径的代码** —— 甚至是旧机上残留的那份。
症状是「改了代码不生效」「启动用的还是旧版本」，排查代价很高。

验证这个坑是否已处理，就解包到临时目录后看导入解析到哪：

```bash
<pkg>/venv/bin/python -c "import hermes_cli; print(hermes_cli.__file__)"
# 期望打印的是当前解包的路径；若是 /usr/local/lib/... 则重绑定没做
```

重绑定做法：把 venv 下**所有文本文件**里的旧前缀 sed 成新前缀（`.so`/`.pyc` 等二进制跳过），
再重建指向旧路径的软链。恢复脚本里应把这步封装成一个函数，并只在路径变化时跑。

**最省事的做法是不换路径**（默认安装路径 + 默认家目录）：没有重绑定问题，几乎不会出错。
向用户交付时建议保持默认，只在用户明确要换时才用 `--install-dir` / `--home` 参数。

## 坑三：网关跑在用户级 systemd，且依赖 linger

```bash
systemctl --user status hermes-gateway      # 不是 systemctl status
ls /root/.config/systemd/user/              # 不是 /etc/systemd/system/
loginctl show-user <user> | grep Linger     # 期望 yes
loginctl enable-linger <user>               # 没开就补
```

漏掉 linger 的症状是「手动能起、重启就不在」—— 用户级服务不会在开机时自动拉起。
单元里的 `Environment=HERMES_HOME=...` 在换家目录时要一并 sed。

## 坑四：运行中不能直接 copy SQLite

`state.db`（会话历史，可达几十 MB）、`kanban.db`、`shared-state.db` 都是 SQLite。
网关在跑时直接 `cp` 可能拿到「写了一半」的库。用官方在线快照：

```bash
sqlite3 ~/.hermes/state.db ".backup '$META/state.db'"
```

恢复时拷回去并删掉 `-wal` / `-shm`，再 `PRAGMA integrity_check` 复核（期望 `ok`）。

## 打包时要排除的

- 运行时残留：`gateway.sock`、`gateway.pid`、`gateway.lock`、`processes.json`、`*.tmp`
  —— 搬过去反而会跟新实例冲突
- 缓存：`cache/`、`audio_cache/`、`image_cache/`（会自动重建）
- `state.db-wal` / `-shm`（已有 `.backup` 快照）
- socket 文件：tar 会打一行 `socket ignored` 警告，属正常，不必因此判失败

## 验证「跨发行版真能恢复」的方法：拿 Docker 装个没那个 Python 的发行版跑一遍

本机能做，不用等目标机。这是发现上面那个致命坑的唯一可靠办法：

```bash
docker run --rm -v /path/to/pkg:/pkg:ro debian:13 bash -c \
  'cd /pkg/<包目录> && bash ./restore.sh --stage-only'
```

先确认基线：`apt-cache policy python3.11` 在 debian:13 里是空的、`python3` 候选是 3.13。
跑完看第 1 步有没有死、第 5/8 步有没有校准成功、`hermes_cli` 能不能导入。
（--stage-only 不会起网关，所以可以在本机安全跑；起网关的完整验证放目标机做。）

## 补丁包：用户已经下了 750MB 整包时，不要再让他重下

修脚本后有两种交付：重打整包（750MB）或发小补丁（30MB）。给已经下过整包的用户
**一律发补丁**。补丁就是三个东西：修复版 `restore.sh` + `python-runtime.tar.gz` +
一个 `apply.sh`，用户解压补丁后在原目录跑一下即可。

`apply.sh` 必须自己做完这三件事，少一件都会留下隐患：

1. **自己找包、必要时自己解包** —— 用户可能只留了 tar.gz、或把解压目录删了；
   不要让他先手工解压（`find` 已解压的 → 找不到就找旁边的 `*.tar.gz` 解开 → 再 find）
2. 替换前把旧 `restore.sh` 备份成 `.bak.<ts>`
3. **重算包内 `SHA256SUMS`** —— 换了包内文件却不更新清单，恢复脚本第 0 步的
   `sha256sum -c` 会失败，等于补丁把包弄坏了；且必须排掉 `SHA256SUMS` 自身

补丁包自身也要 `.sha256` 并验证；交付时给出 `sha256` 值，方便用户传输后自校。

## 恢复后验收

```bash
hermes --version          # 版本与源机一致
systemctl --user status hermes-gateway
hermes doctor
sqlite3 ~/.hermes/state.db "SELECT count(*) FROM sessions;"   # 与源机比对
find ~/.hermes/skills -name SKILL.md | wc -l                  # 技能数量
ls ~/.hermes/memories/                                        # MEMORY.md / USER.md
```

## 不需要防火墙放行（别多此一举）

网关靠**出站长轮询**接 Telegram，没有任何入站监听端口 —— 确认方法：

```bash
GW=$(systemctl --user show hermes-gateway -p MainPID --value)
ss -ltnp | grep "pid=$GW"      # 期望为空（socket fd 全是出站）
```

实测该进程 13 个 socket fd 却零 LISTEN。所以 Hermes 的恢复脚本**不要**加放行逻辑：
一个没有监听端口的服务加 `--open-ports` 只会让人以为它需要对外开放。
需要对外的是 CLI 之外的别的端口（如 web dashboard / proxy）时，再按实际监听的端口处理。

## 迁移后最容易炸的一种状态：两台机抢同一个 bot token

新机恢复完、`hermes-gateway` 一起来，如果旧机的网关还在跑，两边会为同一个 bot 抢
`getUpdates`。Telegram 只允许一个消费者，于是：

```
被踢方  [Telegram] Telegram polling conflict (1/5) … previous session still held open
        → 重试 5 次（约 200s）耗尽
        → Fatal telegram adapter error (telegram_polling_conflict)
        → No connected messaging platforms remain. Shutting down gateway cleanly.
        → systemd Restart=always 再拉起 → 重新抢 → 再被踢（实测 40~60 秒一轮）
```

连带影响：重启窗口里**正在进行的模型请求会被 `context canceled` 打断**，Hermes 那侧报
「OpenAI API didn't respond in time on any of N attempts … Connection error」。
用户看到的是模型故障，实际是本机网关在自杀循环 —— 别顺着「provider 挂了」去查。

### 判定：本机只有一个消费者，却持续 conflict ⇒ 对面在抢

```bash
ps -eo pid,cmd | grep -E '[h]ermes.*gateway'                 # 期望 1 个；多于 1 个先处理本机
systemctl --user show hermes-gateway -p NRestarts -p ActiveEnterTimestamp
cat $HERMES_HOME/gateway.pid                                  # 与 ps 的 PID 对齐，排除陈旧 pid 文件
ss -tnp | grep '149.154.166.110'                              # 谁真的连着 Telegram（149.154.166.110 = API 出口）
TOK=$(grep -aoE '^TELEGRAM_BOT_TOKEN=.*' $HERMES_HOME/.env | head -1 | cut -d= -f2-)
curl -s "https://api.telegram.org/bot$TOK/getMe"              # 确认是不是同一只 bot（比对 username）
curl -s "https://api.telegram.org/bot$TOK/getWebhookInfo"    # url:"" + pending_update_count:0 ⇒ 纯 polling 对撞
```

冲突节奏与重启次数一起看才是证据：`grep -a 'polling conflict' $HERMES_HOME/logs/gateway.log`
的时间戳逐条列出，再对 `$HERMES_HOME/gateway-starts.log`（每行一个 Unix 时间戳，用
`python3 -c` 转本地时间）—— 两者交替出现即为自维持循环。

**不要用 `getUpdates?offset=-1` 做探测**：它会把更早的 update 标记为已确认，有副作用，
可能吃掉在跑那侧的待处理消息。只读证据足够了。

### 处理

1. 远端（通常是新机）停掉并禁用轮询：`systemctl --user stop hermes-gateway && systemctl --user disable hermes-gateway`，
   再 `pgrep -af hermes` 确认无残留（system 级部署则去掉 `--user`）。
2. 远端若确实需要 agent（例如以后要接管），**换一个独立 bot token**，不要复用旧机的 ——
   同一个 token 没有共存方案。
3. 旧机恢复后复查冲突已归零：`grep -ac 'polling conflict' …` 不再增长，
   `generation N` 停止爬升，`polling confirmed healthy` 稳定。

**这条要写进 restore.sh 的收尾提示与交接文档**：迁移类交付默认假设「旧机还在跑」
（用户经常先在新机起一遍验完才回来停旧机），所以必须显式提示「先在旧机停 bot 轮询」。
迁移前**不需要**为它改任何数据 —— 源码、库、包全都不受这个冲突影响，
只有运行中的轮询会互相干扰。

## 安全

包内 `.env` 是全部 API 密钥，`auth.json` 是 OAuth token 与凭据池，`state.db` 含全部历史对话。
未加密传输必须提醒：走 SCP、目录 700 / 文件 600、迁移完考虑轮换 token。
