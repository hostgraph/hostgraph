# The machine is reset right after a session (phase 3 step 12a;
# docs/rollback.md -> On disk before it is recorded): files written without
# fsync are empty after the boot (ext4's delayed allocation), and must not be
# recorded as what the session left. No reset here: an ext4 image on a loop
# device (commit=300), with the state directory and dpkg's database on it, is
# copied while it is mounted; the copy is what the disk would have. Mounted
# (its journal replayed), with another boot id, it is rolled back.
#   f   the copy taken right after the session ended
#   r   taken while the session's command still runs
#   k   the supervisor killed, a rollback stopped by a conflict (exit 3) has
#       written end_state, by the binary and by rollback.sh; then the copy
#   e   the session's filesystem fails its sync: the end is not recorded, the
#       session says so, and it is judged as a crashed one
#   s   its sync hangs: an unattended rollback kills the supervisor after
#       30 s, waits (exit 5) and, once the disk answers, goes on
#   n   nothing changed: no syncfs; a file in /sys that can only be written
#       has nothing to sync: the end is recorded
#   d   the machine crashes late in a rollback, after the directory times; the
#       tmpfs the session wrote to is a new one after the boot, as /tmp is:
#       not the session's directory any more, and no exception (exit 0)
# f and r by hand, --unattended boot and rollback.sh: exit 0, all is back.
source "$E2E/lib.sh"
setup rb-reset
python3 "$E2E/laterboot.py" 1 - true || skip "no time namespaces in this kernel"
# The image is /var/lib there: dpkg's database, the tree and the state directory.
T=/var/lib/hgt-reset ST=/var/lib/hgt-state
BAD=0
bad() { echo "BAD: $*"; BAD=$((BAD + 1)); }
CLEANUP_HOOK='fsfreeze -u "$S/so" 2>/dev/null; pkill -f "^sleep 886$"; sleep 0.3; for d in tmp si so small/m small; do umount "$S/$d" 2>/dev/null; done'
echo 11111111-2222-3333-4444-555555555555 > "$S/boot_id"

# IMG CMD...: in a mount namespace with the image as /var/lib.
cat > "$S/on" <<X
#!/bin/sh
set -e
mount --make-rprivate /
mount -o loop,commit=300 "\$1" /var/lib
shift
exec "\$@"
X
on() { unshare -m sh "$S/on" "$@"; }
later() { python3 "$E2E/laterboot.py" $(($(cut -d. -f1 /proc/uptime) - 1)) "$S/boot_id" sh "$S/on" "$@"; }
cat > "$S/what" <<X # what must be as before the session
    cd /var/lib && find hgt-reset -printf '%p %y %m %s %T@\n' | LC_ALL=C sort && find hgt-reset -type f -exec sha256sum {} + | LC_ALL=C sort
     grep -v '^$' dpkg/status | sha256sum; ls dpkg/info | sha256sum
X

# A package with a file of its own and one its postinst writes.
D=$S/deb; mkdir -p "$D/DEBIAN" "$D$T/pkg"
printf 'Package: hostgraph-testreset\nVersion: 1.0\nArchitecture: all\nMaintainer: none\nDescription: test\n' > "$D/DEBIAN/control"
printf '#!/bin/sh\necho generated > %s/pkg/generated\n' "$T" > "$D/DEBIAN/postinst"
chmod 755 "$D/DEBIAN/postinst"; echo packaged > "$D$T/pkg/packaged"
dpkg-deb --root-owner-group --build "$D" "$S/reset.deb" > /dev/null

truncate -s 500M "$S/start.img"; mkfs.ext4 -q "$S/start.img"
mkdir "$S/m"; mount -o loop "$S/start.img" "$S/m"
cp -a /var/lib/dpkg "$S/m/dpkg"; umount "$S/m"
on "$S/start.img" sh -ec "mkdir $T $ST; cd $T; echo A > over; echo B > sed; echo C > gone
    touch -d '2024-01-02 03:04:05' over .; sh $S/what > $S/before"

cat > "$S/session.sh" <<X
set -e
cd $T
echo changed > over; sed -i s/B/changed/ sed; rm gone
echo new > new; mkdir dir; for i in 1 2 3 4 5; do echo "file \$i" > dir/\$i; done
dpkg -i "$S/reset.deb" > /dev/null
X
# session IMG [TAIL]: it runs on IMG until a `sleep 886`, of its own (TAIL) or
# of the machine, which then stays up. TX; vm CMD...: there.
session() {
    on "$1" sh -c "\"$HG_BIN\" trace --state-dir $ST -- sh -ec '. $S/session.sh; ${2:-:}' 2>&1 | cat > $S/trace.out; exec sleep 886" &
    VM=$!
    for _ in $(seq 300); do P=$(pgrep -f '^sleep 886$') && break; sleep 0.1; done
    [ -n "$P" ] || { cat "$S/trace.out"; die "the session did not come to its point"; }
    TX=$(vm ls "$ST/tx")
}
vm() { nsenter -t "$P" -m "$@"; }
# reset IMG COPY: what is on the disk now is what the next boot finds.
reset() { cp --sparse=always "$1" "$2"; while kill -0 $VM 2> /dev/null; do pkill -9 -f '^sleep 886$' || true; sleep 0.1; done; wait $VM 2> /dev/null || true; }
# back NAME IMG TX ARGS...: rolled back from a copy of IMG, exit 0, all as before.
back() {
    local n=$1 img=$2 tx=$3 rc=0; shift 3
    cp --sparse=always "$img" "$S/c.img"
    later "$S/c.img" bash -c 'tx=$1; shift; rc=0
        if [ "$1" = sh ]; then
            [ -e "$ST/tx/$tx/rollback.sh" ] || "$HG_BIN" rollback --state-dir "$ST" "$tx" --script > /dev/null
            sh "$ST/tx/$tx/rollback.sh" || rc=$?
        else "$HG_BIN" rollback --state-dir "$ST" "$tx" "$@" || rc=$?; fi
        sh "$S/what" > "$S/after"; exit $rc' - "$tx" "$@" > "$S/o" 2>&1 || rc=$?
    [ $rc = 0 ] || { bad "$n: exit $rc"; sed 's/^/    /' "$S/o"; }
    diff "$S/before" "$S/after" > "$S/d" || { bad "$n: not as before the session"; sed 's/^/    /' "$S/d"; }
}
export HG_BIN S ST

echo "== f"
cp --sparse=always "$S/start.img" "$S/a.img"
session "$S/a.img"; reset "$S/a.img" "$S/f.img"
back "f, by hand" "$S/f.img" "$TX"
back "f, --unattended boot" "$S/f.img" "$TX" --unattended boot
back "f, rollback.sh" "$S/f.img" "$TX" sh

echo "== r"
cp --sparse=always "$S/start.img" "$S/a.img"
session "$S/a.img" "exec sleep 886"; reset "$S/a.img" "$S/r.img"
sleep 2.2 # (the next boot begins after it)
back "r, by hand" "$S/r.img" "$TX"
back "r, --unattended boot" "$S/r.img" "$TX" --unattended boot
back "r, rollback.sh" "$S/r.img" "$TX" sh

for W in bin sh; do
    echo "== k, $W"
    cp --sparse=always "$S/start.img" "$S/a.img"
    # (The pauses, before and after the last event, an exec: a file changed
    # within the clock's window of it is a conflict.)
    session "$S/a.img" "sleep 0.3; /bin/true; kill -9 \$PPID"
    sleep 0.3; vm sh -c "echo theirs > $T/over"; rc=0
    if [ $W = bin ]; then vm "$HG_BIN" rollback --state-dir "$ST" "$TX" > "$S/o" 2>&1 || rc=$?
    else vm "$HG_BIN" rollback --state-dir "$ST" "$TX" --script > /dev/null; vm sh "$ST/tx/$TX/rollback.sh" > "$S/o" 2>&1 || rc=$?; fi
    [ $rc = 3 ] || { bad "k, $W: exit $rc before the reset, want 3"; cat "$S/o"; }
    vm grep -q '^O|.*|s|file|' "$ST/tx/$TX/end_state" || bad "k, $W: no end_state"
    reset "$S/a.img" "$S/k.img"
    back "k, $W: --force" "$S/k.img" "$TX" --force
    [ "$(grep -ci '\[forced' "$S/o")" = 1 ] || { bad "k, $W: more than the one file changed since is a conflict"; sed 's/^/    /' "$S/o"; }
done

echo "== e"
mkdir "$S/small"; mount -t tmpfs -o size=30M none "$S/small"
truncate -s 200M "$S/small/img"; mkfs.ext4 -q "$S/small/img"; mkdir "$S/small/m"; mount -o loop "$S/small/img" "$S/small/m"
rc=0; "$HG_BIN" trace --state-dir "$STATE" -- sh -c "head -c 60M /dev/urandom > $S/small/m/big; echo x > $S/x; exit 7" > "$S/o" 2>&1 || rc=$?
cat "$S/o"
[ $rc = 7 ] || bad "e: the session's exit status is $rc, want 7"
grep -q "the session's end is not recorded: .*$S/small/m.*errno" "$S/o" || bad "e: not said"
TX=$(hg_newtx)
grep -q '"status": *"running"' "$STATE/tx/$TX/meta.json" || bad "e: the end is recorded"
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" --dry-run > "$S/o" 2>&1 || rc=$?
grep -q 'did not end cleanly' "$S/o" || { bad "e: not judged as a crashed one (exit $rc)"; cat "$S/o"; }

echo "== n"
if command -v strace > /dev/null; then
    strace -f -e trace=syncfs -o "$S/st" "$HG_BIN" trace --state-dir "$STATE" -- true < /dev/null 2>&1 | cat
    ! grep syncfs "$S/st" || bad "n: a session that changed nothing syncs"
else echo "n: no strace"; fi
if [ -e /sys/bus/platform/drivers_probe ]; then # an open for writing does nothing there
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c ': > /sys/bus/platform/drivers_probe' < /dev/null > "$S/o" 2>&1 || true
    grep -q '"status":"finished"' "$STATE/tx/$(hg_newtx)/meta.json" || { bad "n: a file in /sys: the end is not recorded"; cat "$S/o"; }
else echo "n: no drivers_probe"; fi

echo "== d"
tmpfs() { mount -t tmpfs none "$S/tmp"; }
mkdir "$S/tmp"; tmpfs; mkdir "$S/tmp/sub"; echo old > "$S/kept"
touch -d '2024-01-02 03:04:05' "$S/tmp/sub" "$S/tmp"
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo new > $S/kept; echo x > $S/tmp/x; echo x > $S/tmp/sub/x" < /dev/null 2>&1 | cat
TX=$(hg_newtx); rc=0
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --test-crash-at after-end-times > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || { bad "d: the failpoint: exit $rc"; cat "$S/o"; }
umount "$S/tmp"; tmpfs; rc=0; sleep 1.2
python3 "$E2E/laterboot.py" $(($(cut -d. -f1 /proc/uptime) - 1)) "$S/boot_id" "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/o" 2>&1 || rc=$?
[ $rc = 0 ] || { bad "d: resumed after the boot: exit $rc, want 0"; sed 's/^/    /' "$S/o"; }
[ "$(cat "$S/kept")" = old ] || bad "d: not back"
umount "$S/tmp"

# Last and alone: until the disk answers, whatever syncs on this machine waits.
echo "== s"
truncate -s 200M "$S/so.img"; mkfs.ext4 -q "$S/so.img"; mkdir "$S/so" "$S/si"; mount -o loop "$S/so.img" "$S/so"
truncate -s 100M "$S/so/i.img"; mkfs.ext4 -q "$S/so/i.img"; mount -o loop "$S/so/i.img" "$S/si"
echo old > "$S/si/f"; sync -f "$S/si"
"$HG_BIN" trace --state-dir "$S/st-s" -- sh -c "echo new > $S/si/f; echo new > $S/si/g; fsfreeze -f $S/so" > "$S/s.trace" 2>&1 &
SUP=$!; sleep 2
if [ "$(cut -d' ' -f3 "/proc/$SUP/stat" 2> /dev/null)" != D ]; then
    fsfreeze -u "$S/so"; bad "s: the session ended before its files were on the disk"
else
    TX=$(ls "$S/st-s/tx"); rc=0
    timeout 100 "$HG_BIN" rollback --state-dir "$S/st-s" "$TX" --unattended expired > "$S/o" 2>&1 || rc=$?
    [ $rc = 5 ] || bad "s: exit $rc while the disk hangs, want 5"
    fsfreeze -u "$S/so"; wait $SUP 2> /dev/null || true
    grep -q 'did not exit .* after SIGKILL .*nothing was rolled back' "$S/o" || bad "s: not said"
    grep -q '"status": *"running"' "$S/st-s/tx/$TX/meta.json" || bad "s: the end is recorded"
    rc=0; "$HG_BIN" rollback --state-dir "$S/st-s" "$TX" --unattended expired >> "$S/o" 2>&1 || rc=$?
    [ $rc = 0 ] || bad "s: exit $rc once the disk answers, want 0"
    [ "$(cat "$S/si/f")" = old ] && [ ! -e "$S/si/g" ] || bad "s: not back"
    sed 's/^/    /' "$S/o"
fi
[ $BAD = 0 ] || die "$BAD of the checks above"
