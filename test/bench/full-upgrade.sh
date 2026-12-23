#!/usr/bin/env bash
# A real `apt-get full-upgrade` in sessions of one or more binaries, in a
# chroot copy of this machine's own system: its packages, its dpkg, its
# maintainer scripts, but no service of the host restarted and no boot
# loader touched, and the same upgrade again for every run. Prints per run
# the time, the counts, and from the reply to a create until its object was
# found (meta.json stats identity_found_*: what a replacement would have to
# beat).
#
#   test/bench/full-upgrade.sh RUNS NAME=HOSTGRAPH...
#   KEEP=1: the last session and its tree stay in /var/lib/hgt-up (a
#   rollback's hash pass cold after a reboot is measured on it); without
#   it, or with RUNS 0, everything is removed.
#   HALF=N: the supervisor is killed at N events (a session that crashed
#   in the middle of the upgrade).
#
# Test machines only, as root. Needs twice the system's size on /.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "must run as root on a test machine" >&2; exit 2; }
runs=${1:?runs}; shift
D=/var/lib/hgt-up B=/var/lib/hgt-up/base W=/var/lib/hgt-up/work
down() { local m; for m in "$B" "$W"; do umount "$m/dev/pts" "$m/dev" "$m/proc" 2> /dev/null || true; done; }
drop() { down; ! grep -q " $D/" /proc/mounts || { echo "still mounted beneath $D" >&2; exit 1; }; if mountpoint -q /var/lib/hgt-up; then rm -rf --one-file-system /var/lib/hgt-up/*; else rm -rf --one-file-system /var/lib/hgt-up; fi; }
up() { # TREE
    mount -t proc proc "$1/proc"
    mount -t tmpfs -o mode=755,size=1m dev "$1/dev"
    local n; for n in "null 1 3" "zero 1 5" "full 1 7" "random 1 8" "urandom 1 9" "tty 5 0"; do set -- "$1" $n; mknod -m 666 "$1/dev/$2" c "$3" "$4"; done
    ln -s /proc/self/fd "$1/dev/fd"; mkdir "$1/dev/pts" "$1/dev/shm"; mount -t devpts -o newinstance,ptmxmode=666 devpts "$1/dev/pts"; ln -s pts/ptmx "$1/dev/ptmx"
}
trap down EXIT
[ "$runs" != 0 ] || { drop; exit 0; }
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
if [ ! -e "$D/ready" ]; then
    drop; mkdir -p "$B" "$W"
    rsync -aHAXS --one-file-system --exclude=/var/lib/hgt-up --exclude=/var/lib/hgt-img --exclude='/srv/*' --exclude='/home/*' --exclude='/var/tmp/*' --exclude='/root/*' --exclude='/var/lib/hostgraph*' --exclude='/var/cache/apt/archives/*.deb' --exclude='/swap*' / "$B/"
    rsync -aHAX /boot/ "$B/boot/" --one-file-system
    rm -f "$B/etc/resolv.conf"; cp -L /etc/resolv.conf "$B/etc/resolv.conf"
    printf '#!/bin/sh\nexit 101\n' > "$B/usr/sbin/policy-rc.d"; chmod 755 "$B/usr/sbin/policy-rc.d"
    up "$B"
    for f in /usr/sbin/update-grub /usr/sbin/grub-install /usr/sbin/grub-probe /usr/sbin/grub-mkconfig /usr/lib/grub/grub-multi-install; do
        [ -e "$B$f" ] || continue
        chroot "$B" dpkg-divert --quiet --local --rename --add "$f"; ln -s /bin/true "$B$f"
    done
    { chroot "$B" apt-get -qq update && chroot "$B" apt-get -y -qq -d full-upgrade; } > "$D/download.log" 2>&1 || { tail -n 5 "$D/download.log"; exit 1; }
    down; touch "$D/ready"
fi
echo "$(uname -r), $(ls "$B/var/cache/apt/archives" | grep -c '\.deb$') packages"
for r in $(seq "$runs"); do for x in "$@"; do
    rsync -aHAXS --delete "$B/" "$W/"
    rm -rf /var/lib/hgt-up/state; up "$W"; sync; echo 3 > /proc/sys/vm/drop_caches
    t0=$(date +%s%N)
    "${x#*=}" trace --state-dir "$D/state" -- chroot "$W" apt-get -y -qq --no-download -o Dpkg::Options::=--force-confold full-upgrade > "$D/run.log" 2>&1 &
    sup=$!
    if [ -n "${HALF:-}" ]; then
        while kill -0 $sup 2> /dev/null && [ "$(cat "$D"/state/tx/*/events.jsonl 2> /dev/null | wc -l)" -lt "$HALF" ]; do sleep 1; done
        kill -9 $sup; wait $sup || true; sleep 3; echo "killed at $(cat "$D"/state/tx/*/events.jsonl | wc -l) events"; down; continue
    fi
    wait $sup || { tail -n 30 "$D/run.log"; exit 1; }
    t1=$(date +%s%N); down
    python3 - "${x%%=*}" $(((t1 - t0) / 1000000)) "$D"/state/tx/*/meta.json <<'PY'
import json, sys
s = json.load(open(sys.argv[3]))["stats"]
f = [s.get(f"identity_found_{k}_us") for k in ("p50", "p99", "max")]
print(f"{sys.argv[1]:8} {int(sys.argv[2])/1000:7.1f} s  notifications {s['notifications']}  events {s['events']}  tracked {s['created_tracked']}"
      f"  untracked {s['created_untracked']}  fsyncs {s['fsyncs']}  handling {s['handle_ns']/1e9:.1f} s  found p50/p99/max {f} us", flush=True)
PY
done; done
[ -n "${KEEP:-}" ] || drop
