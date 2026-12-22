# rollback --to N|LABEL (phase 2, step 7). A session with two checkpoints
# and a file held open for writing across both (writes through the fd are
# not syscalls the filter sees: the checkpoint saves the file's state).
# The test fingerprints the tree at each checkpoint (the session waits for
# it). Then: --to 2, --to "port changed" (from the state --to 2 left), a
# full rollback; each leaves the tree as it was at that point. A rollback
# to a later point after that is refused. A path whose state at the
# checkpoint was not saved (over --max-copy-size) is a conflict --force
# does not override; after a partial --to, a full rollback goes on from
# what it left.
# A file the session inherited open for writing (the runner's log) is
# held at the checkpoint, and left alone by --to as by a full rollback.
# rollback.sh --to N and rollback-to-N.sh do the same without the binary.
# An interrupted --to is resumed by recover, or finished by the script its
# pending marker names (the boot unit's fallback without the binary); a
# full rollback after that plans from the state the script left (and
# finds a change made after it).
source "$E2E/lib.sh"
setup rb-checkpoint

# cpsession DIR: the session; $S/NAME.cp1, $S/NAME.cp2: fingerprints at the
# checkpoints, DIR.before before it, DIR.end after it. Sets TX.
cpsession() {
    local d=$1 n
    mkdir -p "$d/conf.d"
    printf 'listen 80\n' > "$d/site.conf"
    printf 'a\n' > "$d/conf.d/a.conf"
    printf 'legacy\n' > "$d/legacy.conf"
    printf 'held\n' > "$d/held.txt"
    touch -h -d '2021-03-04 05:06:07.123456789' "$d"/* "$d"/conf.d/* "$d/conf.d" "$d"
    treefp "$d" > "$d.before"
    rm -f "$S/go1" "$S/go2"
    local was
    was=$(ls "$STATE/tx" 2>/dev/null | LC_ALL=C sort | tail -n 1) || was=
    # Output through a pipe: a file the session holds open across a
    # checkpoint is saved there, and --to would put it back.
    (set -o pipefail; hg -- bash -c "cd $d
sed -i s/80/8080/ site.conf
exec 3>>held.txt
echo one >&3
$HG_BIN checkpoint 'port changed'
until [ -e $S/go1 ]; do sleep 0.05; done
echo two >&3
mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
echo extra >> site.conf
rm legacy.conf
$HG_BIN checkpoint second
until [ -e $S/go2 ]; do sleep 0.05; done
echo three >&3
echo new > new.conf
chmod 600 conf.d.old/a.conf
exec 3>&-" 2>&1 | cat > "$S/session.out") &
    local pid=$! i=0 t
    # This session's transaction (not the one before it).
    until t=$(ls "$STATE/tx" 2>/dev/null | LC_ALL=C sort | tail -n 1) && [ -n "$t" ] && [ "$t" != "$was" ]; do
        i=$((i + 1))
        [ $i -lt 600 ] || { cat "$S/session.out"; die "the session did not start"; }
        sleep 0.05
    done
    for n in 1 2; do
        i=0
        until [ "$(grep -c '"op":"checkpoint"' "$STATE/tx/$t/events.jsonl" 2>/dev/null)" -ge $n ] 2>/dev/null; do
            i=$((i + 1))
            [ $i -lt 600 ] || { cat "$S/session.out"; die "no checkpoint $n"; }
            sleep 0.05
        done
        treefp "$d" > "$S/${d##*/}.cp$n"
        touch "$S/go$n"
    done
    wait $pid || { cat "$S/session.out"; die "session failed"; }
    TX=$t
    treefp "$d" > "$d.end"
    cmp -s "$S/${d##*/}.cp1" "$S/${d##*/}.cp2" && die "nothing changed between the checkpoints"
    cmp -s "$S/${d##*/}.cp2" "$d.end" && die "nothing changed after checkpoint 2"
    return 0
}

same() { # DIR FP: the tree is as in FP
    treefp "$1" | diff "$2" - >&2 || die "tree differs from $2"
}

echo "=== binary: --to 2, --to LABEL, full"
D=$E/one
cpsession "$D"
T=${TX##*-}
[ -x "$STATE/tx/$TX/rollback-to-1.sh" ] && [ -x "$STATE/tx/$TX/rollback-to-2.sh" ] || die "no rollback-to-N.sh"
dash -n "$STATE/tx/$TX/rollback-to-1.sh" || die "dash -n rejects rollback-to-1.sh"

rc=0; rb "$TX" --to 9 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "has no checkpoint 9 (checkpoints: 1, 2)" "$S/o" || die "--to 9: exit $rc"
rc=0; rb "$TX" --to nosuch > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "has no checkpoint labelled nosuch" "$S/o" || die "--to nosuch: exit $rc"

echo "--- --to 2"
rc=0; rb "$TX" --to 2 --dry-run > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "--to 2 --dry-run exit $rc"
grep -q "^rollback plan for $T (trace, root, started .*) to checkpoint 2 \"second\": " "$S/o" || die "--to 2 header"
grep -q "^  restore   $D/held.txt  (changed in step [0-9]*)  (saved while held open for writing: may contain part of a write)" "$S/o" || die "held.txt not marked"
same "$D" "$D.end"
rc=0; rb "$TX" --to 2 > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "--to 2 exit $rc"
grep -q "^rolled back $T to checkpoint 2: " "$S/o" || die "--to 2 summary"
same "$D" "$S/${D##*/}.cp2"
R1=$(basename "$(txdir)")
export TX R1
"$HG_BIN" list --state-dir "$STATE" --json | python3 -c '
import json, os, sys
rows = {r["txid"]: r for r in json.load(sys.stdin)}
tx, r1 = os.environ["TX"], os.environ["R1"]
assert rows[tx]["status"] == "rolled back to checkpoint 2", rows[tx]
assert rows[r1]["command"] == "rollback " + tx.rsplit("-", 1)[1] + " --to 2", rows[r1]
assert rows[r1]["actions"] > 0, rows[r1]
' || die "list after --to 2"
# The table: the plan's actions, the whole command.
n=$(sed -n 's/.*"summary":{"steps":\([0-9]*\).*/\1/p' "$STATE/tx/$R1/meta.json")
"$HG_BIN" list --state-dir "$STATE" | grep -q "^${R1##*-} .* $n  *[0-9]*  rollback ${TX##*-} --to 2\$" || die "list row of $R1 (actions $n)"
"$HG_BIN" show --state-dir "$STATE" "$TX" | grep -q "^rolled back to checkpoint 2 by $R1" || die "show after --to 2"
rc=0; rb "$TX" --to second > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 0 ] && grep -q 'nothing to do: every step is already done' "$S/o" || die "--to second again: exit $rc"

echo "--- --to 'port changed' (after --to 2)"
rc=0; rb "$TX" --to 'port changed' -v > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "--to 1 exit $rc"
grep -q "^rolling back $T (trace, root, started .*) to checkpoint 1 \"port changed\": " "$S/o" || die "--to 1 header"
grep -q "^  restore   $D/held.txt  .*saved while held open for writing" "$S/o" || die "held.txt not marked (--to 1)"
same "$D" "$S/${D##*/}.cp1"
R2=$(basename "$(txdir)")
# Its plan is not the session's rollback.sh: it wrote its own, which finds
# everything done.
dash -n "$STATE/tx/$R2/rollback.sh" || die "dash -n rejects $R2's rollback.sh"
rc=0; sh "$STATE/tx/$R2/rollback.sh" --dry-run > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] && grep -q 'dry run: 0 to do, [0-9]* already done, 0 conflicts' "$S/o" || die "$R2's rollback.sh: exit $rc"

# Forward again (to checkpoint 2) is refused behind the --to 1.
rc=0; rb "$TX" --to 2 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "was already rolled back to checkpoint 1 \"port changed\" (rollback ${R2##*-}); going to a later checkpoint would redo changes" "$S/o" || die "--to 2 after --to 1: exit $rc"

echo "--- full (after --to 1)"
rc=0; rb "$TX" > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "full exit $rc"
same "$D" "$D.before"
rc=0; rb "$TX" --to 2 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "was already rolled back fully" "$S/o" || die "--to 2 after full: exit $rc"
rc=0; rb "$TX" > "$S/o" || rc=$?
[ $rc = 0 ] && grep -q 'nothing to do' "$S/o" || die "full again: exit $rc"

export TX R1 R2
pycheck <<'PY'
import json, os
st = os.path.dirname(tx.dir)
def meta(t): return json.load(open(os.path.join(st, t, 'meta.json')))
m1, m2, m3 = meta(env('R1')), meta(env('R2')), tx.meta
assert m1['to_checkpoint']['n'] == 2 and m1['to_checkpoint']['label'] == 'second', m1
assert m1['command'][-2:] == ['--to', '2'], m1['command']
assert m2['to_checkpoint']['n'] == 1 and m2['to_checkpoint']['label'] == 'port changed', m2
assert m3['to_checkpoint'] is None and m3['rolls_back'] == env('TX'), m3
for m in (m1, m2, m3):
    assert m['status'] == 'finished' and m['summary']['mismatches'] == 0, m
assert m1['to_checkpoint']['seq'] > m2['to_checkpoint']['seq'], (m1, m2)
PY

echo "=== a state the checkpoint did not save; partial --to"
D2=$E/two
mkdir -p "$D2"
printf 'x\n' > "$D2/f"
head -c 4096 /dev/zero > "$D2/big"
hg --max-copy-size 1024 -- bash -c "cd $D2; echo a >> f; $HG_BIN checkpoint one; echo b >> f; echo more >> big" || die "session 2"
TX2=$(basename "$(txdir)")
rc=0; rb "$TX2" --to 1 > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 3 ] || die "--to 1 over an uncaptured state: exit $rc"
grep -q "^  keep      $D2/big  REFUSED: its state at the checkpoint was not saved: .*\[CONFLICT, cannot be forced" "$S/o" || die "big not refused"
grep -q "(open for writing since before the session, never restored)" "$S/o" || die "inherited log not reported"
# --force does not override it: the run goes on without that path.
rc=0; rb "$TX2" --to 1 --force --dry-run > "$S/o" || rc=$?
cat "$S/o"; grep -q "^  keep      $D2/big  .*cannot be forced" "$S/o" || die "--force --dry-run: big not refused"
rc=0; rb "$TX2" --to 1 --skip-conflicts > "$S/o" || rc=$?
cat "$S/o"; [ $rc = 4 ] || die "--to 1 --skip-conflicts: exit $rc"
[ "$(cat "$D2/f")" = "$(printf 'x\na')" ] || die "f not as at the checkpoint"
rc=0; rb "$TX2" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] && [ "$(cat "$D2/f")" = x ] || die "full after a partial --to: exit $rc, f: $(cat "$D2/f")"
grep -q "^  $D2/big  (original not saved" "$S/o" || die "full after a partial --to: big not named"

echo "=== rollback.sh --to"
D3=$E/three
cpsession "$D3"
T3=$TX
X=$STATE/tx/$T3
rc=0; sh "$X/rollback.sh" --to nosuch > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "has no checkpoint labelled 'nosuch'" "$S/o" || die "rollback.sh --to nosuch: exit $rc"
rc=0; sh "$X/rollback-to-1.sh" --to 2 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "rollback-to-1.sh rolls back to checkpoint 1 only" "$S/o" || die "rollback-to-1.sh --to 2: exit $rc"
rc=0; sh "$X/rollback.sh" --to second > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "rollback.sh --to second: exit $rc"
grep -q "to checkpoint 2 \"second\": .*by rollback.sh" "$S/o" || die "rollback.sh --to header"
grep -q "^rolled back ${T3##*-} to checkpoint 2: " "$S/o" || die "rollback.sh --to summary"
same "$D3" "$S/${D3##*/}.cp2"
rc=0; sh "$X/rollback-to-2.sh" > "$S/o" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q 'nothing to do' "$S/o" || { cat "$S/o"; die "rollback-to-2.sh again: exit $rc"; }
# The script keeps no record: further back from the state it left is a
# conflict (docs/rollback.md -> Limits).
rc=0; sh "$X/rollback.sh" --to 1 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 3 ] || die "rollback.sh --to 1 after rollback.sh --to 2: exit $rc, expected conflicts"
same "$D3" "$S/${D3##*/}.cp2"
echo "=== interrupted --to: recover, and the boot unit's fallback without the binary"
D4=$E/four
cpsession "$D4"
T4=$TX
marker() { grep -lx "rolls_back=$T4" /var/lib/hostgraph/pending/* 2>/dev/null | head -n 1; }
rc=0; rb "$T4" --to 2 --test-crash-at after-wal:1 > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/o"; die "--to 2 with a failpoint: exit $rc, expected a kill"; }
M=$(marker); [ -n "$M" ] || die "no pending marker"
grep -qx "to=2" "$M" || { cat "$M"; die "marker without to=2"; }
grep -qx "rollback_sh=.*/tx/[^/]*/rollback.sh" "$M" && ! grep -qx "rollback_sh=.*/tx/$T4/rollback.sh" "$M" || { cat "$M"; die "marker does not name the rollback's own script"; }
rc=0; rb "$T4" --to 1 > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "did not finish: resume it first ('hostgraph recover', or 'hostgraph rollback ${T4##*-} --to 2')" "$S/o" || die "--to 1 while --to 2 is unfinished: exit $rc"
rc=0; "$HG_BIN" recover > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] && grep -q "resuming rollback .* to checkpoint 2 \"second\"" "$S/o" || die "recover: exit $rc"
same "$D4" "$S/${D4##*/}.cp2"
[ -z "$(marker)" ] || die "marker left after recover"

rc=0; rb "$T4" --to 1 --test-crash-at after-wal:0 > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/o"; die "--to 1 with a failpoint: exit $rc, expected a kill"; }
M=$(marker); [ -n "$M" ] || die "no pending marker (--to 1)"
SH=$(sed -n 's/^rollback_sh=//p' "$M")
rc=0; sh "$STATE/tx/$T4/rollback.sh" --pending "$M" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 2 ] && grep -q "is for $SH, not" "$S/o" || die "the session's rollback.sh took a --to marker: exit $rc"
rc=0; sh "$SH" --pending "$M" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "$SH --pending: exit $rc"
same "$D4" "$S/${D4##*/}.cp1"
[ -z "$(marker)" ] || die "marker left after rollback.sh --pending"
[ -f "$(dirname "$SH")/completed" ] || die "no completed record"
# The script records nothing; the binary rebuilds the --to 1 plan, finds
# its steps done and plans the full rollback from the state it left
# (after --to 2 by the binary: a mixed chain).
rc=0; rb "$T4" --dry-run -v > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] && grep -q "dry run: [1-9][0-9]* to do, [0-9]* already done, 0 conflicts" "$S/o" || die "full --dry-run after a --to finished by rollback.sh: exit $rc"
grep -q "^  from the state rollback [0-9a-f]* (to checkpoint 1 \"port changed\") left, finished by rollback.sh" "$S/o" || die "no note on the rebuilt state"
same "$D4" "$S/${D4##*/}.cp1"
rc=0; rb "$T4" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "full after a --to finished by rollback.sh: exit $rc"
same "$D4" "$D4.before"
rc=0; rb "$T4" > "$S/o" 2>&1 || rc=$?
[ $rc = 0 ] && grep -q 'nothing to do' "$S/o" || { cat "$S/o"; die "full again (four): exit $rc"; }

echo "=== a --to finished by rollback.sh, then changed: the full rollback finds the change"
D6=$E/six
cpsession "$D6"
T6=$TX
marker() { grep -lx "rolls_back=$T6" /var/lib/hostgraph/pending/* 2>/dev/null | head -n 1; }
rc=0; rb "$T6" --to 1 --test-crash-at after-wal:0 > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/o"; die "--to 1 with a failpoint (six): exit $rc, expected a kill"; }
M=$(marker); [ -n "$M" ] || die "no pending marker (six)"
SH=$(sed -n 's/^rollback_sh=//p' "$M")
rc=0; sh "$SH" --pending "$M" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "$SH --pending (six): exit $rc"
same "$D6" "$S/${D6##*/}.cp1"
# The --to 1 plan's step for site.conf is no longer done: site.conf keeps
# the state the session left as expected, which it does not have.
echo local >> "$D6/site.conf"
rc=0; rb "$T6" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 3 ] && grep -q "^  [a-z]* *$D6/site.conf  .*CONFLICT" "$S/o" || die "full after a changed --to by rollback.sh: exit $rc, expected a conflict on site.conf"
echo "=== a --to interrupted after its end pass, its utimes lost: the next rollback still finds its finals"
# x/f is appended to after the checkpoint (no entry change in x): --to
# puts f back through a temp file, which changes x, and its end pass puts
# x's times back (a group-committed utimes). The binary is killed right
# after that pass, and its log cut before the pass's first utimes: what a
# crash can leave (the log is a prefix). The resumed run finds x's times
# already right; it must still record x's `final`, else the full
# rollback after it sees x as changed after the session (its ctime is
# the first run's) and keeps x's times (seen in the --to crash test).
D5=$E/five
mkdir -p "$D5/x"
printf 'f\n' > "$D5/x/f"
touch -d '2021-03-04 05:06:07.123456789' "$D5/x/f" "$D5/x" "$D5"
treefp "$D5" > "$S/five.before"
hg -- bash -c "touch $D5/x/new; $HG_BIN checkpoint cp > /dev/null; printf more >> $D5/x/f" > /dev/null 2>&1 || die "session five failed"
T5=$(basename "$(txdir)")
rc=0; rb "$T5" --to 1 --test-crash-at after-end-times > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/o"; die "--to 1 with after-end-times: exit $rc, expected a kill"; }
R5=$(basename "$(txdir)")
[ "$R5" != "$T5" ] || die "no rollback transaction (five)"
L=$STATE/tx/$R5/events.jsonl
n=$(grep -n '"op":"utimes","path":"'"$D5"'/x"' "$L" | grep -v '"rb_step"' | head -n 1 | cut -d: -f1)
[ -n "$n" ] || { cat "$L"; die "no end-pass utimes of x in the --to log"; }
head -n $((n - 1)) "$L" > "$L.cut" && mv "$L.cut" "$L"
rc=0; "$HG_BIN" recover > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "recover (five): exit $rc"
grep -q '"op":"final","path":"'"$D5"'/x"' "$L" || die "the resumed --to recorded no final for x"
rc=0; rb "$T5" > "$S/o" 2>&1 || rc=$?
cat "$S/o"; [ $rc = 0 ] || die "full after the resumed --to: exit $rc"
grep -q "$D5/x .*its times are kept" "$S/o" && die "full rollback kept x's times"
treefp "$D5" | diff "$S/five.before" - >&2 || die "five: tree differs from before the session"
echo "rb-checkpoint ok"
