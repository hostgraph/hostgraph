# A session without `final` events behaves, from its first rollback on,
# like one with them (docs/rollback.md -> The session's end, the table):
# the same sequence on two sessions, one that ended (F), one whose
# supervisor was killed (K); the verdicts must be the same, by the binary
# and by rollback.sh.
#   A  an admin's edit after the session, a rollback with
#      --skip-conflicts (exit 4), a later boot, the same rollback again:
#      the edit is still a conflict, what the first run moved is done
#   B  the edit, `--to 1` (exit 0, it does not touch the edited file), a
#      later boot, all the way back: the edit is a conflict
#   C  the edit, a first run refused (exit 3), a later boot, again
#   D  a full rollback (exit 0), an edit of what it put back, a later
#      boot, again: a conflict
# and without `final` events only, by both:
#   E  no rollback in the session's boot, an edit, a later boot: E is that
#      boot's start, so the edit counts as the session's; the dry run
#      (which writes no E) and the report list it
#   G  the edit, an incomplete rollback (exit 4) that left neither E nor a
#      record (v0.1.0-alpha.1), a later boot, again: judged by the last
#      event, as that one did: the edit is a conflict
# A later boot without a reboot: a time namespace whose boottime starts
# a second ago, another boot id mounted over the kernel's.
source "$E2E/lib.sh"
setup rb-session-end
python3 "$E2E/laterboot.py" 1 - true || skip "no time namespaces in this kernel"
SX='import os,sys; os.setxattr(sys.argv[1], "user.x", b"1")'
echo 11111111-2222-3333-4444-555555555555 > "$S/boot_id"
later() { # CMD...: in a boot that started a second ago
    sleep 2.5
    python3 "$E2E/laterboot.py" $(($(cut -d. -f1 /proc/uptime) - 1)) "$S/boot_id" "$@"
}
session() { # NAME F|K
    D=$S/$1; rm -rf "$D"; mkdir -p "$D/t"; mkfifo "$D/go"
    for f in a b c; do echo "orig $f" > "$D/t/$f"; done
    STATE=$S/state/$1; export STATE
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo new > $D/t/a; $HG_BIN checkpoint one; echo new > $D/t/b; mv $D/t/c $D/t/d; python3 -c '$SX' $D/t/d; sleep 1; sleep 0; read x < $D/go" > "$D/trace.out" 2>&1 &
    local sup=$! i
    for i in $(seq 100); do
        python3 -c 'import os,sys; os.getxattr(sys.argv[1], "user.x")' "$D/t/d" 2> /dev/null && break
        sleep 0.1
    done
    # The session waits for $D/go. K: its supervisor is killed past the last exec
    # (`sleep 0`, 1 s after the last change: E is clear of it), then it may end.
    if [ "$2" = K ]; then
        for i in $(seq 200); do ! grep -qs '"argv":\["sleep","0"\]' "$STATE"/tx/*/events.jsonl || break; sleep 0.1; done
        kill -9 $sup
    fi
    timeout 20 sh -c ': > "$1"' - "$D/go" || die "$1: the session does not wait for $D/go"
    [ "$2" = F ] || for i in $(seq 100); do pgrep -f -- "read x < $D/go" > /dev/null || break; sleep 0.1; done
    wait $sup 2> /dev/null || true
    TX=$(hg_newtx)
    n=$(grep -c '"op":"final"' "$STATE/tx/$TX/events.jsonl" || true)
    if [ "$2" = F ]; then [ "$n" -gt 0 ]; else [ "$n" = 0 ]; fi || die "$1: $n final events"
    [ "$2" = F ] || rb "$TX" --script > /dev/null
}
# on_time FILE: its last change is within the clock window of its last
# event (13 ms with 4 ms ticks). A write waits for its event's sync, so on
# a loaded disk it can be later: then a run lists it, truly.
on_time() {
    python3 - "$STATE/tx/$TX/events.jsonl" "$1" <<'PY'
import calendar, json, os, sys, time
ts = [e["ts"] for e in map(json.loads, open(sys.argv[1])) if e.get("path") == sys.argv[2] and e["op"] != "final"][-1]
t = calendar.timegm(time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S")) + int(ts[20:23]) / 1000
sys.exit(os.stat(sys.argv[2]).st_ctime - t > 0.004)
PY
}
edit() { sleep 0.2; echo "admin's" > "$D/t/$1"; }
run() { # WANT-EXIT OUT [later] ARGS: one rollback, by $BY
    local want=$1 out=$2 l= rc=0; shift 2
    [ "${1:-}" != later ] || { l=later; shift; }
    if [ $BY = bin ]; then
        $l "$HG_BIN" rollback --state-dir "$STATE" "$TX" "$@" > "$out" 2>&1 || rc=$?
    else
        $l sh "$STATE/tx/$TX/rollback.sh" "$@" > "$out" 2>&1 || rc=$?
    fi
    [ $rc = "$want" ] || { cat "$out"; bad "$W: exit $rc, want $want"; }
}
# Every failure is named, not only the first.
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
kept() { [ "$(cat "$D/t/$1")" = "admin's" ] || bad "$W: the admin's edit of $1 was overwritten"; }
# The step lines of a run, without what differs by session (paths' root,
# times, reasons): kind, path, verdict.
verdicts() {
    sed -n "s/^  \(move back\|restore\|remove\|times\|recreate\|replace\) .*$(printf %s "$D" | sed 's/[/.]/\\&/g')\/\(t[^ ]*\).*\[\([a-zA-Z ]*\).*/\1 \2 \3/p" "$1" | sort
}
same() { # OUT-NAME: F's and K's verdicts
    diff <(cat "$S/$1.F") <(cat "$S/$1.K") > "$S/$1.diff" || { cat "$S/$1.diff"; bad "$1: other verdicts than with final events (< F, > K)"; }
}
one() { # A|B|C bin|sh F|K: one sequence
    BY=$2; W=$1/$2/$3
    session "$1$2$3" "$3"
    [ $1 = D ] || edit a
    SE=$STATE/tx/$TX/end_state
    case $1 in
    D) run 0 "$D/1"; edit a ;;
    E)
        local ot=1; on_time "$D/t/b" || ot=0
        run 0 "$D/1" later --dry-run
        [ ! -e "$SE" ] || bad "$W: a dry run wrote E"
        run 0 "$D/2" later --skip-conflicts
        grep -q '^E|boot|' "$SE" || bad "$W: E: $(cat "$SE")"
        for o in 1 2; do
            grep -A1 "^counted as the session's" "$D/$o" | grep -qx "  $D/t/a" || { cat "$D/$o"; bad "$W: run $o does not list the edited file"; }
            [ $ot = 0 ] || ! grep -qx "  $D/t/b" "$D/$o" || bad "$W: run $o lists a file only the session changed"
        done
        [ "$(cat "$D/t/a")" = "orig a" ] || bad "$W: a is not back"
        return ;;
    G)
        BY=bin; run 4 "$D/1" --skip-conflicts; BY=$2
        rm "$SE" ;;
    A) run 4 "$D/1" --skip-conflicts ;;
    B) run 0 "$D/1" --to 1 ;;
    C) run 3 "$D/1" ;;
    esac
    kept a
    [ "$3" = F ] || [ $1 = G ] || grep -q "^E|" "$SE" || bad "$W: the first run recorded no E"
    cp "$SE" "$D/se" 2> /dev/null || true
    if [ $BY = bin ]; then run 3 "$D/2" later -v; else run 3 "$D/2" later; fi
    kept a
    [ ! -e "$D/se" ] || cmp -n "$(stat -c %s "$D/se")" "$D/se" "$SE" || bad "$W: what was recorded was changed"
    verdicts "$D/2" > "$S/$1$2.$3"
}
# Independent (own files, own state dir): at the same time.
pids=
for q in A B C D E G; do for b in bin sh; do for k in F K; do
    case $q$k in EF | GF) continue ;; esac
    (trap - EXIT; one $q $b $k) > "$S/$q$b$k.log" 2>&1 & pids="$pids $!"
done; done; done
for p in $pids; do wait $p || bad "a sequence stopped"; done
cat "$S"/???*.log
for q in A B C D; do for b in bin sh; do same $q$b; done; done
# rollback.sh in a boot under a second old: /proc/uptime "0.8x" became a
# number with a leading zero, which the shell reads as octal ("Illegal
# number", or a wrong end).
W=young BY=sh; session young K; sleep 1.1
until up=$(cut -d' ' -f1 /proc/uptime); case $up in *.8?) ;; *) false ;; esac; do sleep 0.02; done
rc=0; python3 "$E2E/laterboot.py" ${up%.*} "$S/boot_id" \
    sh "$STATE/tx/$TX/rollback.sh" > "$S/young.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ "$(cat "$D/t/a")" = "orig a" ] || { cat "$S/young.out"; bad "a boot under a second old: exit $rc"; }
e=$(sed -n 's/^E|boot|\([0-9]*\)[0-9]\{9\}|.*/\1/p' "$STATE/tx/$TX/end_state"); now=$(date +%s)
[ -n "$e" ] && [ $((now - e)) -le 6 ] && [ $((now - e)) -ge 0 ] || bad "a boot under a second old: E: $(grep '^E' "$STATE/tx/$TX/end_state") at $now"
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "a session without final events: its first rollback fixes what later ones judge by, as with them"
