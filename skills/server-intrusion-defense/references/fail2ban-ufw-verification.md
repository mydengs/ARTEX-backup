# fail2ban + ufw: proving the jail actually enforces

A fail2ban jail can report banned IPs while the firewall holds none of them. The
default `action`/`banaction` chain is the usual cause: when ONE action in the chain
errors out, fail2ban treats the whole ban as failed and rolls it back, but the jail
database still lists the IP.

## Symptom set

```
fail2ban-client status sshd
  |- Currently banned: 6
ufw status | grep -c 'by Fail2Ban'
  0
/var/log/fail2ban.log
  ERROR -- stderr: '/bin/sh: line 8: /usr/sbin/sendmail: No such file or directory'
  ERROR Failed to execute ban jail 'sshd' action 'sendmail-whois-lines': ... 'Error banning <ip>'
```

## Cause 1 — `action = %(action_mwl)s` in `[DEFAULT]`

`action_mwl` = ban + whois + log lines + **mail**. On a host without a working MTA
(`/usr/sbin/sendmail` absent) every ban rolls back. Diagnose:

```bash
grep -nE '^(action|banaction)' /etc/fail2ban/jail.local
```

Fix: delete the `action = %(action_mwl)s` line from `[DEFAULT]`. Per-jail
`banaction = ufw-telegram` (or `ufw`) keeps banning and notification working; only
the email leg is lost, which is what you want unless an MTA is verified working
first. Do not "fix" it by installing a mail server just to satisfy a notification
action — verify `sendmail` actually delivers before reintroducing it, or the next
ban silently rolls back again.

## Cause 2 — the ufw custom action expands to an invalid command

A hand-written `action.d/*-telegram.conf` frequently has:

```ini
[Init]
blocktype = reject
destination =
```

`<destination>` empty expands to a double space, so the command becomes
`ufw prepend reject from <ip> to  comment "by Fail2Ban"` and ufw replies
`ERROR: Wrong number of arguments`. Because the action's `actionban` is a shell
snippet run as one unit, the failure aborts the ban.

Prove the expansion by hand before touching the config — the failure is instant and
unambiguous:

```bash
ufw prepend reject from 198.51.100.77 to  comment "by Fail2Ban"   # ERROR: Wrong number of arguments
ufw prepend deny   from 198.51.100.77 to any comment "by Fail2Ban" # Rule inserted
```

Fix in `[Init]`:

```ini
blocktype = deny
# deny because ufw '-' reject can leave the client hanging on a TCP retry;
# deny is what `ufw insert 1 deny` (the manual path) also produces, keeping the two
# consistent so a later `ufw delete deny from <ip> to any` matches both.
destination = any
```

`any` is required — `to any` is what makes the rule a wildcard ban instead of an
error, and it matches the rule text the manual `ufw insert 1 deny ... to any` path
produces.

## Verification loop (run after every change)

```bash
fail2ban-client -t                      # OK: configuration test is successful
systemctl restart fail2ban && sleep 6
systemctl is-active fail2ban            # active

# round-trip on a TEST-NET-2 address — never a real IP
fail2ban-client set <jail> banip 198.51.100.77
sleep 3; ufw status | grep 198.51       # must show DENY ... # by Fail2Ban
fail2ban-client set <jail> unbanip 198.51.100.77
sleep 2; ufw status | grep 198.51 || echo CLEAN
```

Then re-register IPs that were banned while enforcement was broken — they sit in the
database but have no rule, and they will not be re-added by a restart:

```bash
for ip in $(fail2ban-client get <jail> banip); do
  fail2ban-client set <jail> unbanip "$ip" >/dev/null 2>&1; sleep 0.4
  fail2ban-client set <jail> banip   "$ip" >/dev/null 2>&1; sleep 0.6
done
```

Finally run the consistency check from SKILL.md (`MISSING: <ip>` must print nothing).

## Notes that save time

- `fail2ban-client get <jail> port` / `addfailregex` are **not** valid subcommands —
the error is `Invalid command (no get action or not yet implemented)`. Read the port
from `jail.local` with `configparser` or `grep -A6 '^\[<jail>\]'`.
- `ufw insert 1 deny ...` on an IP that already has a rule prints
  `Skipping inserting existing rule` — that is success, not a failure; the existing
  rule (possibly with a different comment) stays.
- `ufw status` deduplicates by target, so an IP banned by both a manual rule and
  fail2ban shows only one line. Do not read the single line as "fail2ban failed".
- Restarting fail2ban logs `Restore Ban <ip>` for each DB entry; it replays the
  action, so a restart is itself a chance to repair previously-unenforced bans —
  but an entry whose rule already exists is skipped, hence the unban/ban loop above.
- 宝塔 hosts: pure-ftpd commonly listens on a shifted port (e.g. 21021) and sshd on a
  non-22 port. Set each jail's `port` from `ss -tlnp`, not from the upstream default.
