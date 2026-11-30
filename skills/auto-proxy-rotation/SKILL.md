---
name: auto-proxy-rotation
description: 请求目标时 IP 被目标防火墙/WAF 拦截（403/451/429、连接重置、验证码页、地域墙、仅限某地区访问）导致无法继续时调用。自动直连→切代理→换 IP 轮换重试，直到拿到内容，让任务不因出口 IP 被封而中断。
---

# IP 被拦自动切代理继续任务

**适用**：目标按 IP 设限，直连拿不到内容，任务卡住。用本技能的脚本自动换出口 IP 继续，而不是反复重试同一个被封的 IP。

**核心原则**：**被拦就换 IP，换到通为止**。不要因为目标拒绝当前 IP 就判定"目标不可达"或"放弃"。

---

## 一、先判断是不是"IP 被拦"

用这四条区分，判断错了会白换几十个代理：

| 信号 | 含义 | 该怎么做 |
|---|---|---|
| 403 / 451 / 429 / 503 | 目标主动拒绝此 IP | 换 IP（本技能） |
| 连接重置、超时、空响应，但同类站正常 | 被防火墙丢包 | 换 IP（本技能） |
| 页面含验证码、`Access Denied`、`仅限中国大陆` | 地域墙 / 风控 | 换 IP（本技能） |
| 目标 5xx、域名解析失败、全站都不通 | **目标自身故障，不是 IP 问题** | 别换 IP，换思路 |

```bash
# 快速确认基线：先看直连到底给什么
curl -s -o /tmp/b.html -w "code=%{http_code} size=%{size_download} time=%{time_total}\n" \
  --max-time 15 "https://TARGET/path"
head -c 300 /tmp/b.html        # 看是不是拦截页
```

---

## 二、直接用脚本（99% 的情况）

```bash
RETRY=/opt/artex/skills/auto-proxy-rotation/scripts/proxyretry.sh

# 直连优先，被拦自动切代理轮换（最常用）
$RETRY "https://TARGET/path"

# 保存响应体，避免刷屏
$RETRY "https://TARGET/path" -o /tmp/page.html

# 优先大陆出口（目标要求大陆 IP 时）
$RETRY "https://TARGET/path" --prefer cn

# 优先非目标所在国（目标封了整个国家段时）
$RETRY "https://TARGET/path" --prefer other

# 跳过直连，直接上代理
$RETRY "https://TARGET/path" --no-direct

# 加大尝试数量（池子质量差时）
$RETRY "https://TARGET/path" --max 20

# 机器可读结果，便于判断到底被谁拦
$RETRY "https://TARGET/path" --json
```

**输出解读**（全部走 stderr，正文走 stdout 或 `-o`）：

```
[proxyretry] 直连 → blocked: 页面特征「仅限中国大陆」 [820ms]
[proxyretry] 目标地区: CN  (策略: cn)
[proxyretry] 代理 1.2.3.4:8080 (CN) → ok: HTTP 200 67305B [3s]
```

**退出码**：`0` 成功拿到内容｜`2` 全部失败｜`3` 参数错｜`4` 代理池挂了

---

## 三、判定口径（改脚本前必读）

脚本把每次失败分成两类，**这个区分是整个轮换的关键**：

| 判定 | 含义 | 后续动作 |
|---|---|---|
| `blocked` | 目标**主动拒绝了这个出口 IP** | 该代理对**此目标**作废，换下一个 |
| `dead` | **代理本身连不上**（ProxyError/超时/TLS） | 该代理**全局**跳过 |
| `ok` | 拿到正常内容 | 立即返回，停止轮换 |
| `empty` | 200 但内容 <12 字节 | 可疑，换一个再确认 |

**为什么必须分开**：免费代理存活率只有 5~15%，绝大多数失败是代理坏了、跟目标无关。若把 `dead` 也记成"目标拦我"，几分钟内就会把所有代理标记为"被此目标封禁"，轮换直接失效。

**实测证据**：池内 82 个代理随机抽 8 个访问同一个站，**只有 1 个通**，7 个 `ProxyError`/`SSLError` —— 全是 `dead`，不是目标拦截。

### 拦截特征表（脚本内置）

```
状态码：401 403 406 407 429 451 503
英语：access denied / 403 forbidden / not available in your country|region
      your access has been blocked / request blocked / you have been blocked
      cf-error / cloudflare ray id / attention required / just a moment
      checking your browser / are you a robot / unusual traffic from your
      too many requests / rate limit exceeded / verify you are human
      complete the captcha / solve the captcha
中文：访问受限 / 访问被拒绝 / 禁止访问 / 拒绝访问 / 仅限中国大陆
      仅限大陆 / 该地区不可用 / 请求过于频繁 / 人机验证 / 安全验证
      请完成验证 / 疑似异常流量 / 非法请求 / 已被拦截
```

**踩过的坑（务必保留）**：关键词表里千万**不要放假单字 `captcha`**。GitHub 正常页面里有 `octocaptcha_origin_optimization`（功能开关名），会导致 200 的好页面被判 `blocked`，把 4 个可用代理误烧。只匹配 `complete the captcha` / `solve the captcha` 这类完整短语。

---

## 四、地区策略 `--prefer`

脚本会解析目标域名 IP 查归属国，再按策略排代理顺序：

| 值 | 顺序 | 什么场景用 |
|---|---|---|
| `same`（默认） | 目标同地区 → 其它地区 → 大陆最后 | 常规。目标在美国就用 US 出口，最不像跳板 |
| `other` | 与目标不同地区 → 同地区 → 大陆 | 目标按**整个国家**封禁 |
| `cn` | 大陆 → 同地区 → 其它 | 目标要求大陆 IP（政务、本地生活、投票） |
| `random` | 纯随机 | 只想换掉当前 IP，不管位置 |
| `--region XX` | 强制优先该地区，压过 `--prefer` | 明确知道需要某国 IP |

**局限**：目标挂 CDN 时 DNS 解析到的是**边缘节点**不是源站。实测 `www.baidu.com` 判为 HK、`github.com` 判为 SG。CDN 站点上的 `same` 只是"贴近可见节点"；纯地域墙请直接 `--region CN`。

---

## 五、代理池

代理来自本机 ProxyPool（`http://127.0.0.1:39733`），scheduler 每 5 分钟抓取、每 2 分钟校验，池内通常 40~120 个全球代理。

```bash
# 池概况
curl -s http://127.0.0.1:39733/count/

# 看有哪些地区的代理
curl -s http://127.0.0.1:39733/all/ | jq -r '[.[].region] | group_by(.) | map({(.[0]//"??"): length}) | add'

# 池挂了才需要重启
systemctl status proxy-pool-api proxy-pool-scheduler
systemctl restart proxy-pool-api proxy-pool-scheduler
```

脚本自动处理池的情况：
- 已烧毁的代理（此目标上的 `blocked`）会被跳过
- 全部烧完会自动清空重来
- 本批用尽会自动重新拉池再试一轮（最多 2×`--max`）

---

## 六、手工接代理（需要 curl 之外的用法时）

```bash
# 取一个代理
P=$(curl -s http://127.0.0.1:39733/get/ | jq -r .proxy)
curl -s -x "http://$P" https://TARGET/

# 指定地区
P=$(curl -s http://127.0.0.1:39733/all/ | jq -r '[.[]|select(.region=="CN")][0].proxy')
curl -s -x "http://$P" https://TARGET/

# 扫一批找能用的（脚本失败后诊断用）
for P in $(curl -s http://127.0.0.1:39733/all/ | jq -r '.[].proxy' | shuf | head -20); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -k -x "http://$P" "https://TARGET/")
  [ "$code" = "200" ] && { echo "可用: $P"; break; }
done

# 环境变量方式（对 nmap/nuclei 等工具）
export http_proxy="http://$P" https_proxy="http://$P"
nuclei -proxy "http://$P" -u https://TARGET/
nmap -sT -Pn --proxies "http://$P" -p80,443 TARGET
```

---

## 七、典型执行顺序

```
1. curl 直连 → 记下状态码和页面特征
2. 判断：是 IP 被拦（403/超时/验证码页）还是目标自己挂了（5xx/解析失败）
   → 目标自己挂的，别换 IP
3. 是 IP 被拦 → proxyretry.sh "URL" -o /tmp/page.html
4. 全 dead 而没 blocked → 池子质量差，加大 --max 或等 scheduler 补货
5. blocked 多 → 确实是地域墙，换 --prefer cn / other 或 --region
6. 拿到内容 → 核对是不是真页面（不是代理返回的广告/错误页）
```

---

## 八、诚实的限制

1. **免费代理过不了强 WAF**。GitHub、Google 这类对所有免费代理基本全拒。这种目标得靠直连或付费住宅代理，轮换到底也没用。
2. **瞬时可用率低**。池内显示 60~100 条，任一刻能穿透的通常 5~15%。轮换提高成功率，不保证成功。
3. **被烧毁的代理 30 分钟内不再试**。同一目标重复跑会跳过上次失败的，是预期行为；要全量重试就删 `/tmp/.proxyretry/`。
4. **不要用免费代理传凭据**。匿名性无保证，登录态、Cookie、密码可能被代理运营方记录。拿公开页面、探测、绕地域墙可以；敏感操作必须直连或自建出口。
5. **HTTPS 默认 `-k` 不校验证书**。部分代理做 TLS 中间人，这是预期现象不是目标问题。

---

## 九、完成定义

- [ ] 已确认失败原因是 IP 被拦，不是目标自身故障
- [ ] 已用 `proxyretry.sh` 而不是手写 curl 循环
- [ ] 看输出区分了 `blocked`（目标拦）和 `dead`（代理坏）
- [ ] `blocked` 多 → 换过 `--prefer` / `--region`
- [ ] `dead` 多 → 加大 `--max`，没当成目标问题
- [ ] 拿到内容后核对过是真页面
- [ ] 敏感凭据未经免费代理
