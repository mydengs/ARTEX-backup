# 宝塔面板（BT-Panel 13.1.0）台账

## 入口
- 面板端口 `34387`，实际登录入口 **`https://43.255.159.10:34387/762357f5`**（入口随机串在 `/www/server/panel/data/admin_path.pl`，值是 `/762357f5`）
- 用户名 `gquol9jo`

## 404 陷阱：UA 还是入口路径
面板 `BTPanel/__init__.py` 里 `uri_match` 只放行 `^/[\w_\./\-]*$`，且 `check_client_info()` 对不��� `Mozilla` 的 UA 一律当陌生客户端。
**探测面板不要用裸 curl** —— 不带浏览器 UA 时即使路径正确也返回宝塔伪造的假 nginx 404（`<title>404 Not Found</title>` 146 字节），会误判成“入口未知/面板没开”。
```
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
curl -sk -A "$UA" https://127.0.0.1:34387/762357f5   # => 200，<title>宝塔Linux面板</title>
```
判定确实登录页的凭据：页面里同时出现 `name="username"` 和 `name="password"`。

## 凭据存储（13.x 双层）
- **不是** `/www/server/panel/data/default.db`（那是旧版残留，`sites`/`users` 表为空或模板数据）
- 真正在用的：`/www/server/panel/data/db/panel.db` 的 `users` 表，字段 `id,username,password,login_ip,login_time,phone,email,salt`
- 站点在 `/www/server/panel/data/db/site.db`（`sites` + `domain` 表），站点配置文件在 `/www/server/panel/vhost/nginx/*.conf`
- 口令格式 `BT-0x:<AES>`，内层是 MD5。解密（当面板环境可用时）：
```bash
cd /www/server/panel && ./pyenv/bin/python3 -c "
import sys; sys.path.insert(0,'/www/server/panel'); sys.path.insert(0,'/www/server/panel/class')
from PluginLoader import db_decrypt
print(db_decrypt('<BT-0x 后面的串>')['msg'])"
```
解密依赖 `data/panel_secret_key.json`，该文件不变则哈希可直接移植；否则还原旧哈希会登不上。

## 备份/还原面板密码（用户常要求先备份、他手动改、再还原）
1. 备份目录 `/root/bt-pass-backup_<ts>/`，`chmod 700`
2. 存：`panel.db.orig`（整库）、`users_table.sql`（可独立还原）、`cred.txt`、`admin_path.pl.orig`、`a_pass.pl.orig`
3. `users_table.sql` 必须自带 `DROP TABLE IF EXISTS users;` + 显式 `INSERT INTO users (...) VALUES (...);`。
   `sqlite3 .dump` / `.mode insert` 在本机 sqlite 版本上不生成可重放的 INSERT（`-insert` 参数不存在，`.dump users` 会带 `CREATE TABLE` 导致对已有库报 `table users already exists`）—— 用 `select` 拼 `INSERT`，逐字段加引号。
4. 还原脚本流程：`systemctl stop bt` → `cp $DB ${DB}.before_restore.<ts>` → `DROP TABLE IF EXISTS users` → 灌 SQL → 还原 `a_pass.pl`/`admin_path.pl` → `systemctl start bt`
5. **动手前先把用户改后的新密码另存一份**（`/root/bt-pass-userchanged_<ts>/`），否则还原即不可逆丢新密码。
6. 还原后校验三层：字符串比对 `select password`、`db_decrypt` 内层 MD5 一致、带 UA 请求入口返回 200。
7. 只 DROP/重建 `users`，站点表、数据库表、计划任务一概不动；还原后复查 `site.db` 的 `sites` 行数是否未变。

## 面板改了密码但登不上的排查顺序
1. 先按上面 UA 方式请求入口 —— 404 很可能只是 UA 问题，不是密码问题
2. 比对 `users.password` 是否等于备份值
3. 检查 `data/panel_secret_key.json` 是否被重装/重置（变了则旧哈希废）
4. 面板服务状态：`systemctl is-active bt`，端口 `ss -lntp | grep 34387`
