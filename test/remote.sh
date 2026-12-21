#!/usr/bin/env bash
# Build here, run the e2e suite on one or more test machines.
#
#   test/remote.sh <target>[,<target>...] [scenario...]
#   test/remote.sh all [scenario...]       every target in test/matrix/targets
#
# A target is an ssh alias, optionally with a kernel: hg-u24@5.15,
# hg-u24@default. With a kernel the machine is first booted into it
# (test/matrix/boot-kernel.sh); a plain alias runs on whatever kernel it is
# running now. A machine that was booted into a kernel ends on its default.
#
# One target: live output, exits with the suite's exit code.
# Several: different machines run in parallel, targets on the same machine one
# after another. One log per target in test/matrix/logs/, a line per finished
# target, then a summary table and the FAIL/LEAK excerpts. Exit 0 only if
# every target ran and passed with a clean leak check.
#
# Builds for x86_64-linux-none (release) once, rsyncs zig-out/bin and test/ to
# /root/hostgraph/ on each machine. Test machines are disposable (deleted and
# recreated, see test/machines/provision.sh): nothing there is ever the only
# copy of anything. Compatible with macOS's bash 3.2.
set -euo pipefail

usage() { echo "usage: test/remote.sh <target>[,<target>...]|all [scenario...]" >&2; exit 2; }
[ $# -ge 1 ] || usage
spec=$1
shift
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
LOGS=test/matrix/logs

targets=()
if [ "$spec" = all ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        line=$(printf '%s' "$line" | tr -d '[:space:]')
        [ -z "$line" ] || targets+=("$line")
    done < test/matrix/targets
else
    IFS=, read -r -a targets <<< "$spec"
fi
[ ${#targets[@]} -gt 0 ] || usage
for t in "${targets[@]}"; do
    case $t in ''|@*|*@|*@*@*) echo "remote.sh: bad target '$t' (alias or alias@kernel)" >&2; exit 2 ;; esac
done

args=""
for a in "$@"; do args+=" $(printf '%q' "$a")"; done

host_of() { printf '%s' "${1%%@*}"; }
kernel_of() { case $1 in *@*) printf '%s' "${1#*@}" ;; esac; }
fmt_dur() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

sync_host() {
    ssh -o BatchMode=yes -o ConnectTimeout=10 "$1" 'mkdir -p /root/hostgraph/zig-out/bin /root/hostgraph/test' &&
        rsync -a --delete zig-out/bin/ "$1:/root/hostgraph/zig-out/bin/" &&
        rsync -a --delete --exclude '__pycache__' --exclude '/matrix/logs/' --exclude '/crash/logs/' test/ "$1:/root/hostgraph/test/"
}
# HG_TARGET: the alias, for scenarios gated per machine (test/e2e/net-allowed).
run_suite() { ssh -o BatchMode=yes "$1" "cd /root/hostgraph && HG_TARGET=$1 test/e2e/run.sh$args"; }

zig build -Drelease -Dtest-hooks

# An older binary for rb-end-record (a rollback started by a build without
# the end record, resumed by this one): OLD_COMMIT built with test hooks
# from `git archive` (no worktree, no change to the clone), cached, and
# shipped as zig-out/bin/hostgraph-old.
OLD_COMMIT=91cd5ba
old_cache=${XDG_CACHE_HOME:-$HOME/.cache}/hostgraph-old/$OLD_COMMIT
if [ ! -x "$old_cache/hostgraph" ]; then
    rm -rf "$old_cache.src" && mkdir -p "$old_cache.src"
    git archive "$OLD_COMMIT" | tar -x -C "$old_cache.src"
    (cd "$old_cache.src" && zig build -Drelease -Dtest-hooks --prefix "$old_cache.out") > /dev/null
    mkdir -p "$old_cache" && cp "$old_cache.out/bin/hostgraph" "$old_cache/hostgraph"
    rm -rf "$old_cache.src" "$old_cache.out"
fi
cp "$old_cache/hostgraph" zig-out/bin/hostgraph-old

# --- one target: live output (the dev loop)
if [ ${#targets[@]} -eq 1 ]; then
    t=${targets[0]}
    host=$(host_of "$t")
    k=$(kernel_of "$t")
    sync_host "$host"
    [ -z "$k" ] || test/matrix/boot-kernel.sh "$host" "$k"
    set +e
    run_suite "$host"
    rc=$?
    if [ -n "$k" ] && [ "$k" != default ]; then
        test/matrix/boot-kernel.sh "$host" default || rc=1
    fi
    exit $rc
fi

# --- several targets
hosts=()
for t in "${targets[@]}"; do
    h=$(host_of "$t")
    seen=0
    for x in ${hosts[@]+"${hosts[@]}"}; do [ "$x" = "$h" ] && seen=1; done
    [ $seen = 1 ] || hosts+=("$h")
done
rm -rf "$LOGS"
mkdir -p "$LOGS"
echo "matrix: ${#targets[@]} targets on ${#hosts[@]} machines, logs in $LOGS/"

# Field of the HGSUMMARY line in a target's log ("" if there is none).
summary_field() {
    { grep '^HGSUMMARY ' "$LOGS/$1.log" 2>/dev/null || true; } | tail -n 1 | tr ' ' '\n' | sed -n "s/^$2=//p"
}

# One machine, its targets in order. Runs in the background.
run_host() {
    set +e
    local host=$1 t k start status dur switched=0 line
    if ! sync_host "$host" > "$LOGS/$host.sync.log" 2>&1; then
        for t in "${targets[@]}"; do
            [ "$(host_of "$t")" = "$host" ] || continue
            cp "$LOGS/$host.sync.log" "$LOGS/$t.log"
            echo "status=unreachable dur=0" > "$LOGS/$t.result"
            echo "done  $t: unreachable"
        done
        return
    fi
    for t in "${targets[@]}"; do
        [ "$(host_of "$t")" = "$host" ] || continue
        k=$(kernel_of "$t")
        start=$(date +%s)
        status=ran
        : > "$LOGS/$t.log"
        if [ -n "$k" ]; then
            switched=1
            test/matrix/boot-kernel.sh "$host" "$k" >> "$LOGS/$t.log" 2>&1 || status=boot-failed
        fi
        [ $status != ran ] || run_suite "$host" >> "$LOGS/$t.log" 2>&1
        dur=$(($(date +%s) - start))
        echo "status=$status dur=$dur" > "$LOGS/$t.result"
        if [ -n "$(summary_field "$t" pass)" ]; then
            line="$(summary_field "$t" pass) pass, $(summary_field "$t" fail) fail, $(summary_field "$t" skip) skip, leak $(summary_field "$t" leak)"
        elif [ $status = ran ]; then
            line="no summary"
        else
            line=$status
        fi
        echo "done  $t ($(fmt_dur $dur)): $line"
    done
    if [ $switched = 1 ]; then
        test/matrix/boot-kernel.sh "$host" default > "$LOGS/$host.restore.log" 2>&1 ||
            echo "warning: $host did not return to its default kernel (see $LOGS/$host.restore.log)"
    fi
}

pids=()
for h in "${hosts[@]}"; do
    run_host "$h" &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || true; done

ok=1
bad=()
echo
printf '%-16s %-27s %4s %4s %4s  %-11s %6s\n' target kernel pass fail skip leak time
for t in "${targets[@]}"; do
    status=$(sed -n 's/^status=\([^ ]*\).*/\1/p' "$LOGS/$t.result" 2>/dev/null)
    dur=$(sed -n 's/.* dur=//p' "$LOGS/$t.result" 2>/dev/null)
    pass=$(summary_field "$t" pass)
    if [ -n "$pass" ]; then
        fail=$(summary_field "$t" fail)
        leak=$(summary_field "$t" leak)
        printf '%-16s %-27s %4s %4s %4s  %-11s %6s\n' "$t" "$(summary_field "$t" kernel)" "$pass" "$fail" "$(summary_field "$t" skip)" "$leak" "$(fmt_dur "${dur:-0}")"
        if [ "$fail" != 0 ] || [ "$leak" != clean ]; then ok=0; bad+=("$t"); fi
    else
        [ "$status" != ran ] || status="no summary"
        printf '%-16s %-27s %4s %4s %4s  %-11s %6s\n' "$t" - - - - "${status:-not run}" "$(fmt_dur "${dur:-0}")"
        ok=0
        bad+=("$t")
    fi
done

for t in ${bad[@]+"${bad[@]}"}; do
    echo
    echo "--- $t ($LOGS/$t.log)"
    if [ -n "$(summary_field "$t" pass)" ]; then
        awk '/^(FAIL|LEAK)/ { p = 1; print; next } p && /^    \| / { print; next } { p = 0 }' "$LOGS/$t.log"
    else
        tail -n 20 "$LOGS/$t.log"
    fi
done
[ $ok = 1 ]
