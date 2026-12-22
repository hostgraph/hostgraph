# The last judgment of `confirm` (D15, docs/try.md -> When the old shell
# is idle). In a network namespace (trynet.sh), every `try` with a `max`
# clock that starts after 4 s (--test-max-ms).
# The judgment that counts is the last one, after the shell has ended and
# the health checks have passed: what changed something until then makes
# the login too old, whoever ended the shell. Refused: the session has
# ended, the change, when it is rolled back; a new connection confirms.
#   a  sh, --end: the command writes a file on SIGTERM
#   b  an idle bash that writes a file as it exits (its EXIT trap)
#   c  the shell ended before; a daemon of the session writes a file while
#      a health check runs
# timeout: 300
source "$E2E/lib.sh"
setup try-confirm-late
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='pkill -f "^python3 $S/onterm.py" 2> /dev/null; tn_disarm'
# Well before the first session: a file written as one starts is an
# `external` change to it.
for f in a b c; do echo orig > "$E/$f"; done
tn_up 25
source "$E2E/tryshell.sh"

late() { # OUT: refused by the last judgment, then a new connection confirms
    says "$1" "the session has ended"; says "$1" "$E/$L"
    says "$1" "rolled back at [0-9:]+ UTC"; says "$1" "new connection"
    [ ! -e "$STATE/tx/$TX/decision" ] || { bad "$L: decided"; return 0; }
    gone "$ROOT"
    confirm 0 ${L}9
}
cat > "$S/onterm.py" <<'EOF'
import os, signal, sys, time
def term(*_):
    with open(sys.argv[1], "w") as f:
        f.write("late\n")
    os._exit(0)
signal.signal(signal.SIGTERM, term)
signal.signal(signal.SIGHUP, signal.SIG_IGN)
while True:
    time.sleep(1)
EOF
start a /bin/sh "python3 $S/onterm.py $E/a"
confirm 2 a1 --end; [ "$(cat "$E/a")" = late ] || bad "a: the command did not write"
late a1; end
start b /bin/bash "trap 'echo late > $E/b' EXIT"
confirm 2 b1; [ "$(cat "$E/b")" = late ] || bad "b: the shell did not write"
late b1; end
# The check, when `confirm` runs it (the watcher runs it too), makes a
# file; the daemon answers it with a change before the check has passed.
start c /bin/bash "setsid sh -c 'until [ -e $S/go ]; do sleep 0.1; done; echo late > $E/c' > /dev/null 2>&1 < /dev/null &" "--check '! grep -qzx confirm /proc/\$PPID/cmdline || { touch $S/go; sleep 2; }'"
tn_in c "exit"
tn_wait 20 "c: the shell did not exit" grep -q '"type":"root_exit"' "$STATE/tx/$TX/try.jsonl"
confirm 2 c1; [ "$(cat "$E/c")" = late ] || bad "c: the daemon did not write"
late c1; end
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "a write until the decision makes the login too old, whoever ended the shell; a new connection confirms"
