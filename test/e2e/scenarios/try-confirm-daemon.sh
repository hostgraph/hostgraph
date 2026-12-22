# D15 is one rule (phase 3 step 7): the last change is the last event on
# a path the rollback would put back. A daemon a `try` started keeps
# writing while the clock runs; record-only writes (a log line, a file in
# /run, every second) never move the last change, so a new login can
# confirm. In a network namespace (trynet.sh): logins across the veth
# into a test sshd.
# 1. The daemon writes a log line and a /run file every second: `confirm`
#    from a new connection, opened while it writes, is accepted.
# 2. The same daemon also writes a restorable file every second: that
#    moves the last change, so a new connection is never newer than it:
#    refused, twice, and the refusal names the daemon (the process still
#    running, not the child that wrote and is gone), the path and when a
#    login is accepted, facts only: no advice to kill it or to open a new
#    connection. With the daemon stopped,
#    a fresh connection confirms.
# 3. The other way out: --from-any confirms while the daemon runs,
#    recorded as `old` or `close`; the daemon goes on.
# 4. A daemon that writes once and idles: a login older than its write is
#    refused, the text saying that a login made after its last write is
#    accepted; a new one confirms while it runs.
source "$E2E/lib.sh"
setup try-confirm-daemon
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
LOG=/var/log/hostgraph-test-confirm-daemon.log
RUNF=/run/hostgraph-test-confirm-daemon.beat
CLEANUP_HOOK='[ -s "$S/daemon.pid" ] && kill "$(cat "$S/daemon.pid")" 2>/dev/null; tn_disarm; rm -f "$LOG" "$RUNF"'
tn_up 23
F=$E/f
G=$E/g
CF="$HG_BIN confirm --state-dir $STATE"
# The daemon, written before any session: a log line and a /run file
# every second; with an argument, that file too.
printf '%s\n' "echo \$\$ > $S/daemon.pid; while :; do echo beat >> $LOG; date > $RUNF; [ -z \"\${1:-}\" ] || date > \"\$1\"; sleep 1; done" > "$S/daemon"

kept() { # LEG TX: confirmed, nothing rolled back
    [ "$(tn_rec "$2" confirmed)" = 1 ] && [ "$(tn_rec "$2" rolled_back)" = 0 ] || die "$1: records $(cat "$STATE/tx/$2/try.jsonl")"
    grep -qx kind=confirmed "$STATE/tx/$2/decision" || die "$1: decision"
}
beats() { [ "$(grep -c beat "$LOG" 2> /dev/null)" -ge "$1" ]; }

# 1. Record-only writes only.
echo orig > "$F"
rm -f "$LOG" "$RUNF" "$S/daemon.pid"
tn_bg run1 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 -- sh -c 'echo new > $F; nohup sh $S/daemon > /dev/null 2>&1 &'"
tn_wait 10 "1: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 15 "1: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
tn_wait 10 "1: the daemon does not write" beats 2
# A connection opened while the daemon writes; confirm after more beats.
tn_bg c1 "sleep 3; $CF $TX"
wait "$(cat "$TN_DIR/c1.pid")" || { cat "$TN_DIR/c1.out"; die "1: confirm refused while the daemon writes record-only paths"; }
grep -q "confirmed" "$TN_DIR/c1.out" || { cat "$TN_DIR/c1.out"; die "1: confirm said"; }
n=$(grep -c beat "$LOG")
python3 - "$STATE/tx/$TX/events.jsonl" "$LOG" "$RUNF" <<'PY' || die "1: the daemon's writes are not record-only events"
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
for p in sys.argv[2:]:
    w = [e for e in ev if e.get("path") == p and e.get("op") not in ("identity", "final")]
    assert w and all(isinstance(e.get("record_only"), str) for e in w), (p, w[:2])
PY
kept 1 "$TX"
[ "$(cat "$F")" = new ] || die "1: the file changed"
kill "$(cat "$S/daemon.pid")"
tn_wait 20 "1: the session does not end" grep -q '"status":"finished"' "$STATE/tx/$TX/meta.json"
echo "1: confirmed from a new connection while the daemon wrote a log line and a /run file every second ($n beats)"

# 2. A restorable write every second too: it moves the last change.
echo orig > "$F"; echo 0 > "$G"
rm -f "$LOG" "$RUNF" "$S/daemon.pid"
tn_bg run2 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 -- sh -c 'echo new > $F; nohup sh $S/daemon $G > /dev/null 2>&1 &'"
tn_wait 10 "2: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 15 "2: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
tn_wait 10 "2: the daemon does not write" beats 2
DP=$(cat "$S/daemon.pid")
for n in 1 2; do # a second new connection is refused too, as the refusal says
    tn_bg c2.$n "sleep 3; $CF $TX"
    rc=0; wait "$(cat "$TN_DIR/c2.$n.pid")" || rc=$?
    [ $rc = 2 ] || { cat "$TN_DIR/c2.$n.out"; die "2: confirm $n while the daemon writes a restorable file: exit $rc, want 2"; }
    grep -Eq "not newer than the last change \(step [0-9]+, [a-z]+ $G, .*\), which comes from sh, pid $DP, a process of the session that is still running" "$TN_DIR/c2.$n.out" || { cat "$TN_DIR/c2.$n.out"; die "2: refusal $n does not name the daemon (sh, pid $DP) and $G"; }
    grep -q "A login made after its last write is accepted; while it goes on writing, none is. --from-any accepts this login, and gives up the proof" "$TN_DIR/c2.$n.out" || { cat "$TN_DIR/c2.$n.out"; die "2: refusal $n does not say when a login is accepted"; }
    ! grep -Eq "kill|stop it" "$TN_DIR/c2.$n.out" || { cat "$TN_DIR/c2.$n.out"; die "2: refusal $n says to stop the process"; }
    ! grep -Eq "open a new (one|connection)" "$TN_DIR/c2.$n.out" || { cat "$TN_DIR/c2.$n.out"; die "2: refusal $n advises a new connection, which is refused too"; }
done
[ ! -e "$STATE/tx/$TX/decision" ] || die "2: decided by the refused confirm"
kill "$(cat "$S/daemon.pid")"
sleep 0.5
tn_ssh "$CF $TX" > "$S/c2b.out" 2>&1 || { cat "$S/c2b.out"; die "2: confirm from a fresh connection after the daemon stopped"; }
kept 2 "$TX"
echo "2: a restorable write every second: two new connections refused, the daemon named; with it stopped, a fresh connection confirms"

# 3. --from-any while the daemon writes.
tn_wait 20 "2: the session does not end" grep -q '"status":"finished"' "$STATE/tx/$TX/meta.json"
echo orig > "$F"; echo 0 > "$G"
rm -f "$LOG" "$RUNF" "$S/daemon.pid"
tn_bg run3 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 -- sh -c 'echo new > $F; nohup sh $S/daemon $G > /dev/null 2>&1 &'"
tn_wait 10 "3: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 15 "3: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
tn_wait 10 "3: the daemon does not write" beats 2
tn_bg c3 "sleep 3; $CF --from-any $TX"
wait "$(cat "$TN_DIR/c3.pid")" || { cat "$TN_DIR/c3.out"; die "3: confirm --from-any refused"; }
grep -Eq '"type":"confirmed".*"kind":"(old|close)"' "$STATE/tx/$TX/try.jsonl" || die "3: the record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
kept 3 "$TX"
kill -0 "$(cat "$S/daemon.pid")" || die "3: the daemon does not run any more"
kill "$(cat "$S/daemon.pid")"
tn_wait 20 "3: the session does not end" grep -q '"status":"finished"' "$STATE/tx/$TX/meta.json"
echo "3: --from-any confirms while the daemon writes, recorded as not newer; the daemon goes on"

# 4. A daemon that wrote once.
echo orig > "$F"; echo 0 > "$G"
rm -f "$S/daemon.pid"
echo "echo \$\$ > $S/daemon.pid; date > $G; exec sleep 600" > "$S/once"
tn_bg c4 "sleep 8; $CF"
sleep 0.5
tn_bg run4 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 -- sh -c 'echo new > $F; nohup sh $S/once > /dev/null 2>&1 &'"
tn_wait 10 "4: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 15 "4: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
rc=0; wait "$(cat "$TN_DIR/c4.pid")" || rc=$?
DP=$(cat "$S/daemon.pid")
# Its write's child is gone; the daemon (now sleep) is its parent.
[ $rc = 2 ] && grep -q "$G, .*, which comes from sleep, pid $DP, .*A login made after its last write is accepted" "$TN_DIR/c4.out" || { cat "$TN_DIR/c4.out"; die "4: confirm from the older login (exit $rc)"; }
kill -0 "$DP" || die "4: the daemon does not run any more"
tn_ssh "$CF $TX" > "$S/c4b.out" 2>&1 || { cat "$S/c4b.out"; die "4: a new connection refused although the daemon wrote only once"; }
kept 4 "$TX"
kill "$DP"
tn_wait 20 "4: the session does not end" grep -q '"status":"finished"' "$STATE/tx/$TX/meta.json"
echo "4: a daemon that wrote once: the older login refused, a new one confirms while it runs"
