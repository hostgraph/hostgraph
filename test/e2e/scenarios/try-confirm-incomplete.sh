# `confirm` judges the login by the session's log, so the log must be
# complete (docs/try.md -> The login is judged last). What a session's
# processes did is there at once; what its end adds (changes by others in
# the risk zone) is not until the end is written. In a network namespace
# (trynet.sh).
#   a  the session's end hangs (--test-hang-end), the supervisor alive:
#      after 5 s refused, nothing decided; --from-any accepts
#   b  the same, then the supervisor is killed: its end never comes. A
#      login made before that is refused, one made after it confirms
# timeout: 200
source "$E2E/lib.sh"
setup try-confirm-incomplete
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='pkill -9 -f "^$HG_BIN try .*--state-dir $STATE" 2> /dev/null; tn_disarm'
for f in a b; do echo orig > "$E/$f"; done
tn_up 26
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
hang() { # LEG
    L=$1
    tn_bg "$1" "$TN_TRY --state-dir $STATE --confirm 3m --test-hang-end before-finals -- sh -c 'echo new > $E/$1'"
    tn_wait 20 "$1: no watcher" tn_watching
    TX=$(tn_newtx)
    tn_wait 20 "$1: the command did not end" grep -q '"type":"root_exit"' "$STATE/tx/$TX/try.jsonl"
    tn_wait 20 "$1: the session's end does not hang" grep -q "session end hangs" "$TN_DIR/$1.out"
    SUP=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
    sleep 0.3
}
confirm() { # WANT OUT OPTS...
    local rc=0 want=$1 out=$S/$2; shift 2
    tn_ssh "$HG_BIN confirm --state-dir $STATE $* $TX" > "$out" 2>&1 || rc=$?
    sed "s/^/$L: /" "$out"
    [ $rc = "$want" ] || bad "$L: confirm $*: exit $rc, want $want"
}
undecided() { [ ! -e "$STATE/tx/$TX/decision" ] || bad "$L: decided"; }
over() { tn_kill "$L"; kill -9 "$SUP" 2> /dev/null || true; tn_disarm; }

hang a
confirm 2 a1; undecided
grep -q "log is not complete" "$S/a1" || bad "a: does not say that the log is not complete"
[ -e "$STATE/tx/$TX/decision" ] || confirm 0 a2 --from-any
over

hang b
# A login made while the supervisor lives, that confirms once it is gone.
rm -f "$S/go"
tn_bg old "until [ -e $S/go ]; do sleep 0.1; done; $HG_BIN confirm --state-dir $STATE $TX; echo rc=\$?"
sleep 1
kill -9 "$SUP"
sleep 1.5
touch "$S/go"
tn_wait 30 "b: the old login did not answer" grep -q '^rc=' "$TN_DIR/old.out"
sed 's/^/b old: /' "$TN_DIR/old.out"
grep -qx rc=2 "$TN_DIR/old.out" || bad "b: a login older than the supervisor's death: $(grep '^rc=' "$TN_DIR/old.out"), want 2"
grep -q "supervisor" "$TN_DIR/old.out" || bad "b: does not say that the supervisor died"
undecided
tn_kill old
[ -e "$STATE/tx/$TX/decision" ] || confirm 0 b2
over
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "an incomplete log confirms nothing; a dead supervisor's session is confirmed by a login made after its death"
