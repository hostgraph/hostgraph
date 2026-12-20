# A bound on the deadline's rollback (phase 3 step 5, B): a session end
# that never finishes (--test-hang-end) does not hold the rollback up.
# The unattended rollback stops the session, gives its supervisor 30 s to
# finish the record, kills it and rolls the session back as a crashed one
# (identities; `final` events of a session whose meta.json still says
# running are ignored). The rollback starts within the bound (60 s after
# the deadline: 5 s hangup + 15 s stop + 30 s + 10 s, docs/try.md).
# 1. Hung before its `final` events. 2. Hung after them, before
# `finished`: the finals are ignored ("did not end cleanly").
source "$E2E/lib.sh"
setup try-bound
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-bound/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${TPID:-}" ] && kill -9 $TPID 2>/dev/null; true'
F=$E/f

for hang in before-finals after-finals; do
    echo orig > "$F"
    rm -rf "$STATE"
    "$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 2000 --test-hang-end $hang -- sh -c "echo new > $F" > "$S/t-$hang.out" 2>&1 &
    TPID=$!
    i=0; until [ -d "$STATE/tx" ] && [ -n "$(ls "$STATE/tx")" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "$hang: no session"; sleep 0.1; done
    TX=$(ls "$STATE/tx" | head -n 1)
    python3 - "$STATE" "$TX" "$hang" <<'EOF' || die "$hang"
import json, os, sys, time
state, tx, hang = sys.argv[1:4]
txdir = os.path.join(state, "tx", tx)
def recs():
    try:
        return [json.loads(l) for l in open(os.path.join(txdir, "try.jsonl")) if l.strip()]
    except FileNotFoundError:
        return []
end = time.monotonic() + 20
while time.monotonic() < end and not [r for r in recs() if r["type"] == "clock"]:
    time.sleep(0.05)
c = [r for r in recs() if r["type"] == "clock"]
assert c, "no clock"
deadline_wall = time.time() + (int(c[0]["start_boot_ns"]) + 2000 * 10**6 - time.clock_gettime_ns(time.CLOCK_BOOTTIME)) / 1e9
end = time.monotonic() + 120
while time.monotonic() < end and not [r for r in recs() if r["type"] == "rolled_back"]:
    time.sleep(0.2)
rb = [r for r in recs() if r["type"] == "rolled_back"]
assert rb and rb[0].get("exit_code") == 0, f"no rolled_back with exit 0: {recs()}"
def wall(ts):
    import calendar
    t = time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S")
    return calendar.timegm(t) + float("0." + ts[20:23])
rbs = [x for x in os.listdir(os.path.join(state, "tx")) if x != tx]
assert len(rbs) == 1, rbs
m = json.load(open(os.path.join(state, "tx", rbs[0], "meta.json")))
assert m.get("supervisor_killed") is True, m
sm = json.load(open(os.path.join(txdir, "meta.json")))
assert sm["status"] == "running", sm["status"]
late_start = wall(m["start"]) - deadline_wall
late_end = wall(rb[0]["ts"]) - deadline_wall
# The bound is on the waits: 60 s to the first step; the rollback itself
# is a small one here.
assert late_start <= 60.5, f"the rollback started {late_start:.1f} s after the deadline"
assert late_end <= 75, f"rolled back {late_end:.1f} s after the deadline"
print(f"{hang}: the rollback started {late_start:.1f} s after the deadline, done {late_end:.1f} s after it")
EOF
    rc=0; wait $TPID || rc=$?
    TPID=
    [ $rc = 137 ] || { cat "$S/t-$hang.out"; die "$hang: try ended with $rc, not killed"; }
    [ "$(cat "$F")" = orig ] || die "$hang: not rolled back"
    [ ! -e "$ARMED/$TX" ] || die "$hang: the marker stays"
    journalctl --sync 2>/dev/null
    journalctl -u "hostgraph-try-$(echo "$TX" | tail -c 7).service" -o cat --no-pager > "$S/j-$hang.txt"
    grep -q "did not finish session .*'s end within 30 s: killed; rolled back as a crashed session" "$S/j-$hang.txt" || { cat "$S/j-$hang.txt"; die "$hang: no kill line"; }
    if [ $hang = after-finals ]; then
        grep -q "did not end cleanly (no final events)" "$S/j-$hang.txt" || { cat "$S/j-$hang.txt"; die "$hang: the finals were not ignored"; }
    fi
done
echo "try-bound: ok"
