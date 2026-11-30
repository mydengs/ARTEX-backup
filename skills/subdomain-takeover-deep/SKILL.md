---
name: subdomain-takeover-deep
description: 判断某个子域是否可以接管（dangling CNAME / 未认领云资源）时调用。含悬空记录判定、50+ 服务指纹表、以及"能接管"到"已接管"的实证标准——子域接管的确认必须真的控制到页面内容。
---

# 子域接管深挖

**适用**：意图指向某个子域可疑、或要求批量筛查子域接管。

**核心判定原则**：**看到"NXDOMAIN / 服务不存在"的报错页 ≠ 能接管**。必须证明**你注册/认领了那个资源并让该子域返回了你的内容**。

---

## 一、发现候选（从 DNS 侧）

### 1.1 找 CNAME 指向

```bash
# 批量解析子域，找 CNAME
subfinder -d target.com -silent > /tmp/subs.txt
dnsx -l /tmp/subs.txt -cname -resp -silent > /tmp/cnames.txt
grep -iE 'cname' /tmp/cnames.txt | head -50
```

### 1.2 判定悬空：CNAME 指向的资源已不存在

```bash
# 对每个 CNAME 目标做解析，NXDOMAIN = 悬空
while read -r line; do
  sub=$(echo "$line" | awk '{print $1}')
  cn=$(echo "$line" | grep -oE 'CNAME [^ ]+' | awk '{print $2}')
  [ -z "$cn" ] && continue
  # 解析 CNAME 目标
  if ! dig +short "$cn" A | grep -qE '^[0-9]'; then
    echo "SUSPECT: $sub -> $cn (NXDOMAIN)"
  fi
done < /tmp/cnames.txt
```

### 1.3 直接看 HTTP 响应（更可靠）

```bash
# 抓响应体与状态码，匹配"服务未认领"的特征页
httpx -l /tmp/subs.txt -silent -status-code -title -body -o /tmp/httpx.txt
grep -iE 'NoSuchBucket|There is no app here|Repository not found|project not found|404 Not Found.*nginx|This domain is not configured|No such app|Unrecognized domain|domain is not configured|project does not exist' /tmp/httpx.txt
```

---

## 二、服务指纹表（看到这些报错 = 大概率可接管）

### 云存储 / CDN

| 服务 | 特征响应 | 接管方式 |
|---|---|---|
| **AWS S3** | `NoSuchBucket` / `The specified bucket does not exist` | 创建同名 bucket（同 region） |
| **阿里云 OSS** | `NoSuchBucket` / `The specified bucket does not exist` | 创建同名 bucket |
| **腾讯云 COS** | `NoSuchBucket` | 创建同名 bucket |
| **Azure Blob** | `The specified container does not exist` | 创建同名 container |
| **GCP Storage** | `NoSuchBucket` | 创建同名 bucket |
| **CloudFront** | `Bad request` + `CloudFront` 头 | 创建同 distribution（难，需同 alias） |
| **Cloudflare Pages** | `project not found` | 创建同名 Pages 项目 |

### 应用托管平台

| 服务 | 特征 | 接管方式 |
|---|---|---|
| **GitHub Pages** | `There isn't a GitHub Pages site here` | 仓库存同名 → 开 Pages |
| **Heroku** | `No such app` | 创建同名 app |
| **Netlify** | `Not Found - Request ID` / `Site not found` | 创建同名 site |
| **Vercel** | `The deployment could not be found` | 创建同名项目 |
| **Surge.sh** | `project not found` | `surge` 部署同名 |
| **Render** | `Not Found` | 创建同名 service |
| **Firebase** | `Site Not Found` | 创建同名 hosting site |
| **Fly.io** | `404` + fly 头 | — |
| **AWS Elastic Beanstalk** | `404 Not Found` + `eb` | 创建同名环境 |
| **Shopify** | `Sorry, this shop is currently unavailable` | 注册同名 shop |
| **Tumblr** | `There's nothing here` | 注册同名 blog |
| **WordPress.com** | `doesn't exist` | 注册同名站 |
| **Zendesk** | `Help Center Closed` | 注册同名 |
| **UserVoice** | `This UserVoice subdomain is currently available` | 注册同名 |
| **Pantheon** | `The gods are wise, but do not know of the site` | 创建同名 site |
| **Bitbucket** | `Repository not found` | 创建同名 repo |
| **Unbounce** | `The requested URL was not found` | 创建同名 page |
| **Statuspage** | `This page is reserved` / `You are not authorized` | 注册同名 |
| **Fastly** | `Fastly error: unknown domain` | — |
| **Intercom** | `This page is reserved` | — |
| **Discourse** | `The site you are looking for does not exist` | 创建同名 |
| **Cargo** | `404 Not Found` | 注册同名 |
| **Readme.io** | `Project doesnt exist... yet!` | 创建同名项目 |
| **SmartJobBoard** | `Not Found` | 创建同名 |

**自动化验证**：
```bash
# nuclei 有 73 个 takeover 模板
cat /tmp/subs.txt | nuclei -t /root/nuclei-templates/http/takeovers/ -silent
```

---

## 三、判定：从"疑似"到"确认"

### 3.1 疑似（只有报错页）

```bash
# 看到了指纹
curl -s "http://sub.target.com" | grep -iE 'NoSuchBucket|not found'
```
**这只说明资源不存在，不说明你能注册它**。同名的可能被他人占用，或平台限制注册。

### 3.2 尝试认领（真正的验证）

```bash
# 例：AWS S3
aws s3api create-bucket --bucket <bucket-name> --region <region>
# 成功 = 你能认领；AccessDenied = 被别人占了，不可接管

# 例：GitHub Pages
# 创建 username.github.io/<repo> 仓库并开启 Pages

# 例：Heroku
heroku create <app-name>

# 例：Netlify
netlify sites:create --name <site-name>
```

### 3.3 最终确认标准（三条全满足）

```
1. 你成功注册/认领了该资源
2. 该子域解析到的内容变成你的（访问 http://sub.target.com 返回你放的文件）
3. 最好能证明"在子域上执行了 JS 或读取了 Cookie"（同源危害）
```

```bash
# 验证：放个唯一标记文件，然后从目标子域取回
echo "TAKEOVER-PROOF-$(date +%s)" > index.html
# 部署后：
curl -s http://sub.target.com/index.html | grep TAKEOVER-PROOF
```

**注意**：认领资源会产生真实注册行为（可能收费、可能触发平台风控）。**在授权测试中，只做到"确认可注册性"（如平台返回"可创建"），不要真的长期占用他人品牌资产**；如需完整验证，用最短时效的资源并在测试后释放。

---

## 四、常见漏测场景

```
1. NS 委派悬空
   dig NS sub.target.com → 指向不存在的域名服务器
   → 可注册那些 NS 域名，接管整棵子树

2. MX 记录悬空
   发邮件到 @sub.target.com 被第三方接收 → 可收密码重置邮件

3. TXT 记录里的第三方验证
   google-site-verification=xxx（可伪造 GSC）
   SPF 里的 include 指向已失效域名

4. CNAME 链多跳
   a.target.com → b.cdn.com → c.herokuapp.com
   中间任一跳悬空都可接管

5. 通配符 DNS
   *.target.com 指向某个可变资源

6. 子域的子域
   dev.staging.target.com 常被遗忘
```

### 4.1 NS 委派接管（危害最大）

```bash
# 查 NS
dig NS sub.target.com +short
# 若返回的 NS 域名本身 NXDOMAIN → 可注册该 NS 域名 → 接管整个 sub.target.com 下所有记录
dig +short ns1.example-ns.com   # 无结果 = 悬空
```

### 4.2 MX 接管

```bash
dig MX sub.target.com +short
# 指向的邮件服务已停用 → 可注册 → 接收该子域所有邮件（密码重置、验证码）
```

---

## 五、取证与写回

```
vulnclass = "takeover"  （或 "subdomain-takeover"）

severity:
  critical → 已实际接管（能控制子域内容）→ 可钓鱼/偷 Cookie/绕 CSP
  high     → NS 委派悬空（可接管整棵子树）
  high     → MX 悬空（可收邮件）
  medium   → CNAME 悬空且目标资源可注册（未实际注册）
  low      → 仅 DNS 记录异常，无接管路径
```

**证据要求**：
```
已接管：
  evidence: "<子域> 原返回 NoSuchBucket；我已创建同名 bucket 并上传 proof 文件；现在访问该子域返回 TAKEOVER-PROOF-xxxx"
  traffic_refs = [
    {role:"baseline", note:"接管前：子域返回 NoSuchBucket 报错页"},
    {role:"proof",    note:"接管后：子域返回我上传的标记内容"}
  ]

可接管（未实际注册）：
  evidence: "子域 CNAME 指向 xxx.s3.amazonaws.com，返回 NoSuchBucket；用 aws s3api head-bucket 确认该 bucket 名可用（返回 404 而非 AccessDenied）"
  traffic_refs = [{role:"proof", note:"NoSuchBucket 响应"}]
```

**排除时**：
```
record_fact(
  summary="<子域> 未发现接管风险",
  detail="CNAME 指向 xxx.cloudfront.net，正常解析且返回 CloudFront 正常内容（非报错页）；nuclei takeover 模板 73 个全跑过无命中；NS/MX 记录均正常",
  confidence="observed"
)
```

---

## 六、完成定义

- [ ] 已解析候选子域的 CNAME 链（含多跳）
- [ ] 已抓 HTTP 响应并匹配指纹表（或跑过 nuclei takeover 模板）
- [ ] 对每个疑似项：已确认资源是否**真的可注册**（head-bucket / 平台接口返回可用）
- [ ] 已检查 NS / MX / TXT 悬空（这三类最易漏）
- [ ] **"能接管"与"已接管"分开记录**，不要混
- [ ] 确认 → `report_finding`，证据须能区分两种状态
- [ ] 排除 → `record_fact` 注明查过的记录类型
