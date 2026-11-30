---
name: re-lab-toolkit
description: "Use when reversing a website or binary target."
---

# /root/re-lab 逆向实验台

预装好的分析环境，**先看这里再动手**，不要重新搭。venv：`/root/re-lab/venv/bin/python`

## 工具链（已装）
angr 9.2.213 · claripy · z3-solver · capstone · keystone · unicorn · frida 17 · pyelftools · pefile · lief · pycryptodome · pyxdia/pyxbe/pydemumble

## 现成脚本

- `webrecon.py <url> --out <dir>` —— 网站第一分钟侦察：外部脚本（体积/熵/混淆特征）、内联脚本熵、`_0x`/`debugger`/obfuscator.io、WASM 检测、**sourcemap 直取**、常见端点探测
- `resniff.py <bin>` —— capstone 扫 `cmp/sub reg,imm` + 紧邻 `jcc` 模式，拿立即数试跑（常量比较型一发命中）
- `keygen.py <bin>` —— 扫机器码字节提取校验常量，批量生成序列号
- `solve2.py <bin>` —— z3 约束求解（算法型，如 djb2 变体 `h*33^c`）
- `solve_angr.py <bin>` —— angr 符号执行，靶向成功串引用点，不逆算法
- `bypass.sh` —— gdb 运行时绕过（自动算 PIE 基址 + 硬编码偏移断在 cmp，改寄存器）

## 逆向判定顺序（重要）

1. **先测前端有没有真防护** —— `webrecon.py` 一把梭。有 sourcemap 就直接读源码，成本最低
2. **判断逻辑在不在客户端** —— 0 混淆 0 反调试 = 工作量从“对抗”降为“梳理接口”
3. **抓真实请求，不猜接口名** —— 从 index.html / 内联脚本提调用点，比枚举文件名可靠
4. **把字段结构全量 dump 再分析** —— 参数空间是扫出来的（如 type=1..15 全试），不是猜的
5. **业务规则从数据反推 + 找边界样本验证** —— 阈值靠定位临界样本确认，不靠“看起来像”
6. **所有时效性结论显式标注** —— 分页上界/限流/周期都会变，写死就是埋雷

## 已完成的目标分析

### gaga28.com（嘎嘎28网）—— 全彩种接口

**文档**：`docs/gaga28-全彩种接口逆向报告.md`（主）、`docs/gaga28-逆向分析报告.md`
**代码**：`gaga28_lots.py`（8 彩种全支持）、`gaga28_client.py`（加拿大28 专用详尽版）

核心结论：**站点有两条数据通道，千万别假定接口统一**

- **通道 A（AJAX JSON）**：仅加拿大28，`gengduo.php?page&type` 可翻页拿历史
- **通道 B（服务端渲染）**：其余 7 个彩种，数据直出 HTML `<table>`，只能解析 HTML

8 彩种 → 8 个不同接口名（无一重复）：

```
加拿大28      /index.php    api/ajax1.php
台湾宾果28    /tw28.php     api/ajax.php
澳洲28        /az28.php     api/ajax2.php
澳洲幸运5     /azxy5.php    api/azxy10.php     (10球！)
加拿大极速28   /jndjs28.php  api/jndjs.php
宾果幸运28    /bgxy28.php   api/bgxy.php       (404，只能拿历史)
美洲28        /mz28.php     api/meizhou.php
加拿大西部28   /jndxb28.php  api/jndxb.php
```

**必踩的坑（代码里已处理）**：

1. `code` 分隔符不统一：ajax1 用 `+`，其余用 `,`；azxy10 还零填充两位（`02`）
2. `qi` 是 str、`next.qi` 是 int —— 类型不一致，统一成 str
3. UTF-8 BOM → 必须 `decode("utf-8-sig")`
4. `next.sec` 可为负；**澳洲幸运5 的 sec 冻结**（-728 万秒，两次采样不变）
5. **azxy5 历史表渲染的是加拿大28 的数据**（站点串台 bug）→ 抓取必须校验期号归属量级
6. `action`/`number` 是遗留参数，服务端**忽略**；GET 裸请求即可
7. 分页上界持续增长（当日两次实测 930 → 933）；`MAX_PAGE` 只作二分起点，用 `last_page()`
8. **首行语义因 type 而异**：`ajax1.qi`=最新已开奖期、`next.qi`=待开奖期。
   `gengduo type=1` 首行 == `qi`（已开奖，600/600 行有 opentime）；
   `gengduo type=3` 首行 == `next.qi`（待开奖占位 `js='等待开奖中'` `jg='--'`），
   跨期瞬间（sec 转负）也不回填，只会整体平移。
   **判定必须用 `opentime`，不能用期号**（期号跨期前后都指向“下一期”）。
   已落地：`predictions()` 默认 `skip_pending=True` 自动剥掉；`pending_qi()` 区分两个期号
   `drawn_only()` 对 type=1 过滤 0 条，只对 type=3 有效；已加 `pending_qi()` 区分两个期号

**规则（已实测 280 行 0 不符）**：3 球玩法统一 `和值 >= 14 为大`、`sum%2 为单`；加拿大28 周期 210s。

### re-lab 二进制靶子

crackme（常量比较，序列号 `0x5A17F00D`=1511518221；注意 `crackme.c` 注释里的 1511510029 是错的）· crackme2（djb2 变体，`h=0x1505` 起，8 字符 → `0xDEADBEEF`）· packed/unpacked 对比（md5 相同即脱壳正确）

### ThinkCMF X1.6 / ThinkPHP 3.2.3 靶场 —— Web 覆盖链（一条龙，实测全通）

识别：`X-Powered-By: ThinkCMF` + 报错页吐绝对路径（`APP_DEBUG` 没关）+ `data/conf/db.php` 可读。

**链子（按顺序做，别跳步）**

1. **探 `ContentController::fetch()` 直通方法**：`Common\Controller\HomeBaseController`、`AdminbaseController`、`Comment\WidgetController`、`Api\PluginController` 都有
   `fetch($templateFile,$content,$prefix)`。`content` 非空即跳过认证 → `Think\View::fetch` → `Hook view_parse` → **`eval('?>'.$content)`** = 未授权代码执行。
   触发：`?g=admin&m=public&a=fetch&templateFile=public/index&prefix=x&content=<php>...</php>`。
2. **「先访问 login 再 POST dologin」**：`Admin\Controller\PublicController::dologin` 开头检查 session `__SP_ADMIN_LOGIN_PAGE_SHOWED_SUCCESS__`，没访问过登录页就返回 `login error!` —— 直接 POST 永远是 login error，别误判成密码不对。
3. **被前端网关挡时用参数重复绕过**：PHP 取同名参数**最后一个**，WAF 取**第一个**。`a=login&a=fetch` → WAF 见 login 放行、PHP 执行 fetch。
4. **`content`/`templateFile` 被拦时用二次解码**：`application/Common/Behavior/UrldecodeGetBehavior` 对 `$_GET` 再 urldecode 一次 → 参数名写 `con%74ent`、值本体照样编码，WAF 认不出、程序认得。
5. **密码算法**：`sp_password($pw) = "###" . md5(md5(AUTHCODE . $pw))`，`AUTHCODE` 在 `data/conf/db.php`。目标可能是旧算法 `substr(md5(DB_PREFIX),0,12).md5($pw).substr(md5(DB_PREFIX),-4,4)` —— **先读源码确认是哪一种**，别照搬网上的 X1.6 写法。
8. **会话伪造**：`session.save_path` 为空时 PHP 落到 `/tmp`，可写 `/tmp/sess_<id>` 内容 `ADMIN_ID|i:1;name|s:5:"admin";`，直接用 `PHPSESSID=<id>` 进后台（uid=1 免权限校验）。
   **★ 会话 ID 必须是纯 `[a-zA-Z0-9]`**：PHP 会话 ID 字符集为 `a-zA-Z0-9,-`，用下划线（如 `hm_no_pw`）会被**静默丢弃**、重建一个新 ID，表现为“伪造成功但页面未登录”。先用字母数字 ID。
   伪造会话是**绕过密码**的最优解：不需要知道也不修改口令，业务侧无感；比改库重置密码更安全（可验证后即删）。
9. **不要迷信弱口令**：若管理员口令强，仍有三条路绕过密码 —— ①未授权 RCE 本身、②伪造会话、③直接改库 `jz_users.user_pass`（算法已知）。弱口令只是“多一条路”，不是入口。
7. **后台拿权限**：`g=admin&m=user&a=index`（管理员列表）、`m=rbac&a=index`、`m=backup&a=index`（**可拖全库**，比写马更适合取证）。

**必踩的坑**

- **写 payload 时 `fetch` 的 `content` 会被 urldecode 两次**：base64 里含 `+` 会被解成空格 → 落盘文件损坏且报 `Unexpected character in input: '\xNN'` / `syntax error, unexpected ']'`。**用 `hex2bin()` 传 hex**（0-9a-f 免疫 url-decode），别用 base64。落盘后一定 `md5sum` 对比本地。
- **`a=fetch` 带 `templateFile` 就 404「模板不存在」**：`AdminbaseController::parseTemplate` 里 `if(false===strpos($template,'/')) $template=CONTROLLER_NAME.'/'.$template;`，给 `templateFile` 加斜杠（`public/index`）即绕过；`content` 非空时该文件根本不读。
- **报错页的 `模板不存在:` 路径直接泄露 web root**，不用瞎猜目录。
- **`system`/`shell_exec`/`popen`/`proc_open` 常被 disable**，但 `exec`/`passthru` 往往还在 —— 落马前先 dump `ini_get('disable_functions')` 和 `open_basedir`，再挑函数。写马时把 `l=`(scandir) / `f=`(file_get_contents) 一起带上，省得反复投放。
- **`open_basedir` 生效时**（`.user.ini` 里写死）只能在自己站目录+/tmp 内活动；宝塔的 `/www/server/panel` 是 root-only，**web 层拿不到 root**，别把 RCE 说成 root。
- **软链接/目录探测用 `curl -w %{http_code}` 区分**：TP 的 `无法加载控制器` 404 vs nginx 的纯 404 长度不同，能判断控制器是否存在。

## 通用教训

- **多目标站点逆向最容易犯的错是假定接口统一**：先把彩种×接口矩阵铺满再写代码
- **必须校验数据归属**：正是靠期号量级比对才抓出 azxy5 串台 bug
- 用 `/root/re-lab/venv/bin/python`，别用系统 python
- **写死的边界常量会过期**：gaga28 的 page 上界 09-17 半夜实测 930，同日上午已 933。该目标已改用动态二分 `last_page()`
- 同一个报错可能是多种成因：`Expecting value: line 1 column 1` 既可能是 **UTF-8 BOM**（需 `utf-8-sig`）也可能是**空响应**。先看字节再下结论
- 分析结论要落成文档，不要只堆在 `/tmp`（现场残留会被清）

## 产物位置

- `/root/re-lab/docs/` —— 分析报告
- 现场抓取数据（如 gaga28 的 `/tmp/gaga/`、`/tmp/gaga_all/`）放 /tmp，**清理期会丢，重要数据要拷进 re-lab**
