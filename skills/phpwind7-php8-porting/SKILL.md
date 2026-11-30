---
name: phpwind7-php8-porting
description: "Use when porting PHPWind 7 to PHP 8+ or its admin login."
---

# PHPWind 7.3.2 福吧版：PHP 8 移植 + 后台登录

两个独立但同源的技能点。A 进后台，B 把整站跑到 PHP 8.1+。

## A. 后台登录（解开「所有后台写入静默失败」）

现象：口令正确但返回 ~16KB 页面、`Set-Cookie` 里 `b56a8_AdminUser` **先下发再被 deleted**、后续后台页全回登录页 ⇒ 所有"面板写入"其实都打在登录页上。

必须同时满足（缺一即被拒）：

1. **口令源 = `pw_members`，不是 `pw_administrators`**
   - `pw_administrators` 只有 `uid,username,groupid,groups`，**没有 password 列**；后台校验的是会员表口令。`groupid=0` = 创始人级。
   - 报错原文 `密码或安全问题错误` + `您还可以尝试N次` ⇒ 命中说明口令源搞错了，**别再连试**（会锁号）。
2. **必须带隐藏字段 `Login_f`**：HTML 写作 `<INPUT TYPE="hidden" name="Login_f" value=1>`（value 无引号）⇒ `name=".." value=".."` 正则会漏掉。
3. **表单动作是 `admin.php?&verify=<自签>`**，不是裸 `admin.php`。
   - 成功特征：响应仅 ~212B 跳转页 + `b56a8_AdminUser` 生效；随后后台页 >10KB。
   - `admin/admincp.php` 另有 Referer host 校验。

**站点级限速**：`论坛设置:刷新不要快于 3 秒` ⇒ 间隔 <3s 的请求被静默丢弃（回登录页或空页），极易误判成口令/权限问题。自动化请求按 **≥5 秒**节奏。

## B. 附件上传链的死因（排查提示）

`require/postfunc.php:471 postupload()`：三分支全依赖 PHP 上传临时文件（`move_uploaded_file` / `copy` / `writeover(readover($tmp))`）⇒ **`open_basedir` 一开，`/tmp/phpXXXX` 读不到 ⇒ 三支全败**，报错却写成「附件目录不可写(777)」（误导）。改 `db_attachname` 到任何可写目录都无效。
- 另有两道硬拦：`eregi("\\.php$",$filename)` 直接 `exit`（`.php5`/`.phtml` 可绕）；`attachment_` 前缀走 `preg_replace('/(php|asp|...)/i','scp_\1')` 中和，`photo_0`/`face_0` 前缀不中和。
- 运行时取 `global.php:118 $attachdir = R_P.$db_attachname`，值来自缓存 `data/bbscache/config.php`（非直读库）⇒ 改库后必须重建缓存。
- `config[attachname]` 只能填**已存在**的目录名；`admin/settings.php:663` 正则 `^[a-zA-Z0-9_]+$` 禁 `/`（仅目标目录不存在时触发）。
- 配置保存循环 `admin/settings.php:948-971`（`config[<k>]`→`db_<k>`，**仅值变化才 UPDATE**）；缓存重建入口 = `adminjob=updatecache` 页内 `action=cache` 表单。

**写文件能力**：`writeover()`（`require/common.php:75`）= `Pcv()`（只拦 `http://`、`\0`、`..`）+ `touch()` + `fopen('rb+')` + `fwrite()` + `@chmod(0777)` ⇒ 可创建/覆写任意站内路径。

**POP**：全树唯一魔术方法 `Element::__destruct`（`element.class.php:826`）→ `ElementCache::updateFiles`（`elementcache.php:124`）→ `writeover($this->file, …)`。
- 加载 Element 的页：`index.php / sort.php / admin/modepage.php / admin/rebang.php / admin/modepush.php / mode/o/*`。
- `admin/modepage.php` 在部分实例恒 **0B**（Fatal 被 `display_errors=Off` 吞）⇒ 与会话无关，判死。
- `admin/rebang.php` 的 `unserialize` 吃 `pw_config` 的 `nf_*` 行，但写入侧 `serialize($custom)` 固化数组结构 ⇒ 注不进对象。
- 优先试 `mode/o/m_diary.php:37`：**裸** `unserialize($o_uploadsize)`（无 `(array)` 强转）+ 同请求已加载 Element 类。

## C. PHP 8.1+ 移植配方（已跑通前台）

规模：446 个 PHP 文件。实测不兼容：`mysql_*` 30 处/3 文件、`ereg/eregi` 61 处/21 文件、`split` 2、`get_magic_quotes_gpc` 5、`mysql_escape_string` 1；**`each()` / `create_function` / `$HTTP_RAW_POST_DATA` / `utf8_encode` / `money_format` 均 0 处**（工作量可控）。

1. **兼容垫片** `require/compat_php8.php`：`mysql_*` 全套 → mysqli（connect/pconnect/select_db/query/unbuffered_query/fetch_array|assoc|row|object/num_rows/num_fields/field_name/affected_rows/insert_id/error/errno/close/get_server_info/escape_string/real_escape/free_result/data_seek/result/set_charset/ping/list_tables/tablename），用 `$GLOBALS['__pw_my']` 兜连接句柄；补 `MYSQL_ASSOC/NUM/BOTH`、`MYSQL_CLIENT_*`、`get_magic_quotes_gpc()=false`、`set_magic_quotes_runtime()` 空实现。在 `global.php/admin.php/install.php` 顶部各 require 一次。
   - `if(!function_exists('f')) function f(){}` 是**语法错误** ⇒ 写成 `if(...){ function f(){} }`。
2. **`data/sql_config.php` 的 `$database` 保持 `'mysql'`**（走垫片）；写 `mysqli` 会加载 `db_mysqli.php` 并报 `mysqli_query(): Argument #1 must be of type mysqli, int given`。
3. **机械替换**：`ereg/eregi`→`preg_*`（**按引号整体取模式串，不要按逗号切** —— `{2,3}` 会被切坏）；`split/spliti`→`explode`；删 `set_magic_quotes_runtime(0)` 行；`=& new`→`new`；删 `unset($this)`；`$var{n}`→`$var[n]`；`xml_set_object($p,&$this)`→`$this`。
4. **建库**：`lang/install_wind.sql`（先 `TYPE=MyISAM`→`ENGINE=MyISAM`、`TYPE=HEAP`→`ENGINE=MEMORY`）；导入时 `SET SESSION sql_mode=''`（否则严格模式报 `1364 NOT NULL 无默认值`）；`--default-character-set=gbk`。
5. **配置缓存** `data/bbscache/config.php`：从 `pw_config` 重建；**一批键必须输出为 `array(...)` 字面量**（先 unserialize 再导出），名单：`db_hackdb db_bbstitle db_windpost db_windpic db_styledb db_floorname db_creditlog db_sitemsg db_creditpay db_sellset db_modes db_modepages db_question db_answer db_enhideset db_shortcutforum db_advertdb` + `_CREDITDB`。漏了会现 `Cannot access offset of type string on string`。生成脚本里别把函数命名 `exp()`（撞内置）。
6. **安装判定**：`global.php:9 file_exists('install.php') && ObHeader('install.php')` ⇒ 装完把 `install.php` 改名移走。
7. **管理员**：`pw_members` 插 uid=1（`groupid=3`）+ `pw_administrators` 插 `(uid,username,groupid,groups)`（`groupid=0`）。会员表**没有** `lastvisit` 列。

### PHP 8 严格性三连（会一条条冒出来）
1. **裸下标** `$x[word]`（含模板 `{{$GLOBALS[db_menuinit]}}`）⇒ `Undefined constant` ⇒ 加引号。
2. **`int - string`**：空串参与算术（`$timestamp-$lastvisit>$db_onlinetime`）⇒ 在 `global.php` 前部做数值归一化。
3. **字符串当数组取值**：游客态 `global.php:213 $winddb = ''` ⇒ 改 `array()`；`$groupdb/$forum` 同类，`is_array()` 兜底。

### 血泪纪律
- **绝不要对全树做无差别正则批量给裸下标加引号**：会改掉双引号串/heredoc 里的 `$var[key]`，一次搞崩 297 个文件。只限 `{{...}}` 占位符内部，或精确到行。
- **`cp -a` 回滚会一并复原 `data/sql_config.php` 与 `global.php` 补丁** ⇒ 每轮恢复后重打（`$database='mysql'`、垫片 require、数值归一化块、`$winddb = array()`）。
- 改完跑**全量 `php -l`**，这是唯一可靠的"没改坏"判据。

## D. 复刻被入侵过的站的纪律
从目标站抓的源码 = 别人改过的源码，**可能带后门**（常见残留：`xxx--.php`、`xxx屏蔽.php` 这类改前备份副本）。
- 必须拿**原厂安装包**逐文件 md5 比对，差异清单才是完整足迹；明面扫（危险函数 + `$_POST/$_GET`）只排除低级后门，不能"洗清"。
- 数据（DB + 附件 + `data/bbscache/*.php` + `data/style/*.php` + `hack/*/data/*`）单独扫完再导入。
- 上线后立即存一份干净的文件 md5 基线，之后定期比对。
