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
    local to=180; [ "$1" = split ] && to=60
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
    touch $W/armed; sync
    say "ARMED: at the next boot $U.service rolls back $TX ($MODE)"
    ;;
disarm)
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
    else
        $BIN rollback --state-dir $SD "$TX" --skip-conflicts -v > $W/boot-rollback.out 2>&1
        echo "rollback exit $? at $(cut -d' ' -f1 /proc/uptime)" >> $W/boot-times
    fi
    sync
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
    say "3. purge the test packages, remove the spike units, $T and the state dir"
    systemctl disable $U.service $U-late.service 2>/dev/null
    rm -f /etc/systemd/system/$U.service /etc/systemd/system/$U-late.service $W/armed $W/late-boot-id
    rm -f $RD/90-hg-spike1b.conf; rmdir $RD 2>/dev/null
    for p in hostgraph-testpkgd hostgraph-testpkg; do
        systemctl stop $p.service >/dev/null 2>&1; dpkg --purge $p >/dev/null 2>&1
    done
    rm -f /var/cache/apt/archives/hostgraph-testpkg*.deb /var/mail/hostgraph-testpkg
    rm -f /etc/sysctl.d/90-hg-spike1b.conf /etc/ssh/sshd_config.d/90-hg-spike1b.conf
    rm -rf $T; rmdir /etc/hostgraph-test 2>/dev/null
    for f in $W/accounts/*; do [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"; done
    systemctl daemon-reload
    systemctl reset-failed hostgraph-testpkg.service hostgraph-testpkgd.service $U.service $U-late.service >/dev/null 2>&1
    say "4. checks"
    a=$(dpkg --audit 2>&1); say "dpkg --audit: ${a:-empty}"
    bash /root/hostgraph/test/e2e/fingerprint.sh > $W/fp-after.txt
    # Two kernel values change at every boot (the fingerprint's own ignore
    # list is for runs without a reboot).
    pb='^(kernel\.random\.boot_id|net\.ipv4\.tcp_fastopen_key) = '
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
*) echo "usage: boot-rollback.sh prepare plain|hang|split | disarm | collect | restore" >&2; exit 2 ;;
esac
