# A person's `hostgraph rollback` of an armed, undecided `try` (phase 3
# step 5, Q2): the deadline's rollback started early. It takes the
# decision (`requested`, by the person), runs as the unattended rollback
# (reason `requested`) on the person's terminal, records `rolled_back`
# and disarms. confirm then says "too late: rolled back by ...";
# list and show say `requested`.
# 1. The rollback runs to its end.
# 2. The rollback is killed mid-way (failpoint after-rename:0): the
#    watcher finds the decider gone and finishes it (the same rollback,
#    resumed); one `requested`, one `rolled_back`, no `expired`.
source "$E2E/lib.sh"
setup try-request
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-request/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
F=$E/f
G=$E/g

newtx() { ls -t "$STATE/tx" | while read -r t; do grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" || { echo "$t"; break; }; done; }
nrec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" || true; }
unit() { echo "hostgraph-try-$(echo "$1" | tail -c 7).service"; }
waitwatcher() { local i=0; until grep -q '"type":"watcher"' "$STATE/tx/$1/try.jsonl" 2>/dev/null; do i=$((i + 1)); [ $i -lt 100 ] || die "$2: no watcher"; sleep 0.1; done; }
rbs() { grep -l "\"rolls_back\":\"$1\"" "$STATE"/tx/*/meta.json 2>/dev/null; }

check() { # check LEG TX: the end state both legs share
    local leg=$1 tx=$2
    [ "$(cat "$F")" = orig ] && [ "$(cat "$G")" = orig ] || die "$leg: not rolled back ($(cat "$F") $(cat "$G"))"
    [ ! -e "$ARMED/$tx" ] || die "$leg: the marker stays"
    grep -qx kind=requested "$STATE/tx/$tx/decision" || die "$leg: decision $(cat "$STATE/tx/$tx/decision")"
    grep -q '^by=hostgraph rollback (.*, uid [0-9]*)$' "$STATE/tx/$tx/decision" || die "$leg: decided by $(grep ^by= "$STATE/tx/$tx/decision")"
    [ "$(nrec "$tx" requested)" = 1 ] && [ "$(nrec "$tx" rolled_back)" = 1 ] && [ "$(nrec "$tx" expired)" = 0 ] && [ "$(nrec "$tx" confirmed)" = 0 ] || die "$leg: records $(cat "$STATE/tx/$tx/try.jsonl")"
    [ "$(rbs "$tx" | wc -l)" = 1 ] || die "$leg: $(rbs "$tx" | wc -l) rollbacks"
    python3 - "$(rbs "$tx")" <<'EOF' || die "$leg: the rollback's meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "finished", m["status"]
assert (m.get("unattended") or {}).get("reason") == "requested", m.get("unattended")
EOF
    local rc=0
    "$HG_BIN" confirm "$tx" --from-any --state-dir "$STATE" > "$S/c-$leg.out" 2>&1 || rc=$?
    [ $rc != 0 ] && grep -q "too late: rolled back by hostgraph rollback (.*) at " "$S/c-$leg.out" || { cat "$S/c-$leg.out"; die "$leg: confirm said ($rc)"; }
    "$HG_BIN" list --state-dir "$STATE" > "$S/l-$leg.out"
    grep "${tx: -6}" "$S/l-$leg.out" | grep -q "rolled back (requested)" || { cat "$S/l-$leg.out"; die "$leg: list"; }
    "$HG_BIN" list --state-dir "$STATE" --json | python3 -c "import json,sys; r=[x for x in json.load(sys.stdin) if x['txid']=='$tx'][0]; assert r.get('try')=='requested', r" || die "$leg: list --json"
    "$HG_BIN" show --state-dir "$STATE" "$tx" > "$S/s-$leg.out"
    grep -q "^try: rollback requested before the deadline at .* by hostgraph rollback (" "$S/s-$leg.out" || { cat "$S/s-$leg.out"; die "$leg: show"; }
}

# 1. To its end.
echo orig > "$F"; echo orig > "$G"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 60000 -- sh -c "echo new > $F; echo new > $G" > "$S/t1.out" 2>&1 || { cat "$S/t1.out"; die "1: try failed"; }
TX=$(newtx)
waitwatcher "$TX" 1
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/r1.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/r1.out"; die "1: rollback exited $rc"; }
grep -q "is a try waiting for confirmation: rolled back now, as at its deadline" "$S/r1.out" || { cat "$S/r1.out"; die "1: no first line"; }
grep -q "was not confirmed and a person asked for its rollback: rolling back" "$S/r1.out" || { cat "$S/r1.out"; die "1: no unattended line"; }
check 1 "$TX"
i=0; while systemctl is-active --quiet "$(unit "$TX")"; do i=$((i + 1)); [ $i -lt 100 ] || die "1: the watcher stays"; sleep 0.1; done
echo "1: a person's rollback before the deadline: rolled back, recorded as requested"

# 2. Killed mid-way, the watcher finishes it.
echo orig > "$F"; echo orig > "$G"
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 60000 -- sh -c "echo new > $F; echo new > $G" > "$S/t2.out" 2>&1 || { cat "$S/t2.out"; die "2: try failed"; }
TX=$(newtx)
waitwatcher "$TX" 2
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" --test-crash-at after-rename:0 > "$S/r2.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/r2.out"; die "2: rollback not killed (exit $rc)"; }
[ "$(cat "$F")" = orig ] && [ "$(cat "$G")" = new ] || die "2: not cut after the first file ($(cat "$F") $(cat "$G"))"
i=0; while [ -e "$ARMED/$TX" ]; do i=$((i + 1)); [ $i -lt 600 ] || die "2: the watcher did not finish it"; sleep 0.1; done
journalctl --sync 2>/dev/null
journalctl -u "$(unit "$TX")" -o cat --no-pager > "$S/j2.txt"
grep -q "rollback requested at .* (hostgraph rollback (" "$S/j2.txt" || { cat "$S/j2.txt"; die "2: the watcher did not follow the request"; }
grep -q "requested by hostgraph rollback (.*) did not finish: the watcher finishes it" "$S/j2.txt" || { cat "$S/j2.txt"; die "2: the watcher did not say it finishes it"; }
check 2 "$TX"
echo "2: a person's rollback killed mid-way: the watcher finished it"
echo "try-request: ok"
