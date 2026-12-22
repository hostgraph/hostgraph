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
#   2  no E, rollback.sh by hand: its record next to the script, marked
#      finished at its end; a rerun and the binary take their own
#   3  E is the rollback's stop of a leftover (case 2), the binary
#   4  the same killed between the two steps (after-rename:0), resumed
#      by `hostgraph recover`: the record is read, not taken again
#   5  the same resumed by rollback.sh --pending: the rollback's own
#      script, not one an older version left in the session's directory
#   6  the same with its end_record gone: refused (exit 2, nothing
#      changed) by the binary, its dry run, rollback.sh --pending and at
#      boot (a person is needed); the version that started it is named
#   7  a rollback killed before its first change, without a record: it has
#      not started: it starts normally
#   8  a session with `final` events: no record, and its interrupted
#      rollback resumes without one (what alpha.1 leaves)
#   9  rollback.sh by hand stops what the session left running first: its
#      last writes are the session's
#   10 rollback.sh killed between the steps: its record is not finished:
#      `hostgraph rollback` goes on with it, then it is gone
#   11 rollback.sh without nanoseconds (its mktemp fails): every object
#      "cannot tell", --force; the binary reads that record
#   12 a rollback killed after the stop, before its plan ("planned": false),
#      then its script --pending takes the record, moves the file and
#      fails: the binary goes on with that record
#   13 the same, continued as the script itself advises, by hand without
#      --pending: the same record, not a second one; then `completed`
#   14 a rollback to a checkpoint without its record: the way out names
#      the checkpoint and the state dir, in the binary and the script
#   15 the session's last rename was logged and never happened (it failed;
#      a crash before the syscall is the same): the file is judged where
#      it is, and goes back, by the binary and the script
#   16 leg 13 with an unattended rollback: by hand it stays unattended
# Across a real reboot (case 3): the crash test's end-record modes
# (test/crash/node.sh).
source "$E2E/lib.sh"
setup rb-end-record
PENDING=/var/lib/hostgraph/pending
SX='import os,sys; os.setxattr(sys.argv[1], "user.x", b"1")'
CLEANUP_HOOK='pkill -f "^sleep 6[0-9][0-9]$" 2>/dev/null; pkill -f "^python3 $S/w.py" 2>/dev/null; grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'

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

# rec_meta NAME RID BY CASE: the rollback's meta.json end_record
# and its end_record file.
rec_meta() {
    python3 - "$STATE/tx/$2/meta.json" "$STATE/tx/$2/end_record" "$3" "$4" <<'PY' || die "$1: the end record"
import json, sys
m = json.load(open(sys.argv[1]))
er = m["end_record"]
assert er["taken_by"] == sys.argv[3], er
assert er["objects"] >= 1 and er["changed"] == 0 and er["missing"] == 0, er
assert m["session_end"]["case"] == sys.argv[4], m["session_end"]
body = open(sys.argv[2]).read().split("\n")
head = dict(l.split("=", 1) for l in body if "=" in l and "|" not in l)
assert head["v"] == "1" and head["taken_by"] == sys.argv[3] and head["case"] == sys.argv[4], head
# The pass's time: in the record, and the same in meta.json whichever run
# wrote it (a resume reads it).
assert head["ms"].isdigit() and er["ms"] == int(head["ms"]), (head, er)
assert body[-2] == "end", body[-3:]
assert any("|s|file|" in l for l in body), body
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
rec_meta 1 "$(newest_rb)" hostgraph last_event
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
[ ! -e "$F" ] || die "2: the record is not marked finished"
F=$F.finished
[ -f "$F" ] || die "2: no $F"
grep -qx "taken_by=rollback.sh" "$F" && grep -Eqx "ms=[0-9]+" "$F" && grep -qx "case=last_event" "$F" && grep -qx end "$F" || die "2: $F: $(cat "$F")"
grep -q "^[0-9]*|s|file|420|0|0|5|" "$F" || die "2: $F has no state of the file: $(cat "$F")"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/two2.out" 2>&1 || rc=$?
cat "$S/two2.out"
[ $rc = 0 ] || die "2: the rerun: exit $rc"
grep -q "taken by this run before its first change" "$S/two2.out" || die "2: the rerun went on with a finished record"
grep -q "^nothing to do: every step is already done" "$S/two2.out" || die "2: the rerun"
back 2r
rc=0; rb "$TX" --dry-run > "$S/two3.out" 2>&1 || rc=$?
cat "$S/two3.out"
[ $rc = 0 ] && grep -q "taken by this rollback before its first change" "$S/two3.out" || die "2: the binary went on with a finished record (exit $rc)"
echo "2: no E, rollback.sh: every step done; its record finished: a later rollback takes its own"

# -- 3: E by the stop, the binary
session three A
rc=0; rb "$TX" > "$S/three.out" 2>&1 || rc=$?
cat "$S/three.out"
[ $rc = 0 ] || die "3: rollback exit $rc"
grep -q ": 3 steps done, 0 already done, 0 skipped" "$S/three.out" || die "3: not every step done"
back 3
rec_meta 3 "$(newest_rb)" hostgraph stopped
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
rec_meta 4 "$RID" hostgraph stopped
echo "4: killed between the steps, resumed by recover: judged by the record taken at the start"

# -- 5: the same, resumed by rollback.sh --pending
session five A
# What an older version left there must not run.
printf '#!/bin/sh\necho OLD SCRIPT\nexit 99\n' > "$STATE/tx/$TX/rollback.sh"
rc=0; rb "$TX" --test-crash-at after-rename:0 > "$S/five.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/five.out"; die "5: not killed at after-rename:0 (exit $rc)"; }
RID=$(newest_rb)
cp "$STATE/tx/$RID/end_record" "$S/five.rec"
grep -qx "rollback_sh=.*/tx/$RID/rollback.sh" "$PENDING/$RID" || die "5: the marker does not name the rollback's own script: $(cat "$PENDING/$RID")"
grep -q "^echo OLD SCRIPT" "$STATE/tx/$TX/rollback.sh" || die "5: the session's script was replaced"
rc=0; sh "$(sed -n 's/^rollback_sh=//p' "$PENDING/$RID")" --pending "$PENDING/$RID" > "$S/five.sh.out" 2>&1 || rc=$?
cat "$S/five.sh.out"
[ $rc = 0 ] || die "5: rollback.sh --pending exit $rc"
! grep -q SKIPPED "$S/five.sh.out" || die "5: a step skipped"
grep -q "taken by hostgraph before its first change" "$S/five.sh.out" || die "5: rollback.sh did not read the record"
cmp -s "$S/five.rec" "$STATE/tx/$RID/end_record" || die "5: the record was taken again"
[ -f "$STATE/tx/$RID/completed" ] || die "5: no completed"
back 5
echo "5: resumed by rollback.sh --pending: judged by the binary's record"

# -- 6: its record gone: refused
session six A
rc=0; rb "$TX" --test-crash-at after-rename:0 > "$S/six.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/six.out"; die "6: not killed at after-rename:0 (exit $rc)"; }
RID=$(newest_rb); RX=$STATE/tx/$RID
mv "$RX/end_record" "$S/six.rec"
cp "$RX/meta.json" "$S/six.meta"
treefp "$D/t" > "$S/six.fp"
refused() { # NAME RC FILE: exit 2, the version named, nothing changed
    cat "$3"
    [ "$2" = 2 ] || die "6: $1: exit $2, want 2"
    grep -q "started by hostgraph $V, changed something and has no record of the session's end state ($RX/end_record).*nothing was changed" "$3" || die "6: $1: the refusal"
    treefp "$D/t" | diff "$S/six.fp" - >&2 || die "6: $1: the tree changed"
    [ ! -e "$RX/end_record" ] || die "6: $1: a record was made"
}
V=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["supervisor"]["version"])' "$RX/meta.json")
rc=0; rb "$TX" > "$S/six.a" 2>&1 || rc=$?
refused "this version" $rc "$S/six.a"
grep -q "it was removed since; put it back to go on" "$S/six.a" || die "6: no way out (this version's)"
sed -i "s/\"version\":\"$V\"/\"version\":\"0.0.9-older\"/" "$RX/meta.json"
V=0.0.9-older
rc=0; rb "$TX" --dry-run > "$S/six.b" 2>&1 || rc=$?
refused "dry run" $rc "$S/six.b"
rc=0; rb "$TX" > "$S/six.c" 2>&1 || rc=$?
refused "an older version's" $rc "$S/six.c"
grep -q "Finish it with hostgraph 0.0.9-older (HOSTGRAPH below: the path of that version.s binary, from its release)" "$S/six.c" && grep -q "HOSTGRAPH rollback --state-dir $STATE ${TX##*-} --force" "$S/six.c" || die "6: no way out (an older version's)"
[ -f "$PENDING/$RID" ] || die "6: a person's run removed the marker"
cp "$PENDING/$RID" "$S/six.marker"
rc=0; sh "$RX/rollback.sh" --pending "$PENDING/$RID" > "$S/six.d" 2>&1 || rc=$?
refused "rollback.sh --pending" $rc "$S/six.d"
[ ! -e "$PENDING/$RID" ] && grep -qx exit_code=2 "$RX/needs_person" || die "6: rollback.sh: a person is needed"
rm "$RX/needs_person"; cp "$S/six.marker" "$PENDING/$RID"
rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/six.e" 2>&1 || rc=$?
refused "at boot" $rc "$S/six.e"
[ ! -e "$PENDING/$RID" ] && grep -qx exit_code=2 "$RX/needs_person" || die "6: at boot: a person is needed"
# The record put back: it goes on.
cp "$S/six.meta" "$RX/meta.json"; cp "$S/six.rec" "$RX/end_record"
rc=0; rb "$TX" > "$S/six.f" 2>&1 || rc=$?
cat "$S/six.f"
[ $rc = 0 ] || die "6: with the record back: exit $rc"
back 6
echo "6: a rollback that changed something without a record: refused everywhere, at boot a person is needed"

# -- 7: killed before its first change, no record: it starts normally
session seven A
rc=0; rb "$TX" --test-crash-at before-units > "$S/seven.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/seven.out"; die "7: not killed at before-units (exit $rc)"; }
RID=$(newest_rb)
rm "$STATE/tx/$RID/end_record"
rc=0; rb "$TX" > "$S/seven.res" 2>&1 || rc=$?
cat "$S/seven.res"
[ $rc = 0 ] || die "7: exit $rc"
! grep -q "^resuming" "$S/seven.res" || die "7: resumed, although nothing had started"
back 7
rec_meta 7 "$RID" hostgraph stopped
echo "7: no record and no change: started normally, the record taken at the start"

# -- 8: a session with `final` events needs no record
D=$S/eight; mkdir -p "$D/t"; STATE=$S/state/eight; export STATE
echo orig > "$D/t/a"; touch -d '2021-03-04 05:06:07' "$D/t/a" "$D/t"
treefp "$D/t" > "$D/before.fp"
hg -- sh -c "mv $D/t/a $D/t/b && python3 -c '$SX' $D/t/b" > "$D/trace.out" 2>&1 || die "8: session"
TX=$(hg_newtx)
grep -q '"op":"final"' "$STATE/tx/$TX/events.jsonl" || die "8: no final events"
rc=0; rb "$TX" --test-crash-at after-rename:0 > "$S/eight.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/eight.out"; die "8: not killed at after-rename:0 (exit $rc)"; }
RID=$(newest_rb)
[ ! -e "$STATE/tx/$RID/end_record" ] || die "8: an end record beside final events"
rc=0; rb "$TX" > "$S/eight.res" 2>&1 || rc=$?
cat "$S/eight.res"
[ $rc = 0 ] && grep -q "^resuming rollback" "$S/eight.res" || die "8: the resume: exit $rc"
back 8
[ ! -e "$STATE/tx/$RID/end_record" ] || die "8: the resume made a record"
echo "8: a session with final events: resumed without a record"

# -- 9: rollback.sh stops the session's processes first
# w.py FILE: writes on through a file opened in the session, and once more
# when it is told to stop. Every 2 ms: a dry run, which stops nothing,
# always finds a write between its judgment and its check of the step.
cat > "$S/w.py" <<'PY'
import signal, sys, time
f = open(sys.argv[1], "a")
def bye(*_):
    f.write("bye"); f.flush(); sys.exit(0)
signal.signal(signal.SIGTERM, bye)
while True:
    f.write("x"); f.flush(); time.sleep(0.002)
PY
writer() { # NAME: a session that left w.py writing to t/a, crashed
    D=$S/$1; rm -rf "$D"; mkdir -p "$D/t"
    echo orig > "$D/t/a"; touch -d '2021-03-04 05:06:07' "$D/t/a" "$D/t"
    treefp "$D/t" > "$D/before.fp"
    STATE=$S/state/$1; export STATE
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "python3 $S/w.py $D/t/a & sleep 1; sleep 600" > "$D/trace.out" 2>&1 &
    local sup=$!
    sleep 2.5; kill -9 $sup; wait $sup 2> /dev/null || true
    TX=$(hg_newtx)
    rb "$TX" --script > /dev/null
}
writer nine
rc=0; sh "$STATE/tx/$TX/rollback.sh" --dry-run > "$S/nine.dry" 2>&1 || rc=$?
cat "$S/nine.dry"
[ $rc = 0 ] && grep -q "still in its cgroup, stopped first by a run: .*(python3)" "$S/nine.dry" || die "9: dry run (exit $rc)"
grep -q "^dry run: 1 to do, 0 already done, 0 conflicts" "$S/nine.dry" || die "9: the dry run's end"
grep -q python3 <(ps -o comm= -p "$(tr '\n' ',' < "/sys/fs/cgroup/hostgraph/$TX/cgroup.procs" | sed 's/,$//')") || die "9: the dry run stopped it"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/nine.out" 2>&1 || rc=$?
cat "$S/nine.out"
[ $rc = 0 ] && ! grep -q SKIPPED "$S/nine.out" || die "9: rollback.sh exit $rc"
grep -q "its end is .*: a rollback emptied the session's cgroup" "$S/nine.out" || die "9: E is not the stop"
grep -qx "case=stopped" "$STATE/tx/$TX/rollback.sh.end_record.finished" && grep -qx "case=stopped" "$STATE/tx/$TX/session_end" || die "9: E in its files"
back 9
rc=0; rb "$TX" > "$S/nine.rb" 2>&1 || rc=$?
cat "$S/nine.rb"
[ $rc = 0 ] || die "9: hostgraph rollback after it: exit $rc"
# The binary: the same (E is past what they wrote on SIGTERM).
writer ninec
rb "$TX" > "$S/ninec.rb" 2>&1 || { cat "$S/ninec.rb"; die "9: the binary"; }
back 9c
# Run from inside the session's cgroup: refused.
writer nineb
rc=0; sh -c 'echo $$ > /sys/fs/cgroup/hostgraph/'"$TX"'/cgroup.procs; exec sh "$0"' "$STATE/tx/$TX/rollback.sh" > "$S/nineb.out" 2>&1 || rc=$?
cat "$S/nineb.out"
[ $rc = 2 ] && grep -q "this shell is a process of the session" "$S/nineb.out" || die "9: run inside the session: exit $rc"
rb "$TX" > "$S/nineb.rb" 2>&1 || { cat "$S/nineb.rb"; die "9: the binary after the refusal"; }
back 9b
echo "9: rollback.sh: what the session left running stopped first, its writes the session's"

# -- 10: rollback.sh killed between the steps, continued by the binary
session ten L
rb "$TX" --script > /dev/null
mkdir "$S/bin"
cat > "$S/bin/mv" <<'SH'
#!/bin/sh
/usr/bin/mv "$@" || exit
case "$*" in *"/t/b "*"/t/a") kill -9 $PPID ;; esac
SH
chmod 755 "$S/bin/mv"
rc=0; PATH="$S/bin:$PATH" sh "$STATE/tx/$TX/rollback.sh" > "$S/ten.sh" 2>&1 || rc=$?
cat "$S/ten.sh"
[ $rc = 137 ] && [ -e "$D/t/a" ] || die "10: the script was not killed after the move (exit $rc)"
F=$STATE/tx/$TX/rollback.sh.end_record
[ -f "$F" ] || die "10: no record"
rc=0; rb "$TX" > "$S/ten.out" 2>&1 || rc=$?
cat "$S/ten.out"
[ $rc = 0 ] && grep -q "taken by rollback.sh before its first change" "$S/ten.out" || die "10: exit $rc"
# The directory's times: a script run by hand records no decision on them,
# so they are decided again and kept (docs/rollback.md).
[ "$(cat "$D/t/a")" = orig ] && [ "$(ls -A "$D/t")" = a ] && [ "$(stat -c %Y "$D/t/a")" = "$(date -d '2021-03-04 05:06:07' +%s)" ] || die "10: the file is not as before"
rec_meta 10 "$(newest_rb)" rollback.sh last_event
[ ! -e "$F" ] || die "10: the script's record is left for a later rollback"
echo "10: an interrupted rollback.sh: hostgraph rollback goes on with its record"

# -- 11: a record without times
session eleven L
rb "$TX" --script > /dev/null
rc=0; TMPDIR=/nonexistent sh "$STATE/tx/$TX/rollback.sh" --force > "$S/eleven.sh.out" 2>&1 || rc=$?
cat "$S/eleven.sh.out"
[ $rc = 0 ] || die "11: rollback.sh --force without mktemp: exit $rc"
F=$STATE/tx/$TX/rollback.sh.end_record
grep -q '^[0-9]*|c|no_ns|-$' "$F.finished" || die "11: the record: $(cat "$F.finished")"
# As if it had been interrupted.
mv "$F.finished" "$F"
rc=0; rb "$TX" --dry-run > "$S/eleven.out" 2>&1 || rc=$?
cat "$S/eleven.out"
[ $rc = 0 ] && grep -q "taken by rollback.sh before its first change" "$S/eleven.out" || die "11: the binary does not read the record (exit $rc)"
grep -q "^dry run: 0 to do, .*, 0 conflicts" "$S/eleven.out" || die "11: the dry run after rollback.sh"
echo "11: rollback.sh without nanoseconds: the binary reads its record"

# -- 12 and 13: the record rollback.sh --pending took, before the binary planned
# midway NAME: the rollback stops the leftover and is killed; its script
# --pending (the boot's fallback) records the end, moves the file, then a
# step fails: a person is needed, the marker is gone.
mkdir "$S/bin12"
cat > "$S/bin12/setfattr" <<'SH'
#!/bin/sh
exit 1
SH
cat > "$S/bin12/mv" <<'SH'
#!/bin/sh
case "$*" in *"/t/b "*"/t/a") : > "$MOVED"; exec /usr/bin/mv "$@" ;; esac
case "$*" in *"/t/a") [ ! -e "$MOVED" ] || exit 1 ;; esac
exec /usr/bin/mv "$@"
SH
chmod 755 "$S"/bin12/*
midway() {
    session "$1" A
    rc=0; rb "$TX" ${MW:-} --test-crash-at after-stop > "$S/$1.out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/$1.out"; die "$1: not killed at after-stop (exit $rc)"; }
    RID=$(newest_rb); RX=$STATE/tx/$RID
    [ ! -e "$RX/end_record" ] && grep -Eq '"planned": ?false' "$RX/meta.json" || die "$1: the rollback has planned"
    rm -f "$S/$1.moved"
    rc=0; MOVED=$S/$1.moved PATH="$S/bin12:$PATH" sh "$RX/rollback.sh" --pending "$PENDING/$RID" > "$S/$1.sh" 2>&1 || rc=$?
    cat "$S/$1.sh"
    [ $rc = 1 ] && [ -e "$D/t/a" ] && [ ! -e "$D/t/b" ] || die "$1: the script did not fail after the move (exit $rc)"
    [ -f "$RX/end_record" ] && [ ! -e "$PENDING/$RID" ] && grep -qx exit_code=1 "$RX/needs_person" || die "$1: no record, or no person needed"
    cp "$RX/end_record" "$S/$1.rec"
}
midway twelve
rc=0; rb "$TX" > "$S/twelve.res" 2>&1 || rc=$?
cat "$S/twelve.res"
[ $rc = 0 ] && grep -q "taken by this rollback before its first change" "$S/twelve.res" && ! grep -q SKIPPED "$S/twelve.res" || die "12: exit $rc"
rec_meta 12 "$RID" rollback.sh stopped
cmp -s "$S/twelve.rec" "$RX/end_record" || die "12: the record was taken again"
[ "$(cat "$D/t/a")" = orig ] && ! python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$D/t/a" 2> /dev/null || die "12: the file is not as before"
echo "12: the record its script took before the binary planned: hostgraph rollback goes on with it"

midway thirteen
grep -q "sh $RX/rollback.sh or 'hostgraph rollback --state-dir $STATE ${TX##*-}' continues it" "$S/thirteen.sh" || die "13: the advice"
rc=0; sh "$RX/rollback.sh" > "$S/thirteen.res" 2>&1 || rc=$?
cat "$S/thirteen.res"
[ $rc = 0 ] && grep -q "goes on with rollback $RID, which did not finish" "$S/thirteen.res" && ! grep -q SKIPPED "$S/thirteen.res" || die "13: exit $rc"
cmp -s "$S/thirteen.rec" "$RX/end_record" || die "13: the record was taken again"
[ ! -e "$RX/rollback.sh.end_record" ] && [ ! -e "$RX/rollback.sh.end_record.finished" ] || die "13: a second record"
[ -f "$RX/completed" ] && [ ! -e "$RX/needs_person" ] || die "13: the rollback is not recorded as completed"
[ "$(cat "$D/t/a")" = orig ] && ! python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$D/t/a" 2> /dev/null || die "13: the file is not as before"
# It is over: the script run again is a rollback of its own.
rc=0; sh "$RX/rollback.sh" --dry-run > "$S/thirteen.again" 2>&1 || rc=$?
! grep -q "goes on with rollback" "$S/thirteen.again" || { cat "$S/thirteen.again"; die "13: a finished rollback is continued"; }
echo "13: continued by its script by hand, as it advises: the same record, then completed"

# -- 14: to a checkpoint
D=$S/fourteen; rm -rf "$D"; mkdir -p "$D/t"; echo orig > "$D/t/a"
STATE=$S/state/fourteen; export STATE
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo one > $D/t/a; $HG_BIN checkpoint one; mv $D/t/a $D/t/b; python3 -c '$SX' $D/t/b; sleep 1; sleep 3" > "$D/trace.out" 2>&1 &
sup=$!
tn=0; until python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$D/t/b" 2> /dev/null; do tn=$((tn + 1)); [ $tn -lt 100 ] || die "14: the session did not get ready"; sleep 0.1; done
sleep 1; kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
TX=$(hg_newtx)
rc=0; rb "$TX" --to 1 --force --test-crash-at after-rename:0 > "$S/fourteen.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/fourteen.out"; die "14: not killed at after-rename:0 (exit $rc)"; }
RID=$(newest_rb); RX=$STATE/tx/$RID
rm "$RX/end_record"
sed -i 's/"supervisor":{\(.*\)"version":"[^"]*"/"supervisor":{\1"version":"0.0.9-older"/' "$RX/meta.json"
rc=0; rb "$TX" --to 1 > "$S/fourteen.a" 2>&1 || rc=$?
cat "$S/fourteen.a"
[ $rc = 2 ] && grep -q "HOSTGRAPH rollback --state-dir $STATE ${TX##*-} --to 1 --force" "$S/fourteen.a" || die "14: the way out (binary), exit $rc"
rc=0; sh "$RX/rollback.sh" --pending "$PENDING/$RID" > "$S/fourteen.b" 2>&1 || rc=$?
cat "$S/fourteen.b"
[ $rc = 2 ] && grep -q "'hostgraph rollback --state-dir $STATE ${TX##*-} --to 1 --force' finishes it" "$S/fourteen.b" || die "14: the way out (script), exit $rc"
echo "14: a rollback to a checkpoint without its record: the way out names the checkpoint"

# -- 15: a last rename that never happened
norename() { # NAME
    D=$S/$1; rm -rf "$D"; mkdir -p "$D/t"; echo orig > "$D/t/a"
    STATE=$S/state/$1; export STATE
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo new > $D/t/a; setpriv --reuid 65534 --clear-groups python3 -c 'import os; os.rename(\"$D/t/a\", \"$D/t/b\")'; sleep 1; sleep 3" > "$D/trace.out" 2>&1 &
    local sup=$! i
    for i in $(seq 100); do grep -q PermissionError "$D/trace.out" && break; sleep 0.1; done
    sleep 0.5; kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
    TX=$(hg_newtx)
    grep -q "\"op\":\"rename\".*$D/t/b" "$STATE/tx/$TX/events.jsonl" || die "$1: the rename was not logged"
    [ -e "$D/t/a" ] && [ ! -e "$D/t/b" ] || die "$1: the rename happened"
}
norename fifteen
rb "$TX" --script > /dev/null
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/fifteen.sh" 2>&1 || rc=$?
cat "$S/fifteen.sh"
[ $rc = 0 ] && [ "$(cat "$D/t/a")" = orig ] || die "15: rollback.sh exit $rc"
norename fifteenb
rc=0; rb "$TX" > "$S/fifteen.rb" 2>&1 || rc=$?
cat "$S/fifteen.rb"
[ $rc = 0 ] && [ "$(cat "$D/t/a")" = orig ] || die "15: rollback exit $rc"
echo "15: a rename logged but never done: the file judged where it is, put back"

# -- 16: unattended, continued by its script by hand
MW="--unattended expired" midway sixteen
rc=0; sh "$RX/rollback.sh" > "$S/sixteen.res" 2>&1 || rc=$?
cat "$S/sixteen.res"
[ $rc = 0 ] && grep -q "^unattended: as the interrupted rollback started (access objects forced)" "$S/sixteen.res" || die "16: exit $rc"
[ "$(cat "$D/t/a")" = orig ] && [ -f "$RX/completed" ] || die "16: not rolled back"
echo "16: an unattended rollback continued by hand stays unattended"
