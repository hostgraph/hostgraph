#!/usr/bin/env bash
# A loop-mounted XFS or btrfs filesystem for the benchmarks' state dir
# (BENCH_DIR=/mnt/hg-bench-<fs>). The image file lives on the root
# filesystem (ext4 on the test machines), so its fsyncs go through the loop
# device to that filesystem: numbers compare filesystems' journaling, not
# disks. Test machines only, as root.
#
#   test/bench/loopfs.sh up xfs|btrfs [SIZE]   (default 8G; prints the mount point)
#   test/bench/loopfs.sh down xfs|btrfs
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "must run as root on a test machine" >&2; exit 2; }
cmd=${1:?up|down} fs=${2:?xfs|btrfs} size=${3:-8G}
case $fs in xfs|btrfs) ;; *) echo "unknown filesystem $fs" >&2; exit 2 ;; esac
img=/var/tmp/hg-bench-$fs.img
mnt=/mnt/hg-bench-$fs
case $cmd in
    up)
        if mountpoint -q "$mnt"; then umount "$mnt"; fi
        rm -f "$img"
        truncate -s "$size" "$img"
        "mkfs.$fs" -q -f "$img" > /dev/null
        mkdir -p "$mnt"
        mount -o loop "$img" "$mnt"
        echo "$mnt"
        ;;
    down)
        if mountpoint -q "$mnt"; then umount "$mnt"; fi
        rm -f "$img"
        rmdir "$mnt" 2>/dev/null || true
        ;;
    *) echo "usage: loopfs.sh up|down xfs|btrfs [SIZE]" >&2; exit 2 ;;
esac
