# A full shell history (docs/path-classes.md -> shell-history): bash writes
# it at its exit through readline's temp name, `.bash_history-NNNNN.tmp`,
# renamed over the file. That write is no change of the session's: it makes
# no login too old, and a rollback leaves it. In a network namespace
# (trynet.sh), a home directory of its own with 500 lines (bash's default
# limit), two shell `try`s with a `max` clock that starts after 4 s:
#   a  `confirm` ends the idle shell: confirmed
#   b  a login made before the first shell's exit (the second terminal of
#      docs/try.md): the shell exits, that login confirms
# Both logs show the temp name (else nothing was tested). Then both are
# rolled back, b by the binary, a by rollback.sh: the history stays, with
# the lines the shells wrote at their exit.
# timeout: 300
source "$E2E/lib.sh"
setup try-confirm-history
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
H=/home/hg-e2e-history
[ ! -e $H ] || die "$H is there"
CLEANUP_HOOK="tn_disarm; rm -rf $H"
for f in a b; do echo orig > "$E/$f"; done
mkdir -m 700 $H
seq -f 'echo old-%g' 500 > $H/.bash_history; chmod 600 $H/.bash_history
tn_up 28
source "$E2E/tryshell.sh"

written() { # LEG: the shell wrote its history at its exit, through the temp name
    [ "$(wc -l < $H/.bash_history)" = 500 ] || bad "$1: $(wc -l < $H/.bash_history) lines in the history"
    grep -qxF "echo $1 > $E/$1" $H/.bash_history || bad "$1: the shell's line is not in the history"
    [ "$(ls -A $H)" = .bash_history ] || bad "$1: left in the home: $(ls -A $H)"
    python3 - "$STATE/tx/$TX/events.jsonl" "$H" <<'P' || bad "$1: the events of the history"
import json, re, sys
temp = re.compile(re.escape(sys.argv[2]) + r"/\.bash_history-\d{5}\.tmp$")
ev = [e for e in map(json.loads, open(sys.argv[1])) if temp.match(e.get("path") or "")]
print("temp name:", [(e["op"], e.get("record_only")) for e in ev])
# `final`: the temp name is gone at the session's end, so it has no state.
sys.exit(not ({"create", "rename"} <= {e["op"] for e in ev}
              and all(e.get("record_only") == "shell-history" for e in ev if e["op"] not in ("identity", "final"))
              and all(e.get("state") is None for e in ev if e["op"] == "final")))
P
}

start a "/bin/bash HOME=$H" ""
confirm 0 a1; gone "$ROOT"; written a; A=$TX; end

start b "/bin/bash HOME=$H" ""
tn_bg second "until [ -e $S/go ]; do sleep 0.1; done; $HG_BIN confirm --state-dir $STATE $TX; echo rc=\$?; touch $S/said"
sleep 1 # logged in well before the exit
[ "$(tn_rec "$TX" root_exit)" = 0 ] || die "b: the shell has exited already"
tn_in b "exit"
tn_wait 20 "b: the shell did not exit" grep -q '"type":"root_exit"' "$STATE/tx/$TX/try.jsonl"
touch "$S/go"; tn_wait 30 "b: no answer" test -e "$S/said"; sleep 0.2
sed 's/^/b: /' "$TN_DIR/second.out"
grep -qx "rc=0" "$TN_DIR/second.out" || bad "b: the second terminal's login was refused"
written b; tn_kill second; B=$TX
[ "$(tn_rec "$B" confirmed)" = 1 ] || bad "b: not confirmed"
end

cp $H/.bash_history "$S/history"
"$HG_BIN" rollback --state-dir "$STATE" "$B" > "$S/rb-b.out" 2>&1 || { cat "$S/rb-b.out"; bad "b: rollback: exit $?"; }
sh "$STATE/tx/$A/rollback.sh" > "$S/rb-a.out" 2>&1 || { cat "$S/rb-a.out"; bad "a: rollback.sh: exit $?"; }
for f in a b; do [ "$(cat "$E/$f")" = orig ] || bad "$f: not rolled back"; done
cmp "$S/history" $H/.bash_history || bad "the rollback changed the history"
[ "$(ls -A $H)" = .bash_history ] || bad "after the rollback, in the home: $(ls -A $H)"
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "a full history written at the shell's exit: no change of the session's, left by both rollbacks"
