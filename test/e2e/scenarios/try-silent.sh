# A silent drop of the session's own SSH connection (phase 3 step 5,
# D13), in a network namespace (trynet.sh): tn_cut drops that
# connection's packets toward sshd, so sshd sees silence (no RST, no
# FIN). A shell `try` (deadline 15 s) per run:
# 1.  at the prompt: keepalive (e) or the idle limit (--idle 1m),
#     whichever comes first, starts the clock;
# 1b. at the prompt with --no-keepalive: the idle limit;
# 2.  during a command with output: (d) unacked output (90 s);
# 3.  during a silent command: (e) keepalive.
# Each run: a `loss` record and a `clock` record (source loss, the
# signal, its start), REPORT lines with the time from the cut; 2 s before
# the deadline the session's root (and run 3's command) still run:
# nothing is ended before the deadline; at the deadline the file is
# rolled back.
# timeout: 900
source "$E2E/lib.sh"
setup try-silent
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 16
tn_netem_ok || skip "no sch_netem"
F=$E/f

run() { # NAME OPTS LINE SIGNAL...
    local n=$1 opts=$2 line=$3 w ok= src sig start dl cut0 root
    shift 3
    echo orig > "$F"
    tn_bg_tty "$n" "$TN_TRY --state-dir $STATE --test-confirm-ms 15000 $opts"
    tn_wait 20 "$n: no watcher" tn_watching
    TX=$(tn_newtx)
    tn_in "$n" "echo new > $F"
    tn_wait 10 "$n: no change" grep -qx new "$F"
    [ -z "$line" ] || tn_in "$n" "$line"
    # 5 s: the client's keystroke chaff (OpenSSH >= 9.5, up to ~3 s after
    # the last input) and sshd's answers end first; an answer whose ACK
    # the cut drops stays in flight, and no keepalive probe goes out
    # while data is in flight (only unacked output could then fire).
    sleep 5
    cut0=$(tn_boot_ns)
    tn_cut "$n"
    sleep 3
    echo "REPORT: $n: 3 s after the cut, sshd's side: $(nsenter --net=/run/netns/$TN_NS ss -Htnoi state established "sport = :$TN_PORT" "dport = :$(tn_port "$n")" | grep -oE 'timer:\([^)]*\)|unacked:[0-9]+|bytes_sent:[0-9]+|bytes_acked:[0-9]+' | tr '\n' ' ')"
    tn_wait 240 "$n: no clock" grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl"
    read -r src sig start dl < <(tn_clock "$TX")
    [ "$src" = loss ] || die "$n: clock source $src: $(cat "$STATE/tx/$TX/try.jsonl")"
    for w in "$@"; do [ "$sig" = "$w" ] && ok=1; done
    [ -n "$ok" ] || die "$n: signal $sig, wanted $*"
    grep -q "\"type\":\"loss\".*\"signal\":\"$sig\"" "$STATE/tx/$TX/try.jsonl" || die "$n: no loss record"
    echo "REPORT: $n: the clock started by $sig $(((start - cut0) / 1000000)) ms after the cut"
    root=$(tn_root "$TX")
    tn_until_boot $((dl - 2000000000))
    kill -0 "$root" 2> /dev/null || die "$n: the session's root ended before the deadline"
    if [ "$line" = "sleep 600" ]; then
        grep -qx sleep /proc/$(pgrep -P "$root" | head -n 1)/comm 2> /dev/null || die "$n: the command ended before the deadline"
    fi
    [ "$(tn_rec "$TX" rolled_back)" = 0 ] || die "$n: rolled back before the deadline"
    tn_wait 90 "$n: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
    [ "$(cat "$F")" = orig ] || die "$n: not back"
    tn_heal
    tn_kill "$n"
    echo "$n: $sig started the clock; nothing ended before the deadline; rolled back"
}

run 1 "--idle 1m" "" keepalive idle
run 1b "--idle 1m --no-keepalive" "" idle
run 2 "" "while :; do echo tick; sleep 0.1; done" unacked
run 3 "" "sleep 600" keepalive
echo "try-silent: ok"
