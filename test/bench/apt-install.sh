#!/usr/bin/env bash
# Overhead benchmark: wall time of `apt-get install PKG` without and with the
# supervisor (`hostgraph trace`, once per --fsync policy: group, all), plus what the
# supervisor did (notifications, events, files copied, bytes copied, fsyncs,
# time spent handling notifications), and why events were synced
# (sync-reasons.py: originals, removals/renames of pre-session objects, of
# objects created in the session).
#
# The state dir is on the root filesystem (like /var/lib/hostgraph), never on
# tmpfs: on tmpfs fsync is free and the numbers would be meaningless.
#
#   test/bench/apt-install.sh [PKG] [RUNS]      (default: apache2 5)
#
# Not part of the e2e suite: it changes the host (apt cache, logs, users or
# groups some packages create). Run on a test machine only, as root.
# Packages are downloaded first, so the timing excludes the network. One
# unmeasured warm-up install, then plain and traced runs alternate; each run
# is followed by a purge (with autoremove), which must restore the package set.
set -euo pipefail
pkg=${1:-apache2}
runs=${2:-5}
here=$(cd "$(dirname "$0")" && pwd)
HG=${HG_BIN:-$here/../../zig-out/bin/hostgraph}
[ "$(id -u)" = 0 ] || { echo "must run as root on a test machine" >&2; exit 2; }
export DEBIAN_FRONTEND=noninteractive
# BENCH_DIR: the directory that holds the work dir (and so the state dir),
# e.g. a loop-mounted XFS or btrfs filesystem (default /var/lib).
work=${BENCH_DIR:-/var/lib}/hostgraph-bench
rm -rf "$work"
mkdir -p "$work"
[ "$(findmnt -n -o FSTYPE -T "$work")" != tmpfs ] || { echo "$work is on tmpfs" >&2; exit 2; }

pkgset() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' | LC_ALL=C sort; }
pkgset > "$work/pkgs-before"
if grep -q "^ii  $pkg\$" "$work/pkgs-before"; then echo "$pkg is already installed" >&2; exit 2; fi

apt-get install -y -qq --download-only "$pkg" > /dev/null

install_cmd=(apt-get install -y -qq --no-download "$pkg")
purge() {
    apt-get purge -y -qq --autoremove "$pkg" > "$work/purge.log" 2>&1
    pkgset | diff -q - "$work/pkgs-before" > /dev/null || { echo "purge did not restore the package set" >&2; exit 1; }
}
now() { date +%s.%N; }

"${install_cmd[@]}" > /dev/null 2>&1
nfiles=$(dpkg-query -W -f '${Package}\n' | LC_ALL=C sort | comm -13 <(awk '{print $2}' "$work/pkgs-before") - | xargs dpkg -L 2>/dev/null | wc -l)
purge

echo "host: $(hostname)  kernel: $(uname -r)  $(. /etc/os-release && echo "$PRETTY_NAME")  cpus: $(nproc)"
echo "package: $pkg ($(apt-get -s install "$pkg" | grep -c '^Inst') packages, $nfiles paths)  runs: $runs"
printf '%-4s %-11s %8s  %s\n' run mode wall_s "notif events captured dedup bytes_copied fsyncs group_commits uncaptured handle_ms max_handle_ms"
: > "$work/results"
for i in $(seq "$runs"); do
    for mode in plain group all; do
        t0=$(now)
        if [ "$mode" = plain ]; then
            "${install_cmd[@]}" > "$work/run.log" 2>&1
        else
            "$HG" trace --state-dir "$work/state" --fsync "$mode" -- "${install_cmd[@]}" > "$work/run.log" 2>&1
        fi
        t1=$(now)
        wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.2f", b-a}')
        stats=""
        if [ "$mode" != plain ]; then
            tx=$(ls -d "$work"/state/tx/* | LC_ALL=C sort | tail -n 1)
            stats=$(python3 -c '
import json, sys
s = json.load(open(sys.argv[1] + "/meta.json"))["stats"]
print(s["notifications"], s["events"], s["captured_files"], s["deduplicated_files"], s["bytes_copied"], s["fsyncs"], s["group_commits"], s["uncaptured"], round(s["handle_ns"]/1e6), round(s["max_handle_ns"]/1e6, 1))
' "$tx")
            reasons=$(python3 "$here/sync-reasons.py" "$tx")
            p2=$(python3 -c '
import collections, json, os, sys
d = sys.argv[1]
s = json.load(open(d + "/meta.json"))["stats"]
ops = collections.Counter(json.loads(l)["op"] for l in open(d + "/events.jsonl"))
print("utimes=%d setattr=%d identity=%d final=%d final_ms=%.0f final_mb_hashed=%.1f log_kb=%d record_only=%d record_only_mb=%.1f final_record_only=%d" % (
    ops["utimes"], ops["setattr"], s["identity_events"], s["final_events"], s["final_ns"] / 1e6,
    s["final_bytes_hashed"] / 1e6, os.path.getsize(d + "/events.jsonl") // 1024,
    s.get("record_only", 0), s.get("record_only_bytes", 0) / 1e6, s.get("final_record_only", 0)))
' "$tx")
            rm -rf "$work/state"
        fi
        printf '%-4s %-11s %8s  %s\n' "$i" "$mode" "$wall" "$stats"
        [ "$mode" = plain ] || printf '%-4s %-11s %8s  synced: %s\n' "" "" "" "$reasons"
        [ "$mode" = plain ] || printf '%-4s %-11s %8s  phase 2: %s\n' "" "" "" "$p2"
        echo "$mode $wall $stats" >> "$work/results"
        purge
    done
done

python3 - "$work/results" <<'PY'
import statistics, sys
rows = [l.split() for l in open(sys.argv[1])]
mp = statistics.median(float(r[1]) for r in rows if r[0] == 'plain')
print(f"median wall: plain {mp:.2f}s")
names = "notifications events captured_files deduplicated bytes_copied fsyncs group_commits uncaptured handle_ms max_handle_ms".split()
for mode in ('group', 'all'):
    mt = statistics.median(float(r[1]) for r in rows if r[0] == mode)
    t = [list(map(float, r[2:])) for r in rows if r[0] == mode]
    print(f"--fsync {mode}: median wall {mt:.2f}s  overhead {mt - mp:+.2f}s ({(mt / mp - 1) * 100:+.0f}%)")
    print("  median: " + "  ".join(f"{n}={statistics.median(c[i] for c in t):g}" for i, n in enumerate(names)))
PY
