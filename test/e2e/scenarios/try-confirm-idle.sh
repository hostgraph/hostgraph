# When the old shell is idle (D15, docs/try.md): by the kernel, only if no
# other process in the session's cgroup has the shell's session id; bash's
# step marker only adds the typed line. In a network namespace
# (trynet.sh), every `try` with a `max` clock that starts after 4 s
# (--test-max-ms):
#   a  sh with a long silent command: refused, the process named; then
#      --end: confirmed, and neither the shell nor the command runs
#   b  bash at its prompt with a background job: refused, the job named;
#      the job over, confirmed
#   c, d  bash and sh at their prompt: ended and confirmed
#   e  bash that left a daemon with its own session (setsid): confirmed,
#      the daemon goes on
#   f, g  sh and bash, --wait with a command that writes at its end: the login is then
#      older than the last change: refused, the change named, nothing
#      ended; a new connection confirms
#   h, i  bash and sh with a nohup program that must stay (docs/try.md ->
#      confirm): refused, the shell's pid named; SIGHUP to that pid ends
#      the shell alone, a plain confirm then confirms, the program goes on
# timeout: 600
source "$E2E/lib.sh"
setup try-confirm-idle
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='pkill -f "^sleep 31[0-9]$" 2> /dev/null; tn_disarm'
# Well before the first session: a file written as one starts is an
# `external` change to it.
for f in a b c d e f g h i; do echo orig > "$E/$f"; done
tn_up 24
source "$E2E/tryshell.sh"

start a /bin/sh "sleep 311"; A=$(pid 311)
confirm 2 a1; says a1 "sleep.*$A"; undecided
! grep -q "kill $A" "$S/a1" || bad "a: advises to kill the command"
confirm 0 a2 --end; sleep 0.5; gone "$ROOT"; gone "$A"
end
start b /bin/bash "sleep 312 &"; B=$(pid 312)
confirm 2 b1; says b1 "sleep.*$B"; undecided
kill "$B" 2> /dev/null || true; sleep 0.5
confirm 0 b2; gone "$ROOT"
end
start c /bin/bash ""; confirm 0 c1; gone "$ROOT"; end
start d /bin/sh ""; confirm 0 d1; gone "$ROOT"; end
start e /bin/bash "setsid sleep 315 > /dev/null 2>&1 < /dev/null &"; DE=$(pid 315)
confirm 0 e1; gone "$ROOT"
kill -0 "$DE" 2> /dev/null || bad "e: the daemon was ended"
kill "$DE" 2> /dev/null || true
end
for w in "f /bin/sh" "g /bin/bash"; do
    set -- $w
    start $1 $2 "sleep 9; echo late > $E/$1"
    confirm 2 ${1}1 --wait; says ${1}1 "$E/$1"; undecided
    [ "$(cat "$E/$1")" = late ] || bad "$1: --wait did not wait"
    confirm 0 ${1}2; gone "$ROOT"
    end
done
for w in "h /bin/bash 316" "i /bin/sh 317"; do
    set -- $w
    start $1 $2 "nohup sleep $3 > /dev/null 2>&1 &"; N=$(pid $3)
    confirm 2 ${1}1; says ${1}1 "sleep.*$N"; says ${1}1 "pid $ROOT"; undecided
    kill -HUP "$ROOT"; sleep 1; gone "$ROOT"
    kill -0 "$N" 2> /dev/null || bad "$1: the nohup program ended with the shell"
    confirm 0 ${1}2
    kill -0 "$N" 2> /dev/null || bad "$1: confirm ended the nohup program"
    kill "$N" 2> /dev/null || true
    end
done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "idle by the shell's session id: a silent command, a background job and a late write seen; a setsid daemon left alone"
