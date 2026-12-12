#!/usr/bin/env bash
# Fsync cost per capture (phase 1, step 6). For each case a `hostgraph trace`
# session does N operations of one kind; the script reports, from meta.json
# stats, fsyncs per operation by kind (undo blob, undo/xx dir, undo dir,
# synced event, group commit) and the fsync milliseconds per operation, plus
# the session's wall time. Then the standalone microbenchmark of the same
# pattern, sequential vs concurrent (`hg-testhelper fsync-pattern`).
#
#   test/bench/capture-fsync.sh [N] [RUNS] [--fsync group|all]   (default: 200 3 group)
#
# Cases (each in a fresh transaction, so undo/ starts empty):
#   distinct   overwrite N existing files with distinct content
#   identical  overwrite N existing files with identical content (dedup)
#   distinct2  N more distinct files in the same session after a warm-up of
#              N distinct ones (undo/xx/ mostly exists already)
#   renames    create N new files and rename each to a new name
#
# The work dir is on the root filesystem, never tmpfs (fsync would be free).
# Not part of the e2e suite. Run on a test machine only, as root; it leaves
# nothing behind outside /var/lib/hostgraph-bench, which it removes.
set -euo pipefail
n=${1:-200}
runs=${2:-3}
policy=group
[ "${3:-}" = --fsync ] && policy=${4:?}
here=$(cd "$(dirname "$0")" && pwd)
HG=${HG_BIN:-$here/../../zig-out/bin/hostgraph}
H=${HG_HELPER:-$here/../../zig-out/bin/hg-testhelper}
[ "$(id -u)" = 0 ] || { echo "must run as root on a test machine" >&2; exit 2; }
# BENCH_DIR: the directory that holds the work dir (and so the state dir),
# e.g. a loop-mounted XFS or btrfs filesystem (default /var/lib).
work=${BENCH_DIR:-/var/lib}/hostgraph-bench
rm -rf "$work"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT
[ "$(findmnt -n -o FSTYPE -T "$work")" != tmpfs ] || { echo "$work is on tmpfs" >&2; exit 2; }
fs=$(findmnt -n -o FSTYPE -T "$work")
dev=$(findmnt -n -o SOURCE -T "$work")

echo "host: $(hostname)  kernel: $(uname -r)  $(. /etc/os-release && echo "$PRETTY_NAME")  cpus: $(nproc)"
echo "fs: $fs on $dev  N=$n  runs=$runs  --fsync $policy"

d=$work/files
prep() {  # prep CONTENT: N existing files (distinct unless CONTENT is "same")
    rm -rf "$d"; mkdir -p "$d"
    for i in $(seq "$n"); do
        if [ "$1" = same ]; then echo same > "$d/f$i"; else echo "orig $i $RANDOM$RANDOM" > "$d/f$i"; fi
    done
    sync
}
# What the session runs, per case (bash builtins: no exec per file).
body() {
    case $1 in
    distinct|identical) echo "for i in \$(seq $n); do echo x >> $d/f\$i; done" ;;
    distinct2) echo "for i in \$(seq $n); do echo x >> $d/w\$i; done; for i in \$(seq $n); do echo x >> $d/f\$i; done" ;;
    renames) echo "for i in \$(seq $n); do echo x > $d/n\$i; done; mv -t $d/r $d/n*" ;;
    esac
}
: > "$work/results"
for case in distinct identical distinct2 renames; do
    for r in $(seq "$runs"); do
        case $case in
        identical) prep same ;;
        renames) rm -rf "$d"; mkdir -p "$d/r"; sync ;;
        distinct2) prep distinct; for i in $(seq "$n"); do echo "warm $i $RANDOM" > "$d/w$i"; done; sync ;;
        *) prep distinct ;;
        esac
        t0=$(date +%s%N)
        "$HG" trace --state-dir "$work/state" --fsync "$policy" -- bash -c "$(body $case)" > "$work/run.log" 2>&1
        t1=$(date +%s%N)
        tx=$(ls -d "$work"/state/tx/* | LC_ALL=C sort | tail -n 1)
        python3 - "$tx/meta.json" "$case" "$n" "$(( (t1 - t0) / 1000000 ))" >> "$work/results" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))["stats"]
case, n, wall = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
# distinct2: only the second half counts; the warm-up half is subtracted
# using the `distinct` medians later, so record raw totals here.
keys = ["fsync_undo_blob", "fsync_undo_blob_dir", "fsync_undo_dir", "fsync_event", "fsync_group_commit"]
row = {"case": case, "n": n, "wall_ms": wall, "captured": s["captured_files"], "dedup": s["deduplicated_files"],
       "events": s["events"], "fsyncs": s["fsyncs"]}
for k in keys:
    row[k] = s[k]; row[k + "_ms"] = s[k + "_ns"] / 1e6
for k in [k for k in s if k.startswith("synced_") and not k.endswith("_ns")]:
    row[k] = s[k]
print(json.dumps(row))
PY
        rm -rf "$work/state"
    done
done

python3 - "$work/results" "$n" <<'PY'
import json, statistics, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
n = int(sys.argv[2])
kinds = ["fsync_undo_blob", "fsync_undo_blob_dir", "fsync_undo_dir", "fsync_event", "fsync_group_commit"]
short = {"fsync_undo_blob": "blob", "fsync_undo_blob_dir": "xx/", "fsync_undo_dir": "undo/", "fsync_event": "event", "fsync_group_commit": "group"}
def med(rs, k): return statistics.median(r[k] for r in rs)
by = {}
for r in rows: by.setdefault(r["case"], []).append(r)
print()
print("per operation (median of runs; ms are fsync time only):")
print(f"{'case':<10} " + " ".join(f"{short[k]:>6}" for k in kinds) + f" {'fsyncs':>7} {'fsync ms':>9} {'wall ms':>8}")
for case, rs in by.items():
    vals = {k: med(rs, k) for k in kinds}
    ms = sum(med(rs, k + "_ms") for k in kinds)
    wall = med(rs, "wall_ms"); fs = med(rs, "fsyncs")
    if case == "distinct2":  # subtract the warm-up half (= a `distinct` session)
        base = by["distinct"]
        vals = {k: vals[k] - med(base, k) for k in kinds}
        ms -= sum(med(base, k + "_ms") for k in kinds)
        wall -= med(base, "wall_ms"); fs -= med(base, "fsyncs")
    print(f"{case:<10} " + " ".join(f"{vals[k]/n:6.2f}" for k in kinds) + f" {fs/n:7.2f} {ms/n:9.3f} {wall/n:8.3f}")
print()
print("synced events by reason (median per session):")
for case, rs in by.items():
    rs0 = rs[0]
    print(f"  {case:<10} " + " ".join(f"{k[7:]}={med(rs, k):g}" for k in sorted(rs0) if k.startswith("synced_") and med(rs, k)))
PY

echo
echo "microbenchmark (hg-testhelper fsync-pattern, $((n * 5)) captures, 4 KiB blobs):"
for mode in event seq conc; do
    for r in $(seq "$runs"); do
        rm -rf "$work/micro"
        "$H" fsync-pattern "$work/micro" $((n * 5)) "$mode"
    done
done
