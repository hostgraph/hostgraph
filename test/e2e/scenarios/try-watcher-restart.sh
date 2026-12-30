# A watcher that is killed and started again by systemd (after 1 s) knows from the records
# what the first one knew.
# 1. Killed while the command runs, which ends before the new one is there: nobody was
#    there to start the exit clock. The new one starts it at the recorded time: the change
#    goes back at the deadline.
# 2. The same, confirmed from a new login before the deadline.
# 3. Killed after the idle limit started a loss clock: a typed line cancels it.
# timeout: 420
source "$E2E/lib.sh"
setup try-watcher-restart
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 41
F=$E/f
two() { [ "$(tn_rec "$TX" watcher)" -ge 2 ]; }
rec_is() { grep -q "$1" "$STATE/tx/$TX/try.jsonl"; }
try_killed() { # NAME: a try whose command ends while no watcher runs
    echo orig > "$F"; rm -f "$S/go"
    tn_bg "$1" "$TN_TRY --state-dir $STATE --checks none --test-confirm-ms 15000 -- sh -c 'echo new > $F; while [ ! -e $S/go ]; do sleep 0.05; done'"
    tn_wait 20 "$1: no watcher" tn_watching
    TX=$(tn_newtx); TN_PREV=$TX
    tn_wait 10 "$1: no change" grep -qx new "$F"
    systemctl kill -s KILL "$(tn_unit "$TX")"
    touch "$S/go"
    tn_wait 10 "$1: no root_exit record" rec_is '"type":"root_exit"'
    ! two || die "$1: the watcher was back before the command ended"
    tn_wait 20 "$1: no second watcher" two
    tn_wait 5 "$1: no exit clock: $(cut -c1-150 "$STATE/tx/$TX/try.jsonl")" rec_is '"type":"clock".*"source":"exit"'
    python3 - "$STATE/tx/$TX/try.jsonl" <<'PY' || die "$1: the clock does not start at the exit"
import json, sys
r = {x["type"]: x for x in map(json.loads, open(sys.argv[1]))}
sys.exit(r["clock"]["start_boot_ns"] != r["root_exit"]["boot_ns"])
PY
}

try_killed one
tn_wait 60 "1: not rolled back" rec_is '"type":"rolled_back"'
[ "$(cat "$F")" = orig ] || die "1: f is $(cat "$F")"
tn_kill one
echo "1: the command ended while no watcher ran: rolled back at its deadline"

try_killed two
rc=0; tn_ssh "$HG_BIN confirm --state-dir $STATE $TX" > "$S/out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/out"; die "2: confirm: exit $rc"; }
[ "$(cat "$F")" = new ] || die "2: f is $(cat "$F")"
tn_kill two
echo "2: confirmed before the deadline"

tn_bg_tty three "SHELL=/bin/bash $TN_TRY --state-dir $STATE --checks none --confirm 2m --idle 1m"
tn_wait 20 "3: no watcher" tn_watching
TX=$(tn_newtx); TN_PREV=$TX
tn_in three "echo three > $F"
tn_wait 90 "3: no loss clock" rec_is '"type":"clock".*"source":"loss"'
systemctl kill -s KILL "$(tn_unit "$TX")"
tn_wait 45 "3: no second watcher" two
sleep 1
! rec_is '"type":"clock_cancelled"' || die "3: an old line cancelled the clock"
tn_in three "true"
tn_wait 10 "3: a typed line does not cancel the clock" rec_is '"type":"clock_cancelled"'
tn_in three "exit"
tn_wait 20 "3: no exit clock" rec_is '"type":"clock".*"source":"exit"'
rc=0; tn_ssh "$HG_BIN confirm --state-dir $STATE $TX" > "$S/out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/out"; die "3: confirm: exit $rc"; }
tn_kill three
# The backstop's run in the second between two watchers cannot start one either, and ends
# with a failure.
systemctl reset-failed hostgraph-try.service 2> /dev/null || true
echo "3: a typed line cancels the loss clock of the watcher before"
