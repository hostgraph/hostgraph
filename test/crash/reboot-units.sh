#!/usr/bin/env bash
# Units across a real reboot (docs/rollback.md -> Units): a session
# enables a, disables b, masks c, starts d and writes a drop-in for d in
# /run; its rollback is crashed (sysrq b) and the boot unit finishes it
# (the binary, or rollback.sh --pending when the binary is gone).
#   late:  at its 20th file step (disables and stops done before it);
#   early: before any unit action: the boot starts a from the session's
#          link, the recovery disables a and stops it (cancels the job).
# After the boot: a disabled and inactive, b enabled and started (its
# enablement went back), c unmasked, d inactive, the /run drop-in gone
# with the boot, the files restored, no pending marker. The session also
# wrote /etc/sysctl.d/99-hgt-rbr.conf and set vm.vfs_cache_pressure: the
# boot unit (Before=systemd-sysctl.service) removes the file before
# systemd-sysctl applies the files, so the value after the boot is the
# one before the session; the rollback writes no value after a reboot.
# Firewall loaders that run at boot (ufw, nftables, ...) start after the
# recovery (Before=network-pre.target and those units).
# Manual (it crashes the machine), from the driver after
# `test/remote.sh ALIAS <any scenario>` copied the binary and test/:
#   ssh ALIAS bash /root/hostgraph/test/crash/reboot-units.sh arm bin|nobin [late|early]
#   (wait for the reboot)
#   ssh ALIAS bash /root/hostgraph/test/crash/reboot-units.sh check
#   ssh ALIAS bash /root/hostgraph/test/crash/reboot-units.sh cleanup
# Results: docs/notes.md -> Units.
set -u
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-rbr
ST=$W/state
U=hgt-rbr
UD=/usr/local/lib/systemd/system
E=/etc/hostgraph-test/rbr
NOBIN=/var/tmp/hg-rbr-nobin
CONF=/etc/sysctl.d/99-hgt-rbr.conf
K=/proc/sys/vm/vfs_cache_pressure
die() { echo "FAIL: $*"; exit 1; }

cleanup() {
    for x in a b c d; do
        systemctl stop $U-$x.service > /dev/null 2>&1 || true
        systemctl unmask $U-$x.service > /dev/null 2>&1 || true
        systemctl disable $U-$x.service > /dev/null 2>&1 || true
    done
    rm -f $UD/$U-*.service
    rm -f $CONF
    [ -f /var/tmp/hg-rbr-sysctl ] && cat /var/tmp/hg-rbr-sysctl > $K
    rm -rf /run/systemd/system/$U-* "$E" "$W" "$NOBIN" /var/tmp/hg-rbr-mode /var/tmp/hg-rbr-sysctl
    rmdir /etc/hostgraph-test 2> /dev/null || true
    if [ -e /var/tmp/hg-rbr-made-ud ]; then rmdir $UD ${UD%/*} 2> /dev/null; rm -f /var/tmp/hg-rbr-made-ud; fi
    systemctl daemon-reload
    systemctl reset-failed > /dev/null 2>&1 || true
    "$HG" recover --install-unit > /dev/null
    ls /var/lib/hostgraph/pending 2> /dev/null
}

case $1 in
arm)
    mode=$2 when=${3:-late}
    cleanup > /dev/null
    [ -d $UD ] || { mkdir -p $UD && touch /var/tmp/hg-rbr-made-ud; }
    echo "$mode $when" > /var/tmp/hg-rbr-mode
    cat $K > /var/tmp/hg-rbr-sysctl
    v=137
    [ "$(cat $K)" = 137 ] && v=138
    for x in a b c d; do
        printf '[Unit]\nDescription=Hostgraph reboot test %s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $x > $UD/$U-$x.service
    done
    systemctl daemon-reload
    systemctl enable $U-b.service 2> /dev/null
    mkdir -p "$E" "$W"
    for i in $(seq 40); do echo "original $i" > "$E/f$i"; done
    sync
    "$HG" trace --state-dir "$ST" -- bash -c "
        systemctl enable $U-a.service 2> /dev/null &&
        systemctl disable $U-b.service 2> /dev/null && systemctl mask $U-c.service 2> /dev/null &&
        systemctl start $U-d.service &&
        mkdir -p /run/systemd/system/$U-d.service.d &&
        printf '[Service]\nEnvironment=X=1\n' > /run/systemd/system/$U-d.service.d/x.conf &&
        printf 'vm.vfs_cache_pressure = $v\n' > $CONF && sysctl -q -p $CONF &&
        for i in \$(seq 40); do echo changed > $E/f\$i; done" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
    tx=$(ls "$ST/tx" | sort | tail -n 1)
    echo "$tx" > "$W/tx"
    "$HG" rollback --state-dir "$ST" "$tx" --dry-run > "$W/dry.out" 2>&1
    grep units "$W/dry.out"
    at=after-wal:20
    [ "$when" = late ] || at=before-units
    bin=$HG args=()
    if [ "$mode" = nobin ]; then
        mkdir -p "$NOBIN"; cp "$HG" "$NOBIN/hostgraph"; bin=$NOBIN/hostgraph
        args=(--test-crash-wait "$W/nobin.removed")
    fi
    sync
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1' rb "$bin" rollback --state-dir "$ST" "$tx" --test-crash-at $at --test-crash-mode sysrq "${args[@]}" < /dev/null > /dev/null 2>&1 &
    if [ "$mode" = nobin ]; then
        for i in $(seq 4000); do ls /var/lib/hostgraph/pending/* > /dev/null 2>&1 && break; sleep 0.005; done
        # The boot unit's own copy too, or it finishes the rollback instead
        # of rollback.sh; cleanup's install-unit puts it back.
        rm -f "$NOBIN/hostgraph" /var/lib/hostgraph/bin/hostgraph; sync "$NOBIN" /var/lib/hostgraph/bin
        echo removed > "$W/nobin.removed"; sync "$W/nobin.removed"
    fi
    sleep 30
    echo "still up: the crash did not happen"; cat "$W/rb.out"
    ;;
check)
    read -r mode when < /var/tmp/hg-rbr-mode
    # The late unit (rollback.sh without the binary) starts after
    # basic.target and nothing waits for it: the boot settles first.
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    echo "boot unit: $(systemctl show -p Result --value hostgraph-recover.service), ran: $(systemctl show -p ConditionResult --value hostgraph-recover.service)"
    echo "late unit: $(systemctl show -p Result --value hostgraph-recover-late.service), ran: $(systemctl show -p ConditionResult --value hostgraph-recover-late.service)"
    journalctl -b -u hostgraph-recover.service -u hostgraph-recover-late.service --no-pager | grep -E "units|sysctl|rolled back|by rollback.sh|rollback.sh" | sed 's/^.*\]: //'
    bad=0
    [ -z "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] || { echo "pending marker left"; bad=1; }
    [ "$(systemctl is-enabled $U-a.service)" = disabled ] || { echo "a: $(systemctl is-enabled $U-a.service), want disabled"; bad=1; }
    systemctl is-active --quiet $U-a.service && { echo "a active (the boot's start job was not cancelled)"; bad=1; }
    [ "$(systemctl is-enabled $U-b.service)" = enabled ] || { echo "b not enabled"; bad=1; }
    for i in $(seq 20); do systemctl is-active --quiet $U-b.service && break; sleep 0.5; done
    systemctl is-active --quiet $U-b.service || { echo "b not active (its enablement went back)"; bad=1; }
    [ "$(systemctl is-enabled $U-c.service)" = disabled ] || { echo "c: $(systemctl is-enabled $U-c.service), want disabled (unmasked)"; bad=1; }
    systemctl is-active --quiet $U-d.service && { echo "d active"; bad=1; }
    [ ! -e /run/systemd/system/$U-d.service.d ] || { echo "/run drop-in back?"; bad=1; }
    for i in $(seq 40); do [ "$(cat "$E/f$i")" = "original $i" ] || { echo "f$i not restored"; bad=1; break; }; done
    [ ! -e $CONF ] || { echo "$CONF not removed"; bad=1; }
    # Boot order: no cycle broken, recovery done before systemd-sysctl.
    journalctl -b --no-pager | grep -iE "ordering cycle|to break ordering cycle" && { echo "ordering cycle at boot"; bad=1; }
    rd=$(systemctl show -p ExecMainExitTimestampMonotonic --value hostgraph-recover.service)
    ss=$(systemctl show -p ExecMainStartTimestampMonotonic --value systemd-sysctl.service)
    echo "recover done at ${rd}us, systemd-sysctl started at ${ss}us (monotonic)"
    [ -n "$rd" ] && [ -n "$ss" ] && [ "$rd" -gt 0 ] && [ "$ss" -ge "$rd" ] || { echo "systemd-sysctl started before the recovery finished"; bad=1; }
    # Firewall loaders that ran at this boot started after the recovery
    # (restored firewall files are what they load).
    for f in ufw nftables netfilter-persistent iptables ip6tables ipset; do
        fs=$(systemctl show -p ExecMainStartTimestampMonotonic --value $f.service 2> /dev/null)
        [ -n "$fs" ] && [ "$fs" -gt 0 ] || continue
        echo "$f.service started at ${fs}us"
        [ "$fs" -ge "$rd" ] || { echo "$f.service started before the recovery finished"; bad=1; }
    done
    [ "$(cat $K)" = "$(cat /var/tmp/hg-rbr-sysctl)" ] || { echo "vm.vfs_cache_pressure $(cat $K), want $(cat /var/tmp/hg-rbr-sysctl) (did systemd-sysctl apply the file before the rollback removed it?)"; bad=1; }
    [ $bad = 0 ] && echo "PASS $mode $when" || echo "FAIL $mode $when"
    ;;
cleanup) cleanup ;;
esac
