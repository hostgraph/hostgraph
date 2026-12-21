# What a `try` leaves running (phase 3 step 5, D20):
# 1. `try -- sh -c '...; nohup writer &'`: the clock starts when sh exits;
#    at the deadline the writer is stopped (its cgroup emptied: the
#    session's end E) and its writes are rolled back too.
# 2. A confirmation while the writer runs is accepted; the session ends
#    when the writer exits (meta.json finished), nothing rolled back.
# 3. A shell `try` (in a network namespace, trynet.sh: a terminal over a
#    test sshd) whose maximum duration (1m) passes with the shell open
#    and a nohup job: a `max` clock starts and nothing is ended; 2 s
#    before the deadline the shell and the job still run; at the deadline
#    both are gone and their writes rolled back.
# timeout: 600
source "$E2E/lib.sh"
setup try-leftover
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=.*/try-leftover/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${TPID:-}" ] && kill $TPID 2>/dev/null; [ -n "${WPID:-}" ] && kill "$WPID" 2>/dev/null; [ -s "$S/w.pid" ] && kill "$(cat "$S/w.pid")" 2>/dev/null; true'
F=$E/f
G=$E/g
newtx() { ls -t "$STATE/tx" | while read -r t; do grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" || { echo "$t"; break; }; done; }
rec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" || true; }
waitfor() { local secs=$1 what=$2 i=0; shift 2; until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done; }

# 1. Stopped and rolled back at the deadline.
echo orig > "$F"; echo orig > "$G"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 4000 -- sh -c "echo new > $F; nohup sh -c 'echo \$\$ > $S/w.pid; while :; do echo w >> $G; sleep 0.3; done' > /dev/null 2>&1 &" > "$S/t1.out" 2>&1 &
TPID=$!
waitfor 10 "1: the writer does not write" grep -q w "$G"
WPID=$(cat "$S/w.pid")   # the rollback removes the file (the session made it)
[ -n "$WPID" ] || die "1: no writer pid"
TX=$(newtx)
waitfor 10 "1: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
waitfor 90 "1: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
kill -0 "$WPID" 2> /dev/null && die "1: the writer still runs"
[ ! -e "$S/w.pid" ] || die "1: the writer's pid file (made in the session) is not removed"
[ "$(cat "$F")" = orig ] && [ "$(cat "$G")" = orig ] || die "1: not back: f $(cat "$F"), g $(head -c 40 "$G")"
RB=$(grep -l "\"rolls_back\":\"$TX\"" "$STATE"/tx/*/meta.json)
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["status"]=="finished", m["status"]; assert (m.get("session_end") or {}).get("case") in ("finals","stopped"), m.get("session_end")' "$RB" || die "1: the rollback's meta.json"
wait $TPID 2> /dev/null || true; TPID=
echo "1: the writer stopped at the deadline, its writes rolled back"

# 2. Confirmed while the writer runs.
echo orig > "$F"; echo orig > "$G"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 30000 -- sh -c "echo new > $F; nohup sh -c 'echo \$\$ > $S/w.pid; i=0; while [ \$i -lt 10 ]; do echo w >> $G; sleep 0.3; i=\$((i+1)); done' > /dev/null 2>&1 &" > "$S/t2.out" 2>&1 &
TPID=$!
waitfor 10 "2: the writer does not write" grep -q w "$G"
TX=$(newtx)
waitfor 10 "2: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
kill -0 "$(cat "$S/w.pid")" 2> /dev/null || die "2: the writer ended before the confirm (timing)"
"$HG_BIN" confirm "$TX" --from-any --state-dir "$STATE" > "$S/c2.out" 2>&1 || { cat "$S/c2.out"; die "2: confirm refused while the writer runs"; }
waitfor 20 "2: the session does not end after the writer" sh -c "grep -q '\"status\":\"finished\"' $STATE/tx/$TX/meta.json"
wait $TPID 2> /dev/null || true; TPID=
[ "$(cat "$F")" = new ] && [ "$(grep -c w "$G")" = 10 ] || die "2: the session's changes are not kept"
[ "$(rec "$TX" confirmed)" = 1 ] && [ "$(rec "$TX" rolled_back)" = 0 ] || die "2: records"
echo "2: confirmed while the writer runs; the session ended with it"

# 3. A shell try's maximum duration.
source "$E2E/trynet.sh"
CLEANUP_HOOK="$CLEANUP_HOOK; tn_disarm"
tn_up 20
echo orig > "$F"; echo orig > "$G"
rm -f "$S/w.pid"
tn_bg_tty s3 "$HG_BIN try --state-dir $STATE --test-confirm-ms 15000 --max-duration 1m"
tn_wait 20 "3: no watcher" tn_watching
TX=$(tn_newtx)
ROOT=$(tn_root "$TX")
tn_in s3 "echo new > $F; nohup sh -c 'echo \$\$ > $S/w.pid; while :; do echo w >> $G; sleep 1; done' > /dev/null 2>&1 &"
waitfor 10 "3: the job does not write" grep -q w "$G"
WPID=$(cat "$S/w.pid")
waitfor 90 "3: no max clock" grep -q '"type":"clock".*"source":"max"' "$STATE/tx/$TX/try.jsonl"
read -r src sig start dl < <(tn_clock "$TX")
[ "$src" = max ] || die "3: clock $src"
tn_until_boot $((dl - 2000000000))
kill -0 "$ROOT" 2> /dev/null && kill -0 "$WPID" 2> /dev/null || die "3: something ended before the deadline (shell $ROOT, job $WPID)"
[ "$(rec "$TX" rolled_back)" = 0 ] || die "3: rolled back before the deadline"
waitfor 90 "3: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
! kill -0 "$ROOT" 2> /dev/null && ! kill -0 "$WPID" 2> /dev/null || die "3: the shell or the job still runs"
WPID=
[ "$(cat "$F")" = orig ] && [ "$(cat "$G")" = orig ] || die "3: not back: f $(cat "$F"), g $(head -c 40 "$G")"
tn_kill s3
echo "3: the maximum duration: nothing ended before the deadline; both stopped and rolled back"
echo "try-leftover: ok"
