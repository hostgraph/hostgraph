#!/usr/bin/env bash
# Units across a real reboot (docs/rollback.md -> Units): a session
# enables a, disables b, masks c, starts d and writes a drop-in for d in
# /run; its rollback is crashed (sysrq b) and the boot units finish it
# (the binary, or rollback.sh --pending when the binary is gone).
#   late:  at its 20th file step (disables and stops done before it);
#   early: before any unit action.
# The boot after the crash (B1) puts the files back, the enablement as
# link files, calls nothing in systemd, and reboots (R2'); the boot
# after it (B2) starts from them. In B2: a disabled and inactive, b
# enabled and started (the boot applied its enablement), c unmasked, d
# inactive, the /run drop-in gone with the boot, the files restored, no
# pending marker. The session also wrote /etc/sysctl.d/99-hgt-rbr.conf
# and set vm.vfs_cache_pressure: B2's systemd-sysctl applies the restored
# files, so the value is the one before the session; the rollback writes
# no value after a reboot. Firewall loaders that run at boot (ufw,
# nftables, ...) start after the recovery (Before=network-pre.target and
# those units).
#   hand:  no rollback before the crash. The session put a bad file beside
#          the configuration of a service that runs (e; reloaded, it lives
#          on) and installed a service that cannot run (n). The boot after
#          the crash starts both, they fail, and `check` rolls the session
#          back by hand (the binary; nobin: rollback.sh): e runs again, n
#          is gone, no failed unit of the test is left. It also wrote a full
#          unit file over the one of f, a service that runs (`systemctl edit
#          --full`): the boot starts f from the session's file, and after the
#          rollback it runs from its own again. And it broke the
#          configuration of h and restarted it by an alias (ha): h fails at
#          the boot too and takes i along (BindsTo=h), which the session never
#          named: both run again.
# Manual (it crashes the machine), from the driver after
# `test/remote.sh ALIAS <any scenario>` copied the binary and test/:
#   ssh ALIAS bash /root/hostgraph/test/crash/reboot-units.sh arm bin|nobin [late|early|hand]
#   until ssh ALIAS bash /root/hostgraph/test/crash/reboot-units.sh ready; do sleep 15; done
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
    for x in a b c d e n f h i; do
        systemctl stop $U-$x.service > /dev/null 2>&1 || true
        systemctl unmask $U-$x.service > /dev/null 2>&1 || true
        systemctl disable $U-$x.service > /dev/null 2>&1 || true
    done
    rm -f $UD/$U-*.service /etc/systemd/system/$U-f.service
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
    mkdir -p "$E" "$W"
    if [ "$when" = hand ]; then
        app() { printf '[Unit]\nDescription=Hostgraph reboot test %s\n[Service]\nExecStart=/bin/sh -c "sleep 1; [ ! -e %s ] && exec sleep infinity; exit 1"\nExecReload=/bin/true\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2"; }
        app e "$E/bad" > $UD/$U-e.service
        app n / > "$W/n.service"
        for v in old new; do printf '[Service]\nEnvironment=V=%s\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $v > "$W/f.$v"; done
        cp "$W/f.old" $UD/$U-f.service
        app h "$E/hbad" > $UD/$U-h.service
        ln -s $U-h.service $UD/$U-ha.service
        printf '[Unit]\nBindsTo=%s-h.service\nAfter=%s-h.service\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $U $U > $UD/$U-i.service
        systemctl daemon-reload
        systemctl enable --now $U-e.service $U-f.service $U-h.service $U-i.service 2> /dev/null
        sleep 2 # it has read its configuration
        "$HG" trace --state-dir "$ST" -- bash -c "
            touch $E/bad && systemctl reload $U-e.service &&
            touch $E/hbad && systemctl restart $U-ha.service &&
            cp $W/n.service $UD/$U-n.service && systemctl daemon-reload &&
            cp $W/f.new /etc/systemd/system/$U-f.service && systemctl daemon-reload &&
            systemctl restart $U-f.service &&
            systemctl enable --now $U-n.service 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        ls "$ST/tx" | sort | tail -n 1 > "$W/tx"
        cat /proc/sys/kernel/random/boot_id > "$W/arm_boot"
        systemctl is-active --quiet $U-e.service || die "e does not live on"
        sync
        setsid sh -c 'sleep 1; echo b > /proc/sysrq-trigger' < /dev/null > /dev/null 2>&1 &
        exit 0
    fi
    systemctl enable $U-b.service 2> /dev/null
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
    cat /proc/sys/kernel/random/boot_id > "$W/arm_boot"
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
ready)
    # Booted, the boot units done, and the rollback at its end (its
    # marker gone, or a person needed).
    st=$(timeout 10 systemctl is-system-running --wait 2> /dev/null) || true
    case $st in running | degraded) ;; *) echo "not ready: $st"; exit 3 ;; esac
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        [ "$(systemctl show -p ActiveState --value $u)" != activating ] || { echo "not ready: $u is running"; exit 3; }
    done
    rid=$(ls "$ST/tx" | sort | tail -n 1)
    if [ -n "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] && [ ! -f "$ST/tx/$rid/needs_person" ]; then
        echo "not ready: the rollback is pending (a reboot of it under way?)"; exit 3
    fi
    echo ready
    ;;
check)
    read -r mode when < /var/tmp/hg-rbr-mode
    # The late unit (rollback.sh without the binary) starts after
    # basic.target and nothing waits for it: the boot settles first.
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    bad=0
    if [ "$when" = hand ]; then
        cur=$(cat /proc/sys/kernel/random/boot_id)
        [ "$cur" != "$(cat "$W/arm_boot")" ] || die "no reboot"
        sleep 2
        failed() { systemctl list-units --all --plain --no-legend --state=failed | grep -o "^$U-[a-z]*" | paste -sd ' '; }
        echo "after the boot: failed: $(failed); $(systemctl is-system-running)"
        [ "$(failed)" = "$U-e $U-h $U-n" ] || { echo "wanted e, h and n failed"; bad=1; }
        ! systemctl is-active --quiet $U-i.service || { echo "i runs without h"; bad=1; }
        fv() { tr '\0' '\n' < "/proc/$(systemctl show -p MainPID --value $U-f.service)/environ" 2> /dev/null | sed -n 's/^V=//p'; }
        [ "$(fv)" = new ] || { echo "f does not run from the session's file: '$(fv)'"; bad=1; }
        tx=$(cat "$W/tx") rc=0
        if [ "$mode" = nobin ]; then sh "$ST/tx/$tx/rollback.sh" > "$W/rb.out" 2>&1 || rc=$?
        else "$HG" rollback --state-dir "$ST" "$tx" > "$W/rb.out" 2>&1 || rc=$?; fi
        sed 's/^/  /' "$W/rb.out"
        [ $rc = 0 ] || { echo "rollback: exit $rc"; bad=1; }
        sleep 3
        echo "after the rollback: failed: $(failed); e $(systemctl is-active $U-e.service); $(systemctl is-system-running)"
        [ -z "$(failed)" ] || bad=1
        systemctl is-active --quiet $U-e.service || bad=1
        echo "h (named by its alias) $(systemctl is-active $U-h.service); i (went down with it) $(systemctl is-active $U-i.service)"
        systemctl is-active --quiet $U-h.service && systemctl is-active --quiet $U-i.service || bad=1
        echo "f: $(systemctl is-active $U-f.service), V=$(fv)"
        [ "$(fv)" = old ] || bad=1
        [ ! -e "$E/bad" ] && [ ! -e $UD/$U-n.service ] && [ ! -e /etc/systemd/system/$U-f.service ] || { echo "a file of the session is left"; bad=1; }
        ! systemctl list-units --all --plain --no-legend | grep -F "$U-n.service" || bad=1
        [ $bad = 0 ] && echo "PASS $mode $when" || echo "FAIL $mode $when"
        exit $bad
    fi
    rid=$(ls "$ST/tx" | sort | tail -n 1)
    cur=$(cat /proc/sys/kernel/random/boot_id)
    # The `rebooted` mark's boots (v=1: `boot`); only the boot that put
    # the files back changes anything here: one reboot.
    b1=$(sed -n 's/^boots=//p' "$ST/tx/$rid/rebooted" 2> /dev/null)
    [ -n "$b1" ] || b1=$(sed -n 's/^boot=//p' "$ST/tx/$rid/rebooted" 2> /dev/null)
    echo "boots: armed in $(cat "$W/arm_boot"), reboots requested in ${b1:-(none)}, now $cur"
    [ "$(echo $b1 | wc -w)" = 1 ] && [ "$b1" != "$cur" ] && [ "$b1" != "$(cat "$W/arm_boot")" ] || { echo "not one reboot"; bad=1; }
    echo "boot unit: $(systemctl show -p Result --value hostgraph-recover.service), ran: $(systemctl show -p ConditionResult --value hostgraph-recover.service)"
    echo "late unit: $(systemctl show -p Result --value hostgraph-recover-late.service), ran: $(systemctl show -p ConditionResult --value hostgraph-recover-late.service)"
    for b in $b1 $cur; do
        echo "boot $b:"
        journalctl -b "${b//-/}" -u hostgraph-recover.service -u hostgraph-recover-late.service -o cat --no-pager > "$W/units-$b.log" 2>&1
        [ -s "$W/units-$b.log" ] || { echo "  no journal lines of the boot units"; bad=1; }
        grep -E "units|sysctl|rolled back|by rollback.sh|rollback.sh|reboot|boot:" "$W/units-$b.log" | sed 's/^/  /'
        grep -E '^units: (stopped|started|restarted|reloaded|enabled|disabled|masked|unmasked|daemon-reload|reset)' "$W/units-$b.log" | grep -v ' as files ' | grep -q . && { echo "  a unit call by the boot parts"; bad=1; }
    done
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
