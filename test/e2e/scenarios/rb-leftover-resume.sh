# A crash between the stop of a session's leftovers and the plan (phase 3
# step 3, failpoint after-stop): the rollback transaction holds only the
# stop, its pending marker stays; the supervisor still ends the session;
# `hostgraph recover` resumes it from the finished log, deciding directory
# times then (no plan was made before the crash).
source "$E2E/lib.sh"
setup rb-leftover-resume
PENDING=/var/lib/hostgraph/pending
D=$E/demo
CLEANUP_HOOK='[ -n "${WPID:-}" ] && kill -9 "$WPID" 2>/dev/null
grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'
rm -rf "$D"; mkdir -p "$D/sub"
printf 'orig\n' > "$D/a.conf"
printf 'w0\n' > "$D/w.conf"
touch -d '2021-03-04 05:06:07' "$D"/* "$D/sub" "$D"
treefp "$D" > "$S/before.fp"
STATE=$S/st; export STATE
hg -- bash -c "cd $D; echo changed > a.conf; touch sub/new; nohup sh -c 'i=0; while :; do i=\$((i+1)); echo w\$i >> w.conf; sleep 0.05; done' > /dev/null 2>&1 & echo \$! > $S/writer.pid" > "$S/session.out" 2>&1 &
HGPID=$!
for i in $(seq 200); do
    TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1)
    [ -n "$TX" ] && grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" 2>/dev/null && break
    sleep 0.05
done
grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" || die "no leftover_pids"
WPID=$(cat "$S/writer.pid")

rc=0; rb "$TX" --test-crash-at after-stop > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 137 ] || die "the rollback was not killed at after-stop (exit $rc)"
! kill -0 "$WPID" 2>/dev/null || die "the writer still runs"
wait "$HGPID" || die "the supervisor exited non-zero"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
[ "$RID" != "$TX" ] || die "no rollback transaction"
[ -f "$PENDING/$RID" ] || die "no pending marker after the crash"
python3 - "$STATE/tx/$TX/meta.json" "$STATE/tx/$RID/meta.json" <<'PY' || die "after the crash"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "finished" and m["end_reason"] == "leftovers_stopped", m
rm = json.load(open(sys.argv[2]))
assert rm["status"] == "running" and rm["planned"] is False and "dir_times" not in rm, rm
PY

rc=0; "$HG_BIN" recover > "$S/recover.out" 2>&1 || rc=$?
cat "$S/recover.out"
[ $rc = 0 ] || die "recover exit $rc"
[ ! -e "$PENDING/$RID" ] || die "marker left after recover"
treefp "$D" | diff "$S/before.fp" - >&2 || die "the tree is not as before (directory times decided?)"
python3 - "$STATE/tx/$RID/meta.json" <<'PY' || die "the rollback after recover"
import json, sys
rm = json.load(open(sys.argv[1]))
assert rm["status"] == "finished" and rm["resumes"] == 0 and "planned" not in rm and "dir_times" in rm, rm
PY
[ "$(ls "$STATE/tx" | wc -l)" = 2 ] || die "more than one rollback transaction"
echo "resumed by recover from the finished log"
