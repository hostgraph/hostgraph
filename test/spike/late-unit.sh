#!/usr/bin/env bash
# Phase 3 step 5: the dummy-unit boot check, before the late part is
# written (docs/phases/phase-3.md -> step 5, Late). One boot on hg-sandbox
# with dummy units checks D14's two untested proposals:
#   A. nothing waits for the late unit (DefaultDependencies=no,
#      After=basic.target, wanted by multi-user.target): multi-user.target
#      is reached while the late unit still sleeps;
#   B. a waiting `systemctl start` of a unit ordered after
#      multi-user.target, from the late unit, does not deadlock;
#   C. a unit's file and links removed as files by an early unit (before
#      sysinit.target), then `stop --no-block` while PID 1 still has it
#      loaded, then `daemon-reload` (the early part's order, step 5),
#      leave no job and no failed unit. hg5-gone2 keeps the first run's
#      order (reload, no stop) for comparison: its queued start job is
#      failed by the reload ("Failed to start" in the journal).
# Only dummy units (hg5-*); the host's sshd, units and network are never
# touched. One-shot: the early unit removes its arming file first.
#
# From the driver:
#   test/spike/late-unit.sh drive ALIAS     prepare, reboot, wait (20 min), collect, restore
# On the machine (root): prepare | early | late | collect | restore
set -u
W=/var/tmp/hg-spike/late
H=/root/hostgraph/test/spike
SD=/etc/systemd/system
up() { cut -d' ' -f1 /proc/uptime; }
mono() { systemctl show -p "$2" --value "$1"; }

case ${1:-} in
drive)
    HOST=${2:?usage: late-unit.sh drive ALIAS}
    cd "$(dirname "$0")/../.."
    mkdir -p test/spike/logs
    LOG=test/spike/logs/$HOST-$(date -u +%Y%m%dT%H%M%SZ)-late-unit.log
    r() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=8 -o BatchMode=yes "$HOST" "$@"; }
    say() { printf '%s %s\n' "$(TZ=Europe/Helsinki date +%H:%M:%S)" "$*"; }
    {
        rsync -a --delete --exclude '__pycache__' --exclude '/matrix/logs/' --exclude '/crash/logs/' --exclude '/spike/logs/' test/ "$HOST:/root/hostgraph/test/" || exit 1
        r "bash $H/late-unit.sh prepare" || exit 1
        boot0=$(r 'cat /proc/sys/kernel/random/boot_id')
        say "reboot $HOST (boot $boot0)"; t0=$(date +%s)
        r 'systemctl reboot' 2>/dev/null
        sleep 20
        while :; do
            b=$(r 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)
            [ -n "$b" ] && [ "$b" != "$boot0" ] && break
            [ $(( $(date +%s) - t0 )) -gt 1200 ] && { say "no SSH after 20 min: leave the machine, tell the maintainer"; exit 1; }
            sleep 5
        done
        say "SSH back after $(( $(date +%s) - t0 )) s"
        for i in $(seq 60); do r "test -e $W/late.txt" && break; sleep 5; done
        r 'systemctl is-system-running --wait > /dev/null 2>&1'
        rc=0; r "bash $H/late-unit.sh collect" || rc=$?
        r "bash $H/late-unit.sh restore"
        say "collect exit $rc"
        exit $rc
    } 2>&1 | tee "$LOG"
    exit "${PIPESTATUS[0]}"
    ;;
prepare)
    [ "$(id -u)" = 0 ] || { echo "root only" >&2; exit 1; }
    rm -rf $W; mkdir -p $W
    cat > $SD/hg5-early.service <<EOF
[Unit]
Description=Hostgraph step 5 check: the early part's position
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target shutdown.target
Conflicts=shutdown.target
ConditionPathExists=$W/armed
[Service]
Type=oneshot
TimeoutStartSec=30
ExecStart=/bin/bash $H/late-unit.sh early
[Install]
WantedBy=sysinit.target
EOF
    cat > $SD/hg5-late.service <<EOF
[Unit]
Description=Hostgraph step 5 check: the late part's position
DefaultDependencies=no
After=basic.target
Before=shutdown.target
Conflicts=shutdown.target
ConditionPathExists=$W/late-armed
[Service]
Type=oneshot
TimeoutStartSec=120
ExecStart=/bin/bash $H/late-unit.sh late
[Install]
WantedBy=multi-user.target
EOF
    # Ordered after multi-user.target, default dependencies: what the late
    # part's waiting start of such a unit looks like.
    printf '[Unit]\nDescription=Hostgraph step 5 check: a unit after multi-user.target\nAfter=multi-user.target\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n' > $SD/hg5-after.service
    printf '[Unit]\nDescription=Hostgraph step 5 check: an ordinary unit\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n' > $SD/hg5-plain.service
    # The unit whose file (and link) the early part removes; enabled, it
    # would run at boot.
    for g in hg5-gone hg5-gone2; do
        printf '[Unit]\nDescription=Hostgraph step 5 check: a unit the early part removes\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' > $SD/$g.service
    done
    systemctl daemon-reload
    systemctl enable hg5-early.service hg5-late.service hg5-gone.service hg5-gone2.service 2>&1
    ls -l $SD/multi-user.target.wants/hg5-gone.service $SD/multi-user.target.wants/hg5-gone2.service || exit 1
    touch $W/armed; sync
    echo "armed: hg5-early (before sysinit.target), hg5-late (after basic.target), hg5-gone enabled"
    ;;
early)
    rm -f $W/armed; sync     # one-shot
    {
        echo "boot $(cat /proc/sys/kernel/random/boot_id)"
        echo "early_start $(up)"
        echo "jobs before the early part:"; timeout 5 systemctl list-jobs --no-legend 2>&1 | grep hg5 | sed 's/^/  /'
        rm -f $SD/hg5-gone.service $SD/multi-user.target.wants/hg5-gone.service $SD/hg5-gone2.service $SD/multi-user.target.wants/hg5-gone2.service
        t=$(up); timeout 5 systemctl stop --no-block hg5-gone.service; echo "stop --no-block hg5-gone (before the reload) rc=$? $(up) (from $t)"
        t=$(up); timeout 10 systemctl daemon-reload; echo "daemon-reload rc=$? $(up) (from $t)"
        t=$(up); timeout 5 systemctl stop --no-block hg5-gone2.service; echo "stop --no-block hg5-gone2 (after the reload) rc=$? $(up) (from $t)"
        echo "jobs after the early part:"; timeout 5 systemctl list-jobs --no-legend 2>&1 | sed 's/^/  /'
        echo "early_end $(up) mono_ns $(awk '{print $1}' /proc/uptime)"
    } > $W/early.txt 2>&1
    cat /proc/sys/kernel/random/boot_id > $W/late-armed; sync
    ;;
late)
    {
        echo "boot $(cat /proc/sys/kernel/random/boot_id)"
        echo "late_start $(up)"
        sleep 10
        echo "after 10 s: multi-user.target ActiveState=$(systemctl show -p ActiveState --value multi-user.target) at $(up)"
        echo "multi-user.target ActiveEnterTimestampMonotonic=$(mono multi-user.target ActiveEnterTimestampMonotonic)"
        echo "hg5-late ExecMainStartTimestampMonotonic=$(mono hg5-late.service ExecMainStartTimestampMonotonic)"
        t=$(up); timeout 40 systemctl start hg5-after.service; echo "start hg5-after (After=multi-user.target) rc=$? $(up) (from $t)"
        t=$(up); timeout 40 systemctl start hg5-plain.service; echo "start hg5-plain rc=$? $(up) (from $t)"
        echo "hg5-gone: LoadState=$(systemctl show -p LoadState --value hg5-gone.service) ActiveState=$(systemctl show -p ActiveState --value hg5-gone.service)"
        echo "jobs:"; systemctl list-jobs --no-legend 2>&1 | sed 's/^/  /'
        echo "late_end $(up)"
    } > $W/late.tmp 2>&1
    mv $W/late.tmp $W/late.txt
    rm -f $W/late-armed; sync
    ;;
collect)
    fail=0
    check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; fail=1; fi; }
    boot=$(cat /proc/sys/kernel/random/boot_id)
    echo "--- early.txt"; cat $W/early.txt 2>/dev/null
    echo "--- late.txt"; cat $W/late.txt 2>/dev/null
    echo "--- checks (boot $boot)"
    check "the early unit ran in this boot" "grep -qx 'boot $boot' $W/early.txt"
    check "the late unit ran in this boot" "grep -qx 'boot $boot' $W/late.txt"
    mu=$(mono multi-user.target ActiveEnterTimestampMonotonic)
    le=$(mono hg5-late.service ExecMainExitTimestampMonotonic)
    echo "multi-user.target reached at ${mu} us; hg5-late exited at ${le} us"
    check "A: multi-user.target was reached while the late unit still ran" "[ '$mu' -gt 0 ] && [ '$le' -gt '$mu' ]"
    check "A: multi-user.target is active after the late unit's 10 s sleep" "grep -q '^after 10 s: multi-user.target ActiveState=active' $W/late.txt"
    check "A: no After=hg5-late on multi-user.target" "! systemctl show -p After --value multi-user.target | tr ' ' '\n' | grep -qx hg5-late.service"
    check "A: hg5-late is not in multi-user.target's critical chain" "! systemd-analyze critical-chain multi-user.target 2>/dev/null | grep -q hg5-late"
    check "B: the waiting start of hg5-after succeeded" "grep -q '^start hg5-after (After=multi-user.target) rc=0 ' $W/late.txt"
    s=$(sed -n 's/^start hg5-after .* rc=0 \([0-9.]*\) (from \([0-9.]*\))$/\1 \2/p' $W/late.txt)
    echo "B: hg5-after start took $(echo "$s" | awk '{printf "%.2f", $1-$2}') s"
    check "B: in under 30 s (no deadlock until a limit)" "echo '$s' | awk '{exit !(\$1-\$2 < 30)}'"
    check "C: daemon-reload in the early part succeeded" "grep -q '^daemon-reload rc=0 ' $W/early.txt"
    check "C: the stop before the reload succeeded" "grep -q '^stop --no-block hg5-gone (before the reload) rc=0 ' $W/early.txt"
    for g in hg5-gone hg5-gone2; do
        check "C: $g is not loaded" "[ \"\$(systemctl show -p LoadState --value $g.service)\" = not-found ]"
        check "C: $g is inactive" "[ \"\$(systemctl show -p ActiveState --value $g.service)\" = inactive ]"
        check "C: $g is not failed" "! systemctl is-failed --quiet $g.service"
        # A start is a "Starting"/"Started" line; a start job the reload
        # failed is "Failed to start" (JOB_RESULT=failed), nothing ran.
        check "C: $g never started in this boot" "! journalctl -b -q -u $g.service -o cat 2>/dev/null | grep -Eq '^Start(ing|ed) '"
        journalctl -b -q -u $g.service -o cat 2>/dev/null | sed "s/^/  journal $g: /"
        if journalctl -b -q -u $g.service -o cat 2>/dev/null | grep -q '^Failed to start'; then echo "seen   $g: a 'Failed to start' line"; else echo "seen   $g: no 'Failed to start' line"; fi
    done
    check "C: no job left for an hg5 unit" "! systemctl list-jobs --no-legend | grep -q hg5"
    echo "system: $(systemctl is-system-running)"
    systemctl --failed --no-legend | sed 's/^/  failed: /'
    exit $fail
    ;;
restore)
    systemctl stop hg5-after.service hg5-plain.service hg5-gone.service hg5-gone2.service > /dev/null 2>&1
    systemctl disable hg5-early.service hg5-late.service hg5-gone.service hg5-gone2.service > /dev/null 2>&1
    rm -f $SD/hg5-early.service $SD/hg5-late.service $SD/hg5-after.service $SD/hg5-plain.service $SD/hg5-gone.service $SD/hg5-gone2.service
    rm -f $SD/*.wants/hg5-*.service
    systemctl daemon-reload
    systemctl reset-failed 'hg5-*' > /dev/null 2>&1
    mkdir -p /var/tmp/hg-spike/late-runs; cp -a $W "/var/tmp/hg-spike/late-runs/$(date -u +%Y%m%dT%H%M%SZ)" 2>/dev/null
    rm -rf $W
    ls $SD | grep hg5 && echo "LEFT: hg5 units" || echo "restored: no hg5 unit left"
    ;;
*) echo "usage: late-unit.sh drive ALIAS | prepare | early | late | collect | restore" >&2; exit 2 ;;
esac
