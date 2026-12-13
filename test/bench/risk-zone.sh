#!/usr/bin/env bash
# Risk-zone pre-copy cost (phase 2 step 14: measure, then propose). On a
# test machine, as root:
#
#     test/bench/risk-zone.sh [RUNS] [ROOT]      # default 5 runs of /etc
#     WITH_PKG=apache2 test/bench/risk-zone.sh   # the same with PKG installed
#
# WITH_PKG installs the package inside `hostgraph trace` first (a larger
# /etc) and takes it away again with `hostgraph rollback` at the end:
# exact (packages, /etc, units), and Hostgraph tests itself.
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
HG=${HG_BIN:-$here/zig-out/bin/hostgraph}
PKG=${WITH_PKG:-}
if [ -n "$PKG" ]; then
    dpkg-query -W -f '${db:Status-Abbrev}' "$PKG" 2>/dev/null | grep -q '^ii' && { echo "$PKG is already installed"; exit 2; }
    pkgset() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' | LC_ALL=C sort; }
    pkgset > "$W/pkgs-before"
    DEBIAN_FRONTEND=noninteractive "$HG" trace --state-dir "$W/state" -- apt-get install -y -qq "$PKG" > "$W/install.log" 2>&1 ||
        { cat "$W/install.log"; echo "install of $PKG failed"; exit 1; }
    PKG_TX=$(basename "$(ls -d "$W"/state/tx/* | LC_ALL=C sort | tail -n 1)")
    # Taken away on any exit, and the package set must be as before.
    undo_pkg() {
        local rc=0
        "$HG" rollback --state-dir "$W/state" "$PKG_TX" > "$W/rollback.log" 2>&1 || rc=$?
        [ $rc = 0 ] || [ $rc = 4 ] || { cat "$W/rollback.log"; echo "rollback of the $PKG install: exit $rc"; }
        pkgset | diff -q - "$W/pkgs-before" > /dev/null || echo "rollback did not restore the package set"
        rm -rf "$W"
    }
    trap undo_pkg EXIT
fi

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
[ -n "$PKG" ] || rm -rf "$W"
