# A file that cannot be read (EIO) when a rollback judges what a crashed
# session left says nothing about that file: no line in `end_state`, which
# would stand for good, and a conflict in that run only
# (docs/rollback.md -> The session's end). The session wrote a and b, its
# supervisor is killed, then a's blocks fail (a device-mapper error
# segment under the filesystem).
#   bin   hostgraph rollback: exit 3, a named with the errno; b has a
#         line, a has none; the disk reads again: the next run judges a
#         and puts both back
#   sh    the same with rollback.sh
#   ubin  unattended: the read is tried again; the disk heals after 4 s:
#         both back, no conflict
#   ush   the same with the rollback's rollback.sh --pending
source "$E2E/lib.sh"
setup rb-unread
PENDING=/var/lib/hostgraph/pending
command -v dmsetup > /dev/null && command -v filefrag > /dev/null || skip "no dmsetup or filefrag"
DM=hgt-unread LOOP=
M=$S/mnt
CLEANUP_HOOK='umount "$M" 2> /dev/null; dmsetup remove --retry $DM 2> /dev/null; [ -z "$LOOP" ] || losetup -d "$LOOP"; grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'
truncate -s 64M "$S/img"
mkfs.ext4 -q -F "$S/img"
LOOP=$(losetup -f --show "$S/img")
SZ=$(blockdev --getsz "$LOOP")
# The device's links in /dev/disk are how a filesystem is recognised.
settle() { if command -v udevadm > /dev/null; then udevadm settle; fi; [ -e "/dev/disk/by-uuid/$UUID" ] || die "no link for $UUID"; }
UUID=$(blkid -s UUID -o value "$S/img")
heal() { dmsetup suspend $DM; dmsetup load $DM --table "0 $SZ linear $LOOP 0"; dmsetup resume $DM; settle; }
dmsetup create $DM --table "0 $SZ linear $LOOP 0" || skip "device mapper not available"
mkdir "$M"; settle; mount /dev/mapper/$DM "$M"

# broken FILE: its blocks give EIO from now on.
broken() {
    local p l
    sync
    set -- "$1" $(filefrag -v -b512 "$1" | sed -n 's/^ *0: *[0-9]*\.\. *[0-9]*: *\([0-9]*\)\.\. *\([0-9]*\):.*/\1 \2/p')
    p=$2 l=$(($3 - $2 + 1))
    dmsetup suspend $DM
    printf '%s\n' "0 $p linear $LOOP 0" "$p $l error" "$((p + l)) $((SZ - p - l)) linear $LOOP $((p + l))" | dmsetup load $DM
    dmsetup resume $DM; settle
    echo 1 > /proc/sys/vm/drop_caches
    ! cat "$1" > /dev/null 2>&1 || die "$1 can still be read"
}

# session NAME: a and b written, the supervisor killed, a broken.
session() {
    D=$M/$1; STATE=$S/state/$1; export STATE
    mkdir -p "$D"; echo "a before" > "$D/a"; echo "b before" > "$D/b"
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 'a session' > $D/a; echo 'b session' > $D/b; sleep 1 && sleep 3" > "$S/$1.trace" 2>&1 &
    local sup=$!
    # The last event (the second sleep) is later than both writes.
    tn=0; until grep -q '"argv":\["sleep","3"' "$STATE"/tx/*/events.jsonl 2> /dev/null; do tn=$((tn + 1)); [ $tn -lt 100 ] || die "$1: no session"; sleep 0.1; done
    kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
    TX=$(hg_newtx); ES=$STATE/tx/$TX/end_state
}
back() { [ "$(cat "$D/a")" = "a before" ] && [ "$(cat "$D/b")" = "b before" ] || die "$1: not as before: $(cat "$D/a" "$D/b" 2>&1)"; }

for W in bin sh; do
    session $W
    if [ $W = sh ]; then
        rb "$TX" --script > /dev/null || die "sh: --script"
        run() { sh "$STATE/tx/$TX/rollback.sh" "$@"; }
    else run() { rb "$TX" "$@"; }; fi
    broken "$D/a"
    rc=0; run > "$S/$W.1" 2>&1 || rc=$?
    cat "$S/$W.1"
    [ $rc = 3 ] || die "$W: exit $rc, want 3"
    grep -Eq "$D/a .*(not judged: it could not be read|cannot examine)" "$S/$W.1" || die "$W: the conflict does not say that a could not be read"
    [ "$(cat "$D/b")" = "b session" ] || die "$W: b changed"
    # (By their size: the session's output file has a line too.)
    [ "$(grep -c '^O|.*|file|420|0|0|10|' "$ES")" = 1 ] || die "$W: end_state must have b's line and none for a"
    heal
    rc=0; run > "$S/$W.2" 2>&1 || rc=$?
    cat "$S/$W.2"
    [ $rc = 0 ] || die "$W: readable again: exit $rc"
    back $W
    echo "$W: a failed read: no line, a conflict that once; read again, put back"
done

for W in ubin ush; do
    session $W
    if [ $W = ush ]; then
        rc=0; rb "$TX" --unattended expired --test-crash-at before-units > "$S/$W.0" 2>&1 || rc=$?
        [ $rc = 137 ] || { cat "$S/$W.0"; die "ush: not killed before the units (exit $rc)"; }
        RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
        sed -i '/^O|/d' "$ES"   # as if it had died before it judged
        run() { sh "$STATE/tx/$RID/rollback.sh" --pending "$PENDING/$RID"; }
    else run() { rb "$TX" --unattended expired; }; fi
    broken "$D/a"
    { sleep 4; heal; } &
    rc=0; run > "$S/$W.1" 2>&1 || rc=$?
    wait $!
    cat "$S/$W.1"
    [ $rc = 0 ] || die "$W: exit $rc, want 0"
    back $W
    echo "$W: unattended, the read was tried again until the disk answered"
done
