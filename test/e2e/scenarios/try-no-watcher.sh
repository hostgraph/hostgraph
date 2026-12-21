# The watcher does not start (phase 3 step 5; failpoint --test-no-watcher):
# the command never runs, the transaction is `aborted` with no events
# ("no watcher: nothing was run"), the marker is gone.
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
echo "try-no-watcher: ok"
