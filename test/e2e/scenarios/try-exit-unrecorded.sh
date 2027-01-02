# The record of the root's exit is missing from try.jsonl; the session's end is
# in meta.json. The exit clock starts at that end:
#   running    the watcher runs when the supervisor goes
#   restarted  the watcher was stopped, its successor finds the end
#   error      an armed `try` whose command was never run (its child failed
#              before the exec: one Landlock layer too many), status "error"
# Each is rolled back at the deadline; the watcher writes the missing record.
# timeout: 200
source "$E2E/lib.sh"
setup try-exit-unrecorded
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='chattr -i "$STATE"/tx/*/try.jsonl 2> /dev/null || true; tn_disarm || true'
F=$S/conf
T=("$HG_BIN" try --state-dir "$STATE" --risk-zone none --checks none --test-confirm-ms 8000)
rolled() {
    tn_wait 40 "$1: not rolled back at the deadline: $(cat "$STATE/tx/$TX/try.jsonl")" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
    [ "$(cat "$F")" = old ] || die "$1: $F is $(cat "$F")"
    # (running: the watcher could not write it either)
    [ "$1" = running ] || grep '"type":"root_exit"' "$STATE/tx/$TX/try.jsonl" | qgrep '"by_session_end":true' || die "$1: no exit on record"
    tn_wait 10 "$1: still armed" test ! -e "/var/lib/hostgraph/armed/$TX"
}
unrecorded() { # LEG: a session whose exit record cannot be written
    echo old > "$F"
    rm -f "$S/go" "$S/up"
    "${T[@]}" -- sh -c "echo new > $F; : > $S/up; while [ ! -e $S/go ]; do sleep 0.1; done" > "$S/$1.out" 2>&1 &
    local p=$!
    tn_wait 20 "$1: not started: $(cat "$S/$1.out")" test -e "$S/up"
    TX=$(hg_newtx)
    [ "$1" != restarted ] || systemctl stop "$(tn_unit "$TX")"
    chattr +i "$STATE/tx/$TX/try.jsonl"
    : > "$S/go"
    wait $p || true
    chattr -i "$STATE/tx/$TX/try.jsonl"
    grep -q "cannot record the root's exit" "$S/$1.out" || die "$1: the exit was recorded: $(cat "$S/$1.out")"
}
unrecorded running
rolled running
unrecorded restarted
"$HG_BIN" recover --armed > "$S/backstop.out" 2>&1 || die "restarted: the backstop: $(cat "$S/backstop.out")"
rolled restarted
# error
cat > "$S/ll.py" <<'EOF'
import ctypes, os, struct, sys
l = ctypes.CDLL(None, use_errno=True)
if l.syscall(444, None, 0, 1) < 2: sys.exit(77)
l.prctl(38, 1, 0, 0, 0)
for i in range(16):
    fd = l.syscall(444, ctypes.create_string_buffer(struct.pack("Q", 1 << 11)), 8, 0)
    if l.syscall(446, fd, 0): sys.exit(77)
    os.close(fd)
os.execv(sys.argv[1], sys.argv[1:])
EOF
echo old > "$F"
python3 "$S/ll.py" "${T[@]}" --landlock -- sh -c "echo new > $F" > "$S/error.out" 2>&1 && rc=0 || rc=$?
[ $rc != 77 ] || { echo "error: no Landlock ABI 2 here"; exit 0; }
TX=$(hg_newtx)
grep -q '"status":"error"' "$STATE/tx/$TX/meta.json" || die "error: $(cat "$S/error.out")"
rolled error
