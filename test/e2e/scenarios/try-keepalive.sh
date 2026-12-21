# The login socket's keepalive (phase 3 step 5, D13 (e)), in a network
# namespace (trynet.sh). The `keepalive` record holds the old values (the
# namespace's defaults 7200/75/9, SO_KEEPALIVE on: sshd's TCPKeepAlive)
# and the new ones (30/10/127), and they are back
# 1. after the root's exit (`try -- CMD; sleep`: the connection outlives
#    the root);
# 2. after a confirm (a shell try ended by `confirm` at its idle limit,
#    the connection kept by a `sleep` after it);
# 3. after an abort (--test-watcher-slow: the watcher set keepalive but
#    its record came after `try` gave up: `try` stops it and puts the
#    values back from its record).
# Checked twice: the records, and sshd's side of the connection (`ss -o`:
# the keepalive timer under 1 min with 30 s, over 1 h with 7200 s).
# 4. --no-keepalive: nothing set, `try` says unacked output and the idle
#    limit cover the session, and the shell's fallback maximum duration.
# 5. pidfd_getfd refused (--test-refuse-getfd, EPERM, as under Yama
#    ptrace_scope 3): the record says so, `try` says the same as 4 with
#    the errno.
# timeout: 900
source "$E2E/lib.sh"
setup try-keepalive
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 19
F=$E/f
CF="$HG_BIN confirm --state-dir $STATE"

# sshd's keepalive timer on connection NAME, in seconds (-1: none).
katimer() {
    local port; port=$(tn_port "$1")
    nsenter --net=/run/netns/$TN_NS ss -Htno state established "sport = :$TN_PORT" "dport = :$port" | python3 -c 'import re, sys
m = re.search(r"timer:\(keepalive,([0-9.]+)(min|sec|ms),", sys.stdin.read())
print(-1 if not m else int(float(m.group(1)) * {"min": 60, "sec": 1, "ms": 0.001}[m.group(2)]))'
}
records() { # LEG: old and new in the first keepalive record, restored in a later one
    python3 - "$STATE/tx/$TX/try.jsonl" "$1" <<'EOF'
import json, sys
ks = [r for r in map(json.loads, open(sys.argv[1])) if r["type"] == "keepalive"]
leg = sys.argv[2]
assert ks and ks[0].get("old") == {"on": 1, "idle": 7200, "intvl": 75, "cnt": 9}, (leg, ks)
assert ks[0].get("new") == {"on": 1, "idle": 30, "intvl": 10, "cnt": 127}, (leg, ks)
back = [k for k in ks[1:] if k.get("restored")]
assert back and back[-1].get("now") == ks[0]["old"], (leg, ks)
EOF
}
set_seen() { # LEG NAME: the try's values on sshd's side, once the watcher
    # set them (its record); polled: right after a keystroke the socket
    # shows the retransmit timer (`on`), not keepalive
    tn_wait 20 "$1: no keepalive record" grep -q '"type":"keepalive".*"new"' "$STATE/tx/$TX/try.jsonl"
    # The record is durable before the setsockopt (the old values first):
    # until the timer shows the new values.
    local t i seen=
    for i in 1 2 3 4 5 6 7 8 9 10; do
        t=$(katimer "$2")
        seen="$seen $(date -u +%T.%3N)=$t"
        [ "$t" -ge 0 ] && [ "$t" -le 30 ] && break
        sleep 0.5
    done
    echo "$1: readings:$seen"
    if ! { [ "$t" -ge 0 ] && [ "$t" -le 30 ]; }; then
        echo "at $(date -u +%T.%N), client port $(tn_port "$2"), sshd's connections:"
        nsenter --net=/run/netns/$TN_NS ss -Htnoi state established "sport = :$TN_PORT"
        echo "client side:"; ss -Htnp state established "dport = :$TN_PORT"
        echo "try.jsonl:"; cat "$STATE/tx/$TX/try.jsonl"
        echo "the client's output:"; cat "$TN_DIR/$2.out"
        die "$1: sshd's keepalive timer $t s while the try runs, wanted <= 30"
    fi
    echo "REPORT: $1: while armed, sshd's keepalive timer $t s"
}
back_seen() { # LEG NAME
    local t i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        t=$(katimer "$2")
        [ "$t" -gt 3600 ] && break
        sleep 0.5
    done
    [ "$t" -gt 3600 ] || die "$1: sshd's keepalive timer $t s after the restore, wanted > 1 h"
    echo "REPORT: $1: after the restore, sshd's keepalive timer $t s"
}

# 1. After the root's exit.
tn_bg k1 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 -- sh -c 'echo new > $F; sleep 3'; sleep 20"
tn_wait 20 "1: no watcher" tn_watching
TX=$(tn_newtx)
set_seen 1 k1
tn_wait 15 "1: not restored" sh -c "grep '\"type\":\"keepalive\"' $STATE/tx/$TX/try.jsonl | grep -q '\"restored\":true'"
records 1 || die "1: records"
back_seen 1 k1
tn_ssh "$CF $TX" > "$S/c1.out" 2>&1 || { cat "$S/c1.out"; die "1: confirm"; }
tn_kill k1
echo "1: back after the root's exit"

# 2. After a confirm.
tn_bg_tty k2 "$TN_TRY --state-dir $STATE --confirm 2m --idle 1m; sleep 30"
tn_wait 20 "2: no watcher" tn_watching
TX=$(tn_newtx)
tn_in k2 "echo new > $F"
set_seen 2 k2
tn_wait 120 "2: no idle clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"
tn_ssh "$CF $TX" > "$S/c2.out" 2>&1 || { cat "$S/c2.out"; die "2: confirm"; }
tn_wait 15 "2: not restored" sh -c "grep '\"type\":\"keepalive\"' $STATE/tx/$TX/try.jsonl | grep -q '\"restored\":true'"
records 2 || die "2: records"
back_seen 2 k2
tn_kill k2
echo "2: back after a confirm"

# 3. After an abort.
echo orig > "$F"
kanew() { local t; t=$(tn_newtx); [ -n "$t" ] && [ "$t" != "${TN_PREV:-}" ] && grep -q '"type":"keepalive".*"new"' "$STATE/tx/$t/try.jsonl" 2> /dev/null; }
tn_bg k3 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 --test-watcher-slow -- sh -c 'echo new > $F'; sleep 30"
tn_wait 20 "3: keepalive not set" kanew
echo "3: the keepalive record seen at $(date -u +%T.%3N)"
TX=$(tn_newtx)
set_seen 3 k3
tn_wait 30 "3: not aborted" grep -q '"type":"aborted"' "$STATE/tx/$TX/try.jsonl"
grep -q "no watcher within 10 s .*: nothing was run" "$TN_DIR/k3.out" || { cat "$TN_DIR/k3.out"; die "3: try's line"; }
grep -q "the login socket's keepalive values go back (the watcher had set them)" "$TN_DIR/k3.out" || { cat "$TN_DIR/k3.out"; die "3: no restore line"; }
records 3 || die "3: records"
back_seen 3 k3
[ "$(cat "$F")" = orig ] || die "3: the command ran"
tn_kill k3
echo "3: back after an abort"

# 4. --no-keepalive.
tn_bg_tty k4 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 --no-keepalive; sleep 5"
tn_wait 20 "4: no watcher" tn_watching
TX=$(tn_newtx)
# try says these after the watcher's record: waited for.
tn_wait 10 "4: try's line" grep -q "hostgraph: try: --no-keepalive: a lost connection is seen by unacked output and the idle limit only" "$TN_DIR/k4.out"
tn_wait 10 "4: no fallback maximum" grep -q "hostgraph: try: maximum duration .* (no keepalive signal)" "$TN_DIR/k4.out"
! grep -q '"type":"keepalive"' "$STATE/tx/$TX/try.jsonl" || die "4: a keepalive record"
back_seen 4 k4
tn_in k4 exit
tn_wait 20 "4: no exit clock" grep -q '"source":"exit"' "$STATE/tx/$TX/try.jsonl"
# The shell's last change (its history) is milliseconds old: a connection
# within D15's 20 ms (+10 ms of /proc start ticks) of it is refused as
# "older", by design. hg-u24 5.15 met it once.
sleep 0.2
tn_ssh "$CF $TX" > "$S/c4.out" 2>&1 || { cat "$S/c4.out"; die "4: confirm"; }
tn_kill k4
echo "4: --no-keepalive: unacked output, the idle limit and a maximum duration"

# 5. pidfd_getfd refused.
tn_bg_tty k5 "$TN_TRY --state-dir $STATE --test-confirm-ms 60000 --test-refuse-getfd; sleep 5"
tn_wait 20 "5: no watcher" tn_watching
TX=$(tn_newtx)
tn_wait 10 "5: try's line" grep -q "hostgraph: try: keepalive refused on the login socket (errno 1): a lost connection is seen by unacked output and the idle limit only" "$TN_DIR/k5.out"
tn_wait 10 "5: no fallback maximum" grep -q "hostgraph: try: maximum duration .* (no keepalive signal)" "$TN_DIR/k5.out"
grep '"type":"keepalive"' "$STATE/tx/$TX/try.jsonl" | grep -q '"refused":"pidfd_getfd","errno":1' || die "5: record: $(grep keepalive "$STATE/tx/$TX/try.jsonl")"
back_seen 5 k5
tn_in k5 exit
tn_wait 20 "5: no exit clock" grep -q '"source":"exit"' "$STATE/tx/$TX/try.jsonl"
# The shell's last change (its history) is milliseconds old: a connection
# within D15's 20 ms (+10 ms of /proc start ticks) of it is refused as
# "older", by design. hg-u24 5.15 met it once.
sleep 0.2
tn_ssh "$CF $TX" > "$S/c5.out" 2>&1 || { cat "$S/c5.out"; die "5: confirm"; }
tn_kill k5
echo "5: pidfd_getfd refused: said, recorded, the same fallback"
echo "try-keepalive: ok"
