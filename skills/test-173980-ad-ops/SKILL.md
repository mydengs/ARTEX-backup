---
name: test-173980-ad-ops
description: "Use when touching /www/wwwroot/test (173980.com) ads."
---

# /www/wwwroot/test（173980.com）运维

## When to Use

- 路径 `/www/wwwroot/test`、`20261029.6388999.com`、`173980.com`
- 「广告不生效」「广告清空后前台还在」「恢复广告」
- 该站后台 `abab8/admin_index.php` 相关操作

## 档案

| 项 | 值 |
|---|---|
| 宿主 | `136.0.5.81`（本机宝塔） |
| vhost | `/www/server/panel/vhost/nginx/20261029.6388999.com.conf` |
| server_name | `20261029.6388999.com`、`6888999.com.6388999.com`、`*.wanda01..03.chinamedcare.org`（**不是** `6388999.com`，那个是 daohang.1hao 站） |
| root | `/www/wwwroot/test` |
| 后台 | `/abab8/`，账号 `admin` / `ff168168`（`admin` 表明文，登录必带 `?t=2`） |
| 数据库 | `ht_183580bbs1_to`@127.0.0.1（gbk），口令见 `include/config.php` |

本机 curl 验站必须带 Host 头，否则被 btwaf 返 444：

```bash
curl -sk -H 'Host: 20261029.6388999.com' http://127.0.0.1/
```

## 广告机制（文件式，不走数据库）

后台「广告管理」= 字符串替换改写 `include/add_data.php`（14 个槽，无开关变量；**值为空即前台不输出**）。

| tx | 位置 | 变量 |
|---|---|---|
| gg | 高手外链 | `$addhtmltxtgg` |
| a | 开奖下横条 | `$addhtmltxta` |
| b | 金字塔预测 | `$addhtmltxtb` |
| c | 绝杀一肖 | `$addhtmltxtc` |
| d | 双波中特 | `$addhtmltxtd` |
| e | 平特一肖 | `$addhtmltxte` |
| f | 36码中特 | `$addhtmltxtf` |
| g | 单双中特 | `$addhtmltxtg` |
| h | 七尾中特 | `$addhtmltxth` |
| i | 绝杀三肖 | `$addhtmltxti` |
| j | 精品图纸 | `$addhtmltxtj` |
| k | 帖内上部 | `$addhtmltxtk` |
| l | 帖内下部 | `$addhtmltxtl` |
| m | 帖子下部 | `$addhtmltxtm` |

基线（2024 原样）：`add_data.php` **570845 字节 / md5 3d3e2312a2940e94f1b7c0ef89720337 / 14 槽**，
对应首页 **595019 字节**；全空时 248 字节、首页 29607 字节。

### 恢复/回滚

原件两处，字节一致：

```bash
# 1) 本机快照
cp /www/backup/test-add_data.php.20261106-161444 /www/wwwroot/test/include/add_data.php
# 2) 用户放的整站源码包（2024-08-01）
tar xzf /www/wwwroot/test/backup/ht.173980web1.shop_20240801_184622.tar.gz -C /tmp ./include/add_data.php
```

恢复后：`chown www:www`、`php -l`、首页应回到 595019 字节。

### 坑（都踩过）

1. **这个站曾有两个完全相同的程序副本**：根目录 + `/www/wwwroot/test/bbs`（连同一个库、无任何页面引用）。
   在 `/bbs/abab8/` 清广告 → 只改 bbs 副本，根站首页纹丝不动。bbs 副本已于 2026-11-06 删除，
   备份在 `/www/backup/test-bbs-dup-20261106-162124.tar.gz`；不要重建。
2. `abab8/add_ache.php` 第 55 行 `str_replace("\\", '', file_get_contents(...))` 会把全文反斜杠删掉，
   保存含 `\'` 转义的 HTML 后可能语法错 → 报 500 先跑 `php -l include/add_data.php`。
3. `abab8/check.php` 原本只弹 alert 不 exit，**未登录也能 POST 改写广告**；已加 `exit;`，
   原版备份 `/www/backup/test-abab8-check.php.bak.*`。改任何 admin 页前先确认这句还在。
4. 登录 URL 必须带 `?t=2`，否则无任何提示也不建 session。
5. `about/` 是空目录，访问 403，属历史遗留，可忽略。

## 验站三连

```bash
H='Host: 20261029.6388999.com'
curl -sk -H "$H" -o /dev/null -w 'front %{http_code} %{size_download}\n' http://127.0.0.1/
curl -sk -H "$H" -o /dev/null -w 'admin %{http_code} %{size_download}\n' http://127.0.0.1/abab8/admin_index.php
curl -sk -H "$H" http://127.0.0.1/ | grep -ac 'adddszt\|phuong'   # 有广告≈200+，关掉=0
```
