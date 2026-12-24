#!/bin/sh
# The persistent safety net of the 3a Goal (test/goal/try-lockout.sh), run
# on the test machine as root (docs/phases/phase-3.md -> step 8, The safety
# net). Two calendar timers in /etc/systemd/system, enabled, so a reboot or
# a power cycle from the panel keeps them:
#   hg-goal-net         at AT:        the firewall as before the run
#   hg-goal-net-reboot  at AT + GAP: the same, then a reboot, once
# Persistent=true: an AT that passed while the machine was down or booting
# fires as soon as timers run, both at once if both have passed. After
# hostgraph-recover.service (bounded by its own start timeout), never in the
# middle of the boot rollback: the late part has no timeout, so it is not in
# After= but waited for up to 2 min, by both. One lock: the stages never
# work at the same time, and once the reboot stage has begun, the first one
# does nothing. Every wait ends: the reboot stage goes on whatever the first
# one does (after 150 s it kills it).
# A net that fired leaves W/fired: the run counts as failed.
#
#   sh healnet.sh arm W AT [GAP]  # W: a new directory on disk; AT: epoch
#                               # seconds; GAP: seconds between the stages (300)
#   sh healnet.sh fired W       # exit 0 and the times if it fired
#   sh healnet.sh disarm W      # units, stamps and W gone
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
up() { cut -d. -f1 /proc/uptime; }
end=\$((\$(up) + 120))
while [ "\$(timeout 5 systemctl show --value -p ActiveState hostgraph-recover-late.service)" = activating ] && [ "\$(up)" -lt \$end ]; do sleep 1; done
exec 9< $W/lock
if [ "\$1" = heal ]; then
    flock -w 150 9 && [ ! -e $W/rebooting ] || { echo "\$(date -u +%FT%TZ) heal: nothing done: the reboot stage has begun"; exit 0; }
else
    flock -w 150 9 || timeout 10 systemctl kill -s KILL $N.service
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
# Longer than all waits and command timeouts of heal.sh together (555 s).
TimeoutStartSec=900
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
    systemctl disable --quiet --now $N.timer $N-reboot.timer 2> /dev/null || true
    for u in $N $N-reboot; do rm -f $D/$u.timer $D/$u.service /var/lib/systemd/timers/stamp-$u.timer; done
    systemctl daemon-reload
    case $W in /var/tmp/hg-goal-try) rm -rf /var/tmp/hg-goal-try ;; esac
    sync
    ;;
*) echo "usage: healnet.sh arm W AT | fired W | disarm W" >&2; exit 2 ;;
esac
