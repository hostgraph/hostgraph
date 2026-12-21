# An armed `try` of an earlier boot (phase 3 step 5; recover ->
# armedOfEarlierBoots): the boot follows its decision. The armed marker's
# boot is changed to stand for an earlier boot (the session's own boot
# stays this one: E is not case `boot` here; test/boot/try-crash.sh does
# that at a real boot); `hostgraph recover` stands for the boot units.
# 1. An `expired` decision already made (the watcher killed after it, its
#    restart stopped): recover picks it up and rolls back; one `expired`
#    record, `rolled_back` by recover.
# 2. A `confirmed` decision (confirm killed after it, the watcher
#    stopped): recover follows it: nothing rolled back, the marker gone,
#    `confirmed` recovered by the boot.
# 3. No decision (the watcher stopped before the deadline): recover takes
#    it (`expired`, by the boot) and rolls back.
source "$E2E/lib.sh"
setup try-boot
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-boot/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
F=$E/f
FAKE=00000000-0000-4000-8000-000000000000

newtx() { ls -t "$STATE/tx" | while read -r t; do grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" || { echo "$t"; break; }; done; }
rbcount() { grep -l "\"rolls_back\":\"$1\"" "$STATE"/tx/*/meta.json 2>/dev/null | wc -l; }
nrec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" || true; }
unit() { echo "hostgraph-try-$(echo "$1" | tail -c 7).service"; }
waitclock() { local i=0; until grep -q '"type":"clock"' "$STATE/tx/$1/try.jsonl" 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || die "$2: no clock"; sleep 0.1; done; }
fakeboot() { sed -i "s/^boot=.*/boot=$FAKE/" "$ARMED/$1"; grep -qx "boot=$FAKE" "$ARMED/$1" || die "$2: marker"; }
recover() { "$HG_BIN" recover > "$S/rec-$1.out" 2>&1 || { cat "$S/rec-$1.out"; die "$1: recover failed"; }; }

# 1. expired, already decided.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 2000 --test-crash-at watcher-after-decision -- sh -c "echo new > $F" > "$S/t1.out" 2>&1 || { cat "$S/t1.out"; die "1: try failed"; }
TX=$(newtx)
i=0; until [ -e "$STATE/tx/$TX/decision" ]; do i=$((i + 1)); [ $i -lt 1000 ] || die "1: no decision"; sleep 0.01; done
systemctl stop "$(unit "$TX")"
systemctl is-active --quiet "$(unit "$TX")" && die "1: the watcher's restart came first (timing)"
[ "$(rbcount "$TX")" = 0 ] || die "1: the restarted watcher rolled back first (timing)"
grep -qx kind=expired "$STATE/tx/$TX/decision" || die "1: not expired"
fakeboot "$TX" 1
[ "$(cat "$F")" = new ] || die "1: rolled back before recover"
recover 1
grep -q "try ${TX: -6} was armed in an earlier boot and not confirmed: rollback" "$S/rec-1.out" || { cat "$S/rec-1.out"; die "1: recover did not start it"; }
[ "$(cat "$F")" = orig ] || { cat "$S/rec-1.out"; die "1: not rolled back"; }
[ ! -e "$ARMED/$TX" ] || die "1: the marker stays"
[ "$(nrec "$TX" expired)" = 1 ] && [ "$(nrec "$TX" rolled_back)" = 1 ] && [ "$(nrec "$TX" confirmed)" = 0 ] || die "1: records"
grep -q '"type":"rolled_back".*"by":"recover"' "$STATE/tx/$TX/try.jsonl" || die "1: rolled_back not by recover"
grep -qx "by=watcher" "$STATE/tx/$TX/decision" || die "1: the decision changed"
echo "1: an expired decision picked up by recover: rolled back"

# 2. confirmed, the confirm killed after its decision.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 30000 -- sh -c "echo new > $F" > "$S/t2.out" 2>&1 || { cat "$S/t2.out"; die "2: try failed"; }
TX=$(newtx)
waitclock "$TX" 2
systemctl stop "$(unit "$TX")"
rc=0; "$HG_BIN" confirm "$TX" --from-any --test-crash-at after-decision > "$S/c2.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/c2.out"; die "2: confirm not killed (exit $rc)"; }
fakeboot "$TX" 2
recover 2
grep -q "try ${TX: -6} was confirmed at .* (confirm); nothing to roll back" "$S/rec-2.out" || { cat "$S/rec-2.out"; die "2: no follow message"; }
[ "$(cat "$F")" = new ] && [ "$(rbcount "$TX")" = 0 ] || die "2: rolled back"
[ ! -e "$ARMED/$TX" ] || die "2: the marker stays"
grep -q '"type":"confirmed".*"recovered":"recover (boot)"' "$STATE/tx/$TX/try.jsonl" || die "2: confirmed not recovered by the boot"
echo "2: a confirmed decision followed by recover: kept"

# 3. no decision.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 30000 -- sh -c "echo new > $F" > "$S/t3.out" 2>&1 || { cat "$S/t3.out"; die "3: try failed"; }
TX=$(newtx)
waitclock "$TX" 3
systemctl stop "$(unit "$TX")"
fakeboot "$TX" 3
[ ! -e "$STATE/tx/$TX/decision" ] || die "3: decided already"
recover 3
grep -qx "by=recover (boot)" "$STATE/tx/$TX/decision" && grep -qx kind=expired "$STATE/tx/$TX/decision" || die "3: the boot did not decide"
# The rollback it begins is unattended from its first pass: conflicts
# skipped, in its marker (what rollback.sh --pending reads) and meta.json.
grep -q "resuming rollback .* of ${TX: -6} (state dir .*, skip_conflicts" "$S/rec-3.out" || { cat "$S/rec-3.out"; die "3: not resumed with conflicts skipped"; }
[ "$(cat "$F")" = orig ] || { cat "$S/rec-3.out"; die "3: not rolled back"; }
[ ! -e "$ARMED/$TX" ] && [ "$(nrec "$TX" expired)" = 1 ] && [ "$(nrec "$TX" rolled_back)" = 1 ] || die "3: marker or records"
echo "3: no decision: the boot took it and rolled back"
echo "try-boot: ok"
