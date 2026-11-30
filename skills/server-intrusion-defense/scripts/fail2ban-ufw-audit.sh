#!/usr/bin/env bash
# fail2ban-ufw-audit.sh — prove that fail2ban jails actually enforce in ufw.
#
# Read-only. Prints a verdict per jail plus a global count of ufw rules that
# fail2ban claims to own. Exits 1 if any jail lists an IP that ufw does not hold.
#
#   bash fail2ban-ufw-audit.sh            # audit every jail
#   bash fail2ban-ufw-audit.sh sshd       # audit one jail
set -uo pipefail

jails=${*:-$(fail2ban-client status 2>/dev/null | grep 'Jail list:' | sed 's/.*Jail list:[[:space:]]*//' | tr ',' ' ')}
rc=0

printf '=== fail2ban -> ufw enforcement audit ===\n'
printf 'ufw rules owned by fail2ban: %s\n\n' "$(ufw status 2>/dev/null | grep -c 'by Fail2Ban')"

for jail in $jails; do
  [ -z "$jail" ] && continue
  status=$(fail2ban-client status "$jail" 2>/dev/null) || { echo "[$jail] jail not found"; continue; }
  port=$(awk -v j="$jail" '$0=="["j"]"{f=1;next} /^\[/{f=0} f && $1=="port"{print $3}' /etc/fail2ban/jail.local 2>/dev/null)
  banned=$(echo "$status" | sed -n 's/.*Banned IP list:[[:space:]]*//p')
  count=$(echo "$status" | sed -n 's/.*Currently banned:[[:space:]]*//p')

  printf '[%s] port=%s currently_banned=%s\n' "$jail" "${port:-?}" "${count:-0}"

  missing=0
  for ip in $banned; do
    if ufw status 2>/dev/null | grep -q -- "$ip"; then
      printf '  OK      %s\n' "$ip"
    else
      printf '  MISSING %s  <- in jail DB, absent from ufw\n' "$ip"
      missing=$((missing + 1))
    fi
  done

  if [ "$missing" -gt 0 ]; then
    printf '  VERDICT: %s of %s bans NOT enforced\n\n' "$missing" "${count:-0}"
    rc=1
  else
    printf '  VERDICT: consistent\n\n'
  fi
done

if [ "$rc" -ne 0 ]; then
  cat <<'EOS'
Repair order:
  1. fail2ban-client -t                      # config must parse
  2. grep -nE '^(action|banaction)' /etc/fail2ban/jail.local
       remove  action = %(action_mwl)s  from [DEFAULT] (needs sendmail that actually works)
  3. grep -A4 '\[Init\]' /etc/fail2ban/action.d/ufw-telegram.conf
       destination must be 'any', blocktype 'deny'
  4. systemctl restart fail2ban  &&  sleep 6
  5. re-register: for ip in $(fail2ban-client get <jail> banip); do
       fail2ban-client set <jail> unbanip "$ip"; fail2ban-client set <jail> banip "$ip"; done
  6. re-run this script (must print 'consistent')
EOS
exit 1
fi

echo 'All jails consistent: every in-register ban has a matching ufw rule.'
