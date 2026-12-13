#!/usr/bin/env bash
# Risk-zone pre-copy cost (phase 2 step 14: measure, then propose). On a
# test machine, as root:
#
#     test/bench/risk-zone.sh [RUNS] [ROOT]      # default 5 runs of /etc
#
# Prints the size of ROOT, then per mode the median of RUNS runs (warm page
# cache; the first manifest also with a cold cache): the session start's
# manifest only, + one blob per distinct content (fsynced as written, by 16
# processes at once, one syncfs, or not at all, the manifest only), + one pax tar; and the session end's
# rewalk against the manifest. Writes only under /var/tmp/hg-risk-bench
# (the root filesystem, like a state dir); `drop_caches` is the only host
# change.
set -u
RUNS=${1:-5}
ROOT=${2:-/etc}
here=$(cd "$(dirname "$0")/../.." && pwd)
H=${HG_HELPER:-$here/zig-out/bin/hg-testhelper}
W=/var/tmp/hg-risk-bench
[ "$(stat -f -c %T /var/tmp)" = tmpfs ] && { echo "/var/tmp is tmpfs: meaningless"; exit 1; }
rm -rf "$W"; mkdir -p "$W"

echo "host $(hostname)  kernel $(uname -r)  fs $(stat -f -c %T /var/tmp)"
echo "$ROOT: $(find "$ROOT" -xdev | wc -l) entries, $(find "$ROOT" -xdev -type f | wc -l) files, $(du -sxb "$ROOT" | cut -f1) bytes (du), largest $(find "$ROOT" -xdev -type f -printf '%s %p\n' | sort -n | tail -n 1)"
echo "  files over 1 MiB: $(find "$ROOT" -xdev -type f -size +1M | wc -l), over 256 KiB: $(find "$ROOT" -xdev -type f -size +256k | wc -l); with xattrs: $(getfattr -R -h -m - --absolute-names "$ROOT" 2>/dev/null | grep -c '^# file:')"

run() { # run MODE -> prints ms
    local d=$W/$1-$2
    rm -rf "$d"; mkdir -p "$d"
    "$H" risk-bench "$1" "$ROOT" "$d" | tee -a "$W/log" | sed -n 's/.* ms=\([0-9]*\)$/\1/p'
}
median() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }

sync; echo 3 > /proc/sys/vm/drop_caches
echo "manifest, cold cache: $(run manifest cold) ms"
for mode in manifest blobs-seq blobs-conc blobs-syncfs blobs-nosync tar; do
    t=$(for i in $(seq "$RUNS"); do run $mode $i; done | median)
    echo "$mode: $t ms (median of $RUNS)  $(grep "risk-bench ${mode/-/_}:" "$W/log" | tail -n 1 | cut -d' ' -f3-8)"
done
# Session end: rewalk against a manifest, nothing changed.
rm -rf "$W/end"; mkdir -p "$W/end"; "$H" risk-bench manifest "$ROOT" "$W/end" > /dev/null
t=$(for i in $(seq "$RUNS"); do "$H" risk-bench rescan "$ROOT" "$W/end" | sed -n 's/.* ms=\([0-9]*\)$/\1/p'; done | median)
echo "rescan (session end, nothing changed): $t ms (median of $RUNS)"
# The tar is readable without Hostgraph.
n=$(tar --xattrs -tf "$W/tar-1/etc.tar" 2>/dev/null | wc -l)
echo "tar --xattrs -tf: $n entries; size $(stat -c %s "$W/tar-1/etc.tar") bytes"
du -sb "$W/blobs-seq-1/undo" | awk '{print "blob store: " $1 " bytes"}'
rm -rf "$W"
