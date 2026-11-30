# 本机自托管项目清单

**这份清单会过期。** 每次动手前先用命令重新实查，再与下表对照：

```bash
ss -ltnp
systemctl list-units --all --type=service,timer | grep -iE "tg-crm|ds2"
docker ps --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'
```

登录口令等凭据在各项目自己的技能里，不写在本文件。

## 端口 → 项目对照（实测）

| 端口 | 项目 | 形态 | 根目录 | 单元 / 容器 |
|---|---|---|---|---|
| 8088 | tg-crm 生产 | Docker Compose | `/opt/tg-crm` | 容器 `tg-crm-*`（5 个） |
| 5173 / 8080 / 5433 | tg-crm 开发 | 源码直跑 + 独立 PG 容器 | `/opt/tg-crm-dev` | `./dev.sh` |
| 60088 | ds2api native | systemd | `/opt/ds2api/native/60088`（另有 `/opt/ds2` 源码） | `ds2api-native-60088.service` |

## 各项目的备份内容

### tg-crm（8088）—— 交付形态是迁移包，约 360MB

**优先用项目自带的 `ops/migration/backup.sh <目标目录>`**（不是手写脚本）。
产物三件套，布局与已有交付目录对齐：

```
tg-crm-migration-<ts>.tar.gz          整包（含镜像，占 98%）
tg-crm-migration-<ts>.tar.gz.sha256   整包校验（新服务器第一步就跑它）
项目交接文档.md                        按当前真实状态写
```

包内（`migration-data/` 是核心）：

```
postgres.dump + postgres-globals.sql  库 + 角色
redis-data.tar.gz / telegram-session-data.tar.gz
telegraph-session 丢了要重新短信登录，是本项目备份价值的核心
images.tar.gz                         5 个服务的完整镜像（免构建）
manifest.json                         各表行数基线，restore.sh 逐表比对
compose.source.json                   compose 展开结果（环境相关）
restore.sh / migration-tools.py       一键恢复 + 辅助（含 --stage-only/--activate）
```

脚本内含「短暂停写」步骤，跑前确认 `lottery_bets` 无 PENDING/SENDING，
跑后确认五容器仍 healthy。

（早期曾用自建脚本产出 `db/ volumes/ src/ images/` 分栏格式 —— 那是非交付格式，
已被迁移包取代，不要再回去用。）


## 已知的非项目目录（清理时别误删 / 别忽略）

- `/opt/migration`、`/opt/migrationback<日期>/` —— 迁移包交付目录。
  **体量最大（每份 350MB+），且是完整可恢复的交付件**；清理「旧备份」时
  这种目录要单独拿出来问用户，不能当作零散备份一并删。
- `/opt/tg-crm-backups/` —— 历史迁移包（含已解包的目录副本），体积可能很大
- `/opt/hermes-cleanup-backups/` —— agent 自身的清理备份，不属于用户项目
- `/root/*backup*` —— 部署备份与一次性备份混在一起，清理时必须逐个看内容
