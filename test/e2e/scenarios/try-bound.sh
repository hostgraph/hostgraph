# A bound on the deadline's rollback (phase 3 step 5, B) and the
# session's end E (docs/rollback.md -> The session's end): a session end
# that never finishes (--test-hang-end) does not hold the rollback up.
# The unattended rollback stops the session (its cgroup empties: E, case
# `stopped`, durable), gives the supervisor 30 s to finish the record,
# kills it and rolls the session back without `final` events (those of a
# session whose meta.json still says running are ignored), judged by E.
# The rollback starts within the bound (60 s after the deadline: 5 s
# hangup + 15 s stop + 30 s + 10 s, docs/try.md).
# Legs (a table at the end; every leg runs):
# 1. hung before its `final` events, the file the session's last write:
#    rolled back;
# 2. hung after them, before `finished`: rolled back;
# 3. hung before them, the write followed by an exec 0.5 s later: rolled
#    back;
# 4. a plain file changed after E (by the scenario, while the rollback
#    waits for the supervisor): a conflict, skipped, exit 4;
# 5. an access object (/etc/security/..., no PAM module reads it)
#    changed after E: forced back;
# 6. hung before its end snapshots, an nft table added in a network
#    namespace of its own: the rollback that killed the supervisor takes
#    them (`end_snapshots`, taken_by=rollback), the table goes.
source "$E2E/lib.sh"
setup try-bound
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
SEC=/etc/security/hostgraph-test-try-bound.conf
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-bound/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${TPID:-}" ] && kill -9 $TPID 2>/dev/null; rm -f $SEC; true'
F=$E/f
RES=$S/results
: > "$RES"

# leg NAME HANG FILE CMD OUTSIDE(0|1) EXIT CONTENT
leg() {
    local name=$1 hang=$2 file=$3 cmd=$4 outside=$5 want_exit=$6 want=$7
    echo orig > "$file"
    rm -rf "$STATE"
    ${HG_NS:-} "$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 2000 --test-hang-end "$hang" -- sh -c "$cmd" > "$S/t-$name.out" 2>&1 &
    TPID=$!
    local i=0
    until [ -d "$STATE/tx" ] && [ -n "$(ls "$STATE/tx")" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "$name: no session"; sleep 0.1; done
    TX=$(ls "$STATE/tx" | head -n 1)
    python3 - "$STATE" "$TX" "$name" "$RES" "$file" "$outside" <<'EOF' || die "$name"
import calendar, json, os, sys, time
state, tx, name, res, path, outside = sys.argv[1:7]
txdir = os.path.join(state, "tx", tx)
def recs():
    try:
        return [json.loads(l) for l in open(os.path.join(txdir, "try.jsonl")) if l.strip()]
    except FileNotFoundError:
        return []
def rbdir():
    xs = [x for x in os.listdir(os.path.join(state, "tx")) if x != tx]
    return os.path.join(state, "tx", xs[0]) if xs else None
end = time.monotonic() + 20
while time.monotonic() < end and not [r for r in recs() if r["type"] == "clock"]:
    time.sleep(0.05)
c = [r for r in recs() if r["type"] == "clock"]
assert c, "no clock"
deadline_wall = time.time() + (int(c[0]["start_boot_ns"]) + 2000 * 10**6 - time.clock_gettime_ns(time.CLOCK_BOOTTIME)) / 1e9
def has_e():
    try:
        return any(l.startswith("E|") for l in open(os.path.join(txdir, "end_state")))
    except FileNotFoundError:
        return False
if outside == "1":
    # After E (the stop's, in end_state), while the rollback waits 30 s for
    # the supervisor.
    end = time.monotonic() + 40
    while time.monotonic() < end and not has_e():
        time.sleep(0.05)
    assert has_e(), "no E in end_state"
    time.sleep(0.1)
    with open(path, "w") as fh:
        fh.write("outside\n")
end = time.monotonic() + 120
while time.monotonic() < end and not [r for r in recs() if r["type"] == "rolled_back"]:
    time.sleep(0.2)
rb = [r for r in recs() if r["type"] == "rolled_back"]
assert rb, f"no rolled_back: {recs()}"
def wall(ts):
    return calendar.timegm(time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S")) + float("0." + ts[20:23])
m = json.load(open(os.path.join(rbdir(), "meta.json")))
assert m.get("supervisor_killed") is True, m
se = m.get("session_end") or {}
assert se.get("case") == "stopped", se
sm = json.load(open(os.path.join(txdir, "meta.json")))
assert sm["status"] == "running", sm["status"]
late_start = wall(m["start"]) - deadline_wall
late_end = wall(rb[0]["ts"]) - deadline_wall
assert late_start <= 60.5, f"the rollback started {late_start:.1f} s after the deadline"
assert late_end <= 75, f"rolled back {late_end:.1f} s after the deadline"
with open(res, "a") as fh:
    fh.write(f"{name} {late_start:.1f} {late_end:.1f} {rb[0].get('exit_code')} {se['case']}")
EOF
    local rc=0
    wait $TPID || rc=$?
    TPID=
    [ $rc = 137 ] || { cat "$S/t-$name.out"; die "$name: try ended with $rc, not killed"; }
    echo " $(cat "$file") $want_exit $want" >> "$RES"
    [ ! -e "$ARMED/$TX" ] || die "$name: the marker stays"
    journalctl --sync 2>/dev/null
    journalctl -u "hostgraph-try-$(echo "$TX" | tail -c 7).service" -o cat --no-pager > "$S/j-$name.txt"
    grep -q "did not finish session .*'s end within 30 s: killed" "$S/j-$name.txt" || { cat "$S/j-$name.txt"; die "$name: no kill line"; }
    grep -q "its end is .* (a rollback emptied the session's cgroup); changes after it are conflicts" "$S/j-$name.txt" || { cat "$S/j-$name.txt"; die "$name: the report does not name E"; }
    grep -E "SKIPPED|FORCED|forced" "$S/j-$name.txt" | sed 's/^/    /' || true
}

leg last-write before-finals "$F" "echo new > $F" 0 0 orig
leg after-finals after-finals "$F" "echo new > $F" 0 0 orig
leg later-exec before-finals "$F" "echo new > $F; sleep 0.5; /bin/true" 0 0 orig
leg plain-after-E before-finals "$F" "echo new > $F" 1 4 outside
leg access-after-E before-finals "$SEC" "echo new > $SEC" 1 0 orig
if command -v nft > /dev/null; then
    # 6. In a namespace of its own (the watcher's unit joins the try's).
    ip netns del hgtbound 2> /dev/null || true
    ip netns add hgtbound
    CLEANUP_HOOK="$CLEANUP_HOOK; ip netns del hgtbound 2> /dev/null; true"
    HG_NS="nsenter --net=/run/netns/hgtbound"
    leg snapshots before-snapshots "$F" "nft add table inet hgtbound && echo new > $F" 0 0 orig
    grep -q "^taken_by=rollback$" "$STATE/tx/$TX/end_snapshots" || die "snapshots: end_snapshots: $(cat "$STATE/tx/$TX/end_snapshots" 2>&1)"
    grep -q "^parts=units,sysctl,network$" "$STATE/tx/$TX/end_snapshots" || die "snapshots: parts: $(cat "$STATE/tx/$TX/end_snapshots")"
    grep -q "hgtbound" "$STATE/tx/$TX/net/after.txt" || die "snapshots: net/after.txt lacks the table"
    grep -q "its end snapshots (units,sysctl,network) were taken by rollback [0-9a-f]\{6\} at .*, after it stopped the session and killed its supervisor" "$S/j-snapshots.txt" || { cat "$S/j-snapshots.txt"; die "snapshots: the report"; }
    ! ip netns exec hgtbound nft list table inet hgtbound > /dev/null 2>&1 || die "snapshots: the table is still there"
    HG_NS=
    ip netns del hgtbound
fi
grep -q "changed after the session's end" "$S/j-plain-after-E.txt" || { cat "$S/j-plain-after-E.txt"; die "plain-after-E: not a conflict after the session's end"; }
rm -f "$SEC"
echo "REPORT: leg  started  done (s after the deadline)  exit  E  file  | wanted: exit  file"
sed 's/^/REPORT: /' "$RES"
awk '$4 != $7 || $6 != $8 { bad = 1 } END { exit bad }' "$RES" || die "a leg did not end as wanted"
echo "try-bound: ok"
