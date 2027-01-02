# A file with a name that the log never mentions (docs/rollback.md -> The unknown name):
# `o` and `h/o2` are one file, `d/f` and `h/f2` another; the session never names what is in
# `h`. The binary opens the file by its handle: its missing name back, the original in it.
# Compared: contents, modes, times, link counts and inode numbers (of files: a directory
# that the session removed is a new one).
#   back     exit 0, all as before, by hand and unattended; also from a crashed session
#   edit     somebody wrote h/o2 since: the edit stays (invariant 1)
#   kill     at every point between the log and the end, run again: back (invariant 2)
#   again    the rollback of the rollback: as the session left it, then that one's: back;
#            never the last name of the file (invariant 3)
#   gone     somebody removed or replaced h/o2 since, or another filesystem is mounted there,
#            its UUID known or not: exit 4, o named. Not finding the file proves nothing
#            (invariant 5: the log decides whether there is a name it never mentions)
#   sh       rollback.sh has no such call: exit 4, o named (invariant 6)
#   many     300 such files with 64 descriptors: none is held open per step (invariant 4)
#   xfs, btrfs on a loop device
# timeout: 600
source "$E2E/lib.sh"
setup rb-unnamed
W=$S/w PENDING=/var/lib/hostgraph/pending
STRAY="had another name, which the log never mentions"
ONLY="the only name left of a file from before the session"
CLEANUP_HOOK=un_cleanup
un_cleanup() {
    local t cg
    umount "$S/mnt" 2> /dev/null || true
    for t in "$STATE"/tx/*; do
        cg=/sys/fs/cgroup/hostgraph/${t##*/}
        [ ! -d "$cg" ] || echo 1 > "$cg/cgroup.kill" || true
    done
}
all() {
    (cd "$W"; find . -name lost+found -prune -o -type d -printf '%p %m %U %G %T@\n' | sort
    find . -type f -printf '%p %m %U %G %n %T@ %i\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2)
}
empty() { mkdir -p "$W"; find "${W:?}" -mindepth 1 -delete; }
tree() {
    local f
    empty; mkdir -p "$W/h" "$W/d"
    for f in x o d/f; do echo "old $f" > "$W/$f"; done
    ln "$W/o" "$W/h/o2"; ln "$W/d/f" "$W/h/f2"
    case $c in *" p"*) ln "$W/o" "$W/p" ;; esac
    find "$W" -depth -exec touch -d '2024-05-06 07:08:09.123456789' {} +
    all > "$S/before"
}
new() { # SESSION
    c=$1; tree
    case $c in *" @ "*) set -- "${c%% @ *}; $HG_BIN checkpoint one; ${c#* @ }" ;; esac
    (cd "$W"; hg --risk-zone none -- sh -c "$1; true") > "$S/session" 2>&1 || { cat "$S/session"; die "$c: the session failed"; }
    TX=$(hg_newtx); all > "$S/left"
}
last() { ls "$STATE/tx" | sort | tail -n 1; }
roll() { rc=0; rb "$@" > "$S/out" 2>&1 || rc=$?; }
show() { grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
as() { # FILE WHAT
    [ $rc = 0 ] || { bad "$c: $2: exit $rc, want 0"; show; }
    all | diff "$S/$1" - > "$S/d" || { bad "$c: $2: not as $1 (exit $rc)"; head -n 6 "$S/d" | cut -c1-160; }
}
named() { grep -q "/o: .*$STRAY" "$S/out" || { bad "$c: $1: o is not named"; show; }; }
stays() { # EXIT WHAT: somebody's edit is there, o has the original; 4: o is named
    [ $rc = "$1" ] && [ "$(cat "$W/h/o2")" = somebody ] && [ "$(cat "$W/o")" = "old o" ] ||
        { bad "$c: $2: exit $rc, want $1; h/o2: $(cat "$W/h/o2"), o: $(cat "$W/o" 2>&1)"; show; }
    [ "$1" = 0 ] || named "$2"
}
killed() { [ $rc = 137 ] || { bad "$c: not killed at $1: exit $rc"; show; }; }

# --- back
while IFS= read -r c; do
    for how in hand unattended; do
        new "$c"
        case $c in *" @ "*)
            roll "$TX" --to 1
            [ $rc = 0 ] && [ "$(cat "$W/o")" = 1 ] && [ "$W/o" -ef "$W/h/o2" ] || { bad "$c: --to 1: exit $rc, want o and h/o2 one file with 1"; show; } ;;
        esac
        if [ $how = hand ]; then roll "$TX"; else roll "$TX" --unattended expired; fi
        as before "$how"
        roll "$TX"; as before "$how, once more"
    done
done << 'EOC'
rm o
echo new > o; rm o
echo new > o; chmod 600 o; echo z > n; mv n o
sed -i s/old/x/ o
echo new > o; rm o p
echo 1 > o @ rm o
echo new > d/f; rm -r d
EOC
# The supervisor killed before the session ends.
c="echo new > o; rm o (crashed)"; tree; rm -f "$S/ready"
(cd "$W"; exec "$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- bash -c "echo new > o; rm o; sleep 0.3; touch $S/ready; sleep 0.3; exec sleep 60") > "$S/session" 2>&1 &
sup=$!
for _ in $(seq 100); do [ ! -f "$S/ready" ] || break; sleep 0.1; done
[ -f "$S/ready" ] || die "the session did not get going: $(cat "$S/session")"
sleep 0.6; kill -KILL $sup; wait $sup || true
TX=$(hg_newtx); cg=/sys/fs/cgroup/hostgraph/$TX; echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" != 0 ] || break; sleep 0.1; done
! grep -q '"op":"final"' "$STATE/tx/$TX/events.jsonl" || die "a killed supervisor wrote final events"
roll "$TX"; as before "by hand"

# --- edit
for how in hand unattended; do
    opt=; [ $how = hand ] || opt="--unattended expired"
    new "echo new > o; rm o"; echo somebody > "$W/h/o2"
    for n in first second third; do roll "$TX" $opt; stays 4 "$how, h/o2 edited, the $n rollback"; done
    new "rm o"; echo somebody > "$W/h/o2"; roll "$TX" $opt; stays 0 "$how, h/o2 edited"
done
# While a process that the session's command left still runs.
c="echo new > o; rm o; a process left"; tree
(cd "$W"; exec "$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- sh -c "echo new > o; rm o; sleep 60 > /dev/null 2>&1 &") > "$S/session" 2>&1 &
sup=$!
for _ in $(seq 100); do TX=$(hg_newtx); ! grep -qs '"op":"left"' "$STATE/tx/$TX/events.jsonl" || break; sleep 0.1; done
grep -qs '"op":"left"' "$STATE/tx/$TX/events.jsonl" || die "$c: no left event"
sleep 0.1; echo somebody > "$W/h/o2"; roll "$TX"; stays 4 "h/o2 edited"
wait $sup || true

# --- kill
for p in after-wal after-temp-write after-rename before-rb-done; do
    new "echo new > o; rm o"
    roll "$TX" --test-crash-at $p:0; killed $p
    roll "$TX"; as before "killed at $p, run again"
done
if command -v strace > /dev/null; then
    # Not yet linked; linked, not written; written, its metadata not yet back.
    for p in linkat ftruncate fchownat; do
        for edit in no yes; do
            new "echo new > o; rm o"; rc=0
            strace -o "$S/strace" -e trace=$p -e inject=$p:signal=KILL:when=1 "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/out" 2>&1 || rc=$?
            killed $p
            if [ $edit = yes ]; then
                echo somebody > "$W/h/o2"; roll "$TX"; stays 4 "killed at $p, h/o2 edited, run again"
            else
                roll "$TX"; as before "killed at $p, run again"
            fi
        done
    done
else echo "REPORT: SKIPPED: killed between the link and the write: no strace"; fi
# A program runs from the other name: it cannot be written, so a copy.
c="printf x >> o; rm o"; tree; cp "$(command -v bash)" "$W/o"; chmod 755 "$W/o"; cp -p "$W/o" "$S/prog"
(cd "$W"; hg --risk-zone none -- sh -c "$c") > "$S/session" 2>&1; TX=$(hg_newtx)
"$W/h/o2" -c 'sleep 60; :' & pid=$!
for _ in $(seq 50); do [ "$(readlink /proc/$pid/exe)" != "$W/h/o2" ] || break; sleep 0.1; done
roll "$TX"; [ $rc = 4 ] && cmp "$W/o" "$S/prog" || { bad "$c, h/o2 runs: exit $rc, want 4 and o back"; show; }
named "h/o2 runs"
pkill -KILL -P $pid || true; kill -KILL $pid || true; wait $pid 2> /dev/null || true

# --- again
while IFS= read -r c; do
    for p in none after-wal after-temp-write after-rename before-rb-done; do
        new "$c"
        if [ $p != none ]; then roll "$TX" --test-crash-at $p:0; killed $p; fi
        roll "$TX"; as before "the rollback (killed: $p)"
        A=$(last); roll "$A"; as left "the rollback of the rollback (killed: $p)"
        B=$(last); roll "$B"; as before "the rollback of that one (killed: $p)"
    done
done << 'EOC'
echo new > o; rm o
rm o
echo new > d/f; rm -r d
rm -r d
EOC
new "echo new > o; rm o"; roll "$TX"; A=$(last)
roll "$A" --test-crash-at after-wal:0; killed "the second rollback, after-wal"
m=$PENDING/$(last); [ -f "$m" ] || bad "$c: no pending marker of the second rollback"
rc=0; sh "$STATE/tx/$(last)/rollback.sh" --pending "$m" > "$S/out" 2>&1 || rc=$?
as left "the rollback of the rollback, finished by rollback.sh"
for c in "echo new > o; rm o" "rm o"; do
    for by in binary sh; do
        new "$c"; roll "$TX"; A=$(last)
        if [ $by = binary ]; then rm "$W/h/o2"; roll "$A"
        else # (the second one's own script, which finishes it)
            roll "$A" --test-crash-at after-wal:0; killed "the second rollback, after-wal"; rm "$W/h/o2"
            rc=0; sh "$STATE/tx/$(last)/rollback.sh" --pending "$PENDING/$(last)" > "$S/out" 2>&1 || rc=$?
            rm -f "$PENDING/$(last)"
        fi
        { [ $rc = 3 ] || [ $rc = 4 ]; } && [ -f "$W/o" ] && grep -q "$ONLY" "$S/out" ||
            { bad "$c: by $by, h/o2 removed before the second rollback: exit $rc, want 3 or 4, and o there and named"; show; }
    done
done

# --- gone
for what in "h/o2 removed" "h/o2 removed, still open" "h/o2 replaced"; do
    new "echo new > o; rm o"
    exec 9< "$W/h/o2"
    [ "$what" = "h/o2 removed, still open" ] || exec 9<&-
    if [ "$what" = "h/o2 replaced" ]; then echo somebody > "$W/t"; mv "$W/t" "$W/h/o2"; else rm "$W/h/o2"; fi
    roll "$TX"; exec 9<&-
    [ $rc = 4 ] && [ "$(cat "$W/o")" = "old o" ] || { bad "$c: $what: exit $rc, want 4 and o back"; show; }
    named "$what"
    [ "$what" != "h/o2 replaced" ] || [ "$(cat "$W/h/o2")" = somebody ] || bad "$c: $what: the edit is gone"
done

# --- sh
new "echo new > o; rm o"; rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$?
[ $rc = 4 ] && [ "$(cat "$W/o")" = "old o" ] && [ "$(cat "$W/h/o2")" = new ] || { bad "$c: rollback.sh: exit $rc, want 4, o back, h/o2 as the session left it"; show; }
named "rollback.sh"

# --- many
c="300 files"; empty; mkdir "$W/h" "$W/m"
for n in $(seq 300); do echo "old $n" > "$W/m/$n"; ln "$W/m/$n" "$W/h/$n"; done
all > "$S/before"
(cd "$W"; hg --risk-zone none -- sh -c 'for f in m/*; do echo new > $f; done; rm m/*') > "$S/session" 2>&1; TX=$(hg_newtx)
rc=0; (ulimit -n 64; rb "$TX") > "$S/out" 2>&1 || rc=$?; as before "with 64 descriptors"

# --- xfs, btrfs
had_xfs=0; [ ! -d /sys/module/xfs ] || had_xfs=1
for fs in xfs btrfs; do
    if ! command -v mkfs.$fs > /dev/null; then echo "REPORT: SKIPPED: $fs: no mkfs.$fs"; continue; fi
    if ! grep -qw $fs /proc/filesystems && ! modprobe $fs 2> /dev/null; then echo "REPORT: SKIPPED: $fs: not in this kernel"; continue; fi
    truncate -s 400M "$S/img" "$S/img2"; mkfs.$fs -q "$S/img"; mkfs.$fs -q "$S/img2"; mkdir -p "$S/mnt"
    mount -o loop "$S/img" "$S/mnt"; W=$S/mnt
    for s in "echo new > o; rm o" "rm o"; do
        new "$s"; roll "$TX"; as before "$fs"
        A=$(last); roll "$A"; as left "$fs, the rollback of the rollback"
    done
    # Another filesystem there since, with a copy of the files: h/o2 is not the session's.
    # (udev makes the links in by-uuid a moment after the device: hidden, as before that.)
    for uuid in known hidden; do
        new "echo new > o; rm o"; rm -rf "${S:?}/copy"; cp -a "$W/." "$S/copy"
        umount "$S/mnt"; mkfs.$fs -q -f "$S/img2"; mount -o loop "$S/img2" "$S/mnt"; cp -a "$S/copy/." "$W"
        if [ $uuid = known ]; then udevadm settle; roll "$TX"
        else rc=0; unshare -m sh -c 'mount -t tmpfs none /dev/disk/by-uuid && exec "$@"' sh "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/out" 2>&1 || rc=$?; fi
        [ $rc = 4 ] && [ "$(cat "$W/o")" = "old o" ] && [ "$(cat "$W/h/o2")" = new ] || { bad "$c: $fs, another filesystem there, its UUID $uuid: exit $rc, want 4, o back, h/o2 not touched"; show; }
        named "$fs, another filesystem there, its UUID $uuid"
        umount "$S/mnt"; mount -o loop "$S/img" "$S/mnt"
    done
    umount "$S/mnt"; rm -r "$S/img" "$S/img2" "$S/copy"; W=$S/w
    echo "REPORT: $fs: run"
done
# (A module that stays brings its kernel parameters along: a leak for the runner.)
for _ in 1 2 3 4 5; do [ $had_xfs = 0 ] && [ -d /sys/module/xfs ] || break; modprobe -r xfs 2> /dev/null || sleep 1; done
no_bad
echo "rb-unnamed ok"
