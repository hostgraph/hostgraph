# As rb-full-disk (docs/rollback.md -> The reserve), where the room that is
# given back is wanted by others, too:
#   writer   another program keeps filling the disk while the rollback runs
#            (ext4, xfs; btrfs: what happens is printed, not judged)
#   quota    a project quota on xfs instead of a full disk
# By hand, unattended, rollback.sh.
source "$E2E/lib.sh"
setup rb-full-disk-writer
for x in mkfs.ext4 mkfs.xfs mkfs.btrfs xfs_quota; do command -v $x > /dev/null || skip "no $x"; done
source "$E2E/fulldisk.sh"
# (A module this scenario loaded goes again: xfs brings its own sysctl keys.)
if ! grep -q '^xfs ' /proc/modules; then
    unload() { down; for _ in 1 2 3 4 5; do ! grep -q '^xfs ' /proc/modules || modprobe -r xfs 2> /dev/null || sleep 1; done; }
    CLEANUP_HOOK=unload
fi
for fs in ext4 xfs btrfs; do
    for how in hand unattended sh; do
        n=1500; [ $how != sh ] || n=100 # rollback.sh takes some 40 ms a file
        up $fs 400
        : > "$M/other" # (now: a full xfs makes no new file)
        session "writer, $fs, $how" "$CH; $(many $n)"
        fill
        # (One process, so that it is gone when it is killed.)
        python3 -c '
import os, sys
f = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND)
while True:
    try: os.write(f, bytes(4096))
    except OSError: pass' "$M/other" & WPID=$!
        sleep 0.2; kill -0 $WPID || die "writer, $fs, $how: the program that fills the disk is gone"
        roll $how
        if [ $fs = btrfs ]; then
            echo "writer, btrfs, $how (not judged): exit $rc, $(state | diff "$S/before" - | grep -c '^[<>]') differences"
        else
            back "writer, $fs, $how"
            echo "writer, $fs, $how: exit $rc, reserve left $(($(stat -c %s "$STATE/reserve" 2> /dev/null || echo 0) >> 20)) MiB"
        fi
    done
done

for how in hand unattended sh; do
    n=1500; [ $how != sh ] || n=100
    up xfs 400 prjquota
    xfs_quota -x -c "project -s -p $R 42" -c "limit -p bhard=100m 42" "$M" > /dev/null
    session "quota, $how" "$CH; cat /dev/zero > $R/fill1; $(many $n)"
    grep -h "No space\|quota" "$S/session.out" | head -n 1
    [ $rc = 0 ] || bad "quota, $how: a change was refused (exit $rc)"
    in_log "quota, $how" $n
    roll $how; back "quota, $how"
    echo "quota, $how: exit $rc"
done

[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-full-disk-writer ok"
