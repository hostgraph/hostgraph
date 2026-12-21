# The watcher gone (phase 3 step 5, the backstop): hostgraph-try.timer
# runs the backstop every 30 s while a try is armed.
# 1. The watcher is stopped while the session is open: the backstop
#    restarts it (a second `watcher` record) and the later expiry rolls
#    back.
# 2. Stopped after the clock started: restarted, it rolls back at the
#    deadline.
# 3. The restart fails (the watcher's unit name masked, so systemd-run
#    refuses it): the backstop rolls back itself at expiry (`rolled_back`
#    by backstop, a wall line).
# timeout: 600
source "$E2E/lib.sh"
setup try-watcher-gone
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=.*/try-watcher-gone/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${MASKED:-}" ] && systemctl unmask "$MASKED" > /dev/null 2>&1; [ -n "${TPID:-}" ] && kill $TPID 2>/dev/null; true'
F=$E/f
newtx() { ls -t "$STATE/tx" 2> /dev/null | while read -r t; do [ -e "$STATE/tx/$t/meta.json" ] && ! grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" && { echo "$t"; break; }; done; }
rec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" || true; }
unit() { echo "hostgraph-try-$(echo "$1" | tail -c 7).service"; }
waitfor() { local secs=$1 what=$2 i=0; shift 2; until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done; }

# 1. Stopped while the session is open.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 5000 -- sh -c "echo new > $F; sleep 45" > "$S/t1.out" 2>&1 &
TPID=$!
havetx() { test -n "$(newtx)"; }
waitfor 10 "1: no session" havetx
TX=$(newtx)
waitfor 10 "1: no watcher" grep -q '"type":"watcher"' "$STATE/tx/$TX/try.jsonl"
systemctl stop "$(unit "$TX")"
waitfor 45 "1: the backstop did not restart the watcher" sh -c "[ \$(grep -c '\"type\":\"watcher\"' $STATE/tx/$TX/try.jsonl) -ge 2 ]"
# The backstop says so once the new watcher's record is there.
waitfor 15 "1: no restart line from the backstop" sh -c "journalctl --sync; journalctl -u hostgraph-try.service -o cat --no-pager --since '-2 min' | grep -q 'restarted the watcher of ${TX: -6}'"
waitfor 90 "1: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "1: not back"
wait $TPID 2> /dev/null || true; TPID=
echo "1: stopped while the session runs: restarted, rolled back at the deadline"

# 2. Stopped after the clock started.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 20000 -- sh -c "echo new > $F" > "$S/t2.out" 2>&1 || { cat "$S/t2.out"; die "2: try failed"; }
TX=$(newtx)
waitfor 10 "2: no clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"
systemctl stop "$(unit "$TX")"
waitfor 45 "2: the backstop did not restart the watcher" sh -c "[ \$(grep -c '\"type\":\"watcher\"' $STATE/tx/$TX/try.jsonl) -ge 2 ]"
waitfor 60 "2: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "2: not back"
[ "$(rec "$TX" expired)" = 1 ] || die "2: expired records"
echo "2: stopped after the clock started: restarted, rolled back at the deadline"

# 3. The restart fails.
echo orig > "$F"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 3000 -- sh -c "echo new > $F" > "$S/t3.out" 2>&1 || { cat "$S/t3.out"; die "3: try failed"; }
TX=$(newtx)
U=$(unit "$TX")
systemctl stop "$U"
MASKED=$U
systemctl mask "$U" > /dev/null 2>&1 || die "3: cannot mask $U"
waitfor 90 "3: the backstop did not roll back" grep -q '"type":"rolled_back".*"by":"backstop"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "3: not back"
grep -qx "by=backstop" "$STATE/tx/$TX/decision" || die "3: decision by $(sed -n 's/^by=//p' "$STATE/tx/$TX/decision")"
waitfor 15 "3: no wall line from the backstop" sh -c "journalctl --sync; journalctl -u hostgraph-try.service -o cat --no-pager --since '-3 min' | grep -q 'the watcher of ${TX: -6} does not start: the backstop rolls it back'"
systemctl unmask "$U" > /dev/null 2>&1; MASKED=
waitfor 10 "3: the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
echo "3: the restart fails: the backstop rolled back"
echo "try-watcher-gone: ok"
