#!/usr/bin/env bash
# The rollback of a real `apt full-upgrade` whose supervisor was killed (no
# `final` events: every object is judged), cold, again and again from the
# same state: the session is made by full-upgrade.sh on a filesystem in a
# loop image, and every run gets a fresh device-mapper snapshot of it.
#
#   rollback-large.sh make NAME HOSTGRAPH [HALF]   the image (HALF: killed at
#                                       that many events)
#   rollback-large.sh run NAME HOSTGRAPH [ARGS...] one cold rollback; prints
#                                       the pass, the first change, the whole
#                                       time, the peak of its memory
#     MEM=512M: under MemoryMax, no swap; CPUS=1: on one CPU;
#     SH=1: by rollback.sh instead (written first, not measured)
#   rollback-large.sh umount|remove [NAME]
#
# Test machines only, as root. An image needs 10 to 15 GB on /.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "must run as root on a test machine" >&2; exit 2; }
M=/var/lib/hgt-up I=/var/lib/hgt-img HERE=$(cd "$(dirname "$0")" && pwd)
down() {
    local m; for m in $M/base $M/work; do umount "$m/dev/pts" "$m/dev" "$m/proc" 2> /dev/null || true; done
    ! mountpoint -q $M || umount $M
    [ ! -e /dev/mapper/hgt-large ] || dmsetup remove --retry hgt-large
    for l in $(losetup -nO NAME,BACK-FILE | awk -v i="$I/" 'index($2, i) == 1 { print $1 }'); do losetup -d "$l"; done
}
case ${1:?make, run, umount or remove} in
make)
    mkdir -p $I; rmdir $M 2> /dev/null || true; [ ! -e $M ] || mountpoint -q $M || { echo "$M exists" >&2; exit 1; }
    down; truncate -s 24G "$I/$2.img"; mkfs.ext4 -q -F "$I/$2.img"
    mkdir -p $M; mount "$(losetup -f --show --direct-io=on "$I/$2.img")" $M
    HALF=${4:-} KEEP=1 bash "$HERE/full-upgrade.sh" 1 "$2=$3"
    cd $M/state/tx; T=$(ls); echo "$T" > $M/tx
    python3 - "$T" <<'PY'
import json, os, sys
t = sys.argv[1]
m = json.load(open(t + '/meta.json'))
m['status'] = 'running'
for k in ('end', 'exit_code', 'end_reason'): m[k] = None
json.dump(m, open(t + '/meta.json', 'w'))
n = 0
with open(t + '/events.jsonl') as f, open(t + '/e', 'w') as o:
    for l in f:
        if '"op":"final"' not in l and '"op":"netstate"' not in l:
            o.write(l); n += 1
os.replace(t + '/e', t + '/events.jsonl')
for f in ('systemd-after.txt', 'sysctl-after.txt', 'net/after.txt', 'end_state', 'rollback.sh'):
    if os.path.exists(t + '/' + f): os.unlink(t + '/' + f)
print(n, 'events')
PY
    cd /; rm -rf --one-file-system $M/base; sync; fstrim $M; down; du -h "$I/$2.img" ;;
run)
    n=$2 H=$3; shift 3; down
    rm -f $I/cow; truncate -s 20G $I/cow
    a=$(losetup -f --show --direct-io=on -r "$I/$n.img") b=$(losetup -f --show --direct-io=on $I/cow)
    dmsetup create hgt-large --table "0 $(blockdev --getsz "$a") snapshot $a $b N 16"
    mkdir -p $M; mount /dev/mapper/hgt-large $M; T=$(cat $M/tx) st=$M/state
    [ -z "${SH:-}" ] || "$H" rollback --state-dir $st "$T" --script > /dev/null
    sync; echo 3 > /proc/sys/vm/drop_caches
    p=(-p MemoryAccounting=yes); [ -z "${MEM:-}" ] || p+=(-p MemoryMax="$MEM" -p MemorySwapMax=0); [ -z "${CPUS:-}" ] || p+=(-p AllowedCPUs=0)
    if [ -n "${SH:-}" ]; then c=(sh "$st/tx/$T/rollback.sh" "$@"); else c=("$H" rollback --state-dir $st "$T" --no-units "$@"); fi
    rm -f /run/hgt-large.*; systemctl reset-failed hgt-large 2> /dev/null || true
    systemd-run -q --unit=hgt-large --wait -p LimitCORE=0 "${p[@]}" -p StandardOutput=file:/run/hgt-large.out -p StandardError=file:/run/hgt-large.err \
        python3 -c '
import os, resource, subprocess, sys, time
t = time.time(); r = subprocess.call(sys.argv[1:]); u = resource.getrusage(resource.RUSAGE_CHILDREN)
open("/run/hgt-large.res", "w").write(f"{r} {t} {time.time()} {u.ru_maxrss >> 10} {u.ru_utime + u.ru_stime:.1f}")' "${c[@]}" || echo "unit failed (killed?)"
    python3 - "$T" "$st" "$n $(uname -r) ${MEM:-} ${CPUS:+cpus=$CPUS} ${SH:+rollback.sh} $*" <<'PY'
import json, os, sys, glob, datetime
tx, st, name = sys.argv[1:]
try: rc, t0, t1, rss, cpu = open('/run/hgt-large.res').read().split()
except OSError: print(name, 'KILLED'); sys.exit()
t0 = float(t0); out = f'{name}: exit {rc}, {float(t1) - t0:.1f} s, cpu {cpu} s, peak rss {rss} MB'
for d in glob.glob(st + '/tx/*'):
    m = json.load(open(d + '/meta.json'))
    if m.get('kind') != 'rollback': continue
    out += f", judged {m.get('end_state')}"
    for l in open(d + '/events.jsonl'):
        e = json.loads(l)
        if e['op'] not in ('exec', 'rb_done', 'rb_skipped', 'identity', 'final', 'external'):
            t = datetime.datetime.fromisoformat(e['ts'].replace('Z', '+00:00')).timestamp()
            out += f", first change after {t - t0:.1f} s"; break
print(out)
PY
    grep -h "^TIMING" /run/hgt-large.err | tr '\n' ' ' || true; tail -n 2 /run/hgt-large.out | cut -c1-200; tail -n 2 /run/hgt-large.err | cut -c1-200 ;;
umount) down ;;
remove) down; rm -rf --one-file-system $I; rmdir $M ;;
esac
