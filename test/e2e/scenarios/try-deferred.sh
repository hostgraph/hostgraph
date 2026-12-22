# A deferred deadline rollback reaches wall and the journal at once
# (phase 3 step 5, B's deferrals): the state dir's rollback lock is held
# (flock, as another rollback would) across the deadline. The unattended
# rollback exits 5 and writes why to <txdir>/deferred; the watcher says
# "the rollback of TX is deferred (WHY); retrying every 10 s" (wall, the
# journal) on its first deferral. Once the lock is free it rolls back.
# The other deferral (a supervisor that survives SIGKILL) needs a process
# in uninterruptible sleep: not covered here.
source "$E2E/lib.sh"
setup try-deferred
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v flock > /dev/null || skip "no flock"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-deferred/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${LPID:-}" ] && { pkill -P $LPID sleep; kill $LPID; } 2>/dev/null; true'
F=$E/f

echo orig > "$F"
"$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 3000 -- sh -c "echo new > $F" > "$S/t.out" 2>&1 || { cat "$S/t.out"; die "try failed"; }
TX=$(ls "$STATE/tx" | head -n 1)
# -o: the lock is flock's own (not its command's): killing flock frees it.
flock -o "$STATE/rollback.lock" sleep 60 &
LPID=$!
i=0; until [ -e "$STATE/tx/$TX/deferred" ]; do i=$((i + 1)); [ $i -lt 300 ] || die "no deferred file"; sleep 0.1; done
[ "$(cat "$STATE/tx/$TX/deferred")" = "another rollback is running on this host" ] || die "deferred: $(cat "$STATE/tx/$TX/deferred")"
[ "$(cat "$F")" = new ] || die "rolled back while the lock is held"
UNIT="hostgraph-try-$(echo "$TX" | tail -c 7).service"
i=0
until journalctl --sync 2>/dev/null; journalctl -u "$UNIT" -o cat --no-pager | grep -q "the rollback of ${TX: -6} is deferred (another rollback is running on this host); retrying every 10 s"; do
    i=$((i + 1)); [ $i -lt 50 ] || { journalctl -u "$UNIT" -o cat --no-pager; die "no deferral line in the watcher's journal"; }; sleep 0.1
done
# Two retries more (every 10 s): the same reason is not said again.
sleep 21; journalctl --sync 2>/dev/null || true
n=$(journalctl -u "$UNIT" -o cat --no-pager | grep -c "unattended rollback deferred")
[ "$n" = 1 ] || die "the same reason is in the journal $n times in 21 s, want once"
pkill -P $LPID sleep 2>/dev/null || true; kill $LPID 2>/dev/null || true; wait $LPID 2>/dev/null || true; LPID=
i=0; until grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"; do i=$((i + 1)); [ $i -lt 300 ] || die "not rolled back after the lock was freed"; sleep 0.1; done
[ "$(cat "$F")" = orig ] || die "the file is not back"
i=0; until [ ! -e "$ARMED/$TX" ]; do i=$((i + 1)); [ $i -lt 50 ] || die "the marker stays"; sleep 0.1; done
echo "try-deferred: ok"
