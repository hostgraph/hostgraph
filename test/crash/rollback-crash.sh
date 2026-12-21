#!/usr/bin/env bash
# Rollback crash test (phase 2, steps 6 and 7; phase 3 step 7). Run from
# the clone /home/dev/hostgraph on the driver server.
#
#   [CRASH_TO=1] [CRASH_STEP7=...] [CRASH_MAXCOPY=N] test/crash/rollback-crash.sh <target>[,<target>...]|all [RANDOM [NOBIN [FAILPOINTS]]]
#
# CRASH_TO=1: the crashed rollback is a rollback --to 1 (the workload's
# checkpoint), and after each recovery a full rollback follows it
# (test/crash/node.sh, column `chained`).
#
# Targets as in test/remote.sh (alias or alias@kernel; `all` reads
# test/matrix/targets). Per target: an uninterrupted reference rollback,
# then crashes of a rollback of the workload session with sysrq b (no
# sync): each failpoint once (after-wal, after-temp-write, after-rename,
# before-rb-done, after-end-times, before-pending-removal, and pkg-after-wal,
# pkg-after-rename, pkg-before-rb-done at a step on dpkg's database: the
# session installs and upgrades a package after the workload; before-units,
# before-net, after-net-action, before-sysctl: the session also enables
# the package's unit and adds an nft table and routes in test tables);
# CRASH_FAILPOINTS="..." runs only those; FAILPOINTS 0 skips them), then
# RANDOM (default 20) at a random delay; then NOBIN (default 3; the second
# at a step on dpkg's database) at a
# failpoint after the hostgraph binary was removed, so the boot unit
# falls back to rollback.sh --pending. The defaults are phase 2's "Done
# when" (at least 20 random sysrq crashes plus every failpoint once). A
# random crash that misses the rollback (a rerun or ended-first below)
# recovers nothing, so another follows (at most RANDOM more): RANDOM
# counts random crashes the boot unit recovered. After each crash:
# hostgraph-recover.service ran, nothing is pending, the jobs the boot
# queued have run, the fingerprint (files, package, unit, test network
# objects) equals the reference (test/crash/node.sh check).
#
# Then phase 3 step 7's modes (CRASH_STEP7="MODE..." for some, "" for
# none; not with CRASH_TO): a `try` of the workload crashed while armed
# (try-window, try-pre-change), in its deadline's rollback (try-rb-*,
# try-nobin-rb-*), at a decision (try-dec-confirmed, -expired,
# -requested); a boot part crashed once more at boot (boot-*); see
# test/crash/node.sh. CRASH_MAXCOPY=BYTES: every session runs with
# --max-copy-size BYTES and upgrades hostgraph-testpkg 1.0, installed
# before it (below 2 MiB: the package file comes from its kept .deb).
#
# A crash before the rollback was durably started is rerun and counted
# separately; a failpoint that was never reached (no crash) is retried.
#
# Not coming back: while sshd refuses (the machine is up, boot is not
# done: recovery runs before sysinit) or the machine is unreachable while
# another test machine answers, that is the machine's own failure after
# CRASH_WAIT seconds (default 1200). While every test machine is
# unreachable, that is the provider: the wait goes on up to
# CRASH_PROVIDER_WAIT seconds (default 3600) and does not count as a
# failed recovery; such an iteration is `unreachable` in the table. A
# machine that comes back after an outage is checked as usual.
# Targets on one machine run one after the other, machines in parallel. On
# alias@kernel targets GRUB's one-shot entry is set before every crash, so
# the machine comes back on that kernel, and a test unit (node.sh guard,
# ordered before hostgraph-recover.service) sets it again at each boot of
# the iteration, at most twice (R2' allows two reboots): the check wants
# that kernel for every boot of the iteration (`boot_kernels`). The same
# unit, on every target, counts the iteration's boots and holds both boot
# units from the fifth on (a boot loop). Machines end on their default
# kernel. Logs: test/crash/logs/<UTC time>-[to-]<pid>/ (one directory per
# run, with run.txt: arguments and commit; logs/latest is the newest).
# Compatible with macOS's bash 3.2.
#
# The machines crash many times: test machines only.
set -uo pipefail

cd "$(dirname "$0")/../.."
ROOT=$(pwd)
# Every run in its own directory (never overwritten by a rerun), and
# test/crash/logs/latest pointing at the newest.
RUN=$(date -u +%Y%m%dT%H%M%SZ)-${CRASH_TO:+to-}$$
LOGS=$ROOT/test/crash/logs/$RUN
NODE=/root/hostgraph/test/crash/node.sh
WAIT=${CRASH_WAIT:-1200}
TO=${CRASH_TO:-}
case $TO in "" | 1) ;; *) echo "CRASH_TO must be 1 or empty" >&2; exit 2 ;; esac
MAXCOPY=${CRASH_MAXCOPY:-}
case $MAXCOPY in *[!0-9]*) echo "CRASH_MAXCOPY must be a number of bytes" >&2; exit 2 ;; esac
NODE="CRASH_TO=$TO CRASH_MAXCOPY=$MAXCOPY bash $NODE"
PROVIDER_WAIT=${CRASH_PROVIDER_WAIT:-3600}

usage() { echo "usage: test/crash/rollback-crash.sh <target>[,<target>...]|all [RANDOM [NOBIN [FAILPOINTS]]]" >&2; exit 2; }
[ $# -ge 1 ] && [ $# -le 4 ] || usage
RANDOM_N=${2:-20}
NOBIN=${3:-3}
FAILPOINTS=${4:-1}
case $RANDOM_N$NOBIN$FAILPOINTS in *[!0-9]*) usage ;; esac

if [ "$1" = all ]; then
    targets=$(grep -v '^[[:space:]]*#' test/matrix/targets | awk 'NF {print $1}')
else
    targets=$(printf '%s\n' "$1" | tr ',' '\n' | awk 'NF')
fi
[ -n "$targets" ] || usage
aliases=$(printf '%s\n' "$targets" | sed 's/@.*//' | awk '!seen[$0]++')
# Every test machine (for telling a provider outage from one machine's).
all_machines=$( { printf '%s\n' "$aliases"; grep -v '^[[:space:]]*#' test/matrix/targets | awk 'NF {print $1}' | sed 's/@.*//'; } | awk 'NF && !seen[$0]++')

FAILPOINT_MODES=${CRASH_FAILPOINTS:-after-wal after-temp-write after-rename before-rb-done after-end-times before-pending-removal pkg-after-wal pkg-after-rename pkg-before-rb-done before-units before-net after-net-action before-sysctl}
for m in $FAILPOINT_MODES; do
    case " after-wal after-temp-write after-rename before-rb-done after-end-times before-pending-removal pkg-after-wal pkg-after-temp-write pkg-after-rename pkg-before-rb-done before-units before-net after-net-action before-sysctl " in
    *" $m "*) ;;
    *) echo "CRASH_FAILPOINTS: unknown failpoint $m" >&2; exit 2 ;;
    esac
done
NOBIN_MODES="nobin-after-wal nobin-pkg-after-rename nobin-after-rename nobin-before-rb-done"
# Phase 3 step 7 (node.sh's header): a `try` crashed while armed, in its
# deadline's rollback or at a decision; a boot part crashed. Not with
# CRASH_TO. CRASH_STEP7="" leaves them out.
STEP7_ALL="try-window try-window-random try-rb-after-wal try-rb-after-rename try-rb-before-units try-rb-before-pending-removal try-nobin-rb-after-rename try-pre-change try-dec-confirmed try-dec-expired try-dec-requested boot-early-files boot-early-reboot boot-between boot-late boot-early-hang"
STEP7_MODES=${CRASH_STEP7-try-window try-window try-window-random try-rb-after-wal try-rb-after-rename try-rb-before-units try-rb-before-pending-removal try-nobin-rb-after-rename try-pre-change try-dec-confirmed try-dec-expired try-dec-requested boot-early-files boot-early-reboot boot-between boot-late boot-early-hang}
for m in $STEP7_MODES; do
    case " $STEP7_ALL " in *" $m "*) ;; *) echo "CRASH_STEP7: unknown mode $m" >&2; exit 2 ;; esac
done
[ -z "$TO" ] || STEP7_MODES=
# The modes of one target, in order.
PLAN=
[ "$FAILPOINTS" = 0 ] || PLAN=$FAILPOINT_MODES
i=0
while [ $i -lt "$RANDOM_N" ]; do PLAN="$PLAN random"; i=$((i + 1)); done
i=0
while [ $i -lt "$NOBIN" ]; do PLAN="$PLAN $(set -- $NOBIN_MODES; shift $((i % $#)); echo "$1")"; i=$((i + 1)); done
PLAN="$PLAN $STEP7_MODES"

rssh() { local a=$1; shift; ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 "$a" "$@"; }

# probe ALIAS: up, refused (the machine answers, sshd does not) or
# unreachable.
probe() {
    local e
    e=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$1" true 2>&1) && { echo up; return; }
    case $e in *"Connection refused"*) echo refused ;; *) echo unreachable ;; esac
}

# peers_down ALIAS: every other test machine is unreachable too.
peers_down() {
    local p
    for p in $all_machines; do
        [ "$p" = "$1" ] && continue
        [ "$(probe "$p")" = unreachable ] || return 1
    done
    return 0
}

echo "building (release)"
zig build -Drelease -Dtest-hooks || exit 1
[ ! -e "$LOGS" ] || { echo "rollback-crash.sh: $LOGS exists" >&2; exit 1; }
mkdir -p "$LOGS" || exit 1
ln -sfn "$RUN" "$ROOT/test/crash/logs/latest"
printf 'targets=%s random=%s nobin=%s failpoints=%s to=%s maxcopy=%s step7=%s commit=%s\n' "$1" "$RANDOM_N" "$NOBIN" "$FAILPOINTS" "${TO:-full}" "${MAXCOPY:-default}" "$(echo $STEP7_MODES | wc -w)" \
    "$(git rev-parse --short HEAD 2>/dev/null)$(git diff --quiet HEAD 2>/dev/null || echo +dirty)" > "$LOGS/run.txt"

# wait_up ALIAS: until it answers; false (and OUT, a result's reasons)
# when it does not (see the header for the budgets). Sets OUTAGE, the
# seconds every machine was unreachable.
wait_up() {
    local alias=$1 own=0 prov=0 t0 t1 pr
    OUT= OUTAGE=0
    while :; do
        t0=$(date +%s)
        pr=$(probe "$alias")
        [ "$pr" = up ] && return 0
        sleep 5
        t1=$(date +%s)
        if [ "$pr" = unreachable ] && peers_down "$alias"; then
            prov=$((prov + t1 - t0))
            OUTAGE=$prov
        else
            own=$((own + t1 - t0))
        fi
        if [ $own -ge "$WAIT" ]; then
            OUT="fail reasons=\"did not come back: $pr after ${own}s while other machines answer\""
            return 1
        fi
        if [ $prov -ge "$PROVIDER_WAIT" ]; then
            OUT="unreachable reasons=\"every test machine unreachable for ${prov}s (provider)\""
            return 1
        fi
    done
}

# One crash of MODE on ALIAS; KERNEL (or empty) armed in GRUB first.
# Prints one `result ok|fail|unreachable ...` line.
crash_once() {
    local alias=$1 kernel=$2 mode=$3 try boot armed now st line
    for try in 1 2 3; do
        wait_up "$alias" || { echo "result $OUT mode=$mode"; return; }
        if [ -n "$kernel" ]; then
            test/matrix/boot-kernel.sh "$alias" "$kernel" --arm-only > /dev/null || { echo "result fail mode=$mode reasons=\"grub arm failed\""; return; }
        fi
        boot=$(rssh "$alias" cat /proc/sys/kernel/random/boot_id) || { echo "result fail mode=$mode reasons=\"boot_id unreadable\""; return; }
        rssh "$alias" "$NODE guard iter" > /dev/null || { echo "result fail mode=$mode reasons=\"guard iter failed\""; return; }
        armed=$(rssh "$alias" "$NODE arm $mode" 2>&1 | tail -n 1)
        case $armed in
        armed*) ;;
        *) echo "result fail mode=$mode reasons=\"arm: $armed\""; return ;;
        esac
        echo "  $armed" >&2
        while :; do
            sleep 3
            now=$(rssh "$alias" cat /proc/sys/kernel/random/boot_id 2>/dev/null) || now=""
            if [ -z "$now" ]; then
                # Rebooting, or not coming back (wait_up decides which).
                wait_up "$alias" || { echo "result $OUT mode=$mode"; return; }
                continue
            fi
            if [ "$now" != "$boot" ]; then
                # The recovery may reboot once more (R2): check once the
                # boot settled and no reboot of the rollback is under way.
                local waited=0
                until rssh "$alias" "$NODE ready" > /dev/null 2>&1; do
                    sleep 5
                    waited=$((waited + 5))
                    if [ $waited -ge 1200 ]; then echo "result fail mode=$mode reasons=\"not ready in 20 min\""; return; fi
                    rssh "$alias" true > /dev/null 2>&1 || { wait_up "$alias" || { echo "result $OUT mode=$mode"; return; }; }
                done
                line=$(rssh "$alias" "$NODE check $mode" 2>&1 | grep '^result ') || line="result fail mode=$mode reasons=\"check printed no result\""
                [ "$OUTAGE" = 0 ] || line="$line outage_s=$OUTAGE"
                echo "$line"
                return
            fi
            st=$(rssh "$alias" "$NODE status" 2>/dev/null | head -n 1)
            case $st in
            ended*)
                echo "  no crash ($st); again" >&2
                rssh "$alias" "$NODE status" >&2 || true
                break ;;
            esac
        done
    done
    echo "result fail mode=$mode reasons=\"no crash in 3 tries\""
}

run_target() {
    local target=$1 alias kernel="" i mode line got ref extra queue
    alias=${target%@*}
    [ "$alias" = "$target" ] || kernel=${target#*@}
    if [ -n "$kernel" ]; then
        test/matrix/boot-kernel.sh "$alias" "$kernel" || { echo "target $target: boot failed"; return 1; }
    fi
    # The guard (node.sh guard): every boot of an iteration on KERNEL, and
    # a boot loop held after five; on every target.
    local entry=-
    if [ -n "$kernel" ] && [ "$kernel" != default ]; then
        entry=$(test/matrix/boot-kernel.sh "$alias" "$kernel" --entry) && [ -n "$entry" ] || { echo "target $target: no GRUB entry for $kernel"; return 1; }
    fi
    # Quoted: an entry id holds a '>' (submenu>entry).
    rssh "$alias" "$NODE guard on '$entry'" || { echo "target $target: guard failed"; return 1; }
    ref=$(rssh "$alias" "$NODE reference" 2>&1 | tail -n 1)
    echo "$ref"
    case $ref in reference*) ;; *) echo "target $target: no reference"; return 1 ;; esac
    i=0 extra=0 queue=$PLAN
    while [ -n "$queue" ]; do
        set -- $queue
        mode=$1
        shift
        queue="$*"
        i=$((i + 1))
        echo "iteration $i: $mode" >&2
        line=$(crash_once "$alias" "$kernel" "$mode")
        if [ -n "$kernel" ] && [ "$kernel" != default ]; then
            got=$(printf '%s\n' "$line" | sed -n 's/.* kernel=\([^ ]*\).*/\1/p')
            case $got in "$kernel"* | "") ;; *) line="result fail mode=$mode reasons=\"came back on $got, not $kernel\"" ;; esac
            # Every boot of the iteration, not only the last.
            local bks bk
            bks=$(printf '%s\n' "$line" | sed -n 's/.* boot_kernels=\([^ ]*\).*/\1/p')
            for bk in $(printf '%s\n' "$bks" | tr , ' '); do
                case $bk in "$kernel"* | -) ;; *) line="result fail mode=$mode reasons=\"a boot of the iteration ran $bk, not $kernel (boots: $bks)\""; break ;; esac
            done
        fi
        echo "$line"
        echo "  $line" >&2
        # A random crash that missed the rollback (before it was durably
        # started, or after it ended) tested no recovery: one more.
        case $mode:$line in
        "random:result ok "*" rerun=1 "* | "random:result ok "*" ended_first=1 "*)
            if [ $extra -lt "$RANDOM_N" ]; then
                extra=$((extra + 1))
                queue="random $queue"
                echo "  the crash missed the rollback; one more random crash" >&2
            fi ;;
        esac
    done
}

run_alias() {
    local alias=$1 t uses_kernel=0
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$alias" 'mkdir -p /root/hostgraph/zig-out/bin /root/hostgraph/test' &&
        rsync -a --delete zig-out/bin/ "$alias:/root/hostgraph/zig-out/bin/" &&
        rsync -a --delete --exclude '__pycache__' --exclude '/matrix/logs/' --exclude '/crash/logs/' test/ "$alias:/root/hostgraph/test/" ||
        { echo "$alias: sync failed"; return 1; }
    for t in $targets; do
        [ "${t%@*}" = "$alias" ] || continue
        [ "$t" = "$alias" ] || uses_kernel=1
        echo "== target $t"
        run_target "$t" > "$LOGS/$t.results" 2> "$LOGS/$t.log"
        echo "== target $t done"
    done
    rssh "$alias" "$NODE cleanup" || echo "$alias: cleanup failed"   # the guard off too
    [ $uses_kernel = 0 ] || test/matrix/boot-kernel.sh "$alias" default
}

for a in $aliases; do
    run_alias "$a" > "$LOGS/$a.driver" 2>&1 &
done
wait

# Summary: one row per target. Columns up to nobin count crashes with
# the binary present; recovered: the boot unit finished the rollback;
# identical: the fingerprint equals the reference (directories without a
# `final` aside, test/crash/workload.py); reruns: crashed before the
# rollback was durably started; ended-first: a random crash after the
# rollback ended. nobin: crashes without the binary, nobin-rec finished
# by rollback.sh from the boot unit, nobin-ident identical. unreachable:
# every test machine unreachable (provider), not counted as failed.
# chained (CRASH_TO=1): the full rollback after the recovered --to gave
# the state before the session (also after rollback.sh finished the --to).
# step7: of the failpoint crashes, step 7's (try-*, boot-*; try-nobin-*
# count as nobin).
printf '\n%-14s %9s %5s %6s %9s %9s %6s %11s %5s %9s %11s %11s %7s %4s\n' target failpoint step7 random recovered identical reruns ended-first nobin nobin-rec nobin-ident unreachable chained fail
rc=0
for t in $targets; do
    f=$LOGS/$t.results
    [ -f "$f" ] || { printf '%-14s (no results)\n' "$t"; rc=1; continue; }
    awk -v t="$t" '
        /^result / {
            n++
            for (i = 3; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
            mode = v["mode"]
            res = $2
            if (res == "unreachable") { unr++; delete v; next }
            ok = (res == "ok")
            if (!ok) fail++
            if (ok && v["chained"] == "ok") ch++
            if (mode ~ /(^|-)nobin-/) {
                nb++
                if (ok && v["unit_ran"] == "yes" && v["by"] == "rollback.sh") nbrec++
                if (ok && v["identical"] == "yes") nbid++
            } else {
                if (mode == "random") rnd++; else fp++
                if (mode ~ /^(try|boot)-/) s7++
                if (ok) {
                    if (v["unit_ran"] == "yes") rec++
                    if (v["identical"] == "yes") ident++
                    if (v["rerun"] == "1") rer++
                    if (v["ended_first"] == "1") ef++
                }
            }
            delete v
        }
        END { printf "%-14s %9d %5d %6d %9d %9d %6d %11d %5d %9d %11d %11d %7d %4d\n", t, fp, s7, rnd, rec, ident, rer, ef, nb, nbrec, nbid, unr, ch, fail; exit (fail > 0 || n == 0) }
    ' "$f" || rc=1
done
grep -hE 'result (fail|unreachable)' "$LOGS"/*.results 2>/dev/null | sed 's/^/  /'
echo "logs: $LOGS"
exit $rc
