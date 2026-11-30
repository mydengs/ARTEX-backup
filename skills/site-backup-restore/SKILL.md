---
name: site-backup-restore
description: "Use when restoring a copied site: webshells, DB, import."
---

# 接手整站源码备份：体检 → 清马 → 接库 → 验收

## When to Use

用户丢一个站点路径（`/www/wwwroot/<站>`）或一份整站压缩包，说「看看这个网站 / 分析一下源码状态 / 数据库配置是哪个 / 我把库导进去了怎么还是空的」时加载本技能。
这类源码**经常来自被入侵过的服务器**（用户自己会说「那台被人入侵了」），所以体检是第一步，不是上线之后才做。

后台面板机制（登录参数、session 门、广告槽变体、改账号）与已接入站点实例见 `references/xcms-admin-panel.md`。

## 0. 先定位宿主与站点根

站点可能在本机也可能在远程；先确认再动手：

```bash
ls -ld /www/wwwroot/<站>
grep -rl '<站目录名>' /www/server/panel/vhost/nginx/*.conf   # vhost → root 映射
grep -h 'server_name\|root ' <vhost文件>
```

- **vhost 的 `root` 与实际程序目录常差一层**（`root /www/wwwroot/x`，程序在 `x/bbs`）。`.user.ini`、assets 这类按目录生效的东西要放在对的那层。
- 同一 IP 上常挂多站，别把别的站的日志当本站证据。本站 access log 若为 0 字节且刚创建，就是「从没被外部访问过」的硬证据。

## 1. 源码体检：用 mtime 聚类找「植入批次」

不要逐个文件读，先按时间切片——正常程序文件的 mtime 是同一批（安装/升级那天），后门是另一批：

```bash
cd <站点目录>
find . -type f -newermt "<起始日期>" -printf "%TY-%Tm-%Td %TH:%TM  %6s  %p\n" | sort
```

同一天凌晨连续几十个文件、大小多在 100–900 字节、名字是 `a68f44.php`/`k2.php`/`zq7.php`/`i23373.php` 这类随机串 ⇒ 就是后门批次。

再按能力分类扫：

```bash
grep -rlE 'eval\(base64_decode|eval\(\$_|@eval\(|system\(\$_|proc_open\(|stream_socket_client\("unix|PHP_ADMIN_VALUE' --include=*.php .
```

典型组织化工具链（见到一个就按整批处理）：
- 一句话马：`eval(base64_decode($_POST['k']))`、`@eval($_POST[0])`
- 命令执行：`system($_POST['c'])`、`proc_open('/bin/bash -c ...')`
- **打本机 PHP-FPM**：`stream_socket_client("unix:///tmp/php-cgi-54.sock")` + `PHP_ADMIN_VALUE` 覆盖 `open_basedir`/`disable_functions`，配合一个 `f.php`/`f2.php` 客户端库
- 写马模板：某文件里存着字符串 `<?php @eval($_POST[0]); ?>` 等待被写到别处

### 1.1 三种「看着像后门但其实不是」的情况，判错会破坏程序

| 情况 | 判据 | 正确处置 |
|---|---|---|
| 模板缓存文件被改写 | 该文件被后台代码 `include`/写入 HTML（如 `522660/gst_ache.php` 写 `include/gst_data.php`） | **不能删**，把被替换的变量重置为空字符串 |
| 第二个数据库配置 | 只被 `require_once '../include/apidbconfig.php'` 引用，内容是纯变量 + header | 不是后门，是 API 专用配置 |
| 程序自带的 `eval` | `array_iconv()` 里 `eval('return '.$s.';')` 这类框架写法 | 记录即可，不动 |

模板缓存文件的识别法：`grep -rn "<文件名>" --include=*.php .` 看谁在 include/写它；被后台写 HTML 的那几个就是缓存，删了前台/后台会报错。

### 1.1.1 ★ 清理模板缓存文件：只剥木马那一处，整份保留变量（踩过，直接把后台功能搞坏）

**症状**：后台「广告管理」勾选开启 → 提交提示「写入成功」，但刷新后开关仍是关闭；内容却真的变了。

**根因**：清理时把 `include/add_data.php` 重写成只有一行 `$addhtmltxta='';`，
把 **24 个开关变量 `$txt_a…$txt_x` 和其余 23 个内容槽全删了**。这类后台保存靠字符串替换：

```php
$str = str_replace("$strtxt='$addtoptxt'", "$strtxt='$addphotoimg'", $file);  // 内容：能命中
$str = str_replace("$kg_ming=$kg_txt_j", "$kg_ming=$kg_txt_x", $str);          // 开关：$txt_a 不存在 → 匹配不到
```

内容替换命中 → `file_put_contents` 有返回值 → 弹「写入成功」；开关那步静默失败 → 永远存不进去。

**正确做法**：从 `preClean` 快照取原始文件，**只**把木马字符串替换成空值，其余一字不动：

```python
orig = open('/tmp/<从快照解出的>/add_data.php','rb').read().decode('latin-1')
new  = orig.replace("'<?php @eval($_POST[0]); ?>'", "''")   # 只改这一处
assert '@eval' not in new
open(目标,'wb').write(new.encode('latin-1'))
```

**清完必须数变量**（这一条是判据，不是可选）：

```bash
grep -oc '\$txt_[a-x]='            include/add_data.php   # 24
grep -oc '\$addhtmltxt[a-x]='      include/add_data.php   # 24
grep -c '@eval' include/add_data.php                        # 0
php -l include/add_data.php
```

用户已经提交过内容时要**保留**：从当前（残缺）文件里取出 `$addhtmltxta='…'` 的值，塞回重建文件对应槽位，
不要让他重填一遍。开关按他原本意图置 1。

### 1.1.2 后台保存是「改文件」而不是「写库」的功能，清马后要逐个回归

本项目两个广告模块都是文件式存储：

| 后台菜单 | 页面 | 写入文件 | 变量结构 |
|---|---|---|---|
| 广告管理 | `522660/add_ache.php?tx=a..x` | `include/add_data.php` | 24 内容槽 `$addhtmltxta…x` + 24 开关 `$txt_a…x` |
| 高手广告 | `522660/gst_ache.php?tx=…` | `include/gst_data.php` | 12 槽 `$gsthtmltxta,3,7,11…43` |

回归方法（开/关两个方向都要走，只看页面显示不算）：

```bash
# 勾选 → 提交 → 文件里开关应变 1
curl -s -b admin.jar -X POST --data-urlencode 'bcontent=TESTAD123' \
     --data-binary 'kg=on&Submit=提交' "$BASE/522660/add_ache.php?tx=a"   # 期望 alert('写入成功')
grep -o '\$txt_a=[0-9];' include/add_data.php                              # 期望 =1
# 不勾选 → 提交 → 应变 0；测得记得把用户原内容与开关恢复回去
```

最后验前台：`curl -s "$BASE/" | iconv -f gb2312 -t utf-8 | grep <广告关键词>` 要能命中，
并对比首页字节数变化（本例 74099 → 120118）。

`.user.ini` 被改成 **`open_basedir=/`** 是入侵标志（解除目录限制），不是程序默认值；恢复成宝塔默认：

```
open_basedir=/www/wwwroot/<站根>/:/tmp/:/proc/
```

### 1.1.3 ★ 后台改了没效果，先查「同站多副本」

一个站点根下可能有整套重复程序（`/www/wwwroot/x` 与 `/www/wwwroot/x/bbs` 各自带 `include/`、`abab8/`），
两套后台界面一模一样，各自只改自己那份文件。用户在前台看不到变化时，用 mtime 判定，不要猜：

```bash
find . -mtime -2 -type f -not -path '*/runtime/*' -printf '%TY-%Tm-%Td %TH:%TM %10s %p\n' | sort -r | head
```

- 用户说「刚改过」而前台读的那份 mtime 还是几年前 ⇒ 他改的是另一个副本。
- 再比 `include/config.php` 的库名/库用户：相同即「同库重复副本」，删掉不影响数据。

删除多余副本前四查，漏一条可能删掉别人还在用的入口：

```bash
grep -rnaE 'href="(/|\.\./)?<目录>/|src="(/|\.\./)?<目录>/|action="(/|\.\./)?<目录>/' \
     --include=*.php --include=*.htm . | grep -v '^\./<目录>/'      # 空=无引用
grep -rnE 'location.*<目录>|alias.*<目录>' /www/server/panel/vhost/nginx/<vhost>.conf   # 空=无
tar czf /www/backup/<站>-dup-$(date +%Y%m%d-%H%M%S).tar.gz <目录>
tar tzf <上一步的包> | wc -l        # 与 find <目录> -type f | wc -l 对齐后再 rm -rf
```

删完验：旧路径 404、首页 200、后台页 200。

**验收后台页要数表单元素，不要 grep 菜单字样**：这类站把广告槽显示成业务名（高手外链 / 开奖下横条 / 金字塔预测 …），
grep「广告管理」会一无所获而被误判成页面坏了；`grep -c '<form\|<textarea' page.html` 为 0 才是真坏。

### 1.2 后门里的旧路径是最有价值的线索

后门硬编码的绝对路径（如 `/www/wwwroot/luntan/<另一站>/bbs/...`）若在本机不存在，说明整套工具是在另一套同源代码上准备好的再搬过来。据此可反查同源站群，比逐个文件读代码快得多。

## 2. 清理纪律：备份 → 隔离 → 重扫（不要直接 rm）

```bash
cd /www/wwwroot/<站根>
tar czf /www/backup/<站>-preClean-$(date +%Y%m%d-%H%M%S).tar.gz .      # 清前快照
Q=/www/backup/<站>-quarantine-$(date +%Y%m%d-%H%M%S); mkdir -p $Q
# 逐个 mv（保留原目录结构），不要 rm：用户可能要先取证/对比官方源
mv <后门文件> $Q/...
```

- 攻击者留下的日志（`url.txt`、`zz_*.txt`，常见几百 KB）也一起隔离：里面是抓到的参数/回显，属证据。
- 隔离完**必须重扫到 0** 才算清完；只删了肉眼看到的那几个，第二天又会被同一入口写回来。
- 清理后立刻验站点：首页 200 + 后台登录页可达 + 日志里无 `Fatal error`/`Access denied`。
- 只清这站不够：同机其它站、crontab（注释为 `# mypanel-managed` 之类要核实来源）、`.user.ini` 都要扫一遍。

## 3. 定位数据库配置（老 PHP 站常见「两份配置」）

```bash
grep -rn "mysql_connect\|new mysql(\|mysqli_connect" --include=*.php . | head
grep -rn "config.php\|apidbconfig" --include=*.php . | grep -v '^./include/config.php' | head
```

典型结构：

| 文件 | 给谁用 | 变量 |
|---|---|---|
| `include/config.php` | 主站（`include/global.php` 里 `require_once("config.php")` → `new mysql($mydbhost,...)`） | `$mydbhost/$mydbuser/$mydbpw/$mydbname/$mydbcharset` |
| `include/apidbconfig.php` | 只被几个 `*apiext.php` / `ceshi.php` 引用 | `$servername/$dbusername/$dbpassword/$dbname/$dbcharset` |

**只改一份是常见的错**：页面能开，但注册/登录/充值/上传这些 AJAX 接口全报「账号或密码错误」或 500 —— 它们连的还是旧库。改之前先 `grep -rn` 列出所有消费者，改完两处都跑 `php -l`。

字符集：这套老 GBK 程序要 `$mydbcharset="gbk"`（`gb2312` 是子集，遇生僻字会掉字，统一成 `gbk`）。库与连接都用 gbk 才不会乱码；改成 utf8mb4 需要连 `header(charset=)`、`iconv()`、`ereg()` 全套一起改，别动。

## 4. 导入 GBK dump：最常见的「导完还是空库」

**根因：dump 文件头带 `CREATE DATABASE` + `USE`**，用站点账号导入时它切到旧库名，权限不足 → 后面所有 `CREATE TABLE` 全部失败，面板却提示「导入完成」。

```sql
CREATE DATABASE /*!32312 IF NOT EXISTS*/ `old.com` /*!40100 DEFAULT CHARACTER SET utf8 */;
USE `old.com`;
```

判定：`grep -an "^USE \|CREATE DATABASE" dump.sql`；再看 `select count(*) from information_schema.tables where table_schema='<新库>'` 是否为 0。

修法与正确命令：

```bash
sed -e 's/^CREATE DATABASE .*`<旧库>`.*$//' -e 's/^USE `<旧库>`;/USE `<新库>`;/' dump.sql > fixed.sql
mysql --no-defaults --default-character-set=gbk -h127.0.0.1 -u<用户> -p'<密码>' <新库> < fixed.sql
```

- **`--no-defaults` 必须是第一个参数**：本机 `/etc/my.cnf` 的 `[client]` 段常带 `bind-address`，放后面会直接 `unknown variable 'bind-address=127.0.0.1'`，看着像连接串写错。
- `--default-character-set=gbk` 导出、导入两端都要带，漏了就是经典乱码。
- 以后导出单库用 `mysqldump <db>`（**不加 `--databases`**），文件里就不会有 `CREATE DATABASE`/`USE`。

### 4.1 验收：中文要转码判定，别被终端骗

终端是 UTF-8，GBK 数据直接 `mysql -e` 出来必然显示成 `����Ա`，**这不等于数据坏了**：

```bash
mysql ... -N -e "select username from admin; select title from about limit 3" | iconv -f gbk -t utf-8
```

转码后能读出正常中文（`管理员`/`充值与购买规则`）才算真通。

- 一个库里混着 `gbk_chinese_ci` 与 `utf8/utf8mb4_general_ci` 的表是**原库就这样**，不是导入坏了；连接统一 `SET NAMES gbk` 时 MySQL 会自动转换，实测中文正常。
- 必查四件：表数量与预期一致、关键表行数（`bbs_users`/`admin`/`system`）、后台管理员账号能读到、站点首页 200。

### 4.2 一个库里混着 gbk / utf8 / utf8mb4 —— 写中文必须按列字符集给字节

老站常见：全库 default gbk，但 `bbs_users.uname` 是 **utf8mb4**、`admin.username` 是 **gbk**、
另一些表是 utf8。直接用「连接 charset = 目标列 charset」的思路写中文会报：

```
ERROR 1366 (HY000): Incorrect string value: '\xCA\xF7\xB7\xA2\xB2\xC6' for column 'uname'
```

正确做法：先查列字符集，再给对应字节的十六进制字面量（binary → 列字符集只做字节拷贝/校验，最稳）：

```bash
mysql -N -e "select TABLE_NAME,COLUMN_NAME,CHARACTER_SET_NAME from information_schema.columns
             where table_schema='<库>' and column_name in ('uname','username')"
python3 -c "s='摇钱树发财'; print(s.encode('utf-8').hex().upper()); print(s.encode('gbk').hex().upper())"
# utf8mb4 列用 utf8 字节，gbk 列用 gbk 字节
UPDATE bbs_users SET uname=0xE69187E992B1E6A091E58F91E8B4A2 WHERE id=1;   -- utf8mb4
UPDATE admin     SET username=0xD2A1C7AECAF7B7A2B2C6             WHERE id=1;   -- gbk
```

读回来核对时也要用对的客户端字符集：utf8mb4 列用 `--default-character-set=utf8mb4`，gbk 列用 `gbk | iconv -f gbk -t utf-8`。

### 4.3 老 PHP 后台的管理员往往不在 `admin` 表

本例后台登录实际查的是 **`bbs_users` 里 `role in (1,2)` 的记录**：

```php
$sql="select * from bbs_users where 1=1 and uname='$username' and role in (1,2)";
```

`admin` 表只被 `global.php` 用来取显示名。**改密码只改 admin 表 = 完全无效**。
改之前先 `grep -naE "select .*from (admin|bbs_users)" <后台>/login.php` 确认查的是哪张表。

改完必须用真实登录流程验（页面 gb2312，用户名要按 GBK 提交）：

```bash
curl -s -c jar -X POST --data-binary 'username=%D2%A1%C7%AE%CA%F7%B7%A2%B2%C6&pwd=<新密码>' "$BASE/522660/login.php?t=2"
# 期望 alert('登陆成功！')
curl -s -b jar -o /tmp/i.html -w '%{http_code} %{size_download}\n' "$BASE/522660/admin_index.php"
# 期望 200 且页面是后台框架（约 4.5KB），不是「会员已过期」的 1110B
```

- **登录 URL 少一个 GET 参数就是静默无效**：必须 `login.php?t=2` 才进校验分支；POST 到 `login.php` 什么都不发生，
  随后所有后台页弹「请重新登陆」——看着像 session 坏了，其实是根本没登录。抓到 `alert('登陆成功！')` 才算登进去。
- **session 门常常只弹 JS 不 `exit`**：`check.php` 里 `if($_SESSION["admin"]==""){echo "<script>alert('请重新登陆')</script>";}`
  后面没有 `exit;`，未登录的 POST 照样会跑到 `file_put_contents`。用 md5 对比证明，再补 `exit;`：

```bash
F=<被写的文件>; S1=$(md5sum $F|cut -d' ' -f1)
curl -s -X POST -d 'bcontent=HACKTEST&Submit=x' "$BASE/<后台>/add_ache.php?tx=a" >/dev/null
[ "$S1" = "$(md5sum $F|cut -d' ' -f1)" ] && echo 已拦截 || echo 仍有洞
```

修完双向都要验：未登录 POST 文件不改（md5 相同）+ 正常登录后表单仍能提交成功。

## 5. 验收三条（缺一条就不算接上）

```bash
curl -s -o /dev/null -w '%{http_code} %{size_download}\n' -H 'Host: <域名>' http://127.0.0.1/<路径>/
curl -s -H 'Host: <域名>' -X POST -d 'p=bbslogin&k=<api_key>&username=x&userpwd=y' http://127.0.0.1/<路径>/bbsapiext.php
mysql --no-defaults -h127.0.0.1 -u<用户> -p'<密码>' -N -e "select count(*) from information_schema.tables where table_schema='<库>'"
```

API 返回 `{"reflag":-1,"reinfo":"账号或密码错误…"}` 是**好事**：说明连接与 SQL 都通了，只是密码不对。返回 `Access denied for user` 才是配置/权限问题。

## 坑

- **`grep -l` 搜不到不等于干净**：GBK 文件、超长单行（几百 KB 的模板文件）都会让常规 grep 失手，配合 `php -l` 与 `head -c 400` 逐个看。
- **改 GBK 文件不要用 UTF-8 整体重写**：会破坏中文注释与字符串。用 Python `open(...,'rb').read().decode('latin-1')` → 正则替换 → `.encode('latin-1')` 写回，或 `sed` 只改 ASCII 片段。
- **`systemctl is-active` 对面板/包管理器拉起的进程可能显示 inactive**：以 `ss -lntp` 的 pid 与 `ps -o lstart` 为准（同机装了两套 mysqld/mariadb 时尤其明显）。
- **面板的「导入成功」不可信**：以 `information_schema.tables` 的计数为准，导完立刻数表。
- 上线前把 `display_errors` 关掉：这类老站默认开着，报错页会把绝对路径与 SQL 结构直接吐给公网。
- **后台保存会削掉文件里的反斜杠**：`str_replace("\\", '', file_get_contents($f))` 会把 `\'` 之类的转义一起吃掉，
  贴带转义引号的 HTML 保存后可能直接 `Parse error`。每次经面板保存后立刻 `php -l <被写的文件>`。
