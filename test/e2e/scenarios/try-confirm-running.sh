# `confirm` while the session's root still runs (phase 3 step 5, D15), in
# a network namespace (trynet.sh), during a `loss` clock:
# 1. the old shell at its prompt (the idle limit, --idle 1m): `confirm`
#    from a new login ends it and confirms (`ended_running` false);
# 2. a command running in the old shell (its connection cut: keepalive):
#    `confirm` refuses and names the step;
# 3. the same try: `confirm --wait` waits for the command's end, then
#    ends the shell and confirms;
# 4. `confirm --end` ends the shell with its command running and records
#    `ended_running` true.
# 5. the running command changes a restorable file every second, so no
#    login is newer than the last change: `confirm`, `--wait` and `--end`
#    refuse, name the command, say to let it finish and never to kill it;
#    once it has ended a new connection confirms.
# Nothing is rolled back in any leg; the file keeps the session's value.
# timeout: 900
source "$E2E/lib.sh"
setup try-confirm-running
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 18
tn_netem_ok || skip "no sch_netem"
F=$E/f
CF="$HG_BIN confirm --state-dir $STATE"

start() { # NAME OPTS: a shell try that wrote the file
    echo orig > "$F"
    tn_bg_tty "$1" "$TN_TRY --state-dir $STATE --confirm 2m $2"
    tn_wait 20 "$1: no watcher" tn_watching
    TX=$(tn_newtx)
    ROOT=$(tn_root "$TX")
    tn_in "$1" "echo new > $F"
    tn_wait 10 "$1: no change" grep -qx new "$F"
}
lossclock() { # LEG SIGNAL
    tn_wait 120 "$1: no loss clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"
    local src sig start dl
    read -r src sig start dl < <(tn_clock "$TX")
    [ "$src" = loss ] && [ "$sig" = "$2" ] || die "$1: clock $src $sig, wanted loss $2"
}
kept() { # LEG ENDED_RUNNING
    [ "$(tn_rec "$TX" confirmed)" = 1 ] && [ "$(tn_rec "$TX" rolled_back)" = 0 ] || die "$1: records $(cat "$STATE/tx/$TX/try.jsonl")"
    grep '"type":"confirmed"' "$STATE/tx/$TX/try.jsonl" | grep -q "\"ended_running\":$2" || die "$1: ended_running: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
    tn_wait 10 "$1: the old shell still runs" sh -c "! kill -0 $ROOT 2> /dev/null"
    tn_wait 10 "$1: the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
    [ "$(cat "$F")" = new ] || die "$1: the file changed"
}

# 1. At the prompt: the idle limit.
start s1 "--idle 1m"
lossclock 1 idle
tn_ssh "$CF $TX" > "$S/c1.out" 2>&1 || { cat "$S/c1.out"; die "1: confirm refused"; }
kept 1 false
tn_kill s1
echo "1: the old shell at its prompt: ended and confirmed"

# 2. and 3. A command running.
start s2 ""
tn_in s2 "sleep 100"
sleep 5 # the client's keystroke chaff ends first (try-silent)
tn_cut s2
lossclock 2 keepalive
rc=0; tn_ssh "$CF $TX" > "$S/c2.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "step [0-9]* \`sleep 100\` is still running in the old shell, pid $ROOT: --wait waits for it, --end ends it now" "$S/c2.out" || { cat "$S/c2.out"; die "2: confirm with a command running ($rc)"; }
[ ! -e "$STATE/tx/$TX/decision" ] && kill -0 "$ROOT" || die "2: decided or ended"
echo "2: a command running: refused, the step named"
t0=$(date +%s)
tn_ssh "$CF --wait $TX" > "$S/c3.out" 2>&1 || { cat "$S/c3.out"; die "3: confirm --wait refused"; }
grep -q "waiting for step [0-9]* \`sleep 100\` to end (the clock keeps running)" "$S/c3.out" || { cat "$S/c3.out"; die "3: no waiting line"; }
echo "REPORT: 3: confirm --wait returned after $(($(date +%s) - t0)) s"
kept 3 false
tn_heal
tn_kill s2
echo "3: --wait: confirmed after the command's end"

# 4. --end.
start s4 ""
tn_in s4 "sleep 600"
sleep 5 # the same
tn_cut s4
lossclock 4 keepalive
tn_ssh "$CF --end $TX" > "$S/c4.out" 2>&1 || { cat "$S/c4.out"; die "4: confirm --end refused"; }
kept 4 true
tn_heal
tn_kill s4
echo "4: --end: the shell ended with its command, ended_running recorded"
# 5. A command that keeps changing files.
echo 0 > "$E/g" # before the session: made after its start, it is an external change
start s5 ""
# Longer than the loss clock takes to start (up to 60 s) and three
# confirms; it ends before the deadline, 2 min after the loss.
tn_in s5 "for i in \$(seq 110); do date > $E/g; sleep 1; done"
sleep 5 # the same
tn_cut s5
lossclock 5 keepalive
for opt in "" --wait --end; do
    rc=0; tn_ssh "sleep 2; $CF $opt $TX" > "$S/c5.out" 2>&1 || rc=$?
    [ $rc = 2 ] && grep -q "not newer than the last change (step [0-9]*, [a-z]* $E/g, .*), and step [0-9]* .* is still running in the old shell, pid $ROOT: let it finish, then confirm from a new connection" "$S/c5.out" || { cat "$S/c5.out"; die "5: confirm $opt: exit $rc"; }
    ! grep -Eq "kill [0-9]" "$S/c5.out" || { cat "$S/c5.out"; die "5: confirm $opt advises to kill the command"; }
done
[ ! -e "$STATE/tx/$TX/decision" ] && kill -0 "$ROOT" || die "5: decided or ended"
last() { [ $(($(date +%s) - $(stat -c %Y "$E/g"))) -ge 3 ]; }
tn_wait 90 "5: the command does not end" last
tn_ssh "$CF $TX" > "$S/c5b.out" 2>&1 || { cat "$S/c5b.out"; die "5: a new connection refused after the command's end"; }
kept 5 false
tn_heal
tn_kill s5
echo "5: a command that keeps changing files: refused with the command named, confirmed from a new connection after its end"
echo "try-confirm-running: ok"
