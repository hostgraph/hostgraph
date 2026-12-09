# A crashed transaction (supervisor killed with SIGKILL mid-session, so no
# `final` events) rolls back (D4): judged by identity and by ctime after
# its last logged event. The plan says the session did not end cleanly.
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
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "printf x >> $D/f; rm $D/g; mv $D/d $D/d2; printf y >> $D/d2/b; printf n > $D/new; touch $S/ready; exec sleep 60" > "$S/sess.out" 2>&1 &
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
rc=0; rb "$TX" > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "rollback exit $rc"
treefp "$D" | diff "$S/before.fp" - || die "not the original state"

echo "--- a change after the crash is a conflict"
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "printf z >> $D/f; touch $S/ready2; exec sleep 60" > "$S/sess.out" 2>&1 &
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
grep -q "changed after the session's last event" "$S/out" || die "ctime conflict not reported"
