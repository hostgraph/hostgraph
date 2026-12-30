# `confirm` after the supervisor was killed: nobody records the root's exit any more. Once
# no process of the session has its pid, it has exited.
# 1. The command still runs: plain `confirm` says so; `confirm --end` ends it and confirms.
# 2. The command is gone too: plain `confirm` confirms.
# timeout: 300
source "$E2E/lib.sh"
setup try-confirm-crashed
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 42
F=$E/f
for leg in running gone; do
    echo orig > "$F"
    tn_bg $leg "$TN_TRY --state-dir $STATE --checks none --confirm 3m -- sh -c 'echo new > $F; exec sleep 611'"
    tn_wait 20 "$leg: no watcher" tn_watching
    TX=$(tn_newtx); TN_PREV=$TX
    ROOT=$(tn_root "$TX")
    is_sleep() { [ "$(cat /proc/$ROOT/comm 2> /dev/null)" = sleep ]; }
    tn_wait 10 "$leg: the command does not sleep" is_sleep
    SUP=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
    grep -q hostgraph "/proc/$SUP/comm" || die "$leg: supervisor pid $SUP"
    kill -9 "$SUP"
    tn_wait 20 "$leg: no crash clock" grep -q '"type":"clock".*"source":"crash"' "$STATE/tx/$TX/try.jsonl"
    is_sleep || die "$leg: the command went with its supervisor"
    if [ $leg = running ]; then
        rc=0; tn_ssh "$HG_BIN confirm --state-dir $STATE $TX" > "$S/out" 2>&1 || rc=$?
        [ $rc = 2 ] && grep -q "still running in the old shell, pid $ROOT" "$S/out" || { cat "$S/out"; die "running: exit $rc"; }
        is_sleep || die "running: a refusal ended the command"
        rc=0; tn_ssh "$HG_BIN confirm --state-dir $STATE --end $TX" > "$S/out" 2>&1 || rc=$?
    else
        kill "$ROOT"; sleep 0.5
        rc=0; tn_ssh "$HG_BIN confirm --state-dir $STATE $TX" > "$S/out" 2>&1 || rc=$?
    fi
    [ $rc = 0 ] || { cat "$S/out"; die "$leg: exit $rc"; }
    ! is_sleep || die "$leg: the command still runs"
    grep -qx kind=confirmed "$STATE/tx/$TX/decision" || die "$leg: decision: $(cat "$STATE/tx/$TX/decision")"
    [ "$(cat "$F")" = new ] || die "$leg: f is $(cat "$F")"
    tn_kill $leg
    echo "$leg: confirmed"
done
