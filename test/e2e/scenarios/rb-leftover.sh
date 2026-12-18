# What a session leaves running (phase 3 step 3): its command exits and
# leaves a background writer that keeps writing until stopped.
# 1. `rollback` while the root still runs: refused, as before.
# 2. `--dry-run` lists the process it would stop and stops nothing.
# 3. `rollback` stops it (logged first in its rollback transaction), the
#    supervisor ends the session (`end_reason` leftovers_stopped, `final`
#    events), the plan is made from the finished log: the writer's last
#    writes go back too; no cgroup is left.
# 4. A crashed supervisor (SIGKILL) with a process still in its cgroup:
#    the rollback stops it and removes the cgroup.
source "$E2E/lib.sh"
setup rb-leftover
D=$E/demo
mkdir -p "$D"
# A failed case may leave the writer, the session or a crashed one's cgroup.
CLEANUP_HOOK='[ -n "${WPID:-}" ] && kill -9 "$WPID" 2>/dev/null
[ -n "${HGPID:-}" ] && kill "$HGPID" 2>/dev/null
for t in $(ls "$S"/*/tx 2>/dev/null); do c=/sys/fs/cgroup/hostgraph/$t
  [ -d "$c" ] || continue; echo 1 > "$c/cgroup.kill" 2>/dev/null; sleep 0.3; rmdir "$c" 2>/dev/null; done; true'
reset_tree() {
    rm -rf "$D"; mkdir -p "$D"
    printf 'orig\n' > "$D/a.conf"
    printf 'w0\n' > "$D/w.conf"
    touch -d '2021-03-04 05:06:07' "$D"/* "$D"
    treefp "$D" > "$S/before.fp"
}
WRITER="cd $D; echo changed > a.conf; nohup sh -c 'i=0; while :; do i=\$((i+1)); echo w\$i >> w.conf; sleep 0.05; done' > /dev/null 2>&1 & echo \$! > $S/writer.pid"
start_leftover() { # NAME: the session in the background; returns once its root has exited
    STATE=$S/$1; export STATE
    rm -f "$S/writer.pid"
    hg -- bash -c "$WRITER" > "$S/$1.session" 2>&1 &
    HGPID=$!
    local i
    for i in $(seq 200); do
        TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1)
        [ -n "$TX" ] && grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" 2>/dev/null && break
        sleep 0.05
    done
    grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" || die "$1: no leftover_pids in meta.json"
    WPID=$(cat "$S/writer.pid")
    kill -0 "$WPID" || die "$1: the writer is not running"
    export TX
}

# 1. The root still runs: refused.
reset_tree
STATE=$S/root; export STATE
hg -- sleep 30 > /dev/null 2>&1 &
HGPID=$!
for i in $(seq 100); do TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1); [ -n "$TX" ] && break; sleep 0.05; done
sleep 0.5
rc=0; rb "$TX" > "$S/root.out" 2>&1 || rc=$?
cat "$S/root.out"
[ $rc != 0 ] && grep -q "is still running (pid [0-9]*); end it first" "$S/root.out" || die "1: a rollback while the root runs was not refused (exit $rc)"
# The root ends; the supervisor ends the session normally (no cgroup left).
ROOT=$(cat "/sys/fs/cgroup/hostgraph/$TX/cgroup.procs")
case $ROOT in ''|0|*[!0-9]*) die "1: the session's command: '$ROOT'" ;; esac
kill "$ROOT"; wait "$HGPID" || true
HGPID=

# 2. and 3.
reset_tree
start_leftover main
rc=0; rb "$TX" --dry-run > "$S/dry.out" 2>&1 || rc=$?
cat "$S/dry.out"
[ $rc = 0 ] || die "2: dry run exit $rc"
grep -q "would be stopped first" "$S/dry.out" && grep -q "stop pid $WPID \`sh\` (left running by step" "$S/dry.out" || die "2: the dry run does not list the writer"
kill -0 "$WPID" || die "2: the dry run stopped the writer"
[ "$(ls "$STATE/tx" | wc -l)" = 1 ] || die "2: the dry run created a transaction"
sleep 0.3
rc=0; rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 0 ] || die "3: rollback exit $rc"
grep -q "stop pid $WPID \`sh\`" "$S/rb.out" || die "3: the stop is not reported"
! kill -0 "$WPID" 2>/dev/null || die "3: the writer still runs"
wait "$HGPID" || die "3: the supervisor exited non-zero"
HGPID=
treefp "$D" | diff "$S/before.fp" - >&2 || die "3: the tree is not as before (the writer's last writes?)"
[ ! -d "/sys/fs/cgroup/hostgraph/$TX" ] || die "3: the session's cgroup is left"
[ -f "$STATE/tx/$TX/stopped" ] || die "3: no stopped file"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$TX/meta.json" "$STATE/tx/$RID" "$WPID" <<'PY' || die "3: transactions"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "finished" and m["end_reason"] == "leftovers_stopped", (m["status"], m.get("end_reason"))
rm = json.load(open(sys.argv[2] + "/meta.json"))
assert rm["kind"] == "rollback" and rm["status"] == "finished" and rm["resumes"] == 0 and "planned" not in rm, rm
evs = [json.loads(l) for l in open(sys.argv[2] + "/events.jsonl")]
assert evs[0]["op"] == "exec" and evs[0]["argv"][0] == "stop" and sys.argv[3] in evs[0]["argv"], evs[0]
assert evs[0]["path"].endswith("/hostgraph/" + m["txid"]), evs[0]
PY
echo "3: stopped, the session ended (leftovers_stopped), rolled back from the finished log"

# 4. A crashed supervisor with a process left in its cgroup.
reset_tree
start_leftover crash
SUP=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
kill -9 "$SUP"
wait "$HGPID" 2>/dev/null || true
HGPID=
kill -0 "$WPID" || die "4: the writer died with the supervisor"
[ -d "/sys/fs/cgroup/hostgraph/$TX" ] || die "4: no cgroup after the supervisor's crash"
rc=0; rb "$TX" > "$S/crash.out" 2>&1 || rc=$?
cat "$S/crash.out"
# Stopped first, then planned. A crashed session has no `final` events:
# its last logged write may or may not have happened (phase 2's limit),
# so that file can conflict; --force continues the same rollback.
grep -q "the session's supervisor died; [0-9]* process.* still in its cgroup are stopped first" "$S/crash.out" && grep -q "stop pid $WPID \`sh\`" "$S/crash.out" || die "4: the stop is not reported"
if [ $rc = 3 ]; then
    grep -q "the processes still in the cgroup of .* were stopped; nothing else was changed" "$S/crash.out" || die "4: the refusal after the stop does not say so"
    rc=0; rb "$TX" --force > "$S/crash2.out" 2>&1 || rc=$?
    cat "$S/crash2.out"
fi
[ $rc = 0 ] || die "4: rollback exit $rc"
treefp "$D" | diff "$S/before.fp" - >&2 || die "4: the tree is not as before"
! kill -0 "$WPID" 2>/dev/null || die "4: the writer still runs"
[ ! -d "/sys/fs/cgroup/hostgraph/$TX" ] || die "4: the crashed session's cgroup is left"
echo "4: crashed supervisor: the process in its cgroup stopped, the cgroup removed"

# 5. --json: stdout stays one JSON document; the stop's lines go to stderr.
reset_tree
start_leftover json
rc=0; rb "$TX" --dry-run --json > "$S/dry.json" 2> "$S/dry.err" || rc=$?
[ $rc = 0 ] || { cat "$S/dry.json" "$S/dry.err"; die "5: dry run --json exit $rc"; }
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$S/dry.json" || { cat "$S/dry.json"; die "5: dry run --json is not JSON"; }
rc=0; rb "$TX" --json > "$S/rb.json" 2> "$S/rb.err" || rc=$?
cat "$S/rb.err"
[ $rc = 0 ] || { cat "$S/rb.json"; die "5: --json exit $rc"; }
python3 - "$S/rb.json" "$TX" <<'PY' || { cat "$S/rb.json"; die "5: --json output"; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("rollback_txid") and d["txid"] == sys.argv[2], d.keys()
PY
grep -q "stop pid $WPID \`sh\`" "$S/rb.err" || die "5: the stop is not on stderr"
! kill -0 "$WPID" 2>/dev/null || die "5: the writer still runs"
wait "$HGPID" || die "5: the supervisor exited non-zero"
HGPID=
treefp "$D" | diff "$S/before.fp" - >&2 || die "5: the tree is not as before"
echo "5: --json: one JSON document on stdout, the stop on stderr"
