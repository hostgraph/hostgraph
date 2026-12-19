#!/usr/bin/env bash
# The boot split across real reboots (phase 3 step 5; docs/rollback.md ->
# The boot split). Manual: `arm` crashes the machine (sysrq b, no boot
# configuration changed: a power cycle recovers it). From the driver,
# after `test/remote.sh hg-sandbox <any scenario>` copied the binary and
# test/:
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh arm ssh|fw
#   (wait for the reboot)
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh check ssh|fw
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh reload     (no reboot)
#   ssh ALIAS bash /root/hostgraph/test/boot/split.sh cleanup
# The host's own sshd, its units and its network are never the subject: a
# test sshd on 127.0.0.1:2222 behind its own socket unit (as Ubuntu's
# ssh.socket, Accept=no) stands for the host's (`--test-ssh-units`,
# `--test-sshd-config`); the firewall table is a test table.
#   ssh:    a session moves the test socket to 2223 with a drop-in; its
#           unattended rollback is crashed before its first action. At
#           boot the early part removes the drop-in before sockets.target:
#           the socket listens on 2222 again, sshd answers there, no
#           "Failed to start" line in the boot's journal.
#   fw:     a session writes and enables (and starts) a unit that loads a
#           test nft table; the rollback is crashed the same way. At boot
#           the early part removes the unit and its links (as files), its
#           start job is cancelled: it never starts, the table is gone, no
#           "Failed to start" line.
#   reload: a session adds a Banner to the test sshd's config, changed
#           again after the session (a conflict); the unattended rollback
#           forces it back and reloads the test sshd under socket
#           activation (no socket restart: its Listen did not change); an
#           open connection survives, a new one has no banner.
set -u
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-split
ST=$W/state
TD=/etc/hostgraph-test/split
CFG=$TD/sshd_config
SD=/etc/systemd/system
SOCK=hgt-ssh.socket
SVC=hgt-ssh.service
FW=hgt-fw.service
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
    systemctl stop $SVC $SOCK $FW > /dev/null 2>&1 || true
    systemctl disable $SOCK $FW > /dev/null 2>&1 || true
    rm -rf $SD/$SOCK $SD/$SVC $SD/$SOCK.d $SD/$FW $SD/sockets.target.wants/$SOCK $SD/$SVC.requires $SD/multi-user.target.wants/$FW
    nft delete table inet hgtfw 2> /dev/null || true
    for f in /var/lib/hostgraph/pending/*; do grep -qx "state_dir=$ST" "$f" 2> /dev/null && rm -f "$f"; done
    rm -rf "$TD" "$W" /var/tmp/hg-split-mode
    rmdir /etc/hostgraph-test 2> /dev/null || true
    systemctl daemon-reload
    systemctl reset-failed > /dev/null 2>&1 || true
    "$HG" recover --install-unit > /dev/null
}

prep_ssh() {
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
    printf '[Unit]\nDescription=Hostgraph test sshd socket\nBefore=%s\n[Socket]\nListenStream=127.0.0.1:2222\nAccept=no\nFreeBind=yes\n[Install]\nWantedBy=sockets.target\nRequiredBy=%s\n' $SVC $SVC > $SD/$SOCK
    # As the host's ssh.service: options through a variable ($SSHD_OPTS
    # there), so the config is not a path its Exec lines name (the
    # restart rule would restart it; the ssh reload is what is tested).
    printf '[Unit]\nDescription=Hostgraph test sshd\n[Service]\nEnvironment="HGT_SSHD_OPTS=-f %s"\nExecStartPre=/usr/sbin/sshd -t $HGT_SSHD_OPTS\nExecStart=/usr/sbin/sshd -D $HGT_SSHD_OPTS\nExecReload=/usr/sbin/sshd -t $HGT_SSHD_OPTS\nExecReload=/bin/kill -HUP $MAINPID\nKillMode=process\nType=notify\n' "$CFG" > $SD/$SVC
    systemctl daemon-reload
    systemctl enable --now $SOCK 2> /dev/null || die "cannot start $SOCK"
    sshc 2222 true || die "the test sshd does not answer on 2222"
}

crash_rollback() { # ARGS...: the unattended rollback of the newest session, crashed before its first action
    local tx; tx=$(ls "$ST/tx" | sort | tail -n 1)
    echo "$tx" > "$W/tx"
    "$HG" rollback --state-dir "$ST" "$tx" --unattended expired --dry-run "$@" > "$W/dry.out" 2>&1
    sync
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1' rb "$HG" rollback --state-dir "$ST" "$tx" --unattended expired "$@" --test-crash-at before-units --test-crash-mode sysrq < /dev/null > /dev/null 2>&1 &
    sleep 30
    echo "still up: the crash did not happen"; cat "$W/rb.out"
    exit 1
}

boot_common() { # the boot's journal and the boot units
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    local bad=0 u
    for u in hostgraph-recover.service hostgraph-recover-late.service; do
        echo "$u: result $(systemctl show -p Result --value $u), ran $(systemctl show -p ConditionResult --value $u)"
        [ "$(systemctl show -p Result --value $u)" = success ] || bad=1
    done
    journalctl -b -u hostgraph-recover.service -u hostgraph-recover-late.service -o cat --no-pager | grep -E "early part|late part|rolled back|units:|skipped" | sed 's/^/  /'
    if journalctl -b -o cat --no-pager | grep -E "Failed to start" > "$W/failed.txt"; then
        echo "\"Failed to start\" lines in this boot:"; sed 's/^/  /' "$W/failed.txt"; bad=1
    fi
    [ -z "$(ls /var/lib/hostgraph/pending 2> /dev/null)" ] || { echo "pending marker left"; bad=1; }
    local rid; rid=$(ls "$ST/tx" | sort | tail -n 1)
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print("rollback", m["status"], "exit", m.get("exit_code"), "resumes", m.get("resumes"))' "$ST/tx/$rid/meta.json"
    grep -q '^outcome=done' "$ST/tx/$rid/early" || { echo "early mark: $(tr '\n' ' ' < "$ST/tx/$rid/early" 2> /dev/null)"; bad=1; }
    rd=$(systemctl show -p ExecMainExitTimestampMonotonic --value hostgraph-recover.service)
    echo "early part ended at ${rd}us (monotonic); systemd-analyze: $(systemd-analyze 2> /dev/null | head -n 1)"
    return $bad
}

case ${1:-} in
arm)
    what=${2:?ssh or fw}
    cleanup > /dev/null 2>&1
    mkdir -p "$W"
    echo "$what" > /var/tmp/hg-split-mode
    case $what in
    ssh)
        prep_ssh
        "$HG" trace --state-dir "$ST" -- sh -c "mkdir -p $SD/$SOCK.d && printf '[Socket]\nListenStream=\nListenStream=127.0.0.1:2223\n' > $SD/$SOCK.d/port.conf && systemctl daemon-reload && systemctl restart $SOCK" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        sshc 2223 true || die "the test sshd does not answer on 2223 after the session"
        listening 2222 && die "2222 still listening after the session"
        crash_rollback "${TESTSSH[@]}"
        ;;
    fw)
        command -v nft > /dev/null || die "no nft"
        "$HG" trace --state-dir "$ST" -- sh -c "printf '[Unit]\nDescription=Hostgraph test firewall table\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/sbin/nft add table inet hgtfw\nExecStop=/usr/sbin/nft delete table inet hgtfw\n[Install]\nWantedBy=multi-user.target\n' > $SD/$FW && systemctl daemon-reload && systemctl enable --now $FW 2> /dev/null" > "$W/session.out" 2>&1 || { cat "$W/session.out"; die "session"; }
        nft list table inet hgtfw > /dev/null || die "the session's unit did not load the table"
        crash_rollback
        ;;
    *) die "arm ssh|fw" ;;
    esac
    ;;
check)
    what=$(cat /var/tmp/hg-split-mode)
    bad=0
    boot_common || bad=1
    case $what in
    ssh)
        listening 2222 || { echo "2222 not listening"; bad=1; }
        listening 2223 && { echo "2223 listening (the drop-in is back?)"; bad=1; }
        [ ! -e $SD/$SOCK.d/port.conf ] || { echo "the drop-in is still there"; bad=1; }
        sshc 2222 true || { echo "the test sshd does not answer on 2222"; bad=1; }
        ;;
    fw)
        nft list table inet hgtfw > /dev/null 2>&1 && { echo "table inet hgtfw exists"; bad=1; }
        [ ! -e $SD/$FW ] && [ ! -L $SD/multi-user.target.wants/$FW ] || { echo "the unit or its link is still there"; bad=1; }
        if journalctl -b -o cat --no-pager | grep -E "(Starting|Started|Finished) .*(hgt-fw|test firewall table)" > "$W/fw.txt"; then
            echo "the session's unit ran in this boot:"; sed 's/^/  /' "$W/fw.txt"; bad=1
        fi
        ;;
    esac
    [ $bad = 0 ] && echo "PASS $what" || echo "FAIL $what"
    exit $bad
    ;;
reload)
    cleanup > /dev/null 2>&1
    mkdir -p "$W"
    prep_ssh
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
        journalctl -u $u --since "-2min" -o cat --no-pager | grep -qE "Reload|Stopp|Start" && { echo "the host's $u was acted on"; bad=1; }
    done
    kill $hold 2> /dev/null; wait $hold 2> /dev/null
    [ $bad = 0 ] && echo "PASS reload" || echo "FAIL reload"
    exit $bad
    ;;
cleanup)
    cleanup
    ;;
*)
    die "usage: split.sh arm ssh|fw | check | reload | cleanup"
    ;;
esac
