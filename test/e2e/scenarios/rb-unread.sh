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
#   force  a session that ended, the content of a stays unreadable: a
#         conflict; --force puts the original there (its content is not
#         needed for that)
#   access  the same unattended, for an access file (D17): forced after
#         the retries
#   other  what cannot be read is not the session's: its file was
#         replaced by somebody's, which --force keeps, as if it were read
#   move  the session's file was moved away again and what stands at its
#         place cannot be read: nothing to move, not forced either
#   boot  a rollback a person started, killed after its first step, goes
#         on at boot: the read is tried again there too
#   uuid  the filesystem is on two devices with one UUID (the loop device
#         and the mapper's), and udev's link moves to the other one after
#         the session: still the same files
#   stat  a crashed session, rollback.sh: `stat` fails once and works
#         right after: that is not "not found", which would stand
#   stop  the same before rollback.sh stops what the session left running:
#         judged after it, no conflict
#   dir   a directory the session made that cannot be listed: a conflict,
#         not an empty one whose removal fails and ends the run; what comes
#         after it is still done. The binary; rollback.sh skips it
#   final the paths could not be looked at when the session ended, and
#         somebody changed one of them later: what the session left is not
#         known, a conflict, never "unchanged"
source "$E2E/lib.sh"
setup rb-unread
PENDING=/var/lib/hostgraph/pending
command -v dmsetup > /dev/null && command -v filefrag > /dev/null || skip "no dmsetup or filefrag"
DM=hgt-unread LOOP=
M=$S/mnt
CLEANUP_HOOK='pkill -f "^sleep 7431$"; umount "$M" 2> /dev/null; dmsetup remove --retry $DM 2> /dev/null; [ -z "$LOOP" ] || losetup -d "$LOOP"; grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'
truncate -s 64M "$S/img"
# 4 KiB blocks: see broken().
mkfs.ext4 -q -F -b 4096 "$S/img"
LOOP=$(losetup -f --show "$S/img")
SZ=$(blockdev --getsz "$LOOP")
# The device's links in /dev/disk are how a filesystem is recognised.
settle() { if command -v udevadm > /dev/null; then udevadm settle; fi; [ -e "/dev/disk/by-uuid/$UUID" ] || die "no link for $UUID"; }
UUID=$(blkid -s UUID -o value "$S/img")
heal() { dmsetup suspend $DM; dmsetup load $DM --table "0 $SZ linear $LOOP 0"; dmsetup resume $DM; settle; }
dmsetup create $DM --table "0 $SZ linear $LOOP 0" || skip "device mapper not available"
mkdir "$M"; settle; mount /dev/mapper/$DM "$M"

# broken FILE: its blocks give EIO from now on. A directory's block must be
# in no cache for that; drop_caches alone is not enough, for two reasons:
#   a block smaller than a page shares its cached page with blocks the
#   kernel keeps: the filesystem has 4 KiB blocks;
#   on 5.15 each CPU's list of recently used blocks holds it: flushbufs on
#   the mounted device drops the lists and the cached blocks
#   (docs/notes.md -> Found on the way).
broken() {
    local p l
    sync
    set -- "$1" $(filefrag -v -b512 "$1" | sed -n 's/^ *0: *[0-9]*\.\. *[0-9]*: *\([0-9]*\)\.\. *\([0-9]*\):.*/\1 \2/p')
    p=$2 l=$(($3 - $2 + 1))
    dmsetup suspend $DM
    printf '%s\n' "0 $p linear $LOOP 0" "$p $l error" "$((p + l)) $((SZ - p - l)) linear $LOOP $((p + l))" | dmsetup load $DM
    dmsetup resume $DM; settle
    blockdev --flushbufs /dev/mapper/$DM
    echo 3 > /proc/sys/vm/drop_caches
    if [ -d "$1" ]; then ! ls "$1" > /dev/null 2>&1; else ! cat "$1" > /dev/null 2>&1; fi || die "$1 can still be read"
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

# ended NAME: a and b written by a session that ended.
ended() {
    D=$M/$1; STATE=$S/state/$1; export STATE
    mkdir -p "$D"; echo "a before" > "$D/a"; echo "b before" > "$D/b"
    hg -- sh -c "echo 'a session' > $D/a; echo 'b session' > $D/b"
    TX=$(hg_newtx); ES=$STATE/tx/$TX/end_state
}
ended force
broken "$D/a"
rc=0; rb "$TX" > "$S/force.1" 2>&1 || rc=$?
cat "$S/force.1"
[ $rc = 3 ] && grep -q "$D/a .*cannot examine its content (errno 5): if it is replaced, no copy of it is kept" "$S/force.1" || die "force: exit $rc, or a's conflict is not named"
rc=0; rb "$TX" --force > "$S/force.2" 2>&1 || rc=$?
cat "$S/force.2"
[ $rc = 0 ] || die "force: --force: exit $rc"
back force
heal
echo "force: a file whose content cannot be read is replaced"

# The same without a person: a stands for the host's sshd config.
ended access
broken "$D/a"
rc=0; rb "$TX" --unattended expired --test-ssh-units hgt-unread-none.socket,hgt-unread-none.service --test-sshd-config "$D/a" > "$S/access.1" 2>&1 || rc=$?
cat "$S/access.1"
[ $rc = 0 ] || [ $rc = 4 ] || die "access: exit $rc"
grep -q "$D/a .*forced: cannot examine its content (errno 5)" "$S/access.1" || die "access: a was not forced"
back access
heal
echo "access: unattended, an access file is put back all the same"

ended other
hg -- sh -c "echo 'c session' > $D/c"
TX=$(hg_newtx)
echo "somebody's" > "$D/c.new"; mv "$D/c.new" "$D/c"
broken "$D/c"
rc=0; rb "$TX" --force > "$S/other.1" 2>&1 || rc=$?
cat "$S/other.1"
heal
[ "$(cat "$D/c")" = "somebody's" ] || die "other: --force took somebody's file away"
[ $rc = 0 ] || die "other: exit $rc"
echo "other: not the session's: kept"
# The same with a copy of the session's file: what it is cannot be told.
ended copy
hg -- sh -c "echo 'c session' > $D/c"
TX=$(hg_newtx)
cp -p "$D/c" "$D/c.new"; mv "$D/c.new" "$D/c"
broken "$D/c"
rc=0; rb "$TX" --force > "$S/copy.1" 2>&1 || rc=$?
cat "$S/copy.1"
heal
[ "$(cat "$D/c")" = "c session" ] || die "copy: taken away"
[ $rc != 0 ] && [ $rc != 1 ] && grep -q "whether it is a copy of the session's is not known" "$S/copy.1" || die "copy: exit $rc, and not said that nobody can tell"
echo "copy: not known what it is: kept, and said"
# Somebody's file was there at the session's end already: known, kept.
ended late
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 'c session' > $D/c; sleep 3" > "$S/late.trace" 2>&1 &
sup=$!
tn=0; until [ -e "$D/c" ]; do tn=$((tn + 1)); [ $tn -lt 100 ] || die "late: no session"; sleep 0.1; done
sleep 0.5; echo "somebody's" > "$D/c.new"; mv "$D/c.new" "$D/c"
wait $sup || die "late: trace"
TX=$(hg_newtx)
broken "$D/c"
rc=0; rb "$TX" > "$S/late.1" 2>&1 || rc=$?
cat "$S/late.1"
heal
[ "$(cat "$D/c")" = "somebody's" ] || die "late: taken away"
[ $rc = 0 ] || die "late: exit $rc for a file the session's end already knew as another"
echo "late: known not to be the session's: kept, no conflict"

ended move
hg -- sh -c "mv $D/a $D/m; echo 'a new' > $D/a; echo 'b again' > $D/b"
TX=$(hg_newtx)
rm "$D/m"
broken "$D/a"
rc=0; rb "$TX" --force > "$S/move.1" 2>&1 || rc=$?
cat "$S/move.1"
heal
[ $rc != 1 ] && grep -q "not found at $D/m" "$S/move.1" || die "move: exit $rc, or not said that the file is gone"
[ "$(cat "$D/a")" = "a new" ] || die "move: a changed"
echo "move: what is gone cannot be moved back, and nothing stops halfway"

ended boot
rc=0; rb "$TX" --test-crash-at before-rb-done:0 > "$S/boot.0" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/boot.0"; die "boot: not killed after its first step (exit $rc)"; }
[ "$(cat "$D/a")" = "a session" ] && LEFT=$D/a || LEFT=$D/b
broken "$LEFT"
{ sleep 4; heal; } &
rc=0; "$HG_BIN" recover --late > "$S/boot.1" 2>&1 || rc=$?
wait $!
cat "$S/boot.1"
[ $rc = 0 ] || die "boot: exit $rc, want 0"
back boot
echo "boot: the read was tried again until the disk answered"

ended uuid
udevadm trigger -c change "$LOOP"; udevadm settle
[ "$(readlink -f "/dev/disk/by-uuid/$UUID")" = "$LOOP" ] || die "uuid: the link did not move"
rc=0; rb "$TX" > "$S/uuid.1" 2>&1 || rc=$?
cat "$S/uuid.1"
[ $rc = 0 ] || die "uuid: exit $rc: a moved link made it another filesystem"
back uuid
udevadm trigger -c change "/dev/mapper/$DM"; udevadm settle
echo "uuid: a link in /dev/disk that moved changes nothing"

session stat
rb "$TX" --script > /dev/null || die "stat: --script"
mkdir "$S/bin"
# What `st` asks fails for a until heal; the short question works.
cat > "$S/bin/stat" <<EOF
#!/bin/sh
case "\$*" in *"-c %i "*) ;; *"$D/a"*) [ -e "$S/healed" ] || { echo "stat: cannot statx '$D/a': Input/output error" >&2; exit 1; } ;; esac
exec $(command -v stat) "\$@"
EOF
chmod 755 "$S/bin/stat"
rc=0; PATH=$S/bin:$PATH sh "$STATE/tx/$TX/rollback.sh" > "$S/stat.1" 2>&1 || rc=$?
cat "$S/stat.1"
[ $rc = 3 ] || die "stat: exit $rc, want 3"
! grep -q '^O|.*|m|\.$' "$ES" || die "stat: recorded as not found: $(cat "$ES")"
: > "$S/healed"
rc=0; PATH=$S/bin:$PATH sh "$STATE/tx/$TX/rollback.sh" > "$S/stat.2" 2>&1 || rc=$?
cat "$S/stat.2"
[ $rc = 0 ] || die "stat: readable again: exit $rc"
back stat
# stop: `st` fails twice (the group, then a alone), never again.
D=$M/stop; STATE=$S/state/stop; export STATE
mkdir -p "$D"; echo "a before" > "$D/a"; echo "b before" > "$D/b"
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 'a session' > $D/a; echo 'b session' > $D/b; sleep 7431 & sleep 1 && sleep 3" > "$S/stop.trace" 2>&1 &
sup=$!
tn=0; until grep -q '"argv":\["sleep","3"' "$STATE"/tx/*/events.jsonl 2> /dev/null; do tn=$((tn + 1)); [ $tn -lt 100 ] || die "stop: no session"; sleep 0.1; done
kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
TX=$(hg_newtx)
rb "$TX" --script > /dev/null || die "stop: --script"
cat > "$S/bin/stat" <<EOF
#!/bin/sh
case "\$*" in *"-c %i "*) ;; *"$D/a"*) n=\$(cat "$S/n" 2> /dev/null || echo 0)
    [ \$n -ge 2 ] || { echo \$((n + 1)) > "$S/n"; echo "stat: cannot statx '$D/a': Input/output error" >&2; exit 1; } ;; esac
exec $(command -v stat) "\$@"
EOF
rc=0; PATH=$S/bin:$PATH sh "$STATE/tx/$TX/rollback.sh" > "$S/stop.1" 2>&1 || rc=$?
cat "$S/stop.1"
[ "$(cat "$S/n")" = 2 ] || die "stop: stat did not fail as the test wants"
[ $rc = 0 ] || die "stop: exit $rc: a read that failed before the stop is held against the file after it"
back stop
echo "stop: judged again after the stop"
# Only "No such file" is absent, whatever [ -e ] says.
ln -s loop "$S/loop"
for f in st_errno unreadable; do sed -n "/^$f() {/,/^}/p" "$STATE/tx/$TX/rollback.sh"; done > "$S/fn"
LC_ALL=C sh -c '. "$1"; unreadable "$2/loop/x" && ! unreadable "$2/none" && ! unreadable "$1"' sh "$S/fn" "$S" || die "stat: unreadable() takes an error for absent"
echo "stat: a stat that failed is not an answer"

for W in bin sh; do
    ended dir$W
    hg -- sh -c "echo 'b again' > $D/b; mkdir $D/new"
    TX=$(hg_newtx)
    if [ $W = sh ]; then run() { sh "$STATE/tx/$TX/rollback.sh" "$@"; }; else run() { rb "$TX" "$@"; }; fi
    broken "$D/new"
    if [ $W = bin ]; then
        rc=0; run > "$S/dir$W.1" 2>&1 || rc=$?
        cat "$S/dir$W.1"
        [ $rc = 3 ] && grep -q "$D/new .*cannot examine (errno 5)" "$S/dir$W.1" || die "dir: $W: exit $rc, or the directory is not a conflict"
    fi
    rc=0; run --skip-conflicts > "$S/dir$W.2" 2>&1 || rc=$?
    cat "$S/dir$W.2"
    heal
    [ $rc = 4 ] || die "dir: $W: exit $rc, want 4"
    [ "$(cat "$D/b")" = "b session" ] || die "dir: $W: what comes after the directory was not done"
    [ -d "$D/new" ] || die "dir: $W: removed"
    rc=0; rb "$TX" > "$S/dir$W.3" 2>&1 || rc=$?
    [ $rc = 0 ] && [ ! -e "$D/new" ] || { cat "$S/dir$W.3"; die "dir: $W: readable again: exit $rc"; }
    echo "dir: $W: not listed is not empty"
done

D=$M/final; STATE=$S/state/final; export STATE
mkdir -p "$D"; echo "a before" > "$D/a"; echo "b before" > "$D/b"
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 'a session' > $D/a; echo 'b session' > $D/b; sleep 5" > "$S/final.trace" 2>&1 &
sup=$!
tn=0; until [ "$(cat "$D/b")" = "b session" ]; do tn=$((tn + 1)); [ $tn -lt 100 ] || die "final: no session"; sleep 0.1; done
broken "$D"
wait $sup || true
heal
TX=$(hg_newtx)
grep '"op":"final"' "$STATE/tx/$TX/events.jsonl" | grep -q '"reason":"unreadable: errno 5"' || die "final: the session's end could look at everything"
echo "somebody's" >> "$D/a"
for W in bin sh; do
    if [ $W = sh ]; then run() { sh "$STATE/tx/$TX/rollback.sh" "$@"; }; else run() { rb "$TX" "$@"; }; fi
    rc=0; run > "$S/final.$W" 2>&1 || rc=$?
    cat "$S/final.$W"
    grep -q "somebody's" "$D/a" || die "final: $W: somebody's change was overwritten without a word"
    [ $rc = 3 ] && grep -q "$D/a .*not judged: it could not be read when the session ended" "$S/final.$W" || die "final: $W: exit $rc, or not said why"
done
rc=0; rb "$TX" --force > "$S/final.2" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/final.2"; die "final: --force: exit $rc"; }
back final
echo "final: not looked at, at the end, is not unchanged"
