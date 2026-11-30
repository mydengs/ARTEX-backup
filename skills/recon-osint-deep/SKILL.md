---
name: recon-osint-deep
description: 需要深挖资产、找源站真实 IP、从 JS/代码仓库/日志里挖密钥凭据时调用。含源站绕过 CDN、GitHub/GitLab 泄露搜索、JS 密钥提取、error_log 挖掘——这些是"找到别人没找到的入口"的关键。
---

# 侦察与 OSINT 深挖（源站 / 密钥 / 泄露）

**适用**：目标在 CDN 后面、想知道真实 IP；或怀疑有密钥/凭据泄露；或需要扩展资产面。

**核心价值**：这些手法找到的东西**往往直接可用**（真 IP、可用 key、数据库密码），比漏洞挖掘见效更快。

---

## 一、找源站真实 IP（绕 CDN）

### 1.1 先确认是否在 CDN 后

```bash
dig +short target.com
# 若返回 Cloudflare / Akamai / CloudFront 的 IP → 在 CDN 后

# 检查 CNAME 链
dig CNAME target.com +short
dnsx -d target.com -cname -resp

# 看响应头
curl -sI http://target.com | grep -iE 'cf-ray|server|x-akamai|via|x-cache|cf-cache'
```

### 1.2 六种找源站方法

```bash
# ① 历史 DNS 记录（最有效）
# SecurityTrails / Censys / ViewDNS —— 查 CDN 接入前的 A 记录
curl -s "https://api.hackertarget.com/hostsearch/?q=target.com"

# ② 证书透明度日志
curl -s "https://crt.sh/?q=%25.target.com&output=json" | jq -r '.[].name_value' | sort -u
# 找直接暴露的 IP 或未走 CDN 的子域

# ③ 子域中找未走 CDN 的
subfinder -d target.com -silent | httpx -silent -cdn -o /tmp/all.txt
grep -v 'cdn' /tmp/all.txt     # 非 CDN 的子域，其 IP 可能就是源站

# ④ 邮件服务器（MX）常在源站
dig MX target.com +short
for mx in $(dig MX target.com +short | awk '{print $2}'); do
  dig +short $mx
done

# ⑤ 直接扫 IP 段 + Host 头匹配
# 先拿到该组织的 IP 段（ASN 查询）
curl -s "https://api.hackertarget.com/aslookup/?q=target.com"
# 扫 80/443，用 Host 头验证
for ip in $(seq 1 254); do
  r=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: target.com" --max-time 3 "http://1.2.3.$ip/")
  [ "$r" = "200" ] && echo "1.2.3.$ip -> $r"
done

# ⑥ SSRF / 被动 DNS / 代码泄露
# 应用 SSRF 打自己的域名，看解析到哪
# GitHub 搜配置文件里的 IP
```

### 1.3 验证是否真源站

```bash
# 用 Host 头访问候选 IP
curl -sI http://CANDIDATE_IP -H "Host: target.com" | head -5
# 返回目标站的内容 → 确认是源站（可能无 WAF，可直接打）

# 对比指纹
curl -s http://CANDIDATE_IP -H "Host: target.com" | md5sum
curl -s http://target.com | md5sum
```

**价值**：源站往往**没有 WAF**，之前被 CDN 挡住的攻击在这里全部可用。

---

## 二、JS 密钥提取

### 2.1 批量下载 JS 并搜

```bash
# 先抓所有 JS
katana -u http://TARGET -jc -d 3 -silent | grep '\.js$' | sort -u > /tmp/js.txt
wc -l /tmp/js.txt

# 批量搜敏感模式
while read -r u; do
  curl -s --max-time 10 "$u" | grep -oE '(api[_-]?key|apikey|secret|token|password|passwd|pwd|access[_-]?key|private[_-]?key|client[_-]?secret|auth[_-]?token)["'"'"']?\s*[:=]\s*["'"'"'][A-Za-z0-9_\-+/=]{8,}' | head -5 | sed "s|^|$u : |"
done < /tmp/js.txt
```

### 2.2 常见密钥格式（正则速查）

```
AWS AK      AKIA[0-9A-Z]{16}
AWS SK      [0-9a-zA-Z/+]{40}
Google API  AIza[0-9A-Za-z\-_]{35}
GitHub PAT  ghp_[0-9A-Za-z]{36}
GitHub OAuth gh[ous]_[0-9A-Za-z]{36}
Slack       xox[baprs]-[0-9A-Za-z\-]{10,}
Stripe      sk_live_[0-9a-zA-Z]{24}
JWT         eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+
私钥        -----BEGIN (RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----
阿里云 AK   LTAI[0-9A-Za-z]{12,20}
腾讯云      AKID[0-9A-Za-z]{32}
```

```bash
# 一次性全跑
curl -s "$JS_URL" | grep -oE 'AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|ghp_[0-9A-Za-z]{36}|sk_live_[0-9a-zA-Z]{24}|LTAI[0-9A-Za-z]{12,20}|AKID[0-9A-Za-z]{32}|xox[baprs]-[0-9A-Za-z-]{10,}' | sort -u
```

### 2.3 Source Map 还原源码

```bash
# 找 .map 文件
curl -s "$JS_URL" | tail -2 | grep -oE 'sourceMappingURL=.*'
curl -sI "${JS_URL}.map" | head -3

# 有 map 就能还原完整源码（含注释、内部路径、测试凭据）
# 用 source-map 工具或在线还原
```

### 2.4 验证密钥有效性（关键，别只报"发现密钥"）

```bash
# AWS
AWS_ACCESS_KEY_ID=xxx AWS_SECRET_ACCESS_KEY=yyy aws sts get-caller-identity

# Google
curl -s "https://maps.googleapis.com/maps/api/geocode/json?address=test&key=KEY"

# GitHub
curl -s -H "Authorization: token ghp_xxx" https://api.github.com/user

# Slack
curl -s -X POST -H "Content-Type: application/json" -d '{"token":"xoxb-xxx"}' https://slack.com/api/auth.test

# Stripe
curl -s https://api.stripe.com/v1/charges -u sk_live_xxx:
```

**判定**：必须**验证密钥有效**（返回成功而非 401/invalid）才算 finding。仅"发现疑似密钥"→ record_fact(confidence=inferred)。

---

## 三、GitHub / GitLab 泄露搜索

```bash
# 用 gitleaks / trufflehog 扫
git clone --depth 1 https://github.com/ORG/REPO /tmp/repo 2>/dev/null
gitleaks detect -s /tmp/repo -v
trufflehog filesystem /tmp/repo --only-verified

# GitHub 搜索（网页 API，无需 token 也能搜少量）
# 关键词组合：
"target.com" password
"target.com" api_key
org:targetcompany AKIA
org:targetcompany "BEGIN RSA PRIVATE KEY"
filename:.env DB_PASSWORD
filename:config.json "target.com"

# 查公开的 .env / 配置
curl -s "https://raw.githubusercontent.com/ORG/REPO/main/.env"
curl -s "https://raw.githubusercontent.com/ORG/REPO/main/config/database.yml"

# GitLab 公开项目
curl -s "https://TARGET_GITLAB/api/v4/projects?per_page=100" | jq -r '.[].path_with_namespace'
```

**高价值目标**：
```
.env / .env.local / .env.production
config.json / config.yaml / application.properties
docker-compose.yml
.github/workflows/*.yml（含 secrets 引用）
terraform.tfstate（含云凭据）
*.pem / *.key / id_rsa
```

---

## 四、error_log / 日志泄露挖掘

```bash
# 常见路径
for p in /error_log /logs/error_log /var/log/error_log /error.log /logs/error.log \
         /php_errorlog /debug.log /app.log /storage/logs/laravel.log; do
  r=$(curl -s -o /tmp/log.txt -w "%{http_code}" "http://TARGET$p")
  [ "$r" = "200" ] && echo "$p -> $r ($(stat -c%s /tmp/log.txt) bytes)" && cp /tmp/log.txt "/tmp/leak_$(basename $p)"
done

# 从日志里挖
grep -oE '[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+' /tmp/leak_*        # 邮箱
grep -iE 'password|passwd|pwd|token|secret|api[_-]?key' /tmp/leak_*
grep -oE '(10|172|192)\.168?\.[0-9]{1,3}\.[0-9]{1,3}' /tmp/leak_*  # 内网 IP
grep -oE '/[a-zA-Z0-9_/-]+\.php' /tmp/leak_* | sort -u          # 隐藏路径
grep -iE 'SQL syntax|Exception|Stack trace' /tmp/leak_* | head  # SQL/框架信息
```

**日志能给的**：
```
① 数据库报错 → 表名/字段名/SQL 语句（辅助注入）
② 完整绝对路径 → LFI 路径、文件上传落点
③ 内网 IP → 横向目标
④ 用户邮箱/手机 → 撞库、社工
⑤ token/cookie 片段 → 会话劫持
⑥ 隐藏接口路径 → 新攻击面
```

---

## 五、其他泄露面

```bash
# .git 泄露
curl -s -o /dev/null -w "%{http_code}\n" http://TARGET/.git/config
# 有则用 git-dumper 拉全量源码
git-dumper http://TARGET/.git /tmp/dumped

# 备份文件
for ext in bak bak1 backup old orig save swp zip tar.gz rar 7z sql; do
  curl -s -o /dev/null -w "$ext:%{http_code} " "http://TARGET/index.php.$ext"
done

# Swagger / OpenAPI
curl -s http://TARGET/swagger-ui.html | grep -o 'url.*json' | head
curl -s http://TARGET/v2/api-docs | jq '.paths | keys' | head -20
curl -s http://TARGET/openapi.json

# Actuator（Spring Boot）
for e in env health info beans configprops mappings heapdump trace metrics; do
  curl -s -o /dev/null -w "$e:%{http_code} " "http://TARGET/actuator/$e"
done
# heapdump 可下载 → 能提取内存里的凭据（用 jvisualvm 或 strings）

# 环境 / 配置
curl -s http://TARGET/.env
curl -s http://TARGET/server-status
curl -s http://TARGET/phpinfo.php
```

---

## 六、取证与写回

```
vulnclass:
  infoleak      → 信息泄露
  source-leak   → 源码泄露
  secret-leak   → 密钥泄露
  origin-ip     → 源站暴露

severity:
  critical → 有效云 AK/SK、数据库凭据、私钥（已验证可用）
  high     → .git 全量源码、heapdump、可用 API key
  medium   → 仅日志泄露（含路径/邮箱）、source map
  low      → 仅目录列表、无敏感内容
```

**密钥类必须验证有效性**：
```
✅ evidence: "从 /static/js/main.js 提取到 AKIAxxxx；
             aws sts get-caller-identity 返回 Account: 1234567890, Arn: arn:aws:iam::...:user/deploy
             → 密钥有效，且具有 s3:ListAllMyBuckets 权限（aws s3 ls 成功）"

❌ evidence: "发现疑似 AWS 密钥 AKIAxxx"   ← 不算，未验证
```

**源站类证据**：
```
✅ "通过 MX 记录找到 mail.target.com → 1.2.3.4；
    curl -H 'Host: target.com' http://1.2.3.4/ 返回与主站相同的 HTML（md5 一致）；
    该 IP 无 WAF，可绕过 CDN 防护"
```

排除时：
```
record_fact(
  summary="<目标> 未发现源站暴露/密钥泄露",
  detail="crt.sh 查 128 个子域全部走 CDN；MX 指向第三方邮件服务；ASN 段扫描 254 个 IP 无 Host 头匹配；JS 扫描 47 个文件未发现有效密钥（正则命中 3 处均为占位符）；.git/.env/error_log/swagger 全部 404",
  confidence="observed"
)
```

---

## 七、完成定义

- [ ] 已确认是否在 CDN 后（dig + 响应头）
- [ ] 源站：crt.sh、MX、ASN 段、非 CDN 子域 4 条路径试过
- [ ] 源站候选已用 Host 头验证内容一致性（不是只看 IP）
- [ ] JS：已批量下载并正则搜索 9 类密钥格式
- [ ] **发现的密钥已验证有效性**（调用对应 API 返回成功）
- [ ] GitHub/GitLab：gitleaks/trufflehog 跑过，关键词搜索试过
- [ ] error_log：9 个常见路径试过，命中后挖了 6 类信息
- [ ] .git/.env/swagger/actuator 等 4 类泄露面扫过
- [ ] 确认 → finding（密钥类必须含验证结果）
- [ ] 排除 → fact 列明每类试过的路径
