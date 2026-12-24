#!/bin/sh
# The persistent safety net of the 3a Goal (test/goal/try-lockout.sh), run
# on the test machine as root (docs/phases/phase-3.md -> step 8, The safety
# net). Two calendar timers in /etc/systemd/system, enabled, so a reboot or
# a power cycle from the panel keeps them:
#   hg-goal-net         at AT:        the firewall as before the run
#   hg-goal-net-reboot  at AT + GAP: the same, then a reboot, once
# Persistent=true: an AT that passed while the machine was down or booting
# fires as soon as timers run, both at once if both have passed. After
# hostgraph-recover.service (the early part of the boot rollback, bounded by
# its own start timeout); the late part is not waited for: the last resort
# does not depend on what it protects against, and a rollback cut short by
# the reboot goes on at the next boot. One lock: the stages never work at
# the same time, and once the reboot stage has begun, the first one does
# nothing. The reboot stage goes on whatever the first one does (after 150 s
# it kills it).
# A net that fired leaves W/fired: the run counts as failed.
#
#   sh healnet.sh arm W AT [GAP]  # W: a new directory on disk; AT: epoch
#                               # seconds; GAP: seconds between the stages (300)
#   sh healnet.sh fired W       # exit 0 and the times if it fired
#   sh healnet.sh disarm W      # units, stamps and W gone, under the same lock
#                               # (not got in 150 s: exit 1, all left as it is);
#                               # a stage that waited for it then does nothing
set -eu
D=/etc/systemd/system
N=hg-goal-net
W=$2
case $1 in
arm)
    AT=$3 GAP=${4:-300}
    [ ! -e "$W" ] || { echo "healnet: $W exists: an earlier run's net was not disarmed" >&2; exit 1; }
    for u in $N $N-reboot; do [ ! -e $D/$u.timer ] || { echo "healnet: $D/$u.timer exists" >&2; exit 1; }; done
    [ $((AT - $(date +%s))) -ge 240 ] || { echo "healnet: AT is less than 4 min away" >&2; exit 1; }
    mkdir -p "$W"
    [ "$(stat -f -c %T "$W")" != tmpfs ] || { rmdir "$W"; echo "healnet: $W is on tmpfs: gone after a power cycle" >&2; exit 1; }
    cp -a /etc/ufw "$W/etc-ufw"
    cp -a /etc/default/ufw "$W/default-ufw"
    nft -s list ruleset > "$W/nft"
    for k in $(grep -v '^#' /etc/ufw/sysctl.conf | grep = | cut -d= -f1 | tr / .); do sysctl -e "$k"; done | sed 's/ = /=/' > "$W/sysctl"
    : > "$W/lock"
    cat > "$W/heal.sh" <<EOS
#!/bin/sh
# The 3a Goal's safety net: the firewall as before the run. (A redirection
# that fails ends the shell: none here may, on a disk full or read-only.)
(: >> $W/heal.log) 2> /dev/null && exec >> $W/heal.log 2>&1
echo "\$(date -u +%FT%TZ) \$1" | tee -a $W/fired
[ -e $W/lock ] || exit 0
exec 9< $W/lock
if [ "\$1" = heal ]; then
    flock -w 150 9 && [ ! -e $W/rebooting ] || { echo "\$(date -u +%FT%TZ) heal: nothing done: the reboot stage has begun, or a disarm"; exit 0; }
else
    flock -w 150 9 || timeout 10 systemctl kill -s KILL $N.service
fi
[ -d $W/etc-ufw ] || { echo "\$(date -u +%FT%TZ) \$1: nothing done: no saved state (disarmed)"; exit 0; }
if [ "\$1" = reboot ]; then
    # Once: the next boot has no net left that could reboot again.
    touch $W/rebooting
    rm -f $D/timers.target.wants/$N.timer $D/timers.target.wants/$N-reboot.timer $D/$N.timer $D/$N-reboot.timer
fi
timeout 30 sync
# Files first: whatever hangs below, the next boot loads no lockout.
T=/etc/ufw.hg-\$1
rm -rf /etc/ufw.hg-heal /etc/ufw.hg-reboot
timeout 30 cp -a $W/etc-ufw \$T && rm -rf /etc/ufw && mv \$T /etc/ufw
timeout 30 cp -a $W/default-ufw /etc/default/ufw
timeout 30 sync
for t in iptables ip6tables; do timeout 20 \$t -w 10 -P INPUT ACCEPT; done
timeout 30 nft flush ruleset
[ ! -s $W/nft ] || timeout 30 nft -f $W/nft
timeout 20 sysctl -q -e -p $W/sysctl
echo "\$(date -u +%FT%TZ) \$1 done"
timeout 30 sync
[ "\$1" != reboot ] || systemctl reboot
EOS
    sh -n "$W/heal.sh"
    for u in $N $N-reboot; do
        what=heal t=$AT
        [ $u = $N ] || { what=reboot; t=$((AT + GAP)); }
        cat > $D/$u.service <<EOS
[Unit]
Description=Hostgraph 3a Goal: safety net ($what)
After=hostgraph-recover.service

[Service]
Type=oneshot
# Longer than the lock's wait and all command timeouts of heal.sh (430 s).
TimeoutStartSec=600
ExecStart=/bin/sh $W/heal.sh $what
EOS
        cat > $D/$u.timer <<EOS
[Unit]
Description=Hostgraph 3a Goal: safety net ($what)

[Timer]
OnCalendar=$(date -u -d "@$t" '+%Y-%m-%d %H:%M:%S') UTC
Persistent=true
AccuracySec=1s

[Install]
WantedBy=timers.target
EOS
    done
    sync
    systemctl daemon-reload
    systemctl enable --quiet --now $N.timer $N-reboot.timer
    sync
    # Armed means: both wait, for the time asked for.
    for u in $N $N-reboot; do
        t=$AT; [ $u = $N ] || t=$((AT + GAP))
        n=$(systemctl show --value -p NextElapseUSecRealtime $u.timer)
        if [ "$(systemctl is-active $u.timer)" != active ] || [ "$(date -d "$n" +%s)" != "$t" ]; then
            echo "healnet: $u.timer is not armed for $(date -u -d "@$t") (next: $n)" >&2; exit 1
        fi
        echo "safety net: $u.timer at $(date -u -d "@$t" '+%H:%M:%S') UTC"
    done
    ;;
fired) [ -s "$W/fired" ] && cat "$W/fired" ;;
disarm)
    if [ -e "$W/lock" ]; then
        exec 9< "$W/lock"
        flock -w 150 9 || { echo "healnet: not disarmed, nothing changed: a stage of the net has been at work for 150 s" >&2; exit 1; }
    fi
    systemctl disable --quiet --now $N.timer $N-reboot.timer 2> /dev/null || true
    for u in $N $N-reboot; do rm -f $D/$u.timer $D/$u.service /var/lib/systemd/timers/stamp-$u.timer; done
    systemctl daemon-reload
    # By one rename: a stage that waits for the lock finds all of it or nothing.
    case $W in /var/tmp/hg-goal-try) [ ! -e "$W" ] || { rm -rf /var/tmp/hg-goal-try.gone; mv /var/tmp/hg-goal-try /var/tmp/hg-goal-try.gone; rm -rf /var/tmp/hg-goal-try.gone; } ;; esac
    sync
    ;;
*) echo "usage: healnet.sh arm W AT [GAP] | fired W | disarm W" >&2; exit 2 ;;
esac
