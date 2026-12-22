#!/usr/bin/env bash
# The session's end record across real reboots (phase 3 step 7, case 3:
# the session's boot is over; docs/rollback.md -> The session's end). The
# two-step object of rb-end-record (a file that existed renamed, a -> b,
# then given an xattr, in a session whose supervisor is killed: no
# `final` events) in three trees; a reboot; in the later boot E is that
# boot's start, and the rollback takes the end record then:
#   bin    `hostgraph rollback`: every step done (the move changes the
#          object's ctime after E; the restore is judged by the record)
#   sh     the same killed between the two steps (after-rename:0), then
#          resumed by rollback.sh --pending: judged by the binary's record
#   crash  the same crashing the machine between the two steps (sysrq b
#          at after-rename:0); the boot units resume it from its record
# Manual: `reboot` and `later` restart the machine (no boot configuration
# changed: a power cycle recovers it); nothing of the host's sshd, units
# or network is touched. From the driver, after `test/remote.sh ALIAS
# <any scenario>` copied the binary and test/:
#   ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh prepare
#   ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh reboot
#   until ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh booted; do sleep 15; done
#   ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh later
#   until ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh ready; do sleep 15; done
#   ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh check
#   ssh ALIAS bash /root/hostgraph/test/boot/end-record.sh cleanup
set -uo pipefail
HG=/root/hostgraph/zig-out/bin/hostgraph
CHK=/root/hostgraph/test/e2e/hgcheck.py
W=/var/tmp/hg-er
ST=$W/state
PENDING=/var/lib/hostgraph/pending
SX='import os,sys; os.setxattr(sys.argv[1], "user.x", b"1")'
die() { echo "FAIL: $*"; exit 1; }
boot_id() { cat /proc/sys/kernel/random/boot_id; }
newest() { ls "$ST/$1/tx" | LC_ALL=C sort | tail -n 1; }

cleanup() {
    local f
    for f in $PENDING/*; do
        case $(sed -n 's/^state_dir=//p' "$f" 2> /dev/null) in "$ST"/*) rm -f "$f" ;; esac
    done
    rm -rf "$W"
}

two_step() { # NAME
    local d=$W/$1 sup i
    mkdir -p "$d/t" "$ST/$1"
    echo orig > "$d/t/a"
    touch -d '2021-03-04 05:06:07' "$d/t/a" "$d/t"
    python3 "$CHK" treefp "$d/t" > "$d/before.fp"
    "$HG" trace --state-dir "$ST/$1" -- sh -c "mv $d/t/a $d/t/b && python3 -c '$SX' $d/t/b && sleep 1 && sleep 3" > "$d/trace.out" 2>&1 &
    sup=$!
    for i in $(seq 100); do
        python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$d/t/b" 2> /dev/null && break
        sleep 0.1
    done
    sleep 1
    kill -9 "$sup"
    wait "$sup" 2> /dev/null
    sleep 4
    newest "$1" > "$W/$1.tx"
    ! grep -q '"op":"final"' "$ST/$1/tx/$(cat "$W/$1.tx")/events.jsonl" || die "$1: the session has final events"
}

back() { # NAME
    python3 "$CHK" treefp "$W/$1/t" | diff "$W/$1/before.fp" - || die "$1: the tree is not as before"
}

# The rollback's meta.json and end_record: taken by hostgraph in this
# boot's rollback, E case boot.
rec_ok() { # NAME RID
    python3 - "$ST/$1/tx/$2/meta.json" "$ST/$1/tx/$2/end_record" "$ST/$1/tx/$(cat "$W/$1.tx")/session_end" <<'PY' || die "$1: the end record"
import json, sys
m = json.load(open(sys.argv[1]))
er = m["end_record"]
assert er["taken_by"] == "hostgraph" and er["objects"] >= 1 and er["changed"] == 0 and er["missing"] == 0, er
assert m["session_end"]["case"] == "boot", m["session_end"]
body = open(sys.argv[2]).read().split("\n")
assert "ms=%s" % er["ms"] in body, (er, body[:10])
assert "case=boot" in body and body[-2] == "end" and any("|s|file|" in l or "|l|file|" in l for l in body), body
assert "case=boot" in open(sys.argv[3]).read()
PY
}

case ${1:-} in
prepare)
    cleanup
    mkdir -p "$W"
    for n in bin sh crash; do two_step $n; done
    boot_id > "$W/session_boot"
    sync
    echo "prepared: three sessions without final events in boot $(cat "$W/session_boot")"
    ;;
reboot)
    [ -f "$W/session_boot" ] || die "not prepared"
    sync
    systemctl reboot
    ;;
booted)
    [ -f "$W/session_boot" ] && [ "$(boot_id)" != "$(cat "$W/session_boot")" ] || exit 1
    timeout 60 systemctl is-system-running --wait > /dev/null 2>&1
    case $(systemctl is-system-running) in running | degraded) exit 0 ;; esac
    exit 1
    ;;
later)
    [ "$(boot_id)" != "$(cat "$W/session_boot")" ] || die "still the sessions' boot"
    # bin
    tx=$(cat "$W/bin.tx")
    "$HG" rollback --state-dir "$ST/bin" "$tx" --dry-run > "$W/bin.dry" 2>&1; rc=$?
    cat "$W/bin.dry"
    [ $rc = 0 ] && grep -q "^dry run: 3 to do, 0 already done, 0 conflicts" "$W/bin.dry" || die "bin: dry run (exit $rc)"
    "$HG" rollback --state-dir "$ST/bin" "$tx" > "$W/bin.out" 2>&1; rc=$?
    cat "$W/bin.out"
    [ $rc = 0 ] || die "bin: rollback exit $rc"
    grep -q ": 3 steps done, 0 already done, 0 skipped" "$W/bin.out" || die "bin: not every step done"
    grep -q "its end is .*(the session's boot is over" "$W/bin.out" || die "bin: E is not the boot"
    back bin
    rec_ok bin "$(newest bin)"
    echo "bin: case 3, every step done"
    # sh
    tx=$(cat "$W/sh.tx")
    "$HG" rollback --state-dir "$ST/sh" "$tx" --test-crash-at after-rename:0 > "$W/sh.out" 2>&1; rc=$?
    cat "$W/sh.out"
    [ $rc = 137 ] || die "sh: not killed at after-rename:0 (exit $rc)"
    rid=$(newest sh)
    cp "$ST/sh/tx/$rid/end_record" "$W/sh.rec"
    sh "$ST/sh/tx/$rid/rollback.sh" --pending "$PENDING/$rid" > "$W/sh.pending" 2>&1; rc=$?
    cat "$W/sh.pending"
    [ $rc = 0 ] || die "sh: rollback.sh --pending exit $rc"
    ! grep -q SKIPPED "$W/sh.pending" || die "sh: a step skipped"
    grep -q "taken by hostgraph before its first change" "$W/sh.pending" || die "sh: the record was not read"
    cmp -s "$W/sh.rec" "$ST/sh/tx/$rid/end_record" || die "sh: the record was taken again"
    back sh
    rec_ok sh "$rid"
    echo "sh: case 3, killed between the steps, resumed by rollback.sh --pending"
    # crash: the machine crashes between the two steps
    tx=$(cat "$W/crash.tx")
    boot_id > "$W/crash_boot"
    sync
    setsid bash -c '"$@" > '"$W"'/crash.out 2>&1' rb "$HG" rollback --state-dir "$ST/crash" "$tx" --test-crash-at after-rename:0 --test-crash-mode sysrq < /dev/null > /dev/null 2>&1 &
    sleep 30
    echo "still up: the crash did not happen"; cat "$W/crash.out"
    exit 1
    ;;
ready)
    [ -f "$W/crash_boot" ] && [ "$(boot_id)" != "$(cat "$W/crash_boot")" ] || exit 1
    timeout 60 systemctl is-system-running --wait > /dev/null 2>&1
    rid=$(newest crash)
    [ ! -e "$PENDING/$rid" ] || exit 1
    exit 0
    ;;
check)
    rid=$(newest crash)
    echo "crash: rollback $rid, boots since the crash:"
    journalctl --list-boots --no-pager | tail -n 4
    for b in $(journalctl --list-boots --no-pager -o json 2> /dev/null | python3 -c 'import json,sys; print(" ".join(x["boot_id"] for x in json.load(sys.stdin)[-3:]))'); do
        echo "-- boot $b"
        journalctl -b "$b" -u hostgraph-recover.service -u hostgraph-recover-late.service -o cat --no-pager | grep -v "^$" | tail -n 30
    done > "$W/crash.journal" 2>&1
    cat "$W/crash.journal"
    [ ! -e "$PENDING/$rid" ] || die "crash: still pending"
    [ ! -e "$ST/crash/tx/$rid/needs_person" ] || die "crash: a person is needed: $(cat "$ST/crash/tx/$rid/needs_person")"
    grep -q "taken by this rollback before its first change" "$W/crash.journal" || die "crash: the boot's resume did not read the record"
    ! grep -q SKIPPED "$W/crash.journal" || die "crash: a step skipped"
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["status"] == "finished" and m["exit_code"] == 0, (m["status"], m["exit_code"])' "$ST/crash/tx/$rid/meta.json" || die "crash: not finished"
    back crash
    rec_ok crash "$rid"
    echo "crash: case 3, the machine crashed between the steps; the boot units resumed it from its record"
    ;;
cleanup) cleanup ;;
*) echo "usage: end-record.sh prepare|reboot|booted|later|ready|check|cleanup" >&2; exit 2 ;;
esac
