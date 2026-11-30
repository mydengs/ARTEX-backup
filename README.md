# ARTEX v0.3.15 完整备份（含技能库）

首尔生产机 2026-11 快照：可在其它服务器一键复刻的 ARTeX 自主渗透平台。

- `ARTEX@v0.3.15/` — 上游 v0.3.15 源码（未改动）
- `bin/artex.linux-amd64` — 生产在用的编译产物（免装 Go）
- `skills/` — 555 个渗透/逆向/赏金技能（开箱即用）
- `deploy/` — systemd 单元、生产 config、agent-技能绑定 SQL
- **安装照 [DEPLOY.md](DEPLOY.md) 走，约 15 分钟**

⚠️ 仓库请设为 **Private**：`deploy/config.current.json` 含数据库密码。
