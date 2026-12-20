#!/usr/bin/env bash
# The boot split across real reboots (phase 3 step 5, R1, R2', R3-R5;
# docs/rollback.md -> The boot split). Manual: `arm` crashes the machine
# (sysrq b, no boot configuration changed: a power cycle recovers it).
# The boot after the crash (B1) puts the files back and reboots by
# itself; a boot in which the rollback changed something reboots again
# (at most two reboots, R2'); the first clean boot finishes the rollback.
# From the driver, after `test/remote.sh hg-sandbox <any scenario>` copied
# the binary and test/:
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh arm CASE
#   until ssh ALIAS bash /root/hostgraph/test/boot/split.sh ready; do sleep 15; done
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh check
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh reload     (no reboot)
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh cleanup
# `ready` is true once the machine finished booting and the rollback is
# at its end (its marker gone, or a person needed). `check` looks at
# every boot since the crash: B1, B2, ... (the `rebooted` mark's boots),
# then this one.
# A guard independent of Hostgraph's own counter: a test unit
# (hgt-guard.service, ordered before the early unit) counts the boots
# since `arm` and from the fifth on holds both of Hostgraph's boot units
# (a false condition in a /run drop-in, then daemon-reload, before they
# start): a reboot loop ends there. `arm guard-test` proves it (its count
# starts at 4).
# The host's own sshd, its units and its network are never the subject: a
# test sshd on 127.0.0.1:2222 behind its own socket unit (as Ubuntu's
# ssh.socket, Accept=no) stands for the host's (`--test-ssh-units`,
# `--test-sshd-config`); the firewall table is a test table. In every
# case no unit is stopped, started or reloaded by the boot parts (links
# as files only).
#   ssh:    a session moves the test socket to 2223 with a drop-in; its
#           unattended rollback is crashed before its first action. B1:
#           the early part removes the drop-in and reboots before
#           sysinit.target (the socket never starts in B1); B2: 2222.
#   fw:     a session writes and enables (and starts) a unit that loads a
#           test nft table. B1: the early part removes the unit and its
#           link (as files) and reboots: it runs in neither boot.
#   mask:   a session masks the test socket (--now); B1: the early part
#           removes the mask link; B2: the socket is enabled, 2222.
#   netplan: a session adds a netplan file defining a dummy interface
#           with an address (nothing the host uses; validated with
#           `netplan generate --root-dir` first). PID 1's generators run
#           before the early part: B1 generated it, the early part removes
#           the file and reboots before networkd; B2: no hgtdummy0.
#   netplan-slow: the same, the early part cut short at its deadline: B1
#           goes on with the dummy, the late part puts the file back and
#           reboots; B2: no hgtdummy0.
#   hang-slow: as ssh, with `--test-crash-at early-slow:80000`: the early
#           part stops at its own deadline (75 s), outcome timeout; B1
#           goes on (the socket on 2223), the late part puts the drop-in
#           back and reboots; B2: 2222.
#   hang-kill: as ssh, with `--test-crash-at early-hang:1`: the early part
#           hangs, systemd's SIGTERM at 90 s, the handler records timeout;
#           the late part of B1 does the files and reboots; B2: 2222.
#   hang-held: as hang-kill, with the late unit held (a drop-in with a
#           false condition): no reboot; `check` shows the early part's
#           mark alone; `next` removes the hold and reboots: the early
#           part is skipped (timed out at an earlier boot), the late part
#           does the files and reboots; `check` after that boot.
#   recheck-session (a): the session adds a Banner to the test sshd's
#           config and enables hgt-rw.service (no default dependencies,
#           its file made before the session), which at boot waits until
#           the config has no Banner and adds it again. B1: the early part
#           (slow steps) puts the config back and removes hgt-rw's link;
#           hgt-rw, started from it before, rewrites the config; the
#           early part reboots. B2: hgt-rw does not run; the config is
#           forced back (an access object, D17), the rewrite saved in
#           undo/, a second reboot. B3: clean, exit 0.
#   stopwrite (b): the session adds a Banner to the test sshd's config,
#           writes and enables hgt-sw.service (no default dependencies,
#           started at boot), whose ExecStop adds its own Banner lines.
#           B1: the early part puts the config back, removes the unit and
#           its link, reboots; on the way down the ExecStop (the unit is
#           still loaded: no reload at boot) rewrites the config. B2: the
#           unit does not run; the config forced back, a second reboot.
#           B3: clean, exit 0.
#   recheck-other (c): the rewriter enabled before the session (not the
#           session's): it survives the restore and rewrites the config
#           in every boot. B1, B2: forced back (B1 by the early part's
#           plan), a reboot each; B3: forced again after both reboots: no
#           third, exit 4, the marker removed, a person is needed
#           (reason=limit); the test sshd still answers.
#   pkg:    a session upgrades hostgraph-testpkg 1.0 -> 2.0 with big.bin
#           over --max-copy-size (D24: the 1.0 .deb kept, big.bin's member
#           recorded); its unattended rollback is crashed before its first
#           action. B1: the early part puts the other files and dpkg's
#           database back and leaves big.bin to the late part (no reboot
#           by the early part); the late part takes big.bin from the
#           member ("restored from the package archive") and reboots; B2:
#           clean, 1.0, big.bin the 1.0 file.
#   pkg-nobin: as pkg, the rollback run from a copy of the binary that is
#           deleted (with the boot unit's copy) once the marker exists:
#           B1's late unit runs rollback.sh --pending --at-boot, which
#           stages big.bin's member with dpkg-deb and tar and wants the
#           reboot (exit 6); B2: its rerun finds everything done.
#   guard-test: as ssh, the guard's count at 4: B1 holds both boot units
#           (nothing resumed, the marker stays; `cleanup` removes it).
#   reload: a session adds a Banner to the test sshd's config, changed
#           again after the session (a conflict); a person's unattended
#           rollback (not at boot) forces it back and reloads the test
#           sshd under socket activation (no socket restart: its Listen
#           did not change); an open connection survives, a new one has
#           no banner.
#   try:    a `try` (deadline 30 min) writes a file as its last event and
#           busy-loops (no exec after the write); the machine crashes
#           while it is armed (sysrq b after a sync). B1: recover finds the
#           armed marker of an earlier boot, decides `expired`, starts the
#           rollback (reason boot): the session's end E is case `boot` (the
#           start of B1), so the write (after the session's last event,
#           before E) is the session's and goes back; a reboot; B2 clean.
set -u
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-split
ST=$W/state
TD=/etc/hostgraph-test/split
CFG=$TD/sshd_config
SD=/etc/systemd/system
# The test units' files (mask needs /etc/systemd/system/UNIT free).
UL=/usr/local/lib/systemd/system
SOCK=hgt-ssh.socket
SVC=hgt-ssh.service
FW=hgt-fw.service
RW=hgt-rw.service
SW=hgt-sw.service
GUARD=hgt-guard.service
HOLD=$SD/hostgraph-recover-late.service.d/hgt-split-hold.conf
NP=/etc/netplan/99-hgt-dummy.yaml
DUMMY=hgtdummy0
TESTSSH=(--test-ssh-units $SOCK,$SVC --test-sshd-config $CFG)
die() { echo "FAIL: $*"; exit 1; }
sshc() { # PORT ARGS...: a client to the test sshd
    local port=$1; shift
    ssh -p "$port" -i "$W/key" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1 "$@"
}
banner() { # PORT: what a new connection prints before the login (ssh shows banners at INFO)
    ssh -p "$1" -i "$W/key" -o LogLevel=INFO -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=5 root@127.0.0.1 true 2>&1
}
listening() { ss -Hltn "sport = :$1" | grep -q .; }

cleanup() {
    pkill -f "hgt-split-hold" 2> /dev/null || true
    if dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q .; then
        systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
        dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
        rm -f /var/cache/apt/archives/hostgraph-testpkg_*.deb /var/mail/hostgraph-testpkg
        local f
        for f in "$W"/accounts/*; do [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"; done
    fi
    systemctl stop $SVC $SOCK $FW $RW $SW > /dev/null 2>&1 || true
    systemctl unmask $SOCK > /dev/null 2>&1 || true
    systemctl disable $SOCK $FW $RW $SW $GUARD > /dev/null 2>&1 || true
    rm -rf $SD/$SOCK $SD/$SVC $SD/$SOCK.d $SD/$FW $SD/sockets.target.wants/$SOCK $SD/$SVC.requires $SD/multi-user.target.wants/$FW \
        $UL/$SOCK $UL/$SVC $UL/$RW $SD/sysinit.target.wants/$RW $SD/$SW $SD/sysinit.target.wants/$SW "$HOLD" \
        $UL/$GUARD $SD/sysinit.target.wants/$GUARD /run/systemd/system/hostgraph-recover.service.d/hgt-guard.conf \
        /run/systemd/system/hostgraph-recover-late.service.d/hgt-guard.conf
    rmdir "$(dirname "$HOLD")" 2> /dev/null || true
    rmdir /run/systemd/system/hostgraph-recover.service.d /run/systemd/system/hostgraph-recover-late.service.d 2> /dev/null || true
    rm -f /run/hgt-rw.done /run/hgt-rw.content
    nft delete table inet hgtfw 2> /dev/null || true
    if [ -e $NP ] || ip link show $DUMMY > /dev/null 2>&1 || ls /run/systemd/network/*$DUMMY* > /dev/null 2>&1; then
        rm -f $NP
        netplan generate
        ip link del $DUMMY 2> /dev/null || true
    fi
    for f in /var/lib/hostgraph/pending/* /var/lib/hostgraph/armed/*; do grep -qx "state_dir=$ST" "$f" 2> /dev/null && rm -f "$f"; done
    rm -rf "$TD" "$W" /var/tmp/hg-split-mode
    rmdir /etc/hostgraph-test 2> /dev/null || true
    systemctl daemon-reload
    systemctl reset-failed > /dev/null 2>&1 || true
    "$HG" recover --install-unit > /dev/null
}

prep_ssh() {
    mkdir -p $UL
    [ -d /run/sshd ] || die "no /run/sshd (the host's ssh.service makes it; the test sshd needs it)"
    mkdir -p "$TD" "$W"
    ssh-keygen -q -t ed25519 -N '' -f "$W/key"
    ssh-keygen -q -t ed25519 -N '' -f "$TD/host_ed25519"
    cp "$W/key.pub" "$TD/authorized_keys"
    cat > "$CFG" <<EOF
HostKey $TD/host_ed25519
AuthorizedKeysFile $TD/authorized_keys
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
StrictModes no
PidFile none
EOF
    printf '[Unit]\nDescription=Hostgraph test sshd socket\nBefore=%s\n[Socket]\nListenStream=127.0.0.1:2222\nAccept=no\nFreeBind=yes\n[Install]\nWantedBy=sockets.target\nRequiredBy=%s\n' $SVC $SVC > $UL/$SOCK
    # As the host's ssh.service: options through a variable ($SSHD_OPTS
    # there), so the config is not a path its Exec lines name (the
    # restart rule would restart it; the ssh reload is what is tested).
    printf '[Unit]\nDescription=Hostgraph test sshd\n[Service]\nEnvironment="HGT_SSHD_OPTS=-f %s"\nExecStartPre=/usr/sbin/sshd -t $HGT_SSHD_OPTS\nExecStart=/usr/sbin/sshd -D $HGT_SSHD_OPTS\nExecReload=/usr/sbin/sshd -t $HGT_SSHD_OPTS\nExecReload=/bin/kill -HUP $MAINPID\nKillMode=process\nType=notify\n' "$CFG" > $UL/$SVC
    systemctl daemon-reload
    systemctl enable --now $SOCK 2> /dev/null || die "cannot start $SOCK"
    sshc 2222 true || die "the test sshd does not answer on 2222"
}

# The rewriter (recheck-*): at boot, waits up to 120 s for the config
# without a Banner line, adds one, records the boot, its uptime and the
# content it wrote ($W/rw-BOOT.*: kept across the reboot), exits.
prep_rw() {
    echo "hostgraph test banner" > "$TD/banner"
    printf '#!/bin/sh\nb=$(cat /proc/sys/kernel/random/boot_id)\ni=0\nwhile [ $i -lt 600 ]; do\n    if ! grep -q "^Banner" %s; then printf "# hgt-rw\\nBanner %s\\n" >> %s; cut -d" " -f1 /proc/uptime > %s/rw-$b.done; cp %s %s/rw-$b.content; sync; exit 0; fi\n    sleep 0.2; i=$((i + 1))\ndone\n' "$CFG" "$TD/banner" "$CFG" "$W" "$CFG" "$W" > "$TD/rw.sh"
    printf '[Unit]\nDescription=Hostgraph test: rewrites the test sshd config at boot\nDefaultDependencies=no\nAfter=local-fs.target\n[Service]\nExecStart=/bin/sh %s\n[Install]\nWantedBy=sysinit.target\n' "$TD/rw.sh" > $UL/$RW
    systemctl daemon-reload
}

# The boot-loop guard (not Hostgraph's counter): counts the boots since
# `arm` in $W/guard.count; from the fifth on it holds both of Hostgraph's
# boot units in that boot (a false condition in a /run drop-in, then
# daemon-reload, before they start).
prep_guard() { # START
    mkdir -p $UL "$W"
    echo "$1" > "$W/guard.count"
    cat > "$W/guard.sh" <<'GUARD'
#!/bin/sh
W=/var/tmp/hg-split
n=$(cat $W/guard.count 2> /dev/null || echo 0)
n=$((n + 1))
echo $n > $W/guard.count
sync
[ $n -ge 5 ] || exit 0
for u in hostgraph-recover hostgraph-recover-late; do
    mkdir -p /run/systemd/system/$u.service.d
    printf '[Unit]\nConditionPathExists=/nonexistent/hgt-guard\n' > /run/systemd/system/$u.service.d/hgt-guard.conf
done
systemctl daemon-reload
echo "hgt-guard: boot $n since arm: Hostgraph's boot units held"
GUARD
    printf '[Unit]\nDescription=Hostgraph test: boot-loop guard\nDefaultDependencies=no\nAfter=local-fs.target\nBefore=hostgraph-recover.service hostgraph-recover-late.service sysinit.target\n[Service]\nType=oneshot\nExecStart=/bin/sh %s\n[Install]\nWantedBy=sysinit.target\n' "$W/guard.sh" > $UL/$GUARD
    systemctl daemon-reload
    systemctl enable $GUARD 2> /dev/null || die "cannot enable $GUARD"
}

# pkg, pkg-nobin: hostgraph-testpkg 1.0 installed, then upgraded to 2.0
# in a session with big.bin over the copy limit (the 1.0 .deb in apt's
# cache: session end keeps it).
prep_pkg() {
    dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q . && die "hostgraph-testpkg is known to dpkg"
    mkdir -p "$W/accounts"
    local f
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do
        [ -e "/etc/$f" ] && cp -a "/etc/$f" "$W/accounts/$f"
    done
    bash /root/hostgraph/test/e2e/pkg/build.sh "$W/pkg" > "$W/pkg-build.log" 2>&1 || { cat "$W/pkg-build.log"; die "building the test package"; }
    dpkg -i "$W/pkg/hostgraph-testpkg_1.0_all.deb" > /dev/null || die "installing 1.0"
    systemctl stop hostgraph-testpkg.service
    sha256sum < /usr/share/hostgraph-testpkg/big.bin | cut -c1-64 > "$W/bigsha"
    cp "$W/pkg/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    "$HG" trace --state-dir "$ST" --max-copy-size 1048576 -- dpkg -i --force-confold "$W/pkg/hostgraph-testpkg_2.0_all.deb" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
    systemctl stop hostgraph-testpkg.service
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); [d]=m["packages"]["debs"]; assert d["deb"] and d["members"][0]["sha256"], d' "$ST/tx/$(ls "$ST/tx" | sort | tail -n 1)/meta.json" || die "no member recorded"
}

# pkg-nobin: as crash_rollback, from a copy of the binary deleted (with
# the boot unit's copy) once the pending marker exists; the failpoint
# waits for that.
crash_rollback_nobin() {
    local tx i; tx=$(ls "$ST/tx" | sort | tail -n 1)
    echo "$tx" > "$W/tx"
    cat /proc/sys/kernel/random/boot_id > "$W/arm_boot"
    mkdir -p "$W/bin"
    cp "$HG" "$W/bin/hostgraph"
    sync
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1' rb "$W/bin/hostgraph" rollback --state-dir "$ST" "$tx" --unattended expired --test-crash-at before-units --test-crash-mode sysrq --test-crash-wait "$W/nobin.removed" < /dev/null > /dev/null 2>&1 &
    for i in $(seq 2000); do
        grep -lqx "state_dir=$ST" /var/lib/hostgraph/pending/* 2> /dev/null && break
        sleep 0.01
    done
    grep -lqx "state_dir=$ST" /var/lib/hostgraph/pending/* 2> /dev/null || die "no pending marker appeared"
    rm -f "$W/bin/hostgraph" /var/lib/hostgraph/bin/hostgraph
    sync "$W/bin" /var/lib/hostgraph/bin
    echo removed > "$W/nobin.removed"
    sync "$W/nobin.removed"
    sleep 30
    echo "still up: the crash did not happen"; cat "$W/rb.out"
    exit 1
}

crash_rollback() { # ARGS...: the unattended rollback of the newest session, crashed before its first action
    local tx; tx=$(ls "$ST/tx" | sort | tail -n 1)
    echo "$tx" > "$W/tx"
    cat /proc/sys/kernel/random/boot_id > "$W/arm_boot"
    "$HG" rollback --state-dir "$ST" "$tx" --unattended expired --dry-run "$@" > "$W/dry.out" 2>&1
    sync
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1' rb "$HG" rollback --state-dir "$ST" "$tx" --unattended expired "$@" --test-crash-at before-units --test-crash-mode sysrq < /dev/null > /dev/null 2>&1 &
    sleep 30
    echo "still up: the crash did not happen"; cat "$W/rb.out"
    exit 1
}

# The rollback's transaction (the newest).
rid_of() { ls "$ST/tx" | sort | tail -n 1; }
recover_log() { # BOOT: the boot units' lines in that boot
    journalctl -b "${1//-/}" -u hostgraph-recover.service -u hostgraph-recover-late.service -o cat --no-pager
}

boot_common() { # every boot since the crash: the boot units, their journal, the marks
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    local bad=0 u b k=0
    RID=$(rid_of)
    CUR=$(cat /proc/sys/kernel/random/boot_id)
    ARMB=$(cat "$W/arm_boot")
    # The boots in which the rollback requested its reboots, oldest first
    # (`boots`; a v=1 mark has `boot` only).
    REB=$(sed -n 's/^boots=//p' "$ST/tx/$RID/rebooted" 2> /dev/null)
    [ -n "$REB" ] || REB=$(sed -n 's/^boot=//p' "$ST/tx/$RID/rebooted" 2> /dev/null)
    B1=${REB%% *}
    NREB=$(echo $REB | wc -w)
    echo "boots: armed in $ARMB; reboots requested in: ${REB:-(none)}; now $CUR; guard count $(cat "$W/guard.count" 2> /dev/null)"
    if [ -z "${LATE_HELD:-}" ]; then
        [ "$NREB" = "${WANT_REBOOTS:-1}" ] || { echo "$NREB reboot(s), want ${WANT_REBOOTS:-1}"; bad=1; }
        case " $REB " in *" $CUR "*) echo "this boot requested a reboot"; bad=1 ;; esac
        case " $REB " in *" $ARMB "*) echo "a reboot was requested in the armed boot"; bad=1 ;; esac
    fi
    [ "$(cat "$W/guard.count" 2> /dev/null)" -lt 5 ] || [ -n "${GUARDED:-}" ] || { echo "the guard held the boot units (a reboot loop?)"; bad=1; }
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        echo "$u (this boot): result $(systemctl show -p Result --value $u), ran $(systemctl show -p ConditionResult --value $u)"
    done
    if [ -n "${GUARDED:-}" ]; then
        for u in hostgraph-recover.service hostgraph-recover-late.service; do
            [ "$(systemctl show -p ConditionResult --value $u)" = no ] || { echo "$u ran (the guard should hold it)"; bad=1; }
        done
    else
        [ "$(systemctl show -p Result --value hostgraph-recover.service)" = "${WANT_EARLY:-success}" ] || { echo "early unit result is not ${WANT_EARLY:-success}"; bad=1; }
        if [ -n "${LATE_HELD:-}" ]; then
            [ "$(systemctl show -p ConditionResult --value hostgraph-recover-late.service)" = no ] || { echo "the held late unit ran"; bad=1; }
        else
            [ "$(systemctl show -p Result --value hostgraph-recover-late.service)" = "${WANT_LATE:-success}" ] || { echo "late unit result is not ${WANT_LATE:-success}"; bad=1; }
        fi
    fi
    for b in $REB $CUR; do
        k=$((k + 1))
        if [ "$b" = "$CUR" ]; then echo "this boot (B$k):"; else echo "boot $b (B$k):"; fi
        # Every boot of the case ran the boot units (an empty journal would
        # pass every negative check below); not when the guard held them.
        if [ -z "${GUARDED:-}" ]; then
            recover_log "$b" | grep -q . || { echo "  no journal lines of the boot units in boot $b"; bad=1; }
        fi
        recover_log "$b" | grep -E "early part|late part|rolled back|units:|skipped|boot:|reboot|forced|time ran out|SIGTERM" | sed 's/^/  /'
        # R1, R3: no unit call by the boot parts, the links as files only.
        if recover_log "$b" | grep -E '^units: (stopped|started|restarted|reloaded|enabled|disabled|masked|unmasked|daemon-reload|reset)' | grep -v ' as files ' > "$W/calls.txt"; then
            echo "  a unit call by the boot parts:"; sed 's/^/    /' "$W/calls.txt"; bad=1
        fi
        if journalctl -b "${b//-/}" -o cat --no-pager | grep -E "Failed to start" | grep -v "${ALLOW_FAILED:-^$}" > "$W/failed.txt"; then
            echo "  \"Failed to start\" lines:"; sed 's/^/    /' "$W/failed.txt"; bad=1
        fi
    done
    if [ -n "${LATE_HELD:-}${GUARDED:-}" ]; then
        [ -n "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] || { echo "no pending marker (the late part held)"; bad=1; }
    else
        [ -z "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] || { echo "pending marker left"; bad=1; }
    fi
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print("rollback", m["status"], "exit", m.get("exit_code"), "resumes", m.get("resumes"), "reboot", m.get("reboot"))' "$ST/tx/$RID/meta.json"
    echo "early mark: $(tr '\n' ' ' 2> /dev/null < "$ST/tx/$RID/early")"
    echo "files_done: $(tr '\n' ' ' 2> /dev/null < "$ST/tx/$RID/files_done")"
    echo "rebooted: $(tr '\n' ' ' 2> /dev/null < "$ST/tx/$RID/rebooted")"
    [ -f "$ST/tx/$RID/needs_person" ] && echo "needs_person: $(tr '\n' ' ' < "$ST/tx/$RID/needs_person")"
    if [ -n "${WANT_OUTCOME:-}" ]; then
        grep -q "^outcome=$WANT_OUTCOME" "$ST/tx/$RID/early" || { echo "early mark outcome is not $WANT_OUTCOME"; bad=1; }
    fi
    echo "systemd-analyze: $(systemd-analyze 2> /dev/null | head -n 1)"
    return $bad
}

case ${1:-} in
arm)
    what=${2:?ssh or fw}
    cleanup > /dev/null 2>&1
    mkdir -p "$W"
    echo "$what" > /var/tmp/hg-split-mode
    if [ $what = guard-test ]; then prep_guard 4; else prep_guard 0; fi
    case $what in
    ssh | hang-slow | hang-kill | hang-held | guard-test)
        prep_ssh
        "$HG" trace --state-dir "$ST" -- sh -c "mkdir -p $SD/$SOCK.d && printf '[Socket]\nListenStream=\nListenStream=127.0.0.1:2223\n' > $SD/$SOCK.d/port.conf && systemctl daemon-reload && systemctl restart $SOCK" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        sshc 2223 true || die "the test sshd does not answer on 2223 after the session"
        listening 2222 && die "2222 still listening after the session"
        case $what in
        ssh | guard-test) crash_rollback "${TESTSSH[@]}" ;;
        hang-slow) crash_rollback "${TESTSSH[@]}" --test-crash-at early-slow:80000 ;;
        hang-kill) crash_rollback "${TESTSSH[@]}" --test-crash-at early-hang:1 ;;
        hang-held)
            # The late unit does not run at the next boot (a false
            # condition), so that boot shows the early part's mark alone.
            mkdir -p "$(dirname "$HOLD")"
            printf '[Unit]\nConditionPathExists=/nonexistent/hgt-split-hold\n' > "$HOLD"
            crash_rollback "${TESTSSH[@]}" --test-crash-at early-hang:1
            ;;
        esac
        ;;
    recheck-session | recheck-other)
        prep_ssh
        prep_rw
        cp "$CFG" "$W/cfg.orig"
        echo pre-1 > "$TD/pre"
        # The scratch file first: reverse replay puts the config back
        # before it, so a slow step follows the config's (the rewriter
        # meets the config already back).
        if [ $what = recheck-other ]; then
            systemctl enable $RW 2> /dev/null || die "cannot enable $RW"
            "$HG" trace --state-dir "$ST" -- sh -c "echo pre-2 > $TD/pre && echo 'Banner $TD/banner' >> $CFG" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        else
            "$HG" trace --state-dir "$ST" -- sh -c "echo pre-2 > $TD/pre && echo 'Banner $TD/banner' >> $CFG && systemctl enable $RW 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        fi
        systemctl is-active --quiet $RW && die "$RW runs before the boot"
        crash_rollback "${TESTSSH[@]}" --test-crash-at early-slow:3000
        ;;
    stopwrite)
        prep_ssh
        cp "$CFG" "$W/cfg.orig"
        echo "hostgraph test banner" > "$TD/banner"
        # Started at boot from the session's link, before the early part;
        # its ExecStop (on the way down to the reboot) adds a Banner and
        # records the boot and the content it wrote. Its script is made
        # before the session; the unit file and link by the session.
        cat > "$TD/sw.sh" <<SW
#!/bin/sh
b=\$(cat /proc/sys/kernel/random/boot_id)
grep -q "^Banner" $CFG || printf "# hgt-sw\\\\nBanner $TD/banner\\\\n" >> $CFG
cp $CFG $W/sw.content
echo stopped > $W/sw-\$b.done
sync
SW
        cat > "$W/sw.unit" <<SW
[Unit]
Description=Hostgraph test: writes the test sshd config when stopped
DefaultDependencies=no
After=local-fs.target
Before=shutdown.target
Conflicts=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/bin/sh $TD/sw.sh
[Install]
WantedBy=sysinit.target
SW
        # The session also adds a Banner: the config is a plan step, put
        # back in B1; the ExecStop's own lines differ from the session's,
        # so B2 meets a conflict on an access object.
        "$HG" trace --state-dir "$ST" -- sh -c "echo 'Banner $TD/banner' >> $CFG && cp $W/sw.unit $SD/$SW && systemctl daemon-reload && systemctl enable $SW 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        [ -L $SD/sysinit.target.wants/$SW ] || die "the session did not enable $SW"
        crash_rollback "${TESTSSH[@]}"
        ;;
    mask)
        prep_ssh
        "$HG" trace --state-dir "$ST" -- sh -c "systemctl mask --now $SOCK 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        [ "$(systemctl is-enabled $SOCK 2> /dev/null)" = masked ] || die "the session did not mask $SOCK"
        listening 2222 && die "2222 still listening after the mask"
        crash_rollback "${TESTSSH[@]}"
        ;;
    fw)
        command -v nft > /dev/null || die "no nft"
        "$HG" trace --state-dir "$ST" -- sh -c "printf '[Unit]\nDescription=Hostgraph test firewall table\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/sbin/nft add table inet hgtfw\nExecStop=/usr/sbin/nft delete table inet hgtfw\n[Install]\nWantedBy=multi-user.target\n' > $SD/$FW && systemctl daemon-reload && systemctl enable --now $FW 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        nft list table inet hgtfw > /dev/null || die "the session's unit did not load the table"
        crash_rollback
        ;;
    pkg)
        prep_pkg
        crash_rollback
        ;;
    try)
        mkdir -p "$TD"
        echo orig > "$TD/try-f"
        "$HG" recover --install-unit > /dev/null
        setsid bash -c '"$@" > '"$W"'/try.out 2>&1' try "$HG" try --state-dir "$ST" --test-confirm-ms 1800000 -- sh -c "echo new > $TD/try-f; while :; do :; done" < /dev/null > /dev/null 2>&1 &
        i=0
        until [ "$(cat "$TD/try-f")" = new ] && [ -n "$(ls "$ST/tx" 2> /dev/null)" ] && grep -q '"type":"watcher"' "$ST/tx/$(ls "$ST/tx" | head -n 1)/try.jsonl" 2> /dev/null; do
            i=$((i + 1)); [ $i -lt 200 ] || { cat "$W/try.out"; die "the try did not start"; }; sleep 0.1
        done
        tx=$(ls "$ST/tx" | head -n 1)
        echo "$tx" > "$W/tx"
        [ -e "/var/lib/hostgraph/armed/$tx" ] || die "not armed"
        tail -n 1 "$ST/tx/$tx/events.jsonl" | grep -q '"op":"write"' || tail -n 1 "$ST/tx/$tx/events.jsonl" | grep -q '"op":"truncate"' || die "the last event is not the write: $(tail -n 1 "$ST/tx/$tx/events.jsonl")"
        cat /proc/sys/kernel/random/boot_id > "$W/arm_boot"
        sync
        echo b > /proc/sysrq-trigger
        sleep 30
        echo "still up: the crash did not happen"
        exit 1
        ;;
    pkg-nobin)
        prep_pkg
        crash_rollback_nobin
        ;;
    netplan | netplan-slow)
        command -v netplan > /dev/null && [ -x /usr/lib/systemd/system-generators/netplan ] || die "no netplan generator"
        ip link show $DUMMY > /dev/null 2>&1 && die "$DUMMY exists before the test"
        printf 'network:\n  version: 2\n  dummy-devices:\n    %s:\n      addresses: [10.254.254.1/32]\n' $DUMMY > "$W/np.yaml"
        # The file must not break the host's own configuration: the whole
        # /etc/netplan with it, generated in a scratch root first.
        rm -rf "$W/root" && mkdir -p "$W/root/etc/netplan" && cp -a /etc/netplan/. "$W/root/etc/netplan/"
        install -m 600 "$W/np.yaml" "$W/root/etc/netplan/${NP##*/}"
        netplan generate --root-dir "$W/root" > "$W/np-gen.out" 2>&1 || { cat "$W/np-gen.out"; die "netplan generate in the scratch root failed"; }
        ls "$W/root/run/systemd/network/" | grep -q "$DUMMY" || die "netplan generated nothing for $DUMMY"
        "$HG" trace --state-dir "$ST" -- sh -c "install -m 600 $W/np.yaml $NP" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        if [ $what = netplan ]; then crash_rollback; else crash_rollback --test-crash-at early-slow:80000; fi
        ;;
    *) die "arm ssh|fw|hang-slow|hang-kill|hang-held|recheck-session|recheck-other|stopwrite|guard-test|mask|netplan|netplan-slow|pkg|pkg-nobin|try" ;;
    esac
    ;;
next)
    # hang-kill, after its first boot was checked: the late unit may run
    # again; reboot (the second boot of the case).
    [ "$(cat /var/tmp/hg-split-mode)" = hang-held ] || die "next: only after hang-held's first boot"
    rm -f "$HOLD"; rmdir "$(dirname "$HOLD")" 2> /dev/null || true
    echo hang-held-2 > /var/tmp/hg-split-mode
    sync
    systemctl reboot
    ;;
ready)
    # Booted, the boot units done, and the rollback at its end: its marker
    # gone, or a person needed (a boot in the middle of the case is not
    # ready: the rollback reboots it). hang-held and guard-test end with
    # the marker on purpose.
    st=$(timeout 10 systemctl is-system-running --wait 2> /dev/null) || true
    case $st in running | degraded) ;; *) echo "not ready: $st"; exit 3 ;; esac
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        [ "$(systemctl show -p ActiveState --value $u)" = activating ] && { echo "not ready: $u is running"; exit 3; }
    done
    rid=$(rid_of)
    case $(cat /var/tmp/hg-split-mode) in
    hang-held | guard-test) ;;
    *)
        if [ -n "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] && [ ! -f "$ST/tx/$rid/needs_person" ]; then
            echo "not ready: the rollback is pending (a reboot of it under way?)"; exit 3
        fi
        ;;
    esac
    echo "ready: boot $(cat /proc/sys/kernel/random/boot_id), up $(cut -d' ' -f1 /proc/uptime) s"
    ;;
check)
    what=$(cat /var/tmp/hg-split-mode)
    bad=0
    case $what in
    hang-slow | netplan-slow) WANT_OUTCOME=timeout ;;
    # The early part was killed in B1 (its unit failed there).
    hang-kill) WANT_OUTCOME=timeout ALLOW_FAILED="hostgraph-recover.service" ;;
    hang-held) WANT_OUTCOME=timeout WANT_EARLY=timeout LATE_HELD=1 ALLOW_FAILED="hostgraph-recover.service" ;;
    hang-held-2) WANT_OUTCOME=timeout ALLOW_FAILED="hostgraph-recover.service" ;;
    # Two reboots (R2'): a, b end clean; c after both, exit 4 (the late
    # unit's result exit-code).
    recheck-session | stopwrite) WANT_REBOOTS=2 ;;
    recheck-other) WANT_REBOOTS=2 WANT_LATE=exit-code ALLOW_FAILED="hostgraph-recover-late.service" ;;
    guard-test) WANT_REBOOTS=0 GUARDED=1 ;;
    esac
    boot_common || bad=1
    ssh_back() {
        listening 2222 || { echo "2222 not listening"; bad=1; }
        listening 2223 && { echo "2223 listening (the drop-in is back?)"; bad=1; }
        [ ! -e $SD/$SOCK.d/port.conf ] || { echo "the drop-in is still there"; bad=1; }
        sshc 2222 true || { echo "the test sshd does not answer on 2222"; bad=1; }
    }
    socket_in_b1() { # what the test socket did in B1
        echo "test socket in B1: $(journalctl -b "${B1//-/}" -u $SOCK -o cat --no-pager | tr '\n' ';')"
    }
    case $what in
    ssh)
        ssh_back
        socket_in_b1
        journalctl -b "${B1//-/}" -u $SOCK -o cat --no-pager | grep -q "Listening" && { echo "the socket started in B1"; bad=1; }
        ;;
    hang-slow | hang-kill | hang-held-2)
        ssh_back
        socket_in_b1
        case $what in
        hang-slow) recover_log "$B1" | grep -q "time ran out" || { echo "the early part's time did not run out in B1"; bad=1; } ;;
        hang-kill) recover_log "$B1" | grep -q "SIGTERM, the early unit's start timeout" || { echo "no SIGTERM line in B1"; bad=1; } ;;
        hang-held-2) recover_log "$B1" | grep -q "early part skipped (the early part timed out at an earlier boot" || { echo "the early part was not skipped in B1"; bad=1; } ;;
        esac
        recover_log "$B1" | grep -q "the machine reboots" || { echo "no reboot line from the late part in B1"; bad=1; }
        ;;
    hang-held)
        recover_log "$CUR" | grep -q "SIGTERM, the early unit's start timeout" || { echo "no SIGTERM line from the handler"; bad=1; }
        grep -qx 'starts=1' "$ST/tx/$RID/early" || { echo "early mark: not starts=1"; bad=1; }
        listening 2223 || { echo "2223 not listening (the session's drop-in should still be there)"; bad=1; }
        [ $bad = 0 ] && echo "first boot as expected: run 'split.sh next' (removes the hold, reboots)"
        ;;
    recheck-session | recheck-other | stopwrite)
        listening 2222 || { echo "2222 not listening"; bad=1; }
        sshc 2222 true || { echo "the test sshd does not answer on 2222"; bad=1; }
        if [ $what = stopwrite ]; then
            [ -e "$W/sw-$B1.done" ] || { echo "$SW's ExecStop did not write the config on the way down from B1 (the case tests nothing)"; bad=1; }
            echo "ExecStop writes in boots: $(cd "$W" && ls sw-*.done 2> /dev/null | tr '\n' ' ')"
            [ ! -e $SD/$SW ] && [ ! -L $SD/sysinit.target.wants/$SW ] || { echo "$SW or its link is still there"; bad=1; }
            B2s=$(echo $REB | cut -d' ' -f2)
            [ ! -e "$W/sw-$B2s.done" ] || { echo "$SW ran in B2 (its ExecStop at B2's shutdown)"; bad=1; }
            wrote=$W/sw.content
        else
            [ -e "$W/rw-$B1.done" ] || { echo "$RW did not rewrite the config in B1"; bad=1; }
            echo "rewrites in boots: $(cd "$W" && ls rw-*.done 2> /dev/null | tr '\n' ' ')"
            [ "$(cat "$TD/pre")" = pre-1 ] || { echo "the scratch file is not back"; bad=1; }
            wrote=$W/rw-$B1.content
        fi
        k=0
        for b in $REB $CUR; do
            k=$((k + 1))
            recover_log "$b" | grep -F "$CFG" | sed "s/^/  B$k: /"
        done
        # The rewrite found in B2 was forced back (an access object, D17)
        # and saved in undo/ first.
        B2=$(echo $REB | cut -d' ' -f2)
        recover_log "$B2" | grep -F "$CFG" | grep -q "forced" || { echo "the config was not forced back in B2"; bad=1; }
        if [ -f "$wrote" ]; then
            sha=$(sha256sum < "$wrote" | cut -c1-64)
            [ -f "$ST/tx/$RID/undo/${sha:0:2}/$sha" ] || { echo "the rewrite is not in undo/ ($sha)"; bad=1; }
        fi
        rex=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("exit_code"))' "$ST/tx/$RID/meta.json")
        if [ $what = recheck-other ]; then
            # (c): the writer survives the restore: it ran in every boot;
            # the last boot changed something after both reboots: no third.
            for b in $REB $CUR; do [ -e "$W/rw-$b.done" ] || { echo "$RW did not run in boot $b"; bad=1; }; done
            recover_log "$CUR" | grep -q "after its 2 reboots" || { echo "no limit line in this boot"; bad=1; }
            [ "$rex" = 4 ] || { echo "rollback exit $rex, want 4"; bad=1; }
            grep -qx 'reason=limit' "$ST/tx/$RID/needs_person" 2> /dev/null || { echo "needs_person: not reason=limit"; bad=1; }
            python3 -c 'import json,sys; sys.exit(0 if (json.load(open(sys.argv[1])).get("reboot") or {}).get("state") == "limit" else 1)' "$ST/tx/$RID/meta.json" || { echo "meta reboot state is not limit"; bad=1; }
            "$HG" list --state-dir "$ST" | grep -q needs_person || { echo "list does not show needs_person"; bad=1; }
        else
            # (a), (b): the writer is gone after B1; the last boot is clean.
            grep -q '^Banner' "$CFG" && { echo "the rewrite is still there"; bad=1; }
            cmp -s "$CFG" "$W/cfg.orig" || { echo "the config is not as before the session"; bad=1; }
            [ ! -e "$W/rw-$CUR.done" ] && [ ! -e "$W/sw-$CUR.done" ] || { echo "the writer ran in this boot"; bad=1; }
            [ "$rex" = 0 ] || { echo "rollback exit $rex, want 0"; bad=1; }
            [ ! -e "$ST/tx/$RID/needs_person" ] || { echo "needs_person written"; bad=1; }
        fi
        ;;
    guard-test)
        journalctl -b -u $GUARD -o cat --no-pager | grep -q "Hostgraph's boot units held" || { echo "no guard line in this boot"; bad=1; }
        listening 2223 || { echo "2223 not listening (nothing should have been rolled back)"; bad=1; }
        ;;
    pkg | pkg-nobin)
        BIG=/usr/share/hostgraph-testpkg/big.bin
        [ "$(sha256sum < $BIG | cut -c1-64)" = "$(cat "$W/bigsha")" ] || { echo "big.bin is not the 1.0 file"; bad=1; }
        [ "$(dpkg-query -W -f '${Version} ${db:Status-Status}' hostgraph-testpkg)" = "1.0 installed" ] || { echo "hostgraph-testpkg: $(dpkg-query -W -f '${Version} ${db:Status-Status}' hostgraph-testpkg), want 1.0 installed"; bad=1; }
        dpkg --verify hostgraph-testpkg | grep -q "$BIG\$" && { echo "dpkg --verify reports big.bin"; bad=1; }
        recover_log "$B1" | grep -qx "  $BIG  (hostgraph-testpkg 1.0)" || { echo "B1: big.bin not listed as restored from the package archive"; bad=1; }
        if [ $what = pkg ]; then
            recover_log "$B1" | grep -q "package files from kept .debs are put back in the late part" || { echo "B1: the early part did not leave big.bin to the late part"; bad=1; }
            [ "$(stat -c %h $BIG)" = 1 ] || { echo "big.bin has $(stat -c %h $BIG) links"; bad=1; }
        else
            [ -e "$ST/tx/$RID/completed" ] || { echo "no completed file (rollback.sh did not finish it)"; bad=1; }
            recover_log "$B1" | grep -q "rollback.sh" || { echo "B1: the late unit did not run rollback.sh"; bad=1; }
        fi
        ;;
    netplan | netplan-slow)
        [ ! -e $NP ] || { echo "$NP is still there"; bad=1; }
        echo "  B1: networkd lines: $(journalctl -b "${B1//-/}" -u systemd-networkd.service -o cat --no-pager | grep -c .); lines naming $DUMMY: $(journalctl -b "${B1//-/}" -o cat --no-pager | grep -c "$DUMMY")"
        ls /run/systemd/network/ | sed 's/^/  run\/systemd\/network: /'
        if ip link show $DUMMY > /dev/null 2>&1; then
            echo "$DUMMY exists in B2: $(ip -br addr show $DUMMY)"; bad=1
        else
            echo "$DUMMY does not exist in B2"
        fi
        ;;
    try)
        tx=$(cat "$W/tx")
        [ "$(cat "$TD/try-f")" = orig ] || { echo "the try's file is $(cat "$TD/try-f"), not back"; bad=1; }
        [ ! -e "/var/lib/hostgraph/armed/$tx" ] || { echo "the armed marker stays"; bad=1; }
        grep -qx kind=expired "$ST/tx/$tx/decision" && grep -qx "by=recover (boot)" "$ST/tx/$tx/decision" || { echo "decision: $(tr '\n' ' ' < "$ST/tx/$tx/decision")"; bad=1; }
        for k in expired rolled_back; do
            [ "$(grep -c "\"type\":\"$k\"" "$ST/tx/$tx/try.jsonl")" = 1 ] || { echo "try.jsonl: not one $k"; bad=1; }
        done
        python3 - "$ST/tx/$RID/meta.json" <<'EOF' || bad=1
import json, sys
m = json.load(open(sys.argv[1]))
print("  session_end:", m.get("session_end"), "unattended:", m.get("unattended"))
ok = (m.get("session_end") or {}).get("case") == "boot" and (m.get("unattended") or {}).get("reason") == "boot" and m["status"] == "finished" and m.get("exit_code") == 0
sys.exit(0 if ok else 1)
EOF
        recover_log "$B1" | grep -q "was armed in an earlier boot and not confirmed: rollback" || { echo "B1: recover did not start the try's rollback"; bad=1; }
        recover_log "$B1" | grep -q "its end is .* (the session's boot is over: the start of the first later boot this rollback ran in)" || { echo "B1: the report does not name E (case boot)"; bad=1; }
        ;;
    mask)
        ssh_back
        [ "$(systemctl is-enabled $SOCK 2> /dev/null)" = enabled ] || { echo "$SOCK: $(systemctl is-enabled $SOCK 2>&1), want enabled"; bad=1; }
        ;;
    fw)
        nft list table inet hgtfw > /dev/null 2>&1 && { echo "table inet hgtfw exists"; bad=1; }
        [ ! -e $SD/$FW ] && [ ! -L $SD/multi-user.target.wants/$FW ] || { echo "the unit or its link is still there"; bad=1; }
        for b in $B1 $CUR; do
            if journalctl -b "${b//-/}" -o cat --no-pager | grep -E "(Starting|Started|Finished) .*(hgt-fw|test firewall table)" > "$W/fw.txt"; then
                echo "the session's unit ran in boot $b:"; sed 's/^/  /' "$W/fw.txt"; bad=1
            fi
        done
        ;;
    esac
    [ $bad = 0 ] && echo "PASS $what" || echo "FAIL $what"
    exit $bad
    ;;
reload)
    cleanup > /dev/null 2>&1
    mkdir -p "$W"
    prep_ssh
    # The host's ssh units are checked from here on (not "-2min": a boot
    # a minute earlier starts them).
    since=$(date '+%Y-%m-%d %H:%M:%S')
    sleep 1
    # An open connection, held for the whole test.
    sshc 2222 "exec sleep 300 # hgt-split-hold" > /dev/null 2>&1 &
    hold=$!
    sleep 2
    systemctl is-active --quiet $SVC || die "$SVC not active with a connection open"
    pid0=$(systemctl show -p MainPID --value $SVC)
    echo "hostgraph test banner" > "$TD/banner"
    "$HG" trace --state-dir "$ST" -- sh -c "echo 'Banner $TD/banner' >> $CFG && systemctl reload $SVC" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
    banner 2222 | grep -q "hostgraph test banner" || die "no banner after the session"
    echo "# changed after the session" >> "$CFG"
    tx=$(ls "$ST/tx" | sort | tail -n 1)
    rc=0; "$HG" rollback --state-dir "$ST" "$tx" --unattended check-failed "${TESTSSH[@]}" > "$W/rb.out" 2>&1 || rc=$?
    cat "$W/rb.out"
    bad=0
    [ $rc = 0 ] || [ $rc = 4 ] || { echo "rollback exit $rc"; bad=1; }
    grep -q "units: reloaded $SVC (a forced sshd or PAM file (unattended))" "$W/rb.out" || { echo "no reload of $SVC"; bad=1; }
    grep -q "restarted $SOCK" "$W/rb.out" && { echo "the socket was restarted"; bad=1; }
    grep -q "Banner" "$CFG" && { echo "the config was not forced back"; bad=1; }
    kill -0 $hold 2> /dev/null || { echo "the open connection did not survive"; bad=1; }
    banner 2222 | grep -q "hostgraph test banner" && { echo "a new connection still has the banner"; bad=1; }
    sshc 2222 true || { echo "no new connection after the reload"; bad=1; }
    echo "test sshd main pid: $pid0 -> $(systemctl show -p MainPID --value $SVC) (a reload keeps it)"
    [ "$(systemctl show -p MainPID --value $SVC)" = "$pid0" ] || { echo "the test sshd was restarted, not reloaded"; bad=1; }
    for u in ssh.service ssh.socket; do
        journalctl -u $u --since "$since" -o cat --no-pager | grep -qE "Reload|Stopp|Start" && { echo "the host's $u was acted on"; bad=1; }
    done
    kill $hold 2> /dev/null; wait $hold 2> /dev/null
    [ $bad = 0 ] && echo "PASS reload" || echo "FAIL reload"
    exit $bad
    ;;
cleanup)
    cleanup
    ;;
*)
    die "usage: split.sh arm ssh|fw|mask|netplan|netplan-slow|hang-slow|hang-kill|hang-held|recheck-session|recheck-other|pkg|pkg-nobin | ready | check | next | reload | cleanup"
    ;;
esac
