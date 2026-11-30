# 老 GBK 图库/BBS 站（XXCMS 系）后台面板机制

适用于 `abab8/`、`522660/`、`660260/` 这类后台目录名、页面输出 gb2312、模板里大量 `<font>`/`<table>` 的图库站群。
同一套 CMS 在不同站点版本里**广告槽数量与开关机制会不一样**，先数变量再动手。

## 文件分工

| 文件 | 作用 |
|---|---|
| `include/config.php` | 主库配置（`$mydbhost/$mydbuser/$mydbpw/$mydbname/$mydbcharset`），`include/global.php` 引入后全站生效 |
| `include/apidbconfig.php` | 仅供 `*apiext.php` / `ceshi.php` 用，固定 key 校验（如 `rjnjgkalsdi12`） |
| `include/add_data.php` | 广告槽内容，**前台 `global.php` 必 include**，改错全站报错 |
| `include/gst_data.php` | 高手广告槽（部分版本存在） |
| `<后台>/check.php` | session 门，被每个后台页 include |
| `<后台>/login.php` | 登录，**只在 `?t=2` 时进校验分支** |
| `<后台>/add_ache.php` | 广告管理，字符串替换改写 `include/add_data.php` |

## 广告槽的两种变体

| 变体 | 结构 | 关闭方式 |
|---|---|---|
| A（带开关） | 24 内容槽 `$addhtmltxta…x` + 24 开关 `$txt_a…x` | 内容清空 **且** `$txt_x=0` |
| B（无开关） | 14 槽 `$addhtmltxta…m` + `$addhtmltxtgg` | 值置空字符串即不输出 |

前台判定就是值是否为空：

```php
<?if ($addhtmltxta==''){echo "";}else{?>
<?=$addhtmltxta?>
```

数变量的方法（别用 UTF-8 grep 判中文，值里全是 GBK 字节）：

```bash
python3 - <<'PY'
import re; b=open('include/add_data.php','rb').read().decode('latin-1')
print(re.findall(r'(?m)^\s*\$([A-Za-z_][A-Za-z0-9_]*)\s*=', b))
PY
```

清空广告（保留变量名，只把值置空）——直接生成同名变量清单最稳：

```python
names=['addhtmltxta',...,'addhtmltxtm']   # 以实际扫出的清单为准
open(p,'wb').write(("<?php\n"+"".join(f"${n}='';\n" for n in names)+"?>\n").encode('latin-1'))
```

## 面板写文件的两个坑

1. 保存靠 `str_replace("$addhtmltxta='$旧值'", "$addhtmltxta='$新值'")`，**旧值变量不存在就静默不替换**，但 `file_put_contents` 照样执行 → 弹「写入成功」。
2. `str_replace("\\", '', file_get_contents($f))` 会剥掉整个文件的反斜杠，带 `\'` 转义的内容存进去可能变语法错误 → 每次保存后 `php -l`。

## 改后台账号

```bash
grep -naE "select .*from (admin|bbs_users)" <后台>/login.php   # 先确认查哪张表
```

- 查 `admin` 表的版本：密码是**明文**，直接 `update admin set username=…,password=…`。
- 查 `bbs_users ... role in (1,2)` 的版本：改 `bbs_users` 那条（见 SKILL.md §4.3 的列字符集字节写法）。

## 已接入的站点实例

| 站点根 | 对外域名 | 后台 | 库 | 广告变体 |
|---|---|---|---|---|
| `/www/wwwroot/yqsbbs1/bbs` | `bbs1.136.liny.us.kg` | `/bbs/522660/`（`摇钱树发财` / `adminysq522660`） | `522660yqs` | A：24+24 |
| `/www/wwwroot/test` | `20261029.6388999.com`（页内标题 173980.com） | `/abab8/`（`admin` / `ff168168`，明文） | `ht_183580bbs1_to` | B：14 槽 |

`/www/wwwroot/test` 下原有整套重复副本 `bbs/`（与根同库、面板界面一致），已备份到 `/www/backup/test-bbs-dup-*.tar.gz` 后删除；以后用户说「后台改了没效果」先确认他在哪个面板里操作。
