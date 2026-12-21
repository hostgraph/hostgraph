# An outage of the session's own SSH connection that ends (phase 3 step
# 5, D13), in a network namespace (trynet.sh): tn_cut drops that
# connection's packets toward sshd, tn_heal lets them through again.
# One shell `try` (--confirm 2m) for legs 1 and 2:
# 1. during a command with output, a cut of 120 s (not 60 s: (d) fires
#    after 90 s of unacked output, and keepalive probes are not sent
#    while output is unacked): the `loss` clock starts (unacked) and is
#    cancelled after the heal (`clock_cancelled` names the evidence, an
#    ACK); the command finishes untouched;
# 2. during a silent command, a cut of 75 s (not 60 s: (e) fires after
#    30 s idle and 3 probes 10 s apart, up to ~55 s with the 5 s
#    sampling): the clock starts (keepalive) and is cancelled (the probe
#    count back to 0); the command finishes untouched;
#    then the shell exits and a new login confirms: nothing rolled back.
# 3. A cut longer than DUR (15 s) during a silent command: rolled back at
#    the deadline.
# timeout: 1200
source "$E2E/lib.sh"
setup try-outage
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 17
tn_netem_ok || skip "no sch_netem"
F=$E/f
TJ() { cat "$STATE/tx/$TX/try.jsonl"; }

# A cut of SECS during the running step; the clock starts and is
# cancelled after the heal. The command prints DONE-<leg> at its end.
outage() { # LEG SECS SIGNAL EVIDENCE
    local leg=$1 secs=$2 sig=$3 ev=$4 cut0 src s start dl
    local n0; n0=$(grep -c '"type":"clock_cancelled"' "$STATE/tx/$TX/try.jsonl" || true)
    sleep 5 # the client's keystroke chaff ends first (try-silent)
    cut0=$(tn_boot_ns)
    tn_cut sh
    tn_wait $((secs - 2)) "$leg: no clock within the cut" sh -c "grep -c '\"type\":\"clock\"' $STATE/tx/$TX/try.jsonl | grep -qx $((leg))"
    read -r src s start dl < <(tn_clock "$TX")
    [ "$src" = loss ] && [ "$s" = "$sig" ] || die "$leg: clock $src $s, wanted loss $sig"
    echo "REPORT: $leg: the clock started by $sig $(((start - cut0) / 1000000)) ms after the cut"
    tn_until_boot $((cut0 + secs * 1000000000))
    tn_heal
    # A keystroke: the client's next segment carries its ACK.
    tn_in sh ""
    tn_wait 60 "$leg: the clock was not cancelled" sh -c "[ \$(grep -c '\"type\":\"clock_cancelled\"' $STATE/tx/$TX/try.jsonl) -gt $n0 ]"
    grep '"type":"clock_cancelled"' "$STATE/tx/$TX/try.jsonl" | tail -n 1 | grep -q "\"signal\":\"$sig\",\"evidence\":\"$ev\"" || die "$leg: clock_cancelled: $(grep clock_cancelled "$STATE/tx/$TX/try.jsonl" | tail -n 1)"
    local now; now=$(tn_boot_ns)
    echo "REPORT: $leg: cancelled $(((now - cut0) / 1000000 - secs * 1000)) ms after the heal ($ev)"
    [ "$(tn_rec "$TX" rolled_back)" = 0 ] || die "$leg: rolled back"
    tn_wait 200 "$leg: the command did not finish" grep -q "DONE-$leg" "$TN_DIR/sh.out"
    [ "$(cat "$F")" = new ] || die "$leg: the file changed"
}

echo orig > "$F"
tn_bg_tty sh "$TN_TRY --state-dir $STATE --confirm 2m"
tn_wait 20 "no watcher" tn_watching
TX=$(tn_newtx)
tn_in sh "echo new > $F"
tn_wait 10 "no change" grep -qx new "$F"

# 1. Output.
tn_in sh 'for i in $(seq 1500); do echo line $i; sleep 0.1; done; echo DONE-$((0+1))'
tn_wait 10 "1: no output" grep -q "line 5" "$TN_DIR/sh.out"
outage 1 120 unacked "an ACK of the outstanding output"
grep -q "line 1500" "$TN_DIR/sh.out" || die "1: output lost"
echo "1: output, a 120 s cut: the loss clock started and was cancelled; the command finished"

# 2. Silent.
tn_in sh 'sleep 120; echo DONE-$((1+1))'
outage 2 75 keepalive "the keepalive probe count back to 0"
echo "2: silent, a 75 s cut: the loss clock started and was cancelled; the command finished"

tn_in sh exit
tn_wait 20 "no exit clock" sh -c "grep '\"type\":\"clock\"' $STATE/tx/$TX/try.jsonl | tail -n 1 | grep -q '\"source\":\"exit\"'"
tn_ssh "$HG_BIN confirm --state-dir $STATE $TX" > "$S/c.out" 2>&1 || { cat "$S/c.out"; die "confirm refused"; }
[ "$(tn_rec "$TX" confirmed)" = 1 ] && [ "$(tn_rec "$TX" rolled_back)" = 0 ] && [ "$(cat "$F")" = new ] || die "not kept: $(TJ)"
tn_kill sh
echo "1-2: confirmed after the shell's exit: nothing rolled back"

# 3. Longer than DUR.
echo orig > "$F"
tn_bg_tty sh3 "$TN_TRY --state-dir $STATE --test-confirm-ms 15000"
tn_wait 20 "3: no watcher" tn_watching
TX=$(tn_newtx)
tn_in sh3 "echo new > $F"
tn_wait 10 "3: no change" grep -qx new "$F"
tn_in sh3 "sleep 600"
sleep 2
tn_cut sh3
tn_wait 120 "3: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "3: not back"
[ "$(tn_rec "$TX" clock_cancelled)" = 0 ] || die "3: cancelled"
tn_heal
tn_kill sh3
echo "3: a cut longer than DUR: rolled back at the deadline"
echo "try-outage: ok"
