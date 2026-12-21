# `confirm` and its login rules (phase 3 step 5, D15), in a network
# namespace (trynet.sh): logins across the veth into a test sshd.
# 1. The natural flow: a second connection opened after the change and
#    before the command exits; after the exit, `confirm` from it is
#    accepted: nothing rolled back, `confirmed` (kind new, the address).
# 2. A change made after that second login: `confirm` from it is refused
#    ("older than the last change"); from a fresh one accepted.
# 3. The connection that ran `try`: refused ("the SSH connection that ran
#    the try").
# 4. `confirm` before any clock (the command still running): refused
#    ("still running").
source "$E2E/lib.sh"
setup try-confirm
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 12
F=$E/f
CF="$HG_BIN confirm --state-dir $STATE"

kept() { # LEG TX: confirmed, nothing rolled back
    [ "$(tn_rec "$2" confirmed)" = 1 ] && [ "$(tn_rec "$2" rolled_back)" = 0 ] || die "$1: records $(cat "$STATE/tx/$2/try.jsonl")"
    tn_wait 10 "$1: the marker stays" test ! -e "/var/lib/hostgraph/armed/$2"
    grep -qx kind=confirmed "$STATE/tx/$2/decision" || die "$1: decision"
}

# 1. The natural flow.
echo orig > "$F"
tn_bg run1 "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'echo new > $F; sleep 3'"
tn_wait 10 "1: no change" grep -qx new "$F"
TX=$(tn_newtx)
# The second connection: after the change, before the exit; confirm runs
# on it after the exit (the clock started). Not within D15's window of
# the change (20 ms + 10 ms of /proc start ticks: "too close to tell",
# by design; hg-u24 at bbba7ba met it, 26 ms).
sleep 0.2
tn_bg c1 "sleep 4; $CF $TX"
wait "$(cat "$TN_DIR/c1.pid")" || { cat "$TN_DIR/c1.out"; die "1: confirm refused"; }
grep -q "confirmed" "$TN_DIR/c1.out" || { cat "$TN_DIR/c1.out"; die "1: confirm said"; }
kept 1 "$TX"
[ "$(cat "$F")" = new ] || die "1: the file changed"
grep -q '"type":"confirmed".*"kind":"new".*"address":"10.251.12.1' "$STATE/tx/$TX/try.jsonl" || die "1: confirmed record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
echo "1: confirmed from a second connection"

# 2. A change after the second login.
echo orig > "$F"
tn_bg run2 "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'echo a > $F; sleep 2; echo b > $F; sleep 1'"
tn_wait 10 "2: no first change" grep -qx a "$F"
TX=$(tn_newtx)
tn_bg c2 "sleep 5; $CF $TX"
rc=0; wait "$(cat "$TN_DIR/c2.pid")" || rc=$?
[ $rc != 0 ] && grep -q "this SSH connection is older than the last change (step [0-9]*, " "$TN_DIR/c2.out" || { cat "$TN_DIR/c2.out"; die "2: confirm from the older connection ($rc)"; }
[ -e "/var/lib/hostgraph/armed/$TX" ] && [ ! -e "$STATE/tx/$TX/decision" ] || die "2: decided by the refused confirm"
tn_ssh "$CF $TX" > "$S/c2b.out" 2>&1 || { cat "$S/c2b.out"; die "2: confirm from a fresh connection refused"; }
kept 2 "$TX"
echo "2: a change after the login: refused; a fresh login confirms"

# 3. The connection that ran the try.
echo orig > "$F"
rc=0; tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'echo new > $F' && $CF \$(ls -t $STATE/tx | head -n 1)" > "$S/c3.out" 2>&1 || rc=$?
TX=$(tn_newtx)
[ $rc != 0 ] && grep -q "this is the SSH connection that ran the try: confirm from a new one" "$S/c3.out" || { cat "$S/c3.out"; die "3: confirm from the try's own connection ($rc)"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "3: decided"
tn_ssh "$CF $TX" > "$S/c3b.out" 2>&1 || { cat "$S/c3b.out"; die "3: confirm from a fresh connection refused"; }
kept 3 "$TX"
echo "3: the try's own connection: refused"

# 4. Before any clock.
echo orig > "$F"
tn_bg run4 "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'echo new > $F; sleep 4'"
tn_wait 10 "4: no change" grep -qx new "$F"
TX=$(tn_newtx)
rc=0; tn_ssh "$CF $TX" > "$S/c4.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "is still running" "$S/c4.out" || { cat "$S/c4.out"; die "4: confirm before the clock ($rc)"; }
wait "$(cat "$TN_DIR/run4.pid")" 2> /dev/null || true
tn_ssh "$CF $TX" > "$S/c4b.out" 2>&1 || { cat "$S/c4b.out"; die "4: confirm after the exit refused"; }
kept 4 "$TX"
echo "4: before any clock: refused"
echo "try-confirm: ok"
