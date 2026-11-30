# 本机资源画像与站点清单（154.40.42.19）

用户问「这台服务器配置怎么样」「宝塔里有多少个站点」时直接答，不用重新摸。
所有数值都是实测值；要复核就按 §4 的命令重跑一遍。

## 1. 硬件 / 系统

| 项 | 值 |
|---|---|
| 主机名 | `789681.com` |
| 系统 | CentOS Linux 7.2.1511 (Core) |
| 内核 | `3.10.0-327.el7.x86_64`（2015 年，未打补丁） |
| 虚拟化 | Microsoft Hyper-V（`DMI: Microsoft Corporation Virtual Machine`） |
| CPU | **2 vCPU**，1 socket × 2 core 单线程，2399.996 MHz，支持 avx/aes/f16c，无多 NUMA 节点 |
| 内存 | **1832 MB**；swap **4095 MB**（几乎不用）；`vm.swappiness=30` |
| 磁盘 | `sda` 20G：sda1 200M `/boot`、sda2 4G swap、**sda3 15.8G `/` ext4** |
| 根分区 | 已用 8.3G / 16G（**57%**），可用 6.4G；inode 12% |
| 磁盘 I/O | 写 453–525 MB/s，读 804 MB/s（宿主存储很快） |
| 网络 | `eth0` MTU1500，`154.40.42.19/25`，网关 `.126`；**下行实测 ~17MB/s ≈ 136Mbps** |
| 时区 | Asia/Shanghai，**NTP 未启用**（时间会漂） |

磁盘占用大头：`/www/server` 5.4G（MySQL data 2.1G）、`/var/cache` 485M、
`/var/crash` **322M（内核崩溃转储，可清）**、`/www/wwwlogs` 304M（单文件 `www.78968100.xyz.log` 283M）、
`/www/backup` 211M、网站根目录合计 91M。

软件：**宝塔 10.0.2** · nginx **1.30.4** · PHP **5.4.45** · MySQL **5.6.50**。
内核网络参数偏小：`somaxconn=128`、`tcp_max_syn_backlog=128`。

## 2. 站点清单

> **数站点看 `data/db/site.db`，不是 `default.db`。**
> 宝塔 10.x 把站点表拆到了独立库：`/www/server/panel/data/db/site.db` 里的
> `sites` / `domain` / `site_types` 才是权威数据源。
> `data/default.db` 与 `data/db/default.db` 的 `sites` 表是**旧版残留，恒为 0 行** ——
> 只看这两个会得出「面板里没有站点」的错误结论（本人踩过，被用户当场纠正）。
>
> 一次数全所有库的写法：
> ```bash
> for f in $(find /www/server/panel/data -maxdepth 2 -name '*.db' -size +0 | grep -v maillog); do
>   /www/server/panel/pyenv/bin/python3 -c "
> import sqlite3,sys
> c=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True)
> t=[r[0] for r in c.execute(\"select name from sqlite_master where type='table'\")]
> if 'sites' in t:
>     n=c.execute('select count(*) from sites').fetchone()[0]
>     if n: print(sys.argv[1], n)" "$f"
> done
> ```
> 注意 `sqlite3.connect('file:...?mode=ro', uri=True)` 只读打开，避免改动面板库。

**正式站点 3 个**（另加 1 个空的 `default`）：

| 站点 | 根目录 | 大小 | 绑定域名数 |
|---|---|---|---|
| `www.78968100.xyz` | `/www/wwwroot/www.78968100.xyz` | 91M | **32**（主域 + `bbs0`…`bbs29`） |
| `www.7896810.buzz` | `/www/wwwroot/www.7896810.buzz` | 184K | **32**（主域 + `daohang0`…`daohang29`） |
| `www.789681.com` | `/www/wwwroot/www.789681.com` | 68K | **8**（`789681/789682/705558/765558`.com 各自的 www） |

合计 **站点 3 个 / 绑定域名 72 个 / `ssl_domains` 6 条**。
后两个是纯静态导航站（`index.html` + `daohang/`），只有第一个是 PHPWind 论坛站群。

数据库：`www_78968100_xyz` **106 张表、约 4.86 万行、94.2 MB**；
最大的表 `pw_threads` 6926 行 / `pw_adminlog` 5552 / `pw_members` 5977。

## 3. 两个要主动报告的隐患

1. **频繁重启的真因是内核 BUG，不是被入侵。** `/var/crash` 里每份 vmcore 都是
   `kernel BUG at fs/ext4/inode.c:2244!` / `mpage_prepare_extent_to_map [ext4]`，
   是反复跑 Dirty COW 打出来的（见 SKILL.md 坑 14）。
2. **`crontab` 里的 `*/3 * * * * /usr/bin/python /bin/yip`** 是 2016 年的 pyc，
   逻辑为挂载 `/dev/cdrom` 读 `/mnt/cdrom/ip.txt` 配 IP —— 机房预置的系统初始化脚本，
   每 3 分钟空跑一次失败。`md5 c75d41f61b88ca341b1b8d916c2bf3f7`，无恶意外连，可以留。

## 4. 复核命令（SSH 直连跑，一次全出）

```bash
ssh -p 39922 -i /root/.ssh/bbs26_ed25519 root@154.40.42.19 '
lscpu | grep -E "^CPU\(s\)|Model name|MHz"
free -m; df -hT /; swapon -s
curl -s -o /dev/null -w "下行 %{speed_download} B/s\n" --max-time 20 http://cachefly.cachefly.net/10mb.test
for f in /www/server/panel/vhost/nginx/www.*.conf; do
  echo "$(basename $f) 域名=$(grep -m1 server_name $f | sed "s/.*server_name //;s/;//" | wc -w)"
done
'
```

统计站点时**别只看 `sites` 表**（本机恒为 0 行）。
