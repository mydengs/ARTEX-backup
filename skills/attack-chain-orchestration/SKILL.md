---
name: attack-chain-orchestration
description: 已有 1 个以上确认漏洞、需要把单点漏洞串成更大危害时调用。给出"漏洞A的产出喂养漏洞B"的具体衔接方式与验证标准——解决单个洞报完就收工、结果只有 medium 而实际能到 critical 的问题。
---

# 攻击链编排（小洞串大洞）

**适用**：你已经确认了至少一个漏洞（`report_finding` 过），但单独看危害有限（medium/low），或目标是"拿到实际权限/数据"而不只是"发现漏洞"。

**核心认知**：一个 IDOR 报 medium，但 `IDOR 读泄露的 ID → 用 ID 打第二个 IDOR → 拿到管理员 token → 进后台 → 上传 getshell` 是 critical。**链的价值远大于点。**

---

## 一、先判断链的可行性（三问）

| 问题 | 判断方式 |
|---|---|
| **A 的产出能否成为 B 的输入？** | 列 A 能得到什么（id / token / 路径 / 凭据 / 内网地址），B 需要什么 |
| **A 和 B 是否同一目标范围内？** | 跨域组合（A 在 a.com，B 在 b.com）需证明信任关系 |
| **链的每一步都能独立验证吗？** | 不能验证的环节就是"猜想"，链不能成立 |

三问都过 → 可以组链。任一不过 → 记 `record_fact` 为嫌疑，不硬凑。

---

## 二、常见链式衔接矩阵（A 的产出 → B 的入口）

### 信息收集型产出

| A 漏洞 | 产出 | 可喂养的 B |
|---|---|---|
| **IDOR（读）** | 他人 user_id / order_id / 内部路径 | 第二轮 IDOR（写/删）、越权接口、密码重置 |
| **SQLi** | 数据库里的 api_token / 密码 hash / 内部 URL | 认证绕过、JWT 伪造、内网 SSRF |
| **信息泄露（.git/.env）** | 数据库配置、API Key、源码 | 直连数据库、调用内部 API、找源码里的隐藏接口 |
| **目录遍历/LFI** | 源码、配置文件、`/proc/self/environ` | 云 key（→云控制台）、DB 凭据、SSH 私钥 |
| **SSRF** | 内网服务指纹、云元数据凭据 | 打内网未授权服务、云 API 操作 |
| **开放重定向** | 可信域跳转能力 | OAuth code 劫持、钓鱼链接绕过网关 |
| **CORS** | 跨域读任意接口能力 | 读 CSRF token、读 PII、读内部管理接口 |
| **子域接管** | 目标域下的可信页面 | 钓鱼、偷 Cookie（同父域）、绕 CSP、申请 DV 证书 |

### 权限提升型产出

| A 漏洞 | 产出 | 可喂养的 B |
|---|---|---|
| **越权改资料** | 改自己 role/isAdmin 字段 | 进入管理后台 → 后台功能漏洞 |
| **弱口令** | 低权限账号 | 登录后测 IDOR / 垂直越权 |
| **JWT 伪造** | 任意身份 token | 直接访问管理接口 |
| **文件上传（无执行）** | 存储型 XSS / 钓鱼页 | 偷管理员 Cookie → 会话劫持 |
| **XXE** | 读文件能力 | 读私钥/配置 → 横向 |

---

## 三、高价值链条模板（按目标类型选）

### 链 1：数据泄露 → 接管（最常见）

```
① 信息泄露（.git/.env/备份文件）
   → 拿到 DB 连接串 / API Key / JWT secret
② 直连数据库 或 用 secret 伪造 JWT
   → 拿到任意用户身份
③ 以管理员身份访问后台
   → 找后台功能漏洞（上传/命令执行/SSRF）
④ getshell 或 导出全量数据
```

**每步验证点**：
```
① evidence: 该文件可未授权访问 + 内容含凭据
② evidence: 用凭据成功连接/伪造（返回 200 + 管理员数据）
③ evidence: 管理接口返回真实数据
④ evidence: 命令执行输出 或 数据样本
```

### 链 2：IDOR → 越权 → 提权

```
① IDOR 读他人资源 → 泄露的 org_id / team_id / admin 的 user_id
② 用泄露的 id 打同一接口的【写】操作
   → 把自己加进他人团队 / 改他人资源
③ 若接口支持 role 字段 → mass assignment 改自己为 admin
④ 以 admin 身份访问所有管理功能
```

### 链 3：SSRF → 云元数据 → 接管云

```
① SSRF（任意 URL 请求）
② 打 169.254.169.254 拿临时凭据（AWS/Azure/GCP）
③ 用凭据调云 API（列 S3 / 提权 IAM / 创建实例）
④ 云层面横向或数据导出
```

**关键**：云元数据在不同云厂商路径不同：
```
AWS     http://169.254.169.254/latest/meta-data/iam/security-credentials/
阿里云   http://100.100.100.200/latest/meta-data/
Azure   http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01  (需 Metadata:true 头)
GCP     http://metadata.google.internal/computeMetadata/v1/  (需 Metadata-Flavor: Google 头)
```

### 链 4：上传 → XSS → 会话劫持

```
① 上传 HTML/SVG（无执行但能渲染）
② 该文件在目标域下被访问 → 同源执行 JS
③ 若管理员会看这个文件（如头像、附件预览）→ 偷 Cookie/token
④ 用管理员会话进后台
```

### 链 5：重定向 → OAuth 劫持

```
① 开放重定向（能跳到任意外域）
② 找 OAuth 授权端点，redirect_uri 指向受控域或用重定向绕过
③ 诱导授权 → code 送到攻击域
④ 用 code 换 token → 账号接管
```

---

## 四、组链的操作流程

```
第 1 步：盘点已有产出
   list_findings() 看已确认漏洞
   list_facts(q="泄露") 看信息类发现
   提取：每个 finding 能提供什么"原料"（id/token/路径/凭据）

第 2 步：映射到第二节的矩阵
   找出 3 条最可能的衔接路径
   对每条评估：原料是否真的能拿到、B 是否确认存在

第 3 步：逐步验证（严格串行，不要并行）
   验证 A 的产出真实可用 → 再打 B
   每步都要 traffic 证据，不能靠"推理说应该能"

第 4 步：把整条链写成一条 finding
   不用多个 finding 分散报，而是：
   report_finding(
     vulnclass = 影响最大那步的类别（如 "rce" 或 "ato"）
     name = "从 <A> 到 <最终危害> 的完整攻击链"
     summary = "①A ②B ③C ④最终拿到 X"
     evidence = 每一步的请求响应摘要 + 最终影响的实证
     traffic_refs = 全链路的流量，按步骤标 role
   )
```

**同时**：把中间环节的发现用 `record_fact` 记清（它们本身有价值，且规划者可能据此派新意图）。

---

## 五、不要做的事

| 禁止 | 原因 |
|---|---|
| 把"理论上可以串"当成链上报 | 未验证的衔接 = 猜想，不是 finding |
| 并行打 A 和 B | 串行链必须先有 A 的产出才能打 B，并行会空转 |
| 为了凑链把不相关的洞硬拼 | 无因果关系的组合无价值 |
| 只报最后的 critical，隐去前面步骤 | 修复方需要知道完整链路才能修 |
| 在链中间直接扩大范围（如打了内网） | 超出授权范围必须 `add_hint` 交规划者 |

---

## 六、完成定义

- [ ] 已盘点现有 findings 与 facts，提取出可用"原料"清单
- [ ] 已从第二节矩阵中挑出至少 2 条候选链
- [ ] 每条链的每一步都有独立验证（有 traffic 证据）
- [ ] 中间环节用 `record_fact` 记录
- [ ] 完整链用**一条** `report_finding` 报，`summary` 写清分步，`traffic_refs` 覆盖全链路
- [ ] 若链条断在中间（某步打不通）→ 把断点作为 `record_fact`（`confidence=inferred`）记明"已验证到第 N 步，之后需要 X 条件"

---

## 七、与其他 skill 的配合

本 skill 是**编排层**，不重复具体漏洞手法。发现需要打某个具体漏洞时：

```
需要打注入   → web-injection-deep
需要打越权   → web-access-control-deep
需要打文件   → web-file-and-path-deep
需要打 XXE    → web-xxe-deep
需要打 SSTI   → web-ssti-deep
需要打重定向/CORS → web-redirect-cors-deep
需要查子域接管 → subdomain-takeover-deep
不确定打什么  → web-vuln-hunting（广度扫）
```
