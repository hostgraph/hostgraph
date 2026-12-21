# The watcher does not start (phase 3 step 5; failpoint --test-no-watcher):
# the command never runs, the transaction is `aborted` with no events
# ("no watcher: nothing was run"), the marker is gone. Leg 2: the state
# it is in meanwhile (`arming`, meta.json before the marker).
source "$E2E/lib.sh"
setup try-no-watcher
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=.*/try-no-watcher/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
F=$E/f
echo orig > "$F"
rc=0; "$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 20000 --test-no-watcher -- sh -c "echo new > $F" > "$S/t.out" 2>&1 || rc=$?
[ $rc != 0 ] || { cat "$S/t.out"; die "try succeeded without a watcher"; }
grep -q "no watcher within .*: nothing was run" "$S/t.out" || { cat "$S/t.out"; die "no refusal line"; }
[ "$(cat "$F")" = orig ] || die "the command ran"
TX=$(ls "$STATE/tx" | head -n 1)
[ -n "$TX" ] || die "no transaction"
grep -q '"type":"aborted"' "$STATE/tx/$TX/try.jsonl" || die "not aborted: $(cat "$STATE/tx/$TX/try.jsonl")"
python3 - "$STATE/tx/$TX" <<'PY' || die "events"
import json, os, sys
p = os.path.join(sys.argv[1], "events.jsonl")
evs = [json.loads(l) for l in open(p) if l.strip()] if os.path.exists(p) else []
ops = [e["op"] for e in evs]
assert not [o for o in ops if o not in ("uncaptured",)], ops
PY
[ ! -e "/var/lib/hostgraph/armed/$TX" ] || die "the marker stays"
"$HG_BIN" list --state-dir "$STATE" | grep "${TX: -6}" | grep -q "(aborted)" || { "$HG_BIN" list --state-dir "$STATE"; die "list does not say aborted"; }

# Leg 2: while it waits for the watcher (`arming`, 10 s), the transaction
# is never visible without its meta.json (it appears with it, status
# `arming`, before try.jsonl and the marker); list says `arming`; confirm
# and a person's rollback refuse.
rm -rf "$STATE"; mkdir -p "$STATE"
echo orig > "$F"
"$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 20000 --test-no-watcher -- sh -c "echo new > $F" > "$S/t2.out" 2>&1 &
TP=$!
seen=0; i=0
while kill -0 $TP 2> /dev/null && [ $i -lt 150 ]; do
    for d in "$STATE"/tx/*; do
        [ -d "$d" ] || continue
        [ -e "$d/meta.json" ] || die "$(basename "$d") is visible without its meta.json: $(ls "$d")"
    done
    TX=$(ls "$STATE/tx" 2> /dev/null | head -n 1 || true)
    if [ $seen = 0 ] && [ -n "$TX" ] && [ -e "/var/lib/hostgraph/armed/$TX" ]; then
        seen=1
        grep -q '"status":"arming"' "$STATE/tx/$TX/meta.json" || die "meta.json is not arming: $(cat "$STATE/tx/$TX/meta.json")"
        [ -e "$STATE/tx/$TX/try.jsonl" ] || die "no try.jsonl while armed"
        "$HG_BIN" list --state-dir "$STATE" > "$S/l2.out" 2>&1
        grep "${TX: -6}" "$S/l2.out" | grep -q arming || { cat "$S/l2.out"; die "list does not say arming"; }
        rc=0; "$HG_BIN" confirm "${TX: -6}" > "$S/c2.out" 2>&1 || rc=$?
        [ $rc != 0 ] && grep -q "still arming" "$S/c2.out" || { cat "$S/c2.out"; die "confirm did not refuse an arming try (exit $rc)"; }
        rc=0; "$HG_BIN" rollback --state-dir "$STATE" "${TX: -6}" > "$S/r2.out" 2>&1 || rc=$?
        [ $rc != 0 ] && grep -q "still arming" "$S/r2.out" || { cat "$S/r2.out"; die "rollback did not refuse an arming try (exit $rc)"; }
        [ ! -e "$STATE/tx/$TX/decision" ] || die "a decision was taken: $(cat "$STATE/tx/$TX/decision")"
    fi
    i=$((i + 1)); sleep 0.1
done
wait $TP || true
[ $seen = 1 ] || { cat "$S/t2.out"; die "the armed marker was never seen"; }
grep -q "no watcher within .*: nothing was run" "$S/t2.out" || { cat "$S/t2.out"; die "leg 2: no refusal line"; }
grep -q '"status":"aborted"' "$STATE/tx/$TX/meta.json" || die "leg 2: meta.json not aborted"
[ -z "$(ls -A "$STATE/tx" | grep '^\.')" ] || die "a hidden transaction directory stays: $(ls -A "$STATE/tx")"
[ "$(cat "$F")" = orig ] || die "leg 2: the command ran"
echo "try-no-watcher: ok"
