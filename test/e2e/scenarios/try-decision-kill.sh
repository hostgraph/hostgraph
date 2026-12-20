# A kill between a try's decision and its first action, both ways (phase
# 3 step 5, A; decision.zig):
# 1. `confirm` killed right after its decision (--test-crash-at
#    after-decision): the watcher follows it (the `confirmed` record,
#    `recovered`, the marker removed); nothing is rolled back, also past
#    the deadline.
# 2. The same with the watcher stopped first: `rollback --unattended
#    boot` (what the boot runs) follows the decision: exit 0, "was
#    confirmed at", nothing rolled back, the marker removed.
# 3. The watcher killed right after its decision (`expired`): systemd
#    restarts it, the new one follows the decision and rolls back; a
#    `confirm` after the decision says "too late" and exits non-zero.
source "$E2E/lib.sh"
setup try-decision-kill
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-decision-kill/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
F=$E/f

newtx() { ls -t "$STATE/tx" | while read -r t; do grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" || { echo "$t"; break; }; done; }
rbcount() { grep -l "\"rolls_back\":\"$1\"" "$STATE"/tx/*/meta.json 2>/dev/null | wc -l; }
nrec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" || true; }
waitgone() { local i=0; while [ -e "$ARMED/$1" ]; do i=$((i + 1)); [ $i -lt 600 ] || die "$2: the marker of $1 stays"; sleep 0.1; done; }
waitclock() { local i=0; until grep -q '"type":"clock"' "$STATE/tx/$1/try.jsonl" 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || die "$2: no clock"; sleep 0.1; done; }
journal() { journalctl --sync 2>/dev/null; journalctl -u "hostgraph-try-$(echo "$1" | tail -c 7).service" -o cat --no-pager; }

# 1. confirm killed after its decision; the watcher follows.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 6000 -- sh -c "echo new > $F" > "$S/t1.out" 2>&1 || { cat "$S/t1.out"; die "1: try failed"; }
TX=$(newtx)
waitclock "$TX" 1
rc=0; "$HG_BIN" confirm "$TX" --from-any --test-crash-at after-decision > "$S/c1.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/c1.out"; die "1: confirm not killed after the decision (exit $rc)"; }
grep -qx kind=confirmed "$STATE/tx/$TX/decision" || die "1: no confirmed decision"
waitgone "$TX" 1
TS=$(sed -n 's/^ts=//p' "$STATE/tx/$TX/decision")
python3 - "$STATE/tx/$TX/try.jsonl" <<'EOF' || die "1: try.jsonl"
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
c = [r for r in recs if r["type"] == "confirmed"]
assert len(c) == 1 and c[0].get("recovered") == "watcher", c
assert not [r for r in recs if r["type"] in ("expired", "rolled_back")], recs
EOF
journal "$TX" | grep -q "was confirmed at $TS" || { journal "$TX"; die "1: the watcher did not say it followed the confirmation"; }
sleep 7   # past the deadline
[ "$(cat "$F")" = new ] || die "1: the file was rolled back"
[ "$(rbcount "$TX")" = 0 ] || die "1: a rollback ran"
echo "1: confirm killed after its decision: the watcher followed it ($TS)"

# 2. The watcher stopped, confirm killed after its decision; the boot's
#    rollback follows the decision.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 20000 -- sh -c "echo new > $F" > "$S/t2.out" 2>&1 || { cat "$S/t2.out"; die "2: try failed"; }
TX=$(newtx)
waitclock "$TX" 2
systemctl stop "hostgraph-try-$(echo "$TX" | tail -c 7).service"
rc=0; "$HG_BIN" confirm "$TX" --from-any --test-crash-at after-decision > "$S/c2.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/c2.out"; die "2: confirm not killed (exit $rc)"; }
TS=$(sed -n 's/^ts=//p' "$STATE/tx/$TX/decision")
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended boot > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb2.out"; die "2: rollback --unattended boot exit $rc"; }
grep -q "was confirmed at $TS (confirm); nothing to roll back" "$S/rb2.out" || { cat "$S/rb2.out"; die "2: no follow message"; }
[ ! -e "$ARMED/$TX" ] || die "2: the marker stays"
[ "$(cat "$F")" = new ] && [ "$(rbcount "$TX")" = 0 ] || die "2: rolled back"
[ "$(nrec "$TX" confirmed)" = 1 ] && [ "$(nrec "$TX" expired)" = 0 ] || die "2: records"
echo "2: the watcher stopped: rollback --unattended boot followed the confirmation"

# 3. The watcher killed after its decision (expired); its restart follows;
#    a late confirm says too late.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 2000 --test-crash-at watcher-after-decision -- sh -c "echo new > $F" > "$S/t3.out" 2>&1 || { cat "$S/t3.out"; die "3: try failed"; }
TX=$(newtx)
i=0; until [ -e "$STATE/tx/$TX/decision" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "3: no decision"; sleep 0.1; done
grep -qx kind=expired "$STATE/tx/$TX/decision" || die "3: not expired"
rc=0; "$HG_BIN" confirm "$TX" --from-any --state-dir "$STATE" > "$S/c3.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "too late" "$S/c3.out" || { cat "$S/c3.out"; die "3: confirm after the decision (exit $rc)"; }
waitgone "$TX" 3
[ "$(cat "$F")" = orig ] || die "3: not rolled back"
[ "$(rbcount "$TX")" = 1 ] || die "3: $(rbcount "$TX") rollbacks"
[ "$(nrec "$TX" expired)" = 1 ] && [ "$(nrec "$TX" confirmed)" = 0 ] && [ "$(nrec "$TX" rolled_back)" = 1 ] || die "3: records"
journal "$TX" > "$S/j3.txt"
grep -q "watcher killed after the decision" "$S/j3.txt" && grep -q "rolling back (unattended)" "$S/j3.txt" || { cat "$S/j3.txt"; die "3: journal"; }
# A later confirm still says what happened.
rc=0; "$HG_BIN" confirm "$TX" --state-dir "$STATE" > "$S/c3b.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "too late: rolled back at" "$S/c3b.out" || { cat "$S/c3b.out"; die "3: confirm of a finished try (exit $rc)"; }
echo "3: the watcher killed after its decision: restarted, it rolled back; confirm: $(head -n 1 "$S/c3b.out")"
echo "try-decision-kill: ok"
