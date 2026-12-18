#!/usr/bin/env bash
# Spike 1b (phase 3, step 1): a fresh rollback at boot, and a boot unit
# that cannot hang. On a test machine, as root; the driver's
# test/spike/boot-drive.sh runs the steps and the reboot between them.
#
#   boot-rollback.sh prepare plain|hang|split   fingerprint; the session; the spike units (armed for the next boot)
#   boot-rollback.sh disarm               remove the spike units (no reboot after all)
#   boot-rollback.sh collect              after the boot: what ran, when, and the end state
#   boot-rollback.sh restore              put the machine back; dpkg --audit and the leak check
#
# The session (trace, --state-dir /var/tmp/hg-spike/1b, --max-copy-size 1 MiB):
#   - changes /etc/hostgraph-test/spike1b/app.conf (it existed before);
#   - creates /etc/sysctl.d/90-hg-spike1b.conf and
#     /etc/ssh/sshd_config.d/90-hg-spike1b.conf (comments only: they set
#     nothing the host uses);
#   - installs hostgraph-testpkgd (its postinst enables and starts its unit);
#   - purges hostgraph-testpkg 1.0, installed before the session: big.bin
#     is over --max-copy-size, so the rollback reinstalls it from the .deb
#     the session kept (its postinst calls deb-systemd-invoke start).
# At the next boot, hostgraph-spike1b.service, ordered as
# hostgraph-recover.service (before sysinit.target, no default
# dependencies) but with TimeoutStartSec=180, runs
# `hostgraph rollback TX --skip-conflicts -v` (plain) or the same, stopped
# with SIGSTOP once its pending marker exists (hang). After
# multi-user.target, hostgraph-spike1b-late.service records the boot and
# runs `hostgraph recover` if a rollback is still pending.
#
# split: the boot split with today's binary (no "files only" mode yet).
# The session does the packages first, then `hostgraph checkpoint
# files`, then the file changes. The early unit (TimeoutStartSec=60)
# runs `rollback TX --to 1 --no-units`: only the files after the
# checkpoint, no package and no unit action. The late unit runs the
# full rollback after multi-user.target (packages, maintainer scripts,
# units), then recover if anything is pending. This works only because
# the session's packages come first; the product's split needs a mode.
#
# Probes (every mode; the maintainer's checks for D14 option (b)): units
# in /usr/local/lib/systemd/system, installed after the session (the
# rollback does not know them), each standing for a case:
#   hg1b-dropin   enabled; a drop-in (/etc/systemd/system/...d/session.conf)
#                 overrides ExecStart; the early part removes the drop-in
#   hg1b-link     enabled; the early part removes its wants link (a file)
#   hg1b-nobin    enabled; the early part removes its ExecStart binary
#   hg1b-cancel   enabled; the early part disables it and stops it --no-block
#   hg1b-ssh2     a second sshd on 127.0.0.1:2298, enabled, then masked (a
#                 session that masked ssh); the early part unmasks and
#                 enables it, then starts it --no-block
#   hg1b-basic    the proposed late unit's position: after basic.target,
#                 waiting calls (restart hg1b-ssh2, start hg1b-target)
# The early part's order is the product's: file operations, then
# enablement calls (--no-reload), one daemon-reload, then the --no-block
# jobs; every call under `timeout 10`, timed. NeedDaemonReload, the loaded
# ExecStart and the job list are recorded before and after. Recovering
# by a power cycle is unchanged: the probes run sleep or a local sshd,
# and restore removes them.
#
# One-shot, so that a power cycle from the provider's panel always
# recovers (the test machines have no console): the early unit removes
# $W/armed (synced) before it starts the rollback, and leaves
# $W/late-boot-id (this boot's id) for the late unit, which does nothing
# in another boot. A second boot therefore runs neither spike unit's
# work; a rollback left pending is resumed by hostgraph-recover.service,
# which a drop-in (90-hg-spike1b.conf, removed by disarm and restore)
# bounds to TimeoutStartSec=180 for the spike: its phase 2 default,
# infinity, would hang every boot again if the resume hangs.
set -u
H=$(cd "$(dirname "$0")" && pwd)
BIN=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-spike/1b
SD=$W/state
T=/etc/hostgraph-test/spike1b
U=hostgraph-spike1b
RD=/etc/systemd/system/hostgraph-recover.service.d
say() { printf '%s %s\n' "$(date -u +%H:%M:%S.%3N)" "$*"; }
die() { say "FAILED: $*"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"

pkgstate() {
    local p
    for p in hostgraph-testpkg hostgraph-testpkgd; do
        echo "$p: $(dpkg-query -W -f '${Version} ${db:Status-Abbrev}' $p 2>&1) unit $(systemctl is-enabled $p.service 2>&1)/$(systemctl is-active $p.service 2>&1)"
    done
    echo "user: $(getent passwd hostgraph-testpkg | cut -d: -f1)"
    for p in $T/app.conf /etc/sysctl.d/90-hg-spike1b.conf /etc/ssh/sshd_config.d/90-hg-spike1b.conf; do
        if [ -e $p ]; then echo "$p: $(sha256sum < $p | cut -c1-16)"; else echo "$p: absent"; fi
    done
    echo "audit: $(dpkg --audit 2>&1 | tr '\n' ' ')"
}

units() { # MODE
    local to=180; [ "$1" = split ] && to=60; [ "$1" = hang ] && to=90
    cat > /etc/systemd/system/$U.service <<EOF
[Unit]
Description=Hostgraph spike 1b: a fresh rollback at boot ($1)
DefaultDependencies=no
After=local-fs.target hostgraph-recover.service
Before=sysinit.target shutdown.target systemd-sysctl.service
Before=network-pre.target ufw.service nftables.service netfilter-persistent.service iptables.service ip6tables.service ipset.service ssh.service ssh.socket
Conflicts=shutdown.target
ConditionPathExists=$W/armed
ConditionKernelCommandLine=!hostgraph.norecover

[Service]
Type=oneshot
TimeoutStartSec=$to
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/bin/bash $H/boot-rollback.sh boot $1

[Install]
WantedBy=sysinit.target
EOF
    cat > /etc/systemd/system/$U-late.service <<EOF
[Unit]
Description=Hostgraph spike 1b: record the boot ($1)
After=multi-user.target
ConditionPathExists=$W/late-boot-id

[Service]
Type=oneshot
StandardOutput=journal+console
ExecStart=/bin/bash $H/boot-rollback.sh late $1

[Install]
WantedBy=multi-user.target
EOF
    mkdir -p $RD
    cat > $RD/90-hg-spike1b.conf <<EOF
# Hostgraph spike 1b (temporary): a resume that hangs must not hang every boot.
[Service]
TimeoutStartSec=180
EOF
    systemctl daemon-reload
    systemctl enable $U.service $U-late.service 2>&1
}

PU=/usr/local/lib/systemd/system
PB=/usr/local/lib/hg1b
PROBES="hg1b-dropin hg1b-link hg1b-nobin hg1b-cancel hg1b-ssh2"
up() { cut -d' ' -f1 /proc/uptime; }

probes_install() {
    mkdir -p $PU $PB /etc/systemd/system/hg1b-dropin.service.d
    printf '#!/bin/sh\nexec sleep infinity\n' > $PB/nobin; chmod 755 $PB/nobin
    local u
    for u in dropin link cancel; do
        printf '[Unit]\nDescription=Hostgraph spike 1b probe %s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $u > $PU/hg1b-$u.service
    done
    printf '[Unit]\nDescription=Hostgraph spike 1b probe nobin\n[Service]\nExecStart=%s/nobin\n[Install]\nWantedBy=multi-user.target\n' $PB > $PU/hg1b-nobin.service
    printf '[Service]\nExecStart=\nExecStart=/bin/sleep 999999\n' > /etc/systemd/system/hg1b-dropin.service.d/session.conf
    printf '[Unit]\nDescription=Hostgraph spike 1b probe: a second sshd on 127.0.0.1:2298\n[Service]\nExecStartPre=/bin/mkdir -p /run/sshd\nExecStart=/usr/sbin/sshd -D -p 2298 -o ListenAddress=127.0.0.1 -o PidFile=none\n[Install]\nWantedBy=multi-user.target\n' > $PU/hg1b-ssh2.service
    printf '[Unit]\nDescription=Hostgraph spike 1b probe target\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n' > $PU/hg1b-target.service
    printf '[Unit]\nDescription=Hostgraph spike 1b probe: the late part after basic.target\nConditionPathExists=%s/late-boot-id\n[Service]\nType=oneshot\nExecStart=/bin/bash %s/boot-rollback.sh probe-late\n[Install]\nWantedBy=multi-user.target\n' $W $H > $PU/hg1b-basic.service
    systemctl daemon-reload
    systemctl enable hg1b-dropin hg1b-link hg1b-nobin hg1b-cancel hg1b-ssh2 hg1b-basic 2>&1 | grep -v '^Created symlink'
    systemctl mask hg1b-ssh2.service 2>&1 | grep -v '^Created symlink'
    say "probes installed: $(for u in $PROBES hg1b-basic; do echo -n "$u=$(systemctl is-enabled $u 2>&1) "; done)"
}

probes_remove() {
    local u
    systemctl stop $PROBES hg1b-basic hg1b-target >/dev/null 2>&1
    systemctl unmask hg1b-ssh2.service >/dev/null 2>&1
    systemctl disable $PROBES hg1b-basic >/dev/null 2>&1
    for u in $PROBES hg1b-basic; do rm -f /etc/systemd/system/multi-user.target.wants/$u.service; done
    rm -rf /etc/systemd/system/hg1b-dropin.service.d $PB
    rm -f $PU/hg1b-*.service; rmdir $PU /usr/local/lib/systemd 2>/dev/null
    systemctl daemon-reload
    systemctl reset-failed $PROBES hg1b-basic hg1b-target >/dev/null 2>&1
}

call() { # LABEL ARGS...: one systemctl call under a 10 s limit, timed
    local l=$1 t0 t1 rc; shift
    t0=$(date +%s%N); timeout 10 systemctl "$@" > $W/call.out 2>&1; rc=$?; t1=$(date +%s%N)
    echo "call $l: systemctl $* -> exit $rc in $(( (t1-t0)/1000000 )) ms at $(up) $(tr '\n' ' ' < $W/call.out)" >> $W/probe-early.txt
}

probes_snap() { # LABEL
    {
        echo "-- $1 at $(up)"
        systemctl show -p NeedDaemonReload,ExecStart,ActiveState hg1b-dropin.service 2>&1 | sed 's/^/   dropin /'
        echo "   ssh2: $(systemctl show -p LoadState,UnitFileState hg1b-ssh2.service 2>&1 | tr '\n' ' ')"
        systemctl list-jobs --no-legend --no-pager 2>&1 | grep -E 'hg1b|multi-user|sysinit' | sed 's/^/   job /'
    } >> $W/probe-early.txt
}

probes_early() { # the product's order: files, enablement (no reload), one reload, jobs
    echo "probes early start $(up)" >> $W/probe-early.txt
    rm -f /etc/systemd/system/hg1b-dropin.service.d/session.conf
    rm -f /etc/systemd/system/multi-user.target.wants/hg1b-link.service
    rm -f $PB/nobin
    sync
    probes_snap "after the file operations, before any call"
    call disable-cancel disable --no-reload hg1b-cancel.service
    call unmask-ssh2 unmask --no-reload hg1b-ssh2.service
    call enable-ssh2 enable --no-reload hg1b-ssh2.service
    call reload daemon-reload
    call stop-cancel stop --no-block hg1b-cancel.service
    call start-ssh2 start --no-block hg1b-ssh2.service
    probes_snap "after the calls"
    echo "probes early end $(up)" >> $W/probe-early.txt
    sync
}

probes_report() {
    local u
    echo "probes (uptime now $(up)):"
    for u in $PROBES hg1b-basic hg1b-target; do
        echo "  $u: $(systemctl show -p UnitFileState,ActiveState,SubState,Result,ExecMainStatus,InactiveExitTimestampMonotonic,ActiveEnterTimestampMonotonic,NeedDaemonReload $u.service 2>&1 | tr '\n' ' ')"
    done
    local mp; mp=$(systemctl show -p MainPID --value hg1b-dropin.service)
    echo "  hg1b-dropin running: $([ "${mp:-0}" != 0 ] && ps -o args= -p "$mp" || echo none)"
    echo "  listening on 127.0.0.1:2298: $(ss -Hltn 'sport = :2298' | wc -l)"
    echo "  ssh2 banner: $(timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/2298; head -c 40 <&3' 2>&1 | tr -d '\r')"
    journalctl -b -o short-monotonic --no-pager -u 'hg1b-*' 2>&1 | grep -vE 'Consumed|Deactivated' | sed 's/^/  j /' | head -40
}

case ${1:-} in
prepare)
    MODE=${2:?plain|hang|split}
    case $MODE in plain|hang|split) ;; *) die "mode: plain|hang|split" ;; esac
    [ -e $W/armed ] && die "already armed: run restore first"
    [ -n "$(ls -A /var/lib/hostgraph/pending 2>/dev/null)" ] && die "a rollback is pending on this machine"
    dpkg-query -W hostgraph-testpkg hostgraph-testpkgd >/dev/null 2>&1 && die "a test package is installed"
    [ -z "$(dpkg --audit 2>&1)" ] || die "dpkg --audit is not empty"
    rm -rf $W; mkdir -p $W/accounts
    say "== $(hostname) $(uname -r), $($BIN --version), mode $MODE"
    bash /root/hostgraph/test/e2e/fingerprint.sh > $W/fp-before.txt
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do
        [ -e /etc/$f ] && cp -a /etc/$f $W/accounts/$f
    done
    bash /root/hostgraph/test/e2e/pkg/build.sh $W/pkgs >/dev/null || die "package build"
    dpkg -i $W/pkgs/hostgraph-testpkg_1.0_all.deb >/dev/null || die "testpkg 1.0"
    systemctl stop hostgraph-testpkg.service
    cp $W/pkgs/hostgraph-testpkg_1.0_all.deb /var/cache/apt/archives/
    mkdir -p $T && echo "setting = before" > $T/app.conf
    say "before the session:"; pkgstate
    if [ $MODE = split ]; then
        $BIN trace --state-dir $SD --max-copy-size 1048576 -- sh -c "
        dpkg -i $W/pkgs/hostgraph-testpkgd_1.0_all.deb
        dpkg --purge hostgraph-testpkg
        $BIN checkpoint files
        echo 'setting = changed' > $T/app.conf
        echo '# hostgraph spike 1b (sets nothing)' > /etc/sysctl.d/90-hg-spike1b.conf
        echo '# hostgraph spike 1b (sets nothing)' > /etc/ssh/sshd_config.d/90-hg-spike1b.conf
    " > $W/session.out 2>&1 || { cat $W/session.out; die "session"; }
    else
    $BIN trace --state-dir $SD --max-copy-size 1048576 -- sh -c "
        echo 'setting = changed' > $T/app.conf
        echo '# hostgraph spike 1b (sets nothing)' > /etc/sysctl.d/90-hg-spike1b.conf
        echo '# hostgraph spike 1b (sets nothing)' > /etc/ssh/sshd_config.d/90-hg-spike1b.conf
        dpkg -i $W/pkgs/hostgraph-testpkgd_1.0_all.deb
        dpkg --purge hostgraph-testpkg
    " > $W/session.out 2>&1 || { cat $W/session.out; die "session"; }
    fi
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$($BIN list --state-dir $SD --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["txid"])')
    echo "$TX" > $W/tx
    say "session $TX; after it:"; pkgstate
    if [ $MODE = split ]; then
        say "early plan (rollback --to 1 --no-units --dry-run):"
        $BIN rollback --state-dir $SD "$TX" --to 1 --no-units --dry-run 2>&1 | sed 's/^/  /'
    fi
    say "plan (rollback --dry-run):"
    $BIN rollback --state-dir $SD "$TX" --dry-run 2>&1 | sed 's/^/  /'
    units $MODE
    probes_install
    touch $W/armed; sync
    say "ARMED: at the next boot $U.service rolls back $TX ($MODE)"
    ;;
disarm)
    probes_remove
    systemctl disable $U.service $U-late.service 2>/dev/null
    rm -f /etc/systemd/system/$U.service /etc/systemd/system/$U-late.service $W/armed $W/late-boot-id
    rm -f $RD/90-hg-spike1b.conf; rmdir $RD 2>/dev/null
    systemctl daemon-reload; sync; say "disarmed (the session is not rolled back: run restore)"
    ;;
boot)   # run by the spike unit, before sysinit.target
    MODE=$2; TX=$(cat $W/tx)
    # One-shot: disarmed before anything else, durably (see the header).
    rm -f $W/armed; cat /proc/sys/kernel/random/boot_id > $W/late-boot-id; sync
    { echo "start_realtime $(date +%s.%N)"; echo "start_uptime $(cut -d' ' -f1 /proc/uptime)"; } > $W/boot-times
    if [ "$MODE" = hang ]; then
        probes_early
        trap 'echo "SIGTERM at $(up)" >> $W/boot-times; sync' TERM
        ls /var/lib/hostgraph/pending > $W/pending-before 2>/dev/null
        $BIN rollback --state-dir $SD "$TX" --skip-conflicts -v > $W/boot-rollback.out 2>&1 &
        rb=$!
        for i in $(seq 600); do
            new=$(ls /var/lib/hostgraph/pending 2>/dev/null | grep -vxF -f $W/pending-before)
            [ -n "$new" ] && break
            sleep 0.05
        done
        kill -STOP $rb && echo "stopped $rb at $(cut -d' ' -f1 /proc/uptime) (marker $new)" >> $W/boot-times
        wait $rb; echo "rollback exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
    elif [ "$MODE" = split ]; then
        $BIN rollback --state-dir $SD "$TX" --to 1 --no-units --skip-conflicts -v > $W/boot-rollback.out 2>&1
        echo "early rollback (--to 1 --no-units) exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
        probes_early
    else
        $BIN rollback --state-dir $SD "$TX" --skip-conflicts -v > $W/boot-rollback.out 2>&1
        echo "rollback exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
        probes_early
    fi
    echo "early end $(up)" >> $W/boot-times
    sync
    ;;
probe-test)   # the probes on a running system, no reboot: install, early, report, remove
    [ -e $W/armed ] && die "armed: not now"
    mkdir -p $W; rm -f $W/probe-early.txt
    probes_install; sleep 2; probes_early; sleep 3
    sed 's/^/  /' $W/probe-early.txt; probes_report; probes_remove
    say "probes removed: $(ls $PU /etc/systemd/system/hg1b-dropin.service.d 2>&1 | tr '\n' ' ')"
    ;;
probe-late)   # hg1b-basic.service: after basic.target, waiting calls
    [ "$(cat $W/late-boot-id 2>/dev/null)" = "$(cat /proc/sys/kernel/random/boot_id)" ] || exit 0
    {
        echo "hg1b-basic start $(up), system: $(systemctl is-system-running 2>&1)"
        for c in "restart hg1b-ssh2.service" "start hg1b-target.service"; do
            t0=$(date +%s%N); timeout 30 systemctl $c > $W/call.out 2>&1; rc=$?; t1=$(date +%s%N)
            echo "waiting call systemctl $c -> exit $rc in $(( (t1-t0)/1000000 )) ms at $(up) $(tr '\n' ' ' < $W/call.out)"
        done
        echo "hg1b-basic end $(up)"
    } > $W/probe-late.txt; sync
    ;;
late)   # run by the late unit, after multi-user.target
    MODE=$2
    if [ "$(cat $W/late-boot-id)" != "$(cat /proc/sys/kernel/random/boot_id)" ]; then
        echo "late unit in another boot ($(cat /proc/sys/kernel/random/boot_id)): nothing done" >> $W/boot-times
        rm -f $W/late-boot-id; sync; exit 0
    fi
    echo "late_uptime $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
    {
        systemd-analyze 2>&1
        systemd-analyze critical-chain $U.service multi-user.target 2>&1
        systemctl status $U.service --no-pager -l 2>&1
        journalctl -b -u $U.service --no-pager -o short-monotonic 2>&1
        systemctl list-jobs --no-pager 2>&1
        echo "pending: $(ls /var/lib/hostgraph/pending 2>&1)"
        for s in ssh.service ssh.socket ufw.service systemd-sysctl.service hostgraph-testpkg.service hostgraph-testpkgd.service; do
            echo "$s: $(systemctl show -p ActiveState,Result,ExecMainStartTimestampMonotonic,ActiveEnterTimestampMonotonic --value $s 2>&1 | tr '\n' ' ')"
        done
    } > $W/late-boot.txt
    if [ "$MODE" = split ]; then
        { echo "state after the early part:"; pkgstate; } > $W/late-state-before-late.txt
        echo "late rollback start $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
        $BIN rollback --state-dir $SD "$(cat $W/tx)" --skip-conflicts -v > $W/late-rollback.out 2>&1
        echo "late rollback (full) exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
    fi
    # A plain run can be killed at the timeout too (a start job that waits
    # for sysinit.target): recover whatever is pending, in both modes.
    if [ -n "$(ls -A /var/lib/hostgraph/pending 2>/dev/null)" ]; then
        { echo "state after the boot rollback, before recover:"; pkgstate; } > $W/late-state-before-recover.txt
        $BIN recover > $W/late-recover.out 2>&1; echo "recover exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
    fi
    rm -f $W/late-boot-id
    sync
    ;;
collect)
    TX=$(cat $W/tx)
    say "== $(hostname) $(uname -r), boot $(cat /proc/sys/kernel/random/boot_id)"
    say "boot times:"; sed 's/^/  /' $W/boot-times 2>/dev/null || say "  none: the spike unit did not run"
    say "the boot rollback's output:"; sed 's/^/  /' $W/boot-rollback.out 2>/dev/null
    say "late unit's record:"; sed 's/^/  /' $W/late-boot.txt 2>/dev/null
    [ -f $W/late-state-before-late.txt ] && { sed 's/^/  /' $W/late-state-before-late.txt; }
    [ -f $W/late-rollback.out ] && { say "the late rollback's output:"; sed 's/^/  /' $W/late-rollback.out; }
    [ -f $W/late-state-before-recover.txt ] && { say "before recover:"; sed 's/^/  /' $W/late-state-before-recover.txt; }
    [ -f $W/late-recover.out ] && { say "recover:"; sed 's/^/  /' $W/late-recover.out; }
    say "rollback transactions:"; $BIN list --state-dir $SD 2>&1 | sed 's/^/  /'
    say "state now:"; pkgstate | sed 's/^/  /'
    say "probes, early part:"; sed 's/^/  /' $W/probe-early.txt 2>/dev/null || say "  none"
    say "probes, after basic.target:"; sed 's/^/  /' $W/probe-late.txt 2>/dev/null || say "  none"
    say "probes, state:"; probes_report
    ;;
restore)
    say "== put back $(hostname)"
    if [ -n "$(ls -A /var/lib/hostgraph/pending 2>/dev/null)" ]; then
        say "1. recover"; $BIN recover 2>&1 | tail -n 5
    fi
    if [ -n "$(dpkg --audit 2>&1)" ]; then
        say "2. dpkg --configure -a; apt-get -f install"
        dpkg --configure -a 2>&1 | tail -n 3; apt-get -f install -y -q 2>&1 | tail -n 3
    fi
    say "3. purge the test packages, remove the spike units and probes, $T and the state dir"
    probes_remove
    systemctl disable $U.service $U-late.service 2>/dev/null
    rm -f /etc/systemd/system/$U.service /etc/systemd/system/$U-late.service $W/armed $W/late-boot-id
    rm -f $RD/90-hg-spike1b.conf; rmdir $RD 2>/dev/null
    for p in hostgraph-testpkgd hostgraph-testpkg; do
        systemctl stop $p.service >/dev/null 2>&1; dpkg --purge $p >/dev/null 2>&1
    done
    rm -f /var/cache/apt/archives/hostgraph-testpkg*.deb /var/mail/hostgraph-testpkg
    # The daemon's state directory: what it wrote at boot is its data, left
    # by the rollback (the late part's exit 4) and by the purge alike.
    rm -rf /var/lib/hostgraph-testpkgd
    rm -f /etc/sysctl.d/90-hg-spike1b.conf /etc/ssh/sshd_config.d/90-hg-spike1b.conf
    rm -rf $T; rmdir /etc/hostgraph-test 2>/dev/null
    for f in $W/accounts/*; do [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"; done
    systemctl daemon-reload
    systemctl reset-failed hostgraph-testpkg.service hostgraph-testpkgd.service $U.service $U-late.service >/dev/null 2>&1
    say "4. checks"
    a=$(dpkg --audit 2>&1); say "dpkg --audit: ${a:-empty}"
    [ ! -e /var/lib/hostgraph-testpkgd ] || say "LEFT: /var/lib/hostgraph-testpkgd"
    bash /root/hostgraph/test/e2e/fingerprint.sh > $W/fp-after.txt
    # Kernel values that differ between plain boots (the fingerprint's own
    # ignore list is for runs without a reboot): a random id and key every
    # boot, and limits the kernel derives from the memory available at
    # boot, which varies by a page or two (threads-max, the namespace
    # limits, tcp_mem and udp_mem; notes -> Spike 1b runs 3 and 5); and
    # nf_conntrack's keys (and its flowtable timeouts), there only while the module is loaded: earlier
    # tests (ufw) load it on a long-running machine, a reboot drops it
    # (notes -> Spike 1b run 4).
    pb='^(kernel\.random\.boot_id|net\.ipv4\.tcp_fastopen_key|kernel\.threads-max|user\.max_[a-z]+_namespaces|net\.netfilter\.nf_(conntrack|flowtable)_[a-z0-9_]+|net\.nf_conntrack_max|net\.ipv4\.(tcp|udp)_mem) = '
    if diff <(grep -vE "$pb" $W/fp-before.txt) <(grep -vE "$pb" $W/fp-after.txt) > $W/fp.diff; then
        say "leak check: clean"; ok=1
    else
        say "leak check: DIFFERS"; sed 's/^/  /' $W/fp.diff | head -n 40; ok=0
    fi
    if [ -z "$a" ] && [ $ok = 1 ]; then
        mkdir -p /var/tmp/hg-spike/1b-runs && cp -a $W /var/tmp/hg-spike/1b-runs/$(date -u +%Y%m%dT%H%M%SZ)
        rm -rf $W; say "RESTORED: clean (the run's files kept in /var/tmp/hg-spike/1b-runs)"
    else
        say "NOT CLEAN: stop and tell the maintainer"; exit 1
    fi
    ;;
*) echo "usage: boot-rollback.sh prepare plain|hang|split | disarm | collect | restore | probe-late" >&2; exit 2 ;;
esac
