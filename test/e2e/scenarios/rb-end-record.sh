# The session's missing end record (phase 3 step 7; docs/rollback.md ->
# The session's end): a session without `final` events renames a file
# that existed before it (a -> b), then gives it an xattr; its supervisor
# is killed. The plan moves b back to a, then restores a. The move changes
# the object's ctime, so a rollback that judged the restore by time again
# skipped it as "changed after the session" (the alpha.1 bug,
# docs/releases/v0.2.0.md). The rollback now takes the end record itself,
# once, before its first change, and every step is judged by state.
#   1  no E (the session's last event), the binary: all steps done; a
#      change after the session (chmod) is a conflict (exit 3, nothing
#      changed), --force puts it back
#   2  no E, rollback.sh by hand: its record next to the script; a rerun
#      reuses it
#   3  E is the rollback's stop of a leftover (case 2), the binary
#   4  the same killed between the two steps (after-rename:0), resumed
#      by `hostgraph recover`: the record is read, not taken again
#   5  the same resumed by rollback.sh --pending
#   6  a rollback started by a binary without the record (an older
#      build, zig-out/bin/hostgraph-old: test/remote.sh builds it), killed
#      between the steps, resumed by this one: the record built at the
#      resume, what that rollback acted on counting as the session's
#   7  rollback.sh without nanoseconds (its mktemp fails): every object
#      "cannot tell", --force; the binary reads that record (it was once
#      "malformed or cut", refused for ever)
# Across a real reboot (case 3): the crash test's end-record modes
# (test/crash/node.sh).
source "$E2E/lib.sh"
setup rb-end-record
PENDING=/var/lib/hostgraph/pending
SX='import os,sys; os.setxattr(sys.argv[1], "user.x", b"1")'
CLEANUP_HOOK='pkill -f "^sleep 6[0-9][0-9]$" 2>/dev/null; grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'

# session NAME CASE: $S/NAME/t/a renamed to b, then b given user.x, in a
# session whose supervisor is then killed. CASE L: its last commands end
# by themselves (no E: the last event). CASE A: a leftover runs (the
# rollback's stop of it is E).
session() {
    D=$S/$1
    rm -rf "$D"; mkdir -p "$D/t"
    echo orig > "$D/t/a"
    touch -d '2021-03-04 05:06:07' "$D/t/a" "$D/t"
    treefp "$D/t" > "$D/before.fp"
    # $S/state/NAME: the cleanup finds the crashed session's cgroup there
    # (rollback.sh does not remove it).
    STATE=$S/state/$1; export STATE
    local tail="sleep 1 && sleep 3"
    [ "$2" = A ] && tail="sleep 6$((RANDOM % 90 + 10))"
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "mv $D/t/a $D/t/b && python3 -c '$SX' $D/t/b && $tail" > "$D/trace.out" 2>&1 &
    local sup=$! i
    for i in $(seq 100); do
        python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$D/t/b" 2> /dev/null && break
        sleep 0.1
    done
    sleep 1
    kill -9 "$sup"
    wait "$sup" 2> /dev/null || true
    [ "$2" = L ] && sleep 4
    TX=$(hg_newtx)
    [ -n "$TX" ] || die "$1: no session"
    ! grep -q '"op":"final"' "$STATE/tx/$TX/events.jsonl" || die "$1: the session has final events"
}

back() { # NAME: the tree is as before the session
    treefp "$D/t" | diff "$D/before.fp" - >&2 || die "$1: the tree is not as before"
}

newest_rb() { ls "$STATE/tx" | LC_ALL=C sort | tail -n 1; }

# rec_meta NAME RID BY CASE AT_RESUME: the rollback's meta.json end_record
# and its end_record file.
rec_meta() {
    python3 - "$STATE/tx/$2/meta.json" "$STATE/tx/$2/end_record" "$3" "$4" "$5" <<'PY' || die "$1: the end record"
import json, sys
m = json.load(open(sys.argv[1]))
er = m["end_record"]
assert er["taken_by"] == sys.argv[3] and er["at_resume"] == (sys.argv[5] == "1"), er
assert er["objects"] >= 1 and er["changed"] == 0 and er["missing"] == 0, er
assert m["session_end"]["case"] == sys.argv[4], m["session_end"]
body = open(sys.argv[2]).read().split("\n")
head = dict(l.split("=", 1) for l in body if "=" in l and "|" not in l)
assert head["v"] == "1" and head["taken_by"] == sys.argv[3] and head["case"] == sys.argv[4], head
assert head["at_resume"] == sys.argv[5], head
# The pass's time: in the record, and the same in meta.json whichever run
# wrote it (a resume reads it).
assert head["ms"].isdigit() and er["ms"] == int(head["ms"]), (head, er)
assert body[-2] == "end", body[-3:]
assert sys.argv[5] == "1" or any("|s|file|" in l for l in body), body
PY
}

# -- 1: no E, the binary
session one L
rc=0; rb "$TX" --dry-run > "$S/one.dry" 2>&1 || rc=$?
cat "$S/one.dry"
[ $rc = 0 ] || die "1: dry run exit $rc"
grep -q "^dry run: 3 to do, 0 already done, 0 conflicts" "$S/one.dry" || die "1: dry run"
rc=0; rb "$TX" > "$S/one.out" 2>&1 || rc=$?
cat "$S/one.out"
[ $rc = 0 ] || die "1: rollback exit $rc"
grep -q ": 3 steps done, 0 already done, 0 skipped" "$S/one.out" || die "1: not every step done"
grep -q "^the session's end state, not recorded by the session: taken by this rollback before its first change, .*; 1 object judged, 0 changed after its end, 0 not found where it left them; steps judge by it, not by time$" "$S/one.out" ||
    die "1: the report does not say who took the end record"
back 1
rec_meta 1 "$(newest_rb)" hostgraph last_event 0
echo "1: no E: every step done, judged by the end record"

# A change after the session is still a conflict (judged once, by ctime).
session onec L
chmod 600 "$D/t/b"
rc=0; rb "$TX" > "$S/onec.out" 2>&1 || rc=$?
cat "$S/onec.out"
[ $rc = 3 ] || die "1c: a change after the session: exit $rc"
grep -q "restore .*\[CONFLICT: changed after the session's last event (ctime " "$S/onec.out" || die "1c: no conflict on the restore"
[ -e "$D/t/b" ] && [ ! -e "$D/t/a" ] || die "1c: something changed"
[ "$(ls "$STATE/tx" | wc -l)" = 1 ] || die "1c: a rollback transaction was made"
rc=0; rb "$TX" --force > "$S/onef.out" 2>&1 || rc=$?
cat "$S/onef.out"
[ $rc = 0 ] || die "1c: --force exit $rc"
grep -q "1 changed after its end" "$S/onef.out" || die "1c: the record does not count the change"
back 1c
echo "1c: a change after the session: a conflict (exit 3, nothing changed); --force puts it back"

# -- 2: no E, rollback.sh by hand
session two L
rb "$TX" --script > /dev/null
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/two.out" 2>&1 || rc=$?
cat "$S/two.out"
[ $rc = 0 ] || die "2: rollback.sh exit $rc"
! grep -q SKIPPED "$S/two.out" || die "2: a step skipped"
grep -q "^the session's end state, not recorded by the session: taken by this run before its first change, .* UTC; 1 object judged, 0 changed after its end, 0 not found where it left them; steps judge by it, not by time$" "$S/two.out" ||
    die "2: the report does not say who took the end record"
back 2
F=$STATE/tx/$TX/rollback.sh.end_record
[ -f "$F" ] || die "2: no $F"
grep -qx "taken_by=rollback.sh" "$F" && grep -Eqx "ms=[0-9]+" "$F" && grep -qx "case=last_event" "$F" && grep -qx end "$F" || die "2: $F: $(cat "$F")"
grep -q "^[0-9]*|s|file|420|0|0|5|" "$F" || die "2: $F has no state of the file: $(cat "$F")"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/two2.out" 2>&1 || rc=$?
cat "$S/two2.out"
[ $rc = 0 ] || die "2: the rerun: exit $rc"
grep -q "taken by rollback.sh before its first change" "$S/two2.out" || die "2: the rerun did not reuse the record"
grep -q "^nothing to do: every step is already done" "$S/two2.out" || die "2: the rerun"
back 2r
echo "2: no E, rollback.sh: every step done; its record next to the script, reused by a rerun"

# -- 3: E by the stop, the binary
session three A
rc=0; rb "$TX" > "$S/three.out" 2>&1 || rc=$?
cat "$S/three.out"
[ $rc = 0 ] || die "3: rollback exit $rc"
grep -q ": 3 steps done, 0 already done, 0 skipped" "$S/three.out" || die "3: not every step done"
back 3
rec_meta 3 "$(newest_rb)" hostgraph stopped 0
echo "3: E by the stop: every step done"

# -- 4: killed between the two steps, resumed by recover
session four A
rc=0; rb "$TX" --test-crash-at after-rename:0 > "$S/four.out" 2>&1 || rc=$?
cat "$S/four.out"
[ $rc = 137 ] || die "4: not killed at after-rename:0 (exit $rc)"
RID=$(newest_rb)
[ -f "$PENDING/$RID" ] || die "4: no marker"
[ -f "$STATE/tx/$RID/end_record" ] || die "4: no end record before the first change"
[ -e "$D/t/a" ] && [ ! -e "$D/t/b" ] || die "4: the move was not done before the kill"
cp "$STATE/tx/$RID/end_record" "$S/four.rec"
rc=0; "$HG_BIN" recover > "$S/four.rec.out" 2>&1 || rc=$?
cat "$S/four.rec.out"
[ $rc = 0 ] || die "4: recover exit $rc"
grep -q "taken by this rollback before its first change" "$S/four.rec.out" || die "4: the resume did not read the record"
cmp -s "$S/four.rec" "$STATE/tx/$RID/end_record" || die "4: the record was taken again"
back 4
rec_meta 4 "$RID" hostgraph stopped 0
echo "4: killed between the steps, resumed by recover: judged by the record taken at the start"

# -- 5: the same, resumed by rollback.sh --pending
session five A
rc=0; rb "$TX" --test-crash-at after-rename:0 > "$S/five.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/five.out"; die "5: not killed at after-rename:0 (exit $rc)"; }
RID=$(newest_rb)
cp "$STATE/tx/$RID/end_record" "$S/five.rec"
rc=0; sh "$STATE/tx/$TX/rollback.sh" --pending "$PENDING/$RID" > "$S/five.sh.out" 2>&1 || rc=$?
cat "$S/five.sh.out"
[ $rc = 0 ] || die "5: rollback.sh --pending exit $rc"
! grep -q SKIPPED "$S/five.sh.out" || die "5: a step skipped"
grep -q "taken by hostgraph before its first change" "$S/five.sh.out" || die "5: rollback.sh did not read the record"
cmp -s "$S/five.rec" "$STATE/tx/$RID/end_record" || die "5: the record was taken again"
[ -f "$STATE/tx/$RID/completed" ] || die "5: no completed"
back 5
echo "5: resumed by rollback.sh --pending: judged by the binary's record"

# -- 6: a rollback started without a record, resumed by this binary
OLD=$(dirname "$HG_BIN")/hostgraph-old
[ -x "$OLD" ] || die "6: no older binary at $OLD (test/remote.sh builds it)"
"$OLD" --version
session six A
rc=0; "$OLD" rollback --state-dir "$STATE" "$TX" --test-crash-at after-rename:0 > "$S/six.out" 2>&1 || rc=$?
cat "$S/six.out"
[ $rc = 137 ] || die "6: the older binary was not killed at after-rename:0 (exit $rc)"
RID=$(newest_rb)
[ ! -e "$STATE/tx/$RID/end_record" ] || die "6: the older binary wrote an end record"
rc=0; rb "$TX" > "$S/six.res.out" 2>&1 || rc=$?
cat "$S/six.res.out"
[ $rc = 0 ] || die "6: the resume: exit $rc"
grep -q "^the session's end state, not recorded by the session: taken at this resume, .* (this rollback started without one: what it had acted on counts as the session's); 1 object judged" "$S/six.res.out" ||
    die "6: the report does not say the record was built at the resume"
back 6
rec_meta 6 "$RID" hostgraph stopped 1
grep -q '^[0-9]*|a$' "$STATE/tx/$RID/end_record" || die "6: no object counted by the log: $(cat "$STATE/tx/$RID/end_record")"
echo "6: started without a record (an older binary), resumed: the record built at the resume"

# -- 7: a record without times
session seven L
rb "$TX" --script > /dev/null
rc=0; TMPDIR=/nonexistent sh "$STATE/tx/$TX/rollback.sh" --force > "$S/seven.sh.out" 2>&1 || rc=$?
cat "$S/seven.sh.out"
[ $rc = 0 ] || die "7: rollback.sh --force without mktemp: exit $rc"
grep -q '^[0-9]*|c|no_ns|-$' "$STATE/tx/$TX/rollback.sh.end_record" || die "7: the record: $(cat "$STATE/tx/$TX/rollback.sh.end_record")"
rc=0; rb "$TX" --dry-run > "$S/seven.out" 2>&1 || rc=$?
cat "$S/seven.out"
[ $rc = 0 ] && grep -q "taken by rollback.sh before its first change" "$S/seven.out" || die "7: the binary does not read the record (exit $rc)"
grep -q "^dry run: 0 to do, .*, 0 conflicts" "$S/seven.out" || die "7: the dry run after rollback.sh"
echo "7: rollback.sh without nanoseconds: the binary reads its record"
