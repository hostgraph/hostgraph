# A rollback that changed nothing and says so leaves no pending marker
# (docs/rollback.md -> Stops and the marker): with one, the next boot
# would roll the session back although nobody asked again. Decided by
# whether the rollback's log holds an action. A file the rollback must
# write before its first change is made unwritable (a directory stands
# there, or at its temp name), after the stop of what the session left running has
# written the marker:
#   1  a crashed session, its end state cannot be recorded: exit 1,
#      "this run changed nothing", no marker; `recover` finds nothing; the
#      cause gone, `rollback` goes on with the same rollback
#   2  a session with `final` events, the marker cannot be written again:
#      the same ("nothing was changed")
#   3  unattended, the end state can be read but not written (chattr +i;
#      one that cannot be read does not stop it: rb-end-unread): nobody
#      runs it again: deferred (exit 5, why in `deferred`), the marker
#      stays, the next run finishes it
#   4  a rollback killed after its first change, then as 2: something was
#      changed: the marker stays, `recover` finishes it
#   5  a rollback killed after the stop, the next run stops on a conflict:
#      nothing changed: no marker
source "$E2E/lib.sh"
setup rb-marker-unchanged
PENDING=/var/lib/hostgraph/pending
CLEANUP_HOOK='chattr -i "$S"/state/*/tx/*/end_state 2> /dev/null; pkill -f "^python3 $S/left.py" 2>/dev/null; rmdir $PENDING/.*.tmp 2>/dev/null; grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
# What the session leaves running: it takes 2 s to end on SIGTERM.
cat > "$S/left.py" <<'EOF'
import os, signal, sys, time
def term(*_):
    time.sleep(2)
    os._exit(0)
signal.signal(signal.SIGTERM, term)
open(sys.argv[1], "w").close()
while True:
    time.sleep(1)
EOF

# session LEG K|F: a.conf and b.conf changed, a leftover running; K: the
# supervisor is killed.
session() {
    L=$1 D=$S/$1
    mkdir -p "$D/t"
    echo orig > "$D/t/a.conf"; echo orig > "$D/t/b.conf"
    STATE=$S/state/$1; export STATE
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo session > $D/t/a.conf; echo session > $D/t/b.conf; python3 $S/left.py $D/ready > /dev/null 2>&1 & sleep 1" > "$D/trace.out" 2>&1 &
    SUP=$!
    local i=0
    until [ -e "$D/ready" ] && grep -q '"leftover_pids"' "$STATE"/tx/*/meta.json 2> /dev/null; do
        i=$((i + 1)); [ $i -lt 200 ] || { cat "$D/trace.out"; die "$L: the session did not get ready"; }; sleep 0.1
    done
    TX=$(hg_newtx)
    [ "$2" = F ] || { sleep 1; kill -9 $SUP; wait $SUP 2> /dev/null || true; }
}
marker() { grep -lx "rolls_back=$TX" $PENDING/* 2> /dev/null | head -n 1 || true; }
# run record|fixed|marker OPTS...: the rollback, its temp file blocked while it
# stops the leftover; BLOCK is what stands there, RID the rollback.
run() {
    local what=$1 i=0 pid; shift
    rb "$TX" "$@" > "$D/run.out" 2>&1 &
    pid=$!
    until M=$(marker) && [ -n "$M" ]; do
        i=$((i + 1)); [ $i -lt 100 ] || { cat "$D/run.out"; die "$L: no marker during the stop"; }; sleep 0.02
    done
    RID=${M##*/}
    BLOCK=$STATE/tx/$TX/end_state
    [ "$what" != marker ] || BLOCK=$PENDING/.$RID.tmp
    if [ "$what" = fixed ]; then
        i=0; until [ -s "$BLOCK" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "$L: no end_state during the stop"; sleep 0.02; done
        chattr +i "$BLOCK" || skip "no chattr +i on this filesystem"
    elif [ -e "$BLOCK" ]; then
        # Written before the stop: only what the stop cannot change.
        sed "s/^/$L: before the stop: /" "$BLOCK"
        ! grep -v "^v=1$\||c|left|\||c|last|" "$BLOCK" || bad "$L: judged before the stop"
        mv "$BLOCK" "$D/had"
    fi
    [ "$what" = fixed ] || mkdir "$BLOCK"
    rc=0; wait $pid || rc=$?
    sed "s/^/$L: /" "$D/run.out"
    [ "$(cat "$D/t/a.conf" "$D/t/b.conf")" = "session
session" ] || die "$L: something was changed"
}
finish() { # CMD...: with the cause gone, the same rollback finishes
    if [ -d "$BLOCK" ]; then rmdir "$BLOCK"; else chattr -i "$BLOCK"; fi
    [ ! -e "$D/had" ] || mv "$D/had" "$BLOCK"
    rc=0; "$@" > "$D/again.out" 2>&1 || rc=$?
    sed "s/^/$L: /" "$D/again.out"
    [ $rc = 0 ] || bad "$L: again: exit $rc"
    [ "$(cat "$D/t/a.conf" "$D/t/b.conf")" = "orig
orig" ] || bad "$L: again: not rolled back"
    [ -z "$(marker)" ] || bad "$L: again: the marker is left"
    [ "$(ls "$STATE/tx" | wc -l)" = 2 ] || bad "$L: again: a second rollback transaction"
}

for x in "1 K record this run changed nothing" "2 F marker nothing was changed"; do
    set -- $x; says=${x#* * * }
    session $1 $2
    run $3
    [ $rc = 1 ] || bad "$1: exit $rc, want 1"
    grep -q "$says" "$D/run.out" || bad "$1: does not say: $says"
    ! grep -q "without the file" "$D/run.out" || bad "$1: end_state cannot be written, and it promises to go on without it"
    grep -q "nothing else was changed (rollback ${RID##*-} continues it)" "$D/run.out" || bad "$1: does not say that the processes were stopped"
    [ -z "$(marker)" ] || bad "$1: nothing was changed, but the marker is left: the next boot rolls back"
    "$HG_BIN" recover > "$D/recover.out" 2>&1 || true
    grep -q session "$D/t/a.conf" || bad "$1: recover rolled it back"
    [ "$(cat "$D/t/a.conf")" = orig ] || finish rb "$TX"
done

session 3 K
run fixed --unattended expired
[ $rc = 5 ] || bad "3: exit $rc, want 5 (deferred)"
! grep -q "without the file" "$D/run.out" || bad "3: end_state cannot be written, and it promises to go on without it"
grep -q "end_state" "$STATE/tx/$TX/deferred" 2> /dev/null || bad "3: \`deferred\` does not say why"
[ -n "$(marker)" ] || bad "3: the marker is gone: a machine error drops the rollback"
# Run again every 10 s: the same reason is said once, then every 5 minutes
# (the time it was last said is `deferred`'s mtime), with nothing else.
again() { rc=0; rb "$TX" --unattended expired > "$D/retry.out" 2>&1 || rc=$?; [ $rc = 5 ] || bad "3: retry: exit $rc, want 5"; }
for i in 1 2; do again; [ ! -s "$D/retry.out" ] || bad "3: retry $i says it again ($(wc -l < "$D/retry.out") lines)"; done
touch -d "6 minutes ago" "$STATE/tx/$TX/deferred"
again; grep -q "unattended rollback deferred" "$D/retry.out" || bad "3: after 5 minutes nothing is said"
echo "another reason" > "$STATE/tx/$TX/deferred"
again; grep -q "unattended rollback deferred" "$D/retry.out" || bad "3: a new reason is not said"
finish rb "$TX" --unattended expired
grep -q "was not confirmed in time: rolling back" "$D/again.out" && grep -q "rolled back $(echo "$TX" | tail -c 7)" "$D/again.out" || bad "3: the retry that rolls back does not say so"

session 4 F
rc=0; rb "$TX" --test-crash-at before-rb-done:0 > "$D/crash.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$D/crash.out"; die "4: not killed after its first change (exit $rc)"; }
M=$(marker); [ -n "$M" ] || die "4: no marker after the kill"
RID=${M##*/} BLOCK=$PENDING/.${M##*/}.tmp; mkdir "$BLOCK"
rc=0; rb "$TX" > "$D/run.out" 2>&1 || rc=$?
sed 's/^/4: /' "$D/run.out"
[ $rc = 1 ] || bad "4: exit $rc, want 1"
[ -n "$(marker)" ] || bad "4: it changed something before: the marker must stay"
finish "$HG_BIN" recover

# Killed after the stop, before its plan: an interruption, the marker
# stays. The run that goes on with it stops on a conflict, having changed
# nothing: it goes.
session 5 F
rc=0; rb "$TX" --test-crash-at after-stop > "$D/crash.out" 2>&1 || rc=$?
[ $rc = 137 ] && [ -n "$(marker)" ] || { cat "$D/crash.out"; die "5: exit $rc, or no marker after the kill"; }
echo admin > "$D/t/a.conf"
rc=0; rb "$TX" > "$D/run.out" 2>&1 || rc=$?
sed 's/^/5: /' "$D/run.out"
[ $rc = 3 ] || bad "5: exit $rc, want 3"
grep -q "stopped before changing anything" "$D/run.out" || bad "5: does not say that nothing was changed"
[ -z "$(marker)" ] || bad "5: a conflict, nothing changed, but the marker is left"
[ "$(cat "$D/t/a.conf")" = admin ] || bad "5: the admin's edit is gone"

[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "nothing changed: no marker; unattended: deferred, the marker stays; something changed: it stays"
