#!/usr/bin/env bash
# An armed `try` rolled back by the boot units on a machine whose disks are not
# as they should be (docs/rollback.md -> Batches, The reserve). Manual: `arm`
# crashes the machine (sysrq b, as split.sh's `try`; no boot configuration
# changed: a power cycle recovers it). hg-sandbox only. From the driver, after
# `test/remote.sh hg-sandbox <any scenario>` copied the binary and test/:
#   ssh ALIAS bash /root/hostgraph/test/boot/disk.sh arm ro|full
#   until ssh ALIAS bash /root/hostgraph/test/boot/disk.sh ready; do sleep 15; done
#   ssh ALIAS bash /root/hostgraph/test/boot/disk.sh check
#   ssh ALIAS bash /root/hostgraph/test/boot/disk.sh cleanup
#   ro:   one of the try's files is on a small loop filesystem that the boot
#         mounts read-only (a mount unit nothing requires, as `nofail`; before
#         the early part). The other files are back before a service starts, no
#         reboot by Hostgraph, needs_person names the step, the marker is gone.
#   full: `/` has no free byte: filled before the crash, and again at every boot
#         right before the early part (journald frees some at its start). Files
#         back, one reboot by Hostgraph (R2'), exit 0, no person needed.
#         A timer of the test removes the filler 10 minutes after every boot, so
#         that a power cycle recovers the machine.
# The host's sshd and network are not touched.
set -u
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-disk ST=/var/tmp/hg-disk/state T=/etc/hostgraph-test/disk M=/mnt/hgtdisk
SD=/etc/systemd/system SEEN=/run/hgt-disk-seen
UNITS="hgt-disk-look.service hgt-disk-fill.service hgt-disk-free.timer hgt-disk-free.service mnt-hgtdisk.mount"
die() { echo "FAIL: $*"; exit 1; }
unit() { # NAME WANTED-BY: from stdin, enabled
    cat > "$SD/$1"
    mkdir -p "$SD/$2.wants" && ln -sf "$SD/$1" "$SD/$2.wants/$1"
}
cleanup() {
    local u
    systemctl stop hgt-disk-free.timer 2> /dev/null
    rm -f /var/tmp/hgt-fill1 /var/tmp/hgt-fill2
    ! mountpoint -q $M || umount $M
    for u in $UNITS; do rm -f $SD/$u $SD/*.wants/$u; done
    rmdir $SD/local-fs.target.wants 2> /dev/null || true # made by `unit`, if empty now
    systemctl daemon-reload; systemctl reset-failed 'hgt-disk*' 2> /dev/null
    for u in pending armed; do
        for m in /var/lib/hostgraph/$u/*; do [ -f "$m" ] && grep -qF "$ST" "$m" && rm -f "$m"; done
    done
    rm -rf $W $T; rmdir $M 2> /dev/null
    return 0
}
case ${1:-} in
arm)
    what=${2:-}
    case $what in ro | full) ;; *) die "arm ro|full" ;; esac
    [ -z "$(ls /var/lib/hostgraph/pending /var/lib/hostgraph/armed | grep -v :)" ] || die "a rollback is pending or a try armed on this machine"
    cleanup; mkdir -p $W $T $M; echo $what > $W/what
    for n in 1 2 3; do echo "orig $n" > $T/$n; done
    f4=$T/4
    if [ $what = ro ]; then
        # (No journal: after the crash a read-only mount could not replay it.)
        truncate -s 40M $W/img && mkfs.ext4 -q -F -O ^has_journal $W/img && mount -o loop $W/img $M || die "loop filesystem"
        f4=$M/4
        unit mnt-hgtdisk.mount local-fs.target << X
[Unit]
Before=hostgraph-recover.service
[Mount]
What=$W/img
Where=$M
Type=ext4
Options=loop,ro
X
    fi
    echo "orig 4" > $f4
    # What a service that starts at boot finds.
    unit hgt-disk-look.service multi-user.target << X
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'cat $T/1 $T/2 $T/3 > $SEEN; cat $f4 >> $SEEN; df --output=avail / >> $SEEN'
X
    # The way back in case `full`: 10 minutes after every boot.
    unit hgt-disk-free.timer timers.target << X
[Timer]
OnBootSec=10min
X
    cat > $SD/hgt-disk-free.service << X
[Service]
Type=oneshot
ExecStart=/bin/rm -f /var/tmp/hgt-fill1 /var/tmp/hgt-fill2
X
    if [ $what = full ]; then
        cat > $W/fill.sh << 'X'
fallocate -l "$(($(stat -f -c '%f * %S' /) - 67108864))" /var/tmp/hgt-fill1 2> /dev/null
dd if=/dev/zero bs=64k >> /var/tmp/hgt-fill2 2> /dev/null; sync -f /
dd if=/dev/zero bs=1k >> /var/tmp/hgt-fill2 2> /dev/null; sync -f /
df --output=avail / | tail -n 1 > /run/hgt-disk-full
X
        unit hgt-disk-fill.service sysinit.target << X
[Unit]
DefaultDependencies=no
After=local-fs.target systemd-journald.service
Before=hostgraph-recover.service
ConditionPathExists=/var/tmp/hgt-fill1
[Service]
Type=oneshot
TimeoutStartSec=60
ExecStart=/bin/sh -c 'dd if=/dev/zero bs=64k >> /var/tmp/hgt-fill2 2>/dev/null; sync -f /; dd if=/dev/zero bs=1k >> /var/tmp/hgt-fill2 2>/dev/null; sync -f /; df --output=avail / | tail -n 1 > /run/hgt-disk-full'
X
    fi
    systemctl daemon-reload; systemctl start hgt-disk-free.timer
    systemd-analyze verify $SD/hgt-disk-look.service $SD/hgt-disk-free.timer 2>&1 | grep hgt-disk
    "$HG" recover --install-unit > /dev/null
    setsid "$HG" try --state-dir $ST --confirm 30m --checks none --no-keepalive -- \
        sh -c "for n in 1 2 3; do echo new > $T/\$n; done; echo new > $f4; echo made > $T/made; exec sleep 1800" < /dev/null > $W/try.out 2>&1 &
    i=0
    until [ -e $T/made ]; do i=$((i + 1)); [ $i -lt 200 ] || { cat $W/try.out; die "the try did not start"; }; sleep 0.1; done
    sleep 1; ls $ST/tx > $W/tx
    [ -e "/var/lib/hostgraph/armed/$(cat $W/tx)" ] || die "not armed"
    tr -d - < /proc/sys/kernel/random/boot_id > $W/boot; date +%s > $W/at
    stat -c '%b %s' $ST/reserve
    sync
    [ $what = ro ] || sh $W/fill.sh
    df / | tail -n 1; echo "armed ($what): crashing"
    sleep 1; sync
    echo b > /proc/sysrq-trigger
    sleep 30; die "still up: the crash did not happen"
    ;;
ready)
    st=$(timeout 10 systemctl is-system-running --wait 2> /dev/null)
    case $st in running | degraded) ;; *) echo "not ready: $st"; exit 3 ;; esac
    [ "$(tr -d - < /proc/sys/kernel/random/boot_id)" != "$(cat $W/boot)" ] || { echo "not ready: the boot before the crash"; exit 3; }
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        [ "$(systemctl show -p ActiveState --value $u)" != activating ] || { echo "not ready: $u"; exit 3; }
    done
    [ -z "$(ls /var/lib/hostgraph/pending)" ] || { echo "not ready: the rollback is pending"; exit 3; }
    echo "ready: up $(cut -d' ' -f1 /proc/uptime) s"
    ;;
check)
    what=$(cat $W/what) tx=$(cat $W/tx) bad=0
    no() { echo "BAD: $*"; bad=1; }
    rtx=$(grep -l "\"rolls_back\": *\"$tx\"" $ST/tx/*/meta.json | head -n 1); rtx=${rtx%/meta.json}
    [ -n "$rtx" ] || die "no rollback of $tx"
    journalctl -b -u hostgraph-recover.service -u hostgraph-recover-late.service -o short-monotonic --no-pager | cut -c1-260 | sed 's/^/  /'
    echo "seen by a service: $(paste -sd, $SEEN)"
    df / | tail -n 1; [ ! -e /run/hgt-disk-full ] || echo "free before the early part: $(cat /run/hgt-disk-full) KiB"
    echo "boots after the crash: $(last -x reboot 2> /dev/null | grep -c . ) (last -x); rebooted mark: $(cat $rtx/rebooted 2> /dev/null | wc -l)"
    echo "reserve: $(stat -c '%s bytes' $ST/reserve)"
    [ "$(cat $T/1 $T/2 $T/3 | paste -sd,)" = "orig 1,orig 2,orig 3" ] && [ ! -e $T/made ] || no "the files are not back"
    [ "$(head -n 3 $SEEN | paste -sd,)" = "orig 1,orig 2,orig 3" ] || no "a service started before the files were back"
    [ -z "$(ls /var/lib/hostgraph/pending /var/lib/hostgraph/armed | grep -v :)" ] || no "a marker is left"
    if [ $what = ro ]; then
        [ ! -e $rtx/rebooted ] || no "Hostgraph rebooted the machine"
        [ -f $rtx/needs_person ] && sed 's/^/  needs_person: /' $rtx/needs_person || no "no person needed"
        grep -q "$M/4" $rtx/needs_person 2> /dev/null || echo "NOTE: needs_person itself does not name the step"
        journalctl -b -u hostgraph-recover-late.service -o cat --no-pager | grep "$M/4.*FAILED\|FAILED.*$M/4" || no "the report does not name the step"
        [ "$(cat $M/4)" = new ] || no "the file on the read-only disk: $(cat $M/4)"
    else
        [ "$(cat $T/4)" = "orig 4" ] || no "file 4 is not back"
        [ ! -f $rtx/needs_person ] || no "a person is needed: $(paste -sd' ' $rtx/needs_person)"
        [ "$(tr -d ' ' < /run/hgt-disk-full)" = 0 ] || no "the disk was not full at boot"
        grep -q '"status":"finished"' $rtx/meta.json || no "the rollback's end is not recorded"
    fi
    grep -o '"exit_code":[0-9]*' $rtx/meta.json; "$HG" list --state-dir $ST
    [ $bad = 0 ] && echo "PASS $what" || { echo "FAIL $what"; exit 1; }
    ;;
cleanup) cleanup; df / | tail -n 1; ls /var/lib/hostgraph/pending /var/lib/hostgraph/armed ;;
*) die "arm ro|full, ready, check, cleanup" ;;
esac
