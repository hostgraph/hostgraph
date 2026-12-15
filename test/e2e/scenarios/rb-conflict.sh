# Conflicts (D4): a change made after the session stops the whole rollback
# before anything changes (exit 3); --skip-conflicts runs the rest (exit 4);
# --force restores over the change. A later Hostgraph session on the same
# path is named, and rolling that one back first makes the rollback work.
# A foreign file inside a directory the session created keeps the
# directory, reported. Steps blocked only by an earlier conflict's leftover
# name that conflict instead of blaming an outside change.
# A file the session only moved, edited after it, is moved back with the
# edit, not a conflict, and the binary and rollback.sh say so.
source "$E2E/lib.sh"
setup rb-conflict
D=$E/t
base() {
    rm -rf "$D"
    mkdir -p "$D"
    printf 'f0\n' > "$D/f"
    printf 'g0\n' > "$D/g"
    touch -d '2021-01-02 03:04:05' "$D/f" "$D/g"
}
newest() { basename "$(txdir)"; }

echo "--- outside change: stop, nothing changed"
base
treefp "$D" > "$S/before.fp"
hg -- bash -c "printf f1 >> $D/f; printf g1 >> $D/g"
TX=$(newest)
printf '# local\n' >> "$D/f"                   # outside any session
treefp "$D" > "$S/changed.fp"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "/f  (changed in step .*)  \[CONFLICT: content changed after the session (ctime " "$S/out" || die "conflict line"
grep -q "stopped before changing anything: 1 conflict, it can be forced." "$S/out" || die "stop line"
grep -q -- "--force also overwrites the one that can be forced" "$S/out" || die "force hint"
treefp "$D" | cmp -s - "$S/changed.fp" || die "a stopped rollback changed the tree"
[ "$(ls "$STATE/tx" | wc -l)" = 1 ] || die "a stopped rollback created a transaction"
[ -z "$(ls -A /var/lib/hostgraph/pending 2>/dev/null)" ] || die "a stopped rollback left a pending marker"

echo "--- --skip-conflicts"
rc=0; rb "$TX" --skip-conflicts > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 4 ] || die "expected exit 4, got $rc"
[ "$(cat "$D/g")" = g0 ] || die "g not restored"
grep -q '# local' "$D/f" || die "f was overwritten despite --skip-conflicts"
grep -q 'SKIPPED' "$S/out" || die "skipped step not shown"

echo "--- --force"
rc=0; rb "$TX" --force > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "expected exit 0, got $rc"
treefp "$D" | diff "$S/before.fp" - || die "--force did not restore f"

echo "--- a directory changed after the session keeps its times"
# The session adds an entry to D; an outside change adds another. D's
# times are not the session's to put back: they stay as they were when
# the rollback started (not a conflict), and the output says so.
base
hg -- bash -c "printf n > $D/new"
TX=$(newest)
sleep 0.05
printf 'o\n' > "$D/outside"
mt() { python3 -c 'import os,sys; print(os.lstat(sys.argv[1]).st_mtime_ns)' "$1"; }
pre=$(mt "$D")
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "expected exit 0, got $rc"
[ ! -e "$D/new" ] && [ -e "$D/outside" ] || die "entries"
[ "$(mt "$D")" = "$pre" ] || die "D's times not as before the rollback: $(mt "$D") vs $pre"
grep -q "^  times     $D  (changed in step .*)  \[already done: changed after the session; its times are kept (ctime " "$S/out" || die "kept times not reported"
rm -f "$D/outside"

echo "--- a later session on the same path is named"
base
treefp "$D" > "$S/before.fp"
hg -- bash -c "printf one >> $D/f"
TX1=$(newest)
hg -- bash -c "printf two >> $D/f"
TX2=$(newest)
rc=0; rb "$TX1" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "changed by later transaction ${TX2##*-}: roll that back first" "$S/out" || die "later transaction not named"
rb "$TX2" > "$S/out" || { cat "$S/out"; die "rollback of the later session failed"; }
rb "$TX1" > "$S/out" || { cat "$S/out"; die "rollback after the later one failed"; }
treefp "$D" | diff "$S/before.fp" - || die "not back to the original"

echo "--- a foreign file in a directory the session created"
base
hg -- bash -c "mkdir $D/n; printf x > $D/n/mine"
TX=$(newest)
printf 'theirs\n' > "$D/n/theirs"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "directory holds theirs, which the session's record does not name (kept)" "$S/out" || die "foreign file not reported"
rc=0; rb "$TX" --skip-conflicts > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 4 ] || die "expected exit 4, got $rc"
[ -f "$D/n/theirs" ] && [ ! -e "$D/n/mine" ] || die "expected n/theirs kept and n/mine removed"

echo "--- steps blocked by an earlier conflict name it"
base
mkdir -p "$D/c.d"; printf 'a\n' > "$D/c.d/a"
treefp "$D" > "$S/before.fp"
hg -- bash -c "cd $D && mv c.d c.d.old && mkdir c.d && cp -p c.d.old/a c.d/"
TX=$(newest)
printf 'later\n' >> "$D/c.d/a"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "c.d/a .*\[CONFLICT: content changed after the session" "$S/out" || die "the edit is not the conflict"
grep -q "remove .*/c.d  (new in the session)  \[CONFLICT, cannot be forced: depends on the conflict at $D/c.d/a\]" "$S/out" || die "directory removal not attributed"
grep -q "move back .*\[CONFLICT, cannot be forced: depends on the conflict at $D/c.d\]" "$S/out" || die "move back not attributed"
grep -q "stopped before changing anything: 3 conflicts, 1 can be forced." "$S/out" || die "stop line names what can be forced"
grep -q "created after the session\|record does not name\|made outside the session" "$S/out" && die "a leftover blamed on an outside change"
rc=0; rb "$TX" --force > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "--force: expected exit 0, got $rc"
treefp "$D" | diff "$S/before.fp" - || die "--force did not restore the tree"

echo "--- an outside chattr +i: a conflict; --force clears it and says so"
base
treefp "$D" > "$S/before.fp"
hg -- bash -c "printf f1 >> $D/f"
TX=$(newest)
chattr +i "$D/f"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || { chattr -i "$D/f"; die "expected exit 3, got $rc"; }
grep -q "/f  (changed in step .*)  \[CONFLICT: flags changed after the session" "$S/out" || { chattr -i "$D/f"; die "flag conflict not reported"; }
rc=0; rb "$TX" --force > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || { chattr -i "$D/f"; die "--force: expected exit 0, got $rc"; }
grep -q "/f  (changed in step .*)  \[forced: flags changed after the session .*; immutable/append-only cleared\]" "$S/out" || die "--force does not say it cleared the flag"
treefp "$D" | diff "$S/before.fp" - || die "--force did not restore f"

echo "--- moved only, edited after the session: moved back with the edit, said"
base
hg -- bash -c "mv $D/f $D/f.moved"
TX=$(newest)
printf 'later\n' >> "$D/f.moved"
rc=0; rb "$TX" --dry-run > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "dry run: expected exit 0, got $rc"
grep -q "move back $D/f.moved -> $D/f  (moved back with changes made after the session: content, ctime " "$S/out" || die "dry run: no note on the move back"
rc=0; env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin sh "$STATE/tx/$TX/rollback.sh" --dry-run > "$S/out" 2>&1 || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "rollback.sh --dry-run: expected exit 0, got $rc"
grep -q "move back $D/f.moved -> $D/f  (moved back with changes made after the session: content, ctime " "$S/out" || die "rollback.sh dry run: no note"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "expected exit 0, got $rc"
grep -q "move back $D/f.moved -> $D/f  \[done\]  (moved back with changes made after the session: content, ctime " "$S/out" || die "rollback: no note"
[ "$(cat "$D/f")" = "$(printf 'f0\nlater')" ] && [ ! -e "$D/f.moved" ] || die "not moved back with the edit"
"$HG_BIN" show --state-dir "$STATE" "$TX" > /dev/null || die "show"

echo "--- the same with rollback.sh"
base
hg -- bash -c "mv $D/g $D/g.moved"
TX=$(newest)
printf 'later\n' >> "$D/g.moved"
rc=0; env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "rollback.sh: expected exit 0, got $rc"
grep -q "move back $D/g.moved -> $D/g  \[done\]  (moved back with changes made after the session: content, ctime " "$S/out" || die "rollback.sh: no note"
[ "$(cat "$D/g")" = "$(printf 'g0\nlater')" ] || die "rollback.sh: not moved back with the edit"
echo "rb-conflict ok"

echo "--- a move back over the session's file, that file changed after the session"
# debconf's rotation leaves the session's file at f; the move back of the
# original displaces it, so it must be as the session left it.
for tool in binary sh; do
    base
    treefp "$D" > "$S/before.fp"
    hg -- bash -c "printf f1 >> $D/f; mv $D/f $D/g; printf n > $D/f.new; mv $D/f.new $D/f"
    TX=$(newest)
    printf 'later\n' >> "$D/f"
    if [ $tool = binary ]; then run() { rb "$TX" "$@"; }; else run() { env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin sh "$STATE/tx/$TX/rollback.sh" "$@" 2>&1; }; fi
    rc=0; run > "$S/out" || rc=$?
    cat "$S/out"
    [ $rc = 3 ] || die "$tool: expected exit 3, got $rc"
    grep -q "move back $D/g -> $D/f  (over the session's file)  \[CONFLICT: content changed after the session (ctime " "$S/out" || die "$tool: no conflict on the displaced file"
    grep -q "restore   $D/f  (changed in step 0)  \[CONFLICT, cannot be forced: depends on the conflict at $D/f\]" "$S/out" || die "$tool: the restore does not name the conflict it depends on"
    [ "$(cat "$D/f")" = "$(printf 'nlater')" ] || die "$tool: changed something"
    rc=0; run --force > "$S/out" || rc=$?
    cat "$S/out"
    [ $rc = 0 ] || die "$tool --force: expected exit 0, got $rc"
    treefp "$D" | diff "$S/before.fp" - || die "$tool --force: not the original state"
done
