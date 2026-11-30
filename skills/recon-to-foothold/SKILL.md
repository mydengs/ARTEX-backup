---
name: recon-to-foothold
description: 任务刚开始、只有域名或 IP、需要从零摸清资产并找到第一个可利用入口时调用。给出资产到入口面的收敛方法——解决"拿着一堆子域不知道先打哪个"和"扫完资产就报 recon 完成"的问题。
---

# 侦察到打点（资产收敛与入口选择）

**适用**：任务开局，或意图是"侦察某目标"、"找攻击面"、"评估这个站有没有入口"。

**核心问题**：普遍错误是"扫完子域、跑完 nuclei、报一堆信息就结束"。**侦察的终点不是一个清单，而是一个选定的入口。**

---

## 一、收敛路径（广度 → 深度）

```
资产发现 → 存活与指纹 → 攻击面分级 → 选定 1-2 个入口 → 交接给漏洞 skill
   ①          ②            ③              ④                 ⑤
```

**在第 ④ 步之前，不要开始漏洞测试**。资产清单本身不是侦察成果。

---

## 二、① 资产发现（限速，别把目标打挂）

```bash
DOMAIN=target.com

# 被动子域（快，无流量打目标）
subfinder -d $DOMAIN -all -silent | tee /tmp/subs.txt
assetfinder --subs-only $DOMAIN | tee -a /tmp/subs.txt
gau $DOMAIN | awk -F/ '{print $3}' | sort -u | tee -a /tmp/subs.txt   # 历史 URL 里的子域

# 去重
sort -u /tmp/subs.txt -o /tmp/subs.txt && wc -l /tmp/subs.txt

# 证书透明度（补充被动源）
curl -s "https://crt.sh/?q=%25.$DOMAIN&output=json" | jq -r '.[].name_value' | \
  sed 's/\*\.//g' | sort -u | tee -a /tmp/subs.txt
sort -u /tmp/subs.txt -o /tmp/subs.txt
```

**限速纪律**（worker 有 24 并发上限，但目标 WAF 会封）：
```bash
# 大规模扫描必须限速
subfinder -d $DOMAIN -all -silent -rl 50        # 每秒 50 请求
nuclei ... -rate-limit 100 -bulk-size 25        # 明确限速
ffuf ... -rate 50
```

---

## 三、② 存活与指纹（关键信息一次性拿全）

```bash
# httpx 一次拿全：状态码 + 标题 + 技术栈 + CDN + 响应长度
cat /tmp/subs.txt | httpx -silent \
  -status-code -title -tech-detect -cdn -web-server -content-length \
  -threads 30 -rate-limit 80 -o /tmp/live.txt

# 看结果分布
awk '{print $2}' /tmp/live.txt | sort | uniq -c | sort -rn    # 状态码分布
grep -iE 'tech' /tmp/live.txt | head -20
```

**端口扫描（针对 IP，非域名）**：
```bash
# naabu 先扫常用端口（快）
naabu -host $DOMAIN -top-ports 1000 -silent -rate 1000 -o /tmp/ports.txt
# 全端口要对 IP 段做，且必须限速
naabu -list /tmp/ips.txt -p - -silent -rate 1000 -o /tmp/ports_full.txt
```

---

## 四、③ 攻击面分级（这一步决定后续所有工作）

**按"利用概率 × 影响"打分，不要按资产数量排序。**

### 高优先级（先打这些）

| 特征 | 为什么优先 |
|---|---|
| **非标准端口上的 HTTP**（8080/8443/9000/8888） | 管理后台 / API / 中间件，常有默认口令或未授权 |
| **dev / staging / test / uat / demo 子域** | 测试环境，鉴权弱、debug 开启 |
| **管理类路径**（`/admin` `/manage` `/console` `/actuator` `/swagger` `/api-docs`） | 直接功能面 |
| **旧技术栈**（PHP 5.x / Struts2 / WebLogic / Jenkins / 老旧 CMS） | 已知 CVE 密集 |
| **带参数的接口**（`?id=` `?file=` `?url=`） | 注入类入口 |
| **上传 / 导出 / 导入功能** | 直达 RCE/文件读 |
| **登录 / 注册 / 找回密码** | 认证类漏洞入口 |
| **API 子域**（api. / open. / gateway.） | 授权缺陷高发 |
| **响应里有 `X-Powered-By` / 详细报错** | 信息泄露 + 可能调试模式 |

### 低优先级（最后再看）

```
纯静态官网（无参数、无表单、无 JS API）
CDN 后的 404 页
泛解析指向的占位页
只有 403 的空壳目录
```

### 分级命令

```bash
# 快速筛出高价值目标
grep -iE 'dev\.|staging\.|test\.|uat\.|demo\.|admin\.|api\.|manage\.|console\.|internal\.' /tmp/live.txt

# 非标准端口
grep -E ':(8080|8443|9000|8888|8000|5000|3000|7001|9090)' /tmp/live.txt

# 有敏感路径（需先做一轮轻量目录探测，或从 robots/sitemap 找）
for u in $(awk '{print $1}' /tmp/live.txt | head -30); do
  for p in /actuator/env /swagger-ui.html /api-docs /.git/config /admin /console; do
    code=$(curl -s -o /dev/null -w "%{http_code}" -m 5 "$u$p")
    [ "$code" != "404" ] && [ "$code" != "000" ] && echo "$u$p -> $code"
  done
done
```

---

## 五、④ 选定入口（侦察的真正终点）

**只选 1–2 个**，选完写清"为什么是它"：

```
选定入口 = <完整 URL> + <选择理由> + <预期能打什么漏洞类型>

例：
入口 1：https://api.target.com/v1/users?id=1
  理由：API 子域 + 带数字 id 参数 + 返回 JSON（可能 IDOR/SQLi）
  预期：先试 IDOR（双账号对照），再试 SQLi

入口 2：http://dev.target.com:8080/
  理由：dev 子域 + 非标端口 8080 + 响应含 X-Powered-By: PHP/5.4
  预期：旧 PHP 版本 CVE、debug 模式信息泄露、可能弱口令后台
```

**写回**：这一步的产物是 `record_fact` + `insert_assets`，且必须明确说明"下一步该打什么"。

---

## 六、⑤ 交接（不要停在侦察）

选定入口后，**立刻按入口类型加载对应 skill 继续打**：

```
入口是带参数的接口     → web-injection-deep / web-access-control-deep
入口是上传/导出功能     → web-file-and-path-deep
入口是 XML/SOAP 接口    → web-xxe-deep
入口有回显参数          → web-ssti-deep
入口有跳转/跨域         → web-redirect-cors-deep
入口是可疑子域 CNAME    → subdomain-takeover-deep
不确定打什么            → web-vuln-hunting（广度扫一遍再定）
```

**侦察完成后必须做的事**：
1. `insert_assets` 登记所有发现的资产（root_domain / subdomain / service / endpoint）
2. `record_fact` 记一条汇总事实：资产全貌 + 分级结论 + 选定的入口 + 理由
3. 若本意图只到侦察，在 fact 的 `summary` 里**明确点出"建议下一步打 X 入口的 Y 漏洞"**，交给规划者

---

## 七、常见跑偏

| 错误 | 后果 | 正确做法 |
|---|---|---|
| 只跑 subfinder 就报完成 | 拿不到任何可利用点 | 必须做到第 ④ 步选定入口 |
| 子域全量跑 nuclei 全模板 | 打挂目标 / 被封 IP / 耗时几小时 | 先分级，只对高价值目标跑针对性模板 |
| 目录爆破用超大字典 | 几万请求，触发 WAF | 先用 `common.txt`(4751)，命中再深挖 |
| 把所有存活资产都列进 fact | 图谱膨胀，规划者无法决策 | 只记汇总 + 分级结论 + 选定入口 |
| 不登记资产就往下打 | 后续无法关联、覆盖率统计失真 | 每次发现新资产立刻 `insert_assets` |
| 侦察阶段就尝试漏洞利用 | 越界、且信息不全容易白打 | 侦察只做只读探测；漏洞测试是下一步意图 |

---

## 八、完成定义

- [ ] 已做被动子域收集（≥2 个源）并去重
- [ ] 已用 httpx 拿到存活 + 状态码 + 技术栈 + CDN 信息
- [ ] 已按第四节特征完成攻击面**分级**（不是平铺列表）
- [ ] **已选定 1–2 个具体入口**，并写清理由与预期漏洞类型
- [ ] 已 `insert_assets` 登记全部资产（含 root_domain / subdomain / service / endpoint）
- [ ] 已 `record_fact` 汇总侦察结论并在 summary 里给出下一步建议
- [ ] 扫描全程有速率限制（有明确参数，不是默认全速）

---

## 九、工具路径速查

```bash
字典：/opt/wordlists/common.txt (4751)
      /opt/wordlists/raft-medium-dirs.txt (29999)
      /opt/wordlists/subdomains-5000.txt (5000)
      /opt/wordlists/subdomains-20000.txt (20000)
模板：/root/nuclei-templates  (14104 个)
      takeovers 73 / exposures 712 / cves 4407
```
