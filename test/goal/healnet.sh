#!/bin/sh
# The persistent safety net of the 3a Goal (test/goal/try-lockout.sh), run
# on the test machine as root (docs/phases/phase-3.md -> step 8, The safety
# net). Two calendar timers in /etc/systemd/system, enabled, so a reboot or
# a power cycle from the panel keeps them:
#   hg-goal-net         at AT:        the firewall as before the run
#   hg-goal-net-reboot  at AT + 5 min: the same, then a reboot, once
# Persistent=true: an AT that passed while the machine was down or booting
# fires as soon as timers run. After hostgraph-recover.service (bounded by
# its own start timeout), never in the middle of the boot rollback. The late
# part has no timeout, so it is not in After= but waited for up to 2 min.
# A net that fired leaves W/fired: the run counts as failed.
#
#   sh healnet.sh arm W AT      # W: a new directory on disk; AT: epoch seconds
#   sh healnet.sh fired W       # exit 0 and the times if it fired
#   sh healnet.sh disarm W      # units, stamps and W gone
set -eu
D=/etc/systemd/system
N=hg-goal-net
W=$2
case $1 in
arm)
    AT=$3
    [ ! -e "$W" ] || { echo "healnet: $W exists: an earlier run's net was not disarmed" >&2; exit 1; }
    for u in $N $N-reboot; do [ ! -e $D/$u.timer ] || { echo "healnet: $D/$u.timer exists" >&2; exit 1; }; done
    [ $((AT - $(date +%s))) -ge 240 ] || { echo "healnet: AT is less than 4 min away" >&2; exit 1; }
    mkdir -p "$W"
    [ "$(stat -f -c %T "$W")" != tmpfs ] || { rmdir "$W"; echo "healnet: $W is on tmpfs: gone after a power cycle" >&2; exit 1; }
    cp -a /etc/ufw "$W/etc-ufw"
    cp -a /etc/default/ufw "$W/default-ufw"
    nft -s list ruleset > "$W/nft"
    for k in $(grep -v '^#' /etc/ufw/sysctl.conf | grep = | cut -d= -f1 | tr / .); do sysctl -e "$k"; done | sed 's/ = /=/' > "$W/sysctl"
    cat > "$W/heal.sh" <<EOS
#!/bin/sh
# The 3a Goal's safety net: the firewall as before the run.
exec >> $W/heal.log 2>&1
echo "\$(date -u +%FT%TZ) \$1" | tee -a $W/fired
if [ "\$1" = reboot ]; then
    # Once: the next boot has no net left that could reboot again.
    rm -f $D/timers.target.wants/$N.timer $D/timers.target.wants/$N-reboot.timer $D/$N.timer $D/$N-reboot.timer
fi
sync
if [ "\$1" = heal ]; then
    i=0
    while [ \$i -lt 120 ] && [ "\$(systemctl show --value -p ActiveState hostgraph-recover-late.service)" = activating ]; do sleep 1; i=\$((i + 1)); done
fi
# Files first: whatever hangs below, the next boot loads no lockout.
rm -rf /etc/ufw.hg-heal && cp -a $W/etc-ufw /etc/ufw.hg-heal && rm -rf /etc/ufw && mv /etc/ufw.hg-heal /etc/ufw
cp -a $W/default-ufw /etc/default/ufw
sync
for t in iptables ip6tables; do timeout 20 \$t -w 10 -P INPUT ACCEPT; done
timeout 30 nft flush ruleset
[ ! -s $W/nft ] || timeout 30 nft -f $W/nft
timeout 20 sysctl -q -e -p $W/sysctl
echo "\$(date -u +%FT%TZ) \$1 done"
sync
[ "\$1" != reboot ] || systemctl reboot
EOS
    sh -n "$W/heal.sh"
    for u in $N $N-reboot; do
        what=heal t=$AT
        [ $u = $N ] || { what=reboot; t=$((AT + 300)); }
        cat > $D/$u.service <<EOS
[Unit]
Description=Hostgraph 3a Goal: safety net ($what)
After=hostgraph-recover.service

[Service]
Type=oneshot
TimeoutStartSec=300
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
        t=$AT; [ $u = $N ] || t=$((AT + 300))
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
