# A crashed transaction (supervisor killed with SIGKILL mid-session, so no
# `final` events) rolls back (D4): judged by identity and by ctime at or
# after its last logged event (same millisecond counts as after: unit test
# changedSince). The plan says the session did not end cleanly. The
# first sessions pause before their last events so their own changes are
# clearly earlier; the last one ends on a change to a file, which then
# cannot be told from a later outside change: a conflict that says so,
# forced with --force.
source "$E2E/lib.sh"
setup rb-crashed
CLEANUP_HOOK='for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && echo 1 > "$c/cgroup.kill" 2>/dev/null; sleep 0.2; rmdir "$c" 2>/dev/null; done'
D=$E/t
mkdir -p "$D/d"
printf 'f\n' > "$D/f"
printf 'g\n' > "$D/g"
printf 'b\n' > "$D/d/b"
touch -d '2021-01-02 03:04:05' "$D/f" "$D/g" "$D/d/b"
treefp "$D" > "$S/before.fp"
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "printf x >> $D/f; rm $D/g; mv $D/d $D/d2; printf y >> $D/d2/b; printf n > $D/new; touch $S/ready; sleep 0.1; exec sleep 60" > "$S/sess.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready" ] && break; sleep 0.1; done
[ -f "$S/ready" ] || die "session did not get going: $(cat "$S/sess.out")"
sleep 0.2
kill -KILL "$sup"
wait "$sup" || true
cg=/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
TX=$(basename "$(txdir)")
grep -q '"status":"running"' "$(txdir)/meta.json" || die "expected a transaction that never finished"
grep -q '"op":"final"' "$(txdir)/events.jsonl" && die "a killed supervisor wrote final events"

rc=0; rb "$TX" --dry-run > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "dry run exit $rc"
grep -q 'the session did not end cleanly (no final events)' "$S/out" || die "crash not reported"
# The window comes from the clock resolution recorded at session start
# (meta.json clock.coarse_res_ns), not the rollback's kernel: with a 1 s
# tick (window 3 s) the session's own changes 0.1 s before its last event
# fall inside it and conflict.
M=$(txdir)/meta.json
cp "$M" "$S/meta.bak"
grep -Eq '"clock":\{"coarse_res_ns":[1-9][0-9]*\}' "$M" || die "no clock resolution in meta.json"
sed -i -E 's/"coarse_res_ns":[0-9]+/"coarse_res_ns":1000000000/' "$M"
rc=0; rb "$TX" --dry-run > "$S/out1s" || rc=$?
cp "$S/meta.bak" "$M"
cat "$S/out1s"
[ $rc = 3 ] || die "1 s tick: expected exit 3, got $rc"
grep -q "cannot tell by whom" "$S/out1s" || die "1 s tick: no window conflict"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "rollback exit $rc"
treefp "$D" | diff "$S/before.fp" - || die "not the original state"

echo "--- a change after the crash is a conflict"
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "printf z >> $D/f; touch $S/ready2; sleep 0.1; exec sleep 60" > "$S/sess.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready2" ] && break; sleep 0.1; done
sleep 0.2
kill -KILL "$sup"
wait "$sup" || true
cg=/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
TX=$(basename "$(txdir)")
sleep 0.05
printf 'later\n' >> "$D/f"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "changed after the session's last recorded event" "$S/out" || die "ctime conflict not reported"

echo "--- the session's last event changed the file: cannot tell, conflict"
printf 'h0\n' > "$D/h"
touch -d '2021-01-02 03:04:05' "$D/h"
treefp "$D" > "$S/before3.fp"
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "touch $S/ready3; sleep 0.05; printf q >> $D/h; while :; do :; done" > "$S/sess.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready3" ] && break; sleep 0.1; done
sleep 0.3
kill -KILL "$sup"
wait "$sup" || true
cg=/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
TX=$(basename "$(txdir)")
tail -n 1 "$(txdir)/events.jsonl" | grep -q "\"path\":\"$D/h\"" || die "the last event is not the change to h"
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 3 ] || die "expected exit 3, got $rc"
grep -q "$D/h .*\[CONFLICT: changed after the session's last recorded event, cannot tell by whom; --force if it was the session" "$S/out" || die "ambiguity not reported"
rc=0; rb "$TX" --force > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "--force: expected exit 0, got $rc"
treefp "$D" | diff "$S/before3.fp" - || die "--force did not restore h"
