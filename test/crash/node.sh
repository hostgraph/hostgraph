#!/usr/bin/env bash
# On a test machine, as root: one step of the rollback crash test (phase 2,
# step 6). Driven from the Mac by test/crash/rollback-crash.sh.
#
#   node.sh reference          workload session + uninterrupted rollback:
#                              timings, the reference fingerprint
#   node.sh arm MODE           workload session, then the rollback started
#                              in the background so that it crashes the
#                              machine (sysrq b, no sync):
#     POINT                    at failpoint POINT (after-wal, after-temp-write,
#                              after-rename, before-rb-done,
#                              before-pending-removal) of a random step
#                              that reaches it
#     random                   after a random delay within the reference
#                              rollback's duration
#     nobin-POINT              as POINT, run from a copy of the binary that
#                              is deleted (durably) once the pending marker
#                              exists: the boot unit must fall back to
#                              rollback.sh --pending
#   node.sh script             after reference: the workload session again,
#                              rolled back by its rollback.sh (no binary):
#                              time, result against the reference
#   node.sh status             after arm, if the machine did not crash:
#                              whether the rollback ended without one
#   node.sh check MODE         after the reboot: recovery ran, nothing
#                              pending, fingerprint against the reference;
#                              one `result ...` line (ended_first=1: the
#                              random crash came after the rollback ended)
#   node.sh cleanup            remove the workload, state and reference;
#                              point the boot unit at the real binary
#
# Paths: the trees /var/tmp/hg-e2e/crash/tree and /etc/hostgraph-test/crash,
# state dir /var/tmp/hg-e2e/crash/state, reference data in
# /var/tmp/hg-crash-ref (all disk-backed).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=/root/hostgraph/zig-out/bin/hostgraph
W=/var/tmp/hg-e2e/crash
T1=$W/tree
T2=/etc/hostgraph-test/crash
STATE=$W/state
REF=/var/tmp/hg-crash-ref
NOBIN=/var/tmp/hg-crash-bin
PENDING=/var/lib/hostgraph/pending

die() { echo "node.sh: $*" >&2; exit 1; }
now() { date +%s.%N; }
secs() { python3 -c "import sys; print('%.2f' % (float(sys.argv[2]) - float(sys.argv[1])))" "$1" "$2"; }
fp() { python3 "$E2E/hgcheck.py" treefp "$T1"; echo "== $T2"; python3 "$E2E/hgcheck.py" treefp "$T2"; }
# fpcmp A B NO_FINAL: compare fingerprints A and B. Paths in the JSON
# list NO_FINAL (absolute; workload.py: directories the session has no
# `final` for, whose times the rollback keeps) may differ in mtime only.
# Prints "<exempt> <other>": exempt mtime-only differences on those
# directories, every other difference (directory mtimes elsewhere too).
fpcmp() {
    python3 - "$1" "$2" "$3" "$T1" "$T2" <<'EOF'
import json, sys
def load(p):
    out, sect = {}, ""
    for line in open(p):
        if line.startswith("== "):
            sect = line[3:].strip()
            continue
        k, v = line.rstrip("\n").split(" ", 1)
        out[(sect, k)] = json.loads(v)
    return out
a, b = load(sys.argv[1]), load(sys.argv[2])
t1, t2 = sys.argv[4], sys.argv[5]
exempt_keys = set()
for path in json.load(open(sys.argv[3])):
    for sect, root in (("", t1), (t2, t2)):
        if path.startswith(root + "/"):
            exempt_keys.add((sect, path[len(root) + 1:]))
exempt = other = 0
for k in set(a) | set(b):
    x, y = a.get(k), b.get(k)
    if x == y:
        continue
    if k in exempt_keys and x and y and x.get("type") == y.get("type") == 0o040000:
        x2, y2 = dict(x), dict(y)
        x2.pop("mtime_ns", None); y2.pop("mtime_ns", None)
        if x2 == y2:
            exempt += 1
            continue
    other += 1
print(exempt, other)
EOF
}

# The workload's no_final list (its session's output) as a JSON file.
no_final() { sed -n 's/^no_final //p' "$W/session.out" > "$1"; [ -s "$1" ] || die "the workload printed no no_final list"; }

newest_tx() { ls -d "$STATE"/tx/* 2>/dev/null | LC_ALL=C sort | tail -n 1 | xargs -r basename; }
our_markers() { grep -ls "^state_dir=$STATE\$" "$PENDING"/* 2>/dev/null || true; }

# The workload's tree and its session; TX in $W/tx. Everything synced, so
# a crash afterwards loses nothing of it.
prepare() {
    [ "$(stat -f -c %T /var/tmp)" != tmpfs ] || die "/var/tmp is tmpfs"
    for m in $(our_markers); do rm -f "$m"; done
    [ ! -e "$T1" ] || chattr -R -i -a "$T1" 2>/dev/null || true
    [ ! -e "$T2" ] || chattr -R -i -a "$T2" 2>/dev/null || true
    rm -rf "$W" "$T2"
    mkdir -p "$W" "$REF" "$(dirname "$T2")"
    python3 "$HERE/workload.py" setup "$T1" "$T2"
    fp > "$REF/before.fp"
    sync
    local t0 t1
    t0=$(now)
    "$HG" trace --state-dir "$STATE" -- python3 "$HERE/workload.py" mutate "$T1" "$T2" > "$W/session.out" 2>&1 ||
        { cat "$W/session.out"; die "session failed"; }
    t1=$(now)
    secs "$t0" "$t1" > "$W/session_s"
    newest_tx > "$W/tx"
    "$HG" rollback --state-dir "$STATE" "$(cat "$W/tx")" --dry-run --json > "$W/plan.json" ||
        die "dry run failed"
    sync
}

cmd_reference() {
    prepare
    local tx t0 t1
    tx=$(cat "$W/tx")
    t0=$(now)
    "$HG" rollback --state-dir "$STATE" "$tx" > "$W/rb.out" 2>&1 || { tail -n 30 "$W/rb.out"; die "reference rollback failed"; }
    t1=$(now)
    secs "$t0" "$t1" > "$REF/rollback_s"
    fp > "$REF/reference.fp"
    cp "$W/session_s" "$REF/session_s"
    no_final "$REF/no_final.json"
    # The reference differs from the state before the session exactly in
    # the mtimes of the directories without a `final`, nowhere else.
    local exempt other
    read -r exempt other < <(fpcmp "$REF/before.fp" "$REF/reference.fp" "$REF/no_final.json")
    local want
    want=$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "$REF/no_final.json")
    [ "$other" = 0 ] || die "reference: $other differences from the state before the session other than the expected directory mtimes"
    [ "$exempt" = "$want" ] || die "reference: $exempt of the $want directories without a final differ (the times of the others were restored: rule wrong?)"
    echo "reference kernel=$(uname -r) session_s=$(cat "$REF/session_s") rollback_s=$(cat "$REF/rollback_s") steps=$(steps_of any | wc -l) no_final=$want $(tail -n 1 "$W/session.out")"
}

# Plan steps (indices) that reach failpoint $1.
steps_of() {
    python3 - "$W/plan.json" "$1" <<'EOF'
import json, sys
plan = json.load(open(sys.argv[1]))
point = sys.argv[2]
kinds = {
    "after-wal": {"restore", "recreate", "replace", "move", "exchange", "remove", "unlink", "times"},
    "after-temp-write": {"recreate", "replace"},
    "after-rename": {"recreate", "replace", "move", "exchange", "times"},
    "before-rb-done": {"restore", "recreate", "replace", "move", "exchange", "remove", "unlink", "unflag", "flag", "times"},
}.get(point)
for i, s in enumerate(plan["steps"]):
    if kinds is None or s["kind"] in kinds:
        print(i)
EOF
}

cmd_arm() {
    local mode=$1 point bin=$HG n="" at
    prepare
    local tx
    tx=$(cat "$W/tx")
    case $mode in
    nobin-*) point=${mode#nobin-} ;;
    *) point=$mode ;;
    esac
    if [ "$point" = random ]; then
        at=""
    elif [ "$point" = before-pending-removal ]; then
        at=$point
    else
        local cand
        cand=$(steps_of "$point")
        [ -n "$cand" ] || die "no step reaches $point"
        if [ "${mode#nobin-}" != "$mode" ]; then
            # Late enough that the binary is gone before the crash.
            cand=$(printf '%s\n' "$cand" | awk -v m="$(steps_of any | wc -l)" '$1 >= m / 2')
        fi
        n=$(printf '%s\n' "$cand" | shuf -n 1)
        at=$point:$n
    fi
    if [ "${mode#nobin-}" != "$mode" ]; then
        rm -rf "$NOBIN"
        mkdir -p "$NOBIN"
        cp "$HG" "$NOBIN/hostgraph"
        bin=$NOBIN/hostgraph
    fi
    local args=(rollback --state-dir "$STATE" "$tx")
    [ -z "$at" ] || args+=(--test-crash-at "$at" --test-crash-mode sysrq)
    rm -f "$W/rb.exit" "$W/nobin.removed"
    # Detached from this ssh session; the exit code lands in rb.exit if the
    # machine does not crash.
    setsid bash -c '"$@" > '"$W"'/rb.out 2>&1; echo $? > '"$W"'/rb.exit' rb "$bin" "${args[@]}" < /dev/null > /dev/null 2>&1 &
    if [ "${mode#nobin-}" != "$mode" ]; then
        # The marker exists before the first action; then the binary goes,
        # durably (sysrq does not sync).
        local i
        for i in $(seq 4000); do
            [ -z "$(our_markers)" ] || break
            [ ! -e "$W/rb.exit" ] || break
            sleep 0.005
        done
        [ -n "$(our_markers)" ] || die "no pending marker appeared"
        rm -f "$NOBIN/hostgraph"
        sync "$NOBIN"
        [ -e "$W/rb.exit" ] && die "the rollback ended before the binary was removed"
        echo removed > "$W/nobin.removed"
        sync "$W/nobin.removed"
    fi
    if [ "$point" = random ]; then
        local d
        d=$(python3 -c "import random,sys; print('%.3f' % (random.random() * float(sys.argv[1])))" "$(cat "$REF/rollback_s")")
        setsid bash -c "sleep $d; echo b > /proc/sysrq-trigger" < /dev/null > /dev/null 2>&1 &
        echo "armed mode=$mode delay=$d"
    else
        echo "armed mode=$mode at=$at"
    fi
}

cmd_script() {
    [ -f "$REF/reference.fp" ] || die "no reference: run node.sh reference first"
    prepare
    local tx t0 t1 rc=0
    tx=$(cat "$W/tx")
    t0=$(now)
    sh "$STATE/tx/$tx/rollback.sh" > "$W/sh.out" 2>&1 || rc=$?
    t1=$(now)
    fp > "$W/after.fp"
    local exempt other
    read -r exempt other < <(fpcmp "$REF/reference.fp" "$W/after.fp" "$REF/no_final.json")
    echo "script kernel=$(uname -r) rollback_sh_s=$(secs "$t0" "$t1") exit=$rc steps=$(steps_of any | wc -l) no_final_mtimes=$exempt other_diffs=$other"
}

cmd_status() {
    if [ -e "$W/rb.exit" ]; then
        echo "ended exit=$(cat "$W/rb.exit")"
        tail -n 5 "$W/rb.out"
    else
        echo running
    fi
}

rb_status() {
    [ -f "$STATE/tx/$1/meta.json" ] || return 0
    python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('status'))" "$STATE/tx/$1/meta.json"
}

cmd_check() {
    local mode=$1 tx rid st reasons="" rerun=0 unit_ran=no by=binary ended_first=0
    tx=$(cat "$W/tx")
    rid=$(newest_tx)
    [ "$rid" != "$tx" ] || rid=""
    if [ "$(systemctl show -p ConditionResult --value hostgraph-recover.service)" = yes ]; then
        unit_ran=yes
        [ "$(systemctl show -p Result --value hostgraph-recover.service)" = success ] ||
            reasons+="unit failed ($(systemctl show -p ExecMainStatus --value hostgraph-recover.service)); "
    fi
    journalctl -b -u hostgraph-recover.service --no-pager > "$W/unit.log" 2>&1 || true
    local u0 u1 unit_s=-
    u0=$(systemctl show -p ExecMainStartTimestampMonotonic --value hostgraph-recover.service)
    u1=$(systemctl show -p ExecMainExitTimestampMonotonic --value hostgraph-recover.service)
    [ "${u0:-0}" = 0 ] || [ "${u1:-0}" = 0 ] || unit_s=$(python3 -c "import sys; print('%.1f' % ((int(sys.argv[2]) - int(sys.argv[1])) / 1e6))" "$u0" "$u1")
    [ -z "$(our_markers)" ] || reasons+="marker left; "
    if [ $unit_ran = no ] && [ -n "$rid" ] && [ "$(rb_status "$rid")" = finished ] && [ -z "$(our_markers)" ]; then
        # A random crash after the rollback had ended.
        [ "$mode" = random ] || reasons+="rollback ended without a crash at its failpoint; "
        ended_first=1
    elif [ $unit_ran = no ]; then
        # Nothing was pending at boot: the crash came before the rollback
        # was durably started. Then no action may be in its log.
        if [ -n "$rid" ] && grep -q '"rb_step"' "$STATE/tx/$rid/events.jsonl" 2>/dev/null; then
            reasons+="actions logged but no marker at boot; "
        fi
        "$HG" rollback --state-dir "$STATE" "$tx" > "$W/rerun.out" 2>&1 || reasons+="rerun exit $?; "
        rerun=1
        rid=$(newest_tx)
    fi
    if [ -n "$rid" ] && [ -f "$STATE/tx/$rid/meta.json" ]; then
        st=$(rb_status "$rid")
        if [ -f "$STATE/tx/$rid/completed" ]; then
            by=rollback.sh
            st=$(sed -n 's/^status=//p' "$STATE/tx/$rid/completed")
        fi
        [ "$st" = finished ] || reasons+="rollback status $st; "
    else
        reasons+="no rollback transaction; "
    fi
    case $mode in
    nobin-*)
        [ -e "$W/nobin.removed" ] || reasons+="crashed before the binary was removed; "
        if [ $rerun = 0 ] && [ $ended_first = 0 ]; then
            [ $by = rollback.sh ] || reasons+="not finished by rollback.sh; "
            grep -q 'by rollback.sh' "$W/unit.log" || reasons+="unit log without rollback.sh; "
        fi
        ;;
    *) [ $by = binary ] || reasons+="finished by $by; " ;;
    esac
    fp > "$W/after.fp"
    # Exactly as the reference, except the mtimes of the directories
    # without a `final` (both runs give them the time they ran).
    local same=yes exempt other
    no_final "$W/no_final.json"
    cmp -s "$W/no_final.json" "$REF/no_final.json" || reasons+="no_final differs from the reference's; "
    read -r exempt other < <(fpcmp "$REF/reference.fp" "$W/after.fp" "$REF/no_final.json")
    [ "$other" = 0 ] || same=no
    [ "$other" = 0 ] || reasons+="fingerprint: $other paths differ from the reference; "
    local result=ok
    [ -z "$reasons" ] || result=fail
    echo "result $result mode=$mode unit_ran=$unit_ran by=$by rerun=$rerun ended_first=$ended_first identical=$same no_final_mtimes=$exempt other_diffs=$other unit_s=$unit_s kernel=$(uname -r) ${reasons:+reasons=\"${reasons%; }\"}"
}

cmd_cleanup() {
    for m in $(our_markers); do rm -f "$m"; done
    [ ! -e "$T1" ] || chattr -R -i -a "$T1" 2>/dev/null || true
    [ ! -e "$T2" ] || chattr -R -i -a "$T2" 2>/dev/null || true
    rm -rf "$W" "$T2" "$REF" "$NOBIN"
    rmdir /etc/hostgraph-test 2>/dev/null || true
    "$HG" recover --install-unit > /dev/null
}

[ "$(id -u)" = 0 ] || die "must run as root"
case ${1:-} in
reference) cmd_reference ;;
arm) [ $# = 2 ] || die "usage: node.sh arm MODE"; cmd_arm "$2" ;;
status) cmd_status ;;
script) cmd_script ;;
check) [ $# = 2 ] || die "usage: node.sh check MODE"; cmd_check "$2" ;;
cleanup) cmd_cleanup ;;
*) sed -n '2,25p' "$0" >&2; exit 2 ;;
esac
