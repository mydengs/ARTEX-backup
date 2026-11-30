# ARTEX v0.3.15 完整部署备份 — 新机安装手册

本仓库是 2026-11 生产机（首尔）上 ARTeX 平台的**全量备份**：源码 + 现成编译好的二进制 + 555 个技能库 + systemd/config + agent 角色绑定 SQL。照本手册在新服务器 15 分钟内可原样拉起，**不需要再单独上传或重配技能**。

## 仓库结构

```
ARTEX@v0.3.15/          官方 v0.3.15 源码（与上游 zip 逐文件 diff 一致，无本地魔改）
bin/artex.linux-amd64   生产机在用的二进制（49MB, linux/amd64, go1.26.10 编译, 内置前端）
skills/                 555 个技能目录（约 30MB），即生产机 /opt/artex/skills
deploy/artex.service    systemd 单元（与生产机一致）
deploy/config.current.json  生产配置（含 PG 密码，注意仓库设为 private）
deploy/bindings.sql     PG 数据导出：agents、agent_visibility、agent_skill_visibility、
                        mcp_servers、task_templates —— 技能→agent 的角色绑定全在里面
```

## 依赖

- **PostgreSQL 必须**（没有 PG 起不来），生产用的是 PG 17
- 直接用 `bin/` 里的二进制：无其它依赖
- 若要自己重编译：Go ≥ 1.26.3（go.mod 要求 `go 1.26.3`），推荐源码目录里的 `./build.sh`（会把内置前端一并打包）；裸 `go build ./cmd/artex` 需要先有导出好的 webui dist

## 安装步骤（快速路径，用现成二进制）

```bash
# 1. 装 PG 并建库（密码见 deploy/config.current.json，可自改后同步改 config）
apt install postgresql-17        # 或你发行版等价命令
sudo -u postgres psql -c "CREATE USER artex WITH PASSWORD 'ArtexP39600xK9m';"
sudo -u postgres psql -c "CREATE DATABASE artex OWNER artex;"

# 2. 铺文件
mkdir -p /opt/artex
cp bin/artex.linux-amd64 /opt/artex/artex && chmod +x /opt/artex/artex
cp deploy/config.current.json /opt/artex/config.json
cp -a skills /opt/artex/skills
mkdir -p /opt/artex/data

# 3. systemd
cp deploy/artex.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now artex

# 4. 首次启动会自动建 schema；等 5 秒后先初始化登录密码（新库必须先 init，否则登录 403 密码未初始化）
curl -s -X POST http://127.0.0.1:39600/api/auth/init \
  -H 'Content-Type: application/json' -d '{"password":"Artex@39600"}'
# 之后正常登录：
TOKEN=$(curl -s -X POST http://127.0.0.1:39600/api/auth/login \
  -H 'Content-Type: application/json' \
  -d '{"username":"ARTEX","password":"Artex@39600"}' | jq -r .token)

# 5. 灌回 agent 与技能绑定（表已由首启建好，此时才能导）
PGPASSWORD=ArtexP39600xK9m psql -h 127.0.0.1 -U artex -d artex -f deploy/bindings.sql
systemctl restart artex
```

## 账号与端口

| 项 | 值 |
|---|---|
| 登录用户名 | `ARTEX`（源码硬编码，唯一账号） |
| 登录密码 | `Artex@39600` |
| PG | 库/用户均为 `artex`，密码 `ArtexP39600xK9m` |
| 控制台/API | `0.0.0.0:39600` |
| 流量录制代理 | `127.0.0.1:8788`（只绑本机） |

## 技能库说明（重点）

- systemd 里 `ARTEX_SKILL_DIR=/opt/artex/skills`，启动即加载全部 555 个技能，**无需再逐个上传**
- 绑定键是**目录名**（不是 frontmatter 的 name），别重命名技能目录
- 哪些技能绑给哪个 agent：已随 `deploy/bindings.sql` 带走，第 5 步导入后开箱即用
- 之后新增技能：放进 `/opt/artex/skills/<slug>/SKILL.md`，再 PUT 绑定：

```bash
curl -s -X PUT http://127.0.0.1:39600/api/agents/<agent_key>/visibility \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"mcp":[<现有mcp id>],"skill":["<新技能目录名>"]}'
# 注意：这个接口整体替换 mcp 和 skill 两个数组，只传 skill 会把该 agent 的 MCP 全解绑
```

## LLM 接入（新库必配一次）

```bash
curl -s -X POST http://127.0.0.1:39600/api/llm -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"provider":"openai","model":"<模型名>","base_url":"https://<中转>/v1","api_key":"sk-...","context_window_k":200}'
```
LLM 配置存在 PG 里，不在 config.json；备份包不含 API key，需自己填。

## 已知坑（生产实测）

- 新库不先 `/api/auth/init` 就登录 → `403 密码未初始化`
- 任务秒 `done` 且 tokens 全 0 = 根本没跑，先看 `journalctl -u artex -n 40`
- 改 `-addr` 端口后必须 `systemctl daemon-reload && systemctl restart artex`
- 验证技能是否真被调用以 PG 表为准：`SELECT ts,skill,agent_key,task_id,found FROM skill_usage ORDER BY id DESC LIMIT 10;`（`/api/skills/{name}/usage` 经常回空）
