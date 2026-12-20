# A bound on the deadline's rollback (phase 3 step 5, B): a session end
# that never finishes (--test-hang-end) does not hold the rollback up.
# The unattended rollback stops the session, gives its supervisor 30 s to
# finish the record, kills it and rolls the session back as a crashed one
# (identities; `final` events of a session whose meta.json still says
# running are ignored). The rollback starts within the bound (60 s after
# the deadline: 5 s hangup + 15 s stop + 30 s + 10 s, docs/try.md).
# 1. Hung before its `final` events, the file the session's last write.
# 2. Hung after them, before `finished`: the finals are ignored ("did
#    not end cleanly"). 3. Hung before them, the write followed by a later
#    exec (0.5 s after). Every leg runs; a table at the end; the scenario
#    fails if a leg did not roll the file back (exit 0).
source "$E2E/lib.sh"
setup try-bound
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
ARMED=/var/lib/hostgraph/armed
CLEANUP_HOOK='for m in $ARMED/*; do grep -q "^state_dir=.*/try-bound/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; [ -n "${TPID:-}" ] && kill -9 $TPID 2>/dev/null; true'
F=$E/f

RES=$S/results
: > "$RES"
for leg in before-finals after-finals before-finals:later-exec; do
    hang=${leg%%:*}
    cmd="echo new > $F"
    [ "$leg" = "${leg%:later-exec}" ] || cmd="echo new > $F; sleep 0.5; /bin/true"
    echo orig > "$F"
    rm -rf "$STATE"
    "$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 2000 --test-hang-end $hang -- sh -c "$cmd" > "$S/t-$hang.out" 2>&1 &
    TPID=$!
    i=0; until [ -d "$STATE/tx" ] && [ -n "$(ls "$STATE/tx")" ]; do i=$((i + 1)); [ $i -lt 100 ] || die "$hang: no session"; sleep 0.1; done
    TX=$(ls "$STATE/tx" | head -n 1)
    python3 - "$STATE" "$TX" "$leg" "$RES" <<'EOF' || die "$leg"
import json, os, sys, time
state, tx, hang, res = sys.argv[1:5]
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
assert rb, f"no rolled_back: {recs()}"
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
print(f"{hang}: the rollback started {late_start:.1f} s after the deadline, done {late_end:.1f} s after it, exit {rb[0].get('exit_code')}")
open(res, "a").write(f"{hang} {late_start:.1f} {late_end:.1f} {rb[0].get('exit_code')}")
EOF
    rc=0; wait $TPID || rc=$?
    TPID=
    [ $rc = 137 ] || { cat "$S/t-$hang.out"; die "$leg: try ended with $rc, not killed"; }
    echo " $(cat "$F")" >> "$RES"
    [ ! -e "$ARMED/$TX" ] || die "$leg: the marker stays"
    journalctl --sync 2>/dev/null
    journalctl -u "hostgraph-try-$(echo "$TX" | tail -c 7).service" -o cat --no-pager > "$S/j-$leg.txt"
    grep -q "did not finish session .*'s end within 30 s: killed; rolled back as a crashed session" "$S/j-$leg.txt" || { cat "$S/j-$leg.txt"; die "$leg: no kill line"; }
    grep -q "did not end cleanly (no final events)" "$S/j-$leg.txt" || { cat "$S/j-$leg.txt"; die "$leg: not judged as a crashed session"; }
    grep -E "SKIPPED|restore " "$S/j-$leg.txt" | sed 's/^/    /'  || true
done
echo "leg  started(s after deadline)  done(s)  exit  file"
cat "$RES"
awk '$4 != 0 || $5 != "orig" { bad = 1 } END { exit bad }' "$RES" || die "a leg did not roll the file back"
echo "try-bound: ok"
