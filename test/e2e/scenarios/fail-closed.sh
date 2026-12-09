# Kill the supervisor (SIGKILL) mid-session: the session's next filtered
# syscall fails with ENOSYS (the kernel's answer when the listener is gone),
# and the event log is still valid JSONL.
source "$E2E/lib.sh"
setup fail-closed
CLEANUP_HOOK='pkill -KILL -f "write-loop $S/out.txt" ; for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && [ "$(sed -n "s/populated //p" $c/cgroup.events)" = 0 ] && rmdir "$c"; done'
"$HG_BIN" trace --state-dir "$STATE" -- "$H" write-loop "$S/out.txt" 400 20 > "$S/helper.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/out.txt" ] && [ "$(wc -l < "$S/out.txt")" -ge 5 ] && break; sleep 0.1; done
[ "$(wc -l < "$S/out.txt")" -ge 5 ] || die "helper did not start writing: $(cat "$S/helper.out")"
kill -KILL "$sup"
wait "$sup" || true
for _ in $(seq 100); do grep -q 'open errno=' "$S/helper.out" && break; sleep 0.1; done
cat "$S/helper.out"
grep -q 'open errno=38 ' "$S/helper.out" || die "expected the next open to fail with ENOSYS"
lines=$(wc -l < "$S/out.txt")
# The supervisor could not remove its cgroup; wait for it to empty, remove it.
cg=/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
export LINES_WRITTEN=$lines
pycheck <<'PY'
p = env('S') + '/out.txt'
evs = [e for e in tx.events if e.get('path') == p and e['op'] != 'identity']
n = int(env('LINES_WRITTEN'))
# Every open that went through was recorded before it continued; the open in
# flight when the supervisor died may be recorded and then failed.
assert n <= len(evs) <= n + 1, (n, len(evs))
assert evs[0]['op'] == 'create' and all(e['op'] == 'write' and e['prior'] == evs[0]['seq'] for e in evs[1:])
assert tx.meta['status'] == 'running'  # the supervisor never finished
PY
