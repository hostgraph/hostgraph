# rollback.sh of a crashed session that changed a package, while dpkg's
# database is locked by something outside the session: refused (exit 2)
# before what the session left running is stopped (the binary's order,
# docs/rollback.md -> What the session left running). The lock released:
# it stops them and rolls back.
source "$E2E/lib.sh"
setup rb-stop-dpkg
pkg_setup
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null; echo done > $S/ready; sleep 600" > "$S/trace.out" 2>&1 &
sup=$!
i=0; until [ -e "$S/ready" ]; do i=$((i + 1)); [ $i -lt 300 ] || { cat "$S/trace.out"; die "the session did not get ready"; }; sleep 0.1; done
sleep 1; kill -9 $sup; wait $sup 2> /dev/null || true
TX=$(hg_newtx)
CG=/sys/fs/cgroup/hostgraph/$TX/cgroup.procs
rb "$TX" --script > /dev/null
python3 -c '
import fcntl, sys, time
f = open("/var/lib/dpkg/lock", "a"); fcntl.lockf(f, fcntl.LOCK_EX)
open(sys.argv[1], "w").close(); time.sleep(600)' "$S/locked" &
lk=$!
i=0; until [ -e "$S/locked" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "no lock"; sleep 0.1; done
before=$(cat "$CG"); [ -n "$before" ] || die "nothing left running"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/busy.out" 2>&1 || rc=$?
kill $lk; wait $lk 2> /dev/null || true
cat "$S/busy.out"
[ $rc = 2 ] && grep -q "dpkg or apt is running (/var/lib/dpkg/lock is locked); .*nothing was stopped or changed" "$S/busy.out" || die "with the lock held: exit $rc"
[ "$(cat "$CG")" = "$before" ] || die "the session's processes were stopped by a refused run"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/run.out" 2>&1 || rc=$?
cat "$S/run.out"
[ $rc = 0 ] || die "with the lock released: exit $rc"
! dpkg-query -W hostgraph-testpkg 2> /dev/null | grep -q . || die "the package is still known"
echo "dpkg running outside the session: refused before anything was stopped; then rolled back"

# On btrfs /proc/locks names another device than stat does: the lock's
# holder is found by the inode number, and it is a process of the session,
# which is stopped, not refused. dpkg's database is a copy on a btrfs
# image, in a mount namespace of its own.
command -v mkfs.btrfs > /dev/null || { echo "btrfs: not run, no mkfs.btrfs"; exit 0; }
modprobe btrfs 2> /dev/null || true
grep -qw btrfs /proc/filesystems || { echo "btrfs: not run, no btrfs in this kernel"; exit 0; }
truncate -s 512M "$S/img"; mkfs.btrfs -q "$S/img"; mkdir "$S/mnt"
unshare -m sh -c "mount -o loop $S/img $S/mnt && cp -a /var/lib/dpkg/. $S/mnt && mount --bind $S/mnt /var/lib/dpkg && touch $S/mounted && exec sleep 895" &
hold=$!
# If the rollback did not run: the package goes by the database that knows
# it, in that namespace, before the namespace does.
btrfs_cleanup() {
    pkill -f "^python3 $S/lock.py$"; sleep 0.3
    ! nsenter -t $hold -m dpkg-query -W hostgraph-testpkg 2> /dev/null | grep -q . || nsenter -t $hold -m dpkg --purge hostgraph-testpkg
    kill $hold; rmdir /sys/fs/cgroup/hostgraph/* 2> /dev/null
}
CLEANUP_HOOK="btrfs_cleanup > /dev/null 2>&1; $CLEANUP_HOOK"
i=0; until [ -e "$S/mounted" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "btrfs: not mounted"; sleep 0.1; done
[ "$(nsenter -t $hold -m stat -f -c %T /var/lib/dpkg)" = btrfs ] || die "btrfs: not on btrfs"
rm -f "$S/ready"
cat > "$S/lock.py" <<PY
import fcntl, time
f = open("/var/lib/dpkg/lock", "a"); fcntl.lockf(f, fcntl.LOCK_EX)
open("$S/ready", "w").close(); time.sleep(600)
PY
nsenter -t $hold -m "$HG_BIN" trace --state-dir "$STATE" -- sh -c "dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null; python3 $S/lock.py" > "$S/trace2.out" 2>&1 &
sup=$!
i=0; until [ -e "$S/ready" ]; do i=$((i + 1)); [ $i -lt 300 ] || { cat "$S/trace2.out"; die "btrfs: the session did not get ready"; }; sleep 0.1; done
sleep 1; kill -9 $sup; wait $sup 2> /dev/null || true
TX=$(hg_newtx)
nsenter -t $hold -m "$HG_BIN" rollback --state-dir "$STATE" "$TX" --script > /dev/null
rc=0; nsenter -t $hold -m sh "$STATE/tx/$TX/rollback.sh" > "$S/btrfs.out" 2>&1 || rc=$?
cat "$S/btrfs.out"
[ $rc = 0 ] || die "btrfs: the session's own process holds dpkg's lock: exit $rc, want 0"
! nsenter -t $hold -m dpkg-query -W hostgraph-testpkg 2> /dev/null | grep -q . || die "btrfs: the package is still known"
echo "btrfs: the lock's holder is the session's: stopped, rolled back"
