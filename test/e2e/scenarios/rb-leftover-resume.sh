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
    TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1) || TX=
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

# A crash before the signal (before-stop): the processes still run, the
# marker and the unplanned rollback are there. `recover` reopens that
# rollback (never a second one), stops them and finishes.
rm -rf "$D"; mkdir -p "$D/sub"
printf 'orig\n' > "$D/a.conf"
printf 'w0\n' > "$D/w.conf"
touch -d '2021-03-04 05:06:07' "$D"/* "$D/sub" "$D"
treefp "$D" > "$S/before2.fp"
STATE=$S/st2; export STATE
hg -- bash -c "cd $D; echo changed > a.conf; nohup sh -c 'i=0; while :; do i=\$((i+1)); echo w\$i >> w.conf; sleep 0.05; done' > /dev/null 2>&1 & echo \$! > $S/writer.pid" > "$S/session2.out" 2>&1 &
HGPID=$!
for i in $(seq 200); do
    TX=$(ls "$STATE/tx" 2>/dev/null | head -n 1) || TX=
    [ -n "$TX" ] && grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" 2>/dev/null && break
    sleep 0.05
done
grep -q '"leftover_pids"' "$STATE/tx/$TX/meta.json" || die "2: no leftover_pids"
WPID=$(cat "$S/writer.pid")
rc=0; rb "$TX" --test-crash-at before-stop > "$S/rb2.out" 2>&1 || rc=$?
cat "$S/rb2.out"
[ $rc = 137 ] || die "2: the rollback was not killed at before-stop (exit $rc)"
kill -0 "$WPID" || die "2: the writer was stopped before the signal"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
[ -f "$PENDING/$RID" ] || die "2: no pending marker"
rc=0; "$HG_BIN" recover > "$S/recover2.out" 2>&1 || rc=$?
cat "$S/recover2.out"
[ $rc = 0 ] || die "2: recover exit $rc"
! kill -0 "$WPID" 2>/dev/null || die "2: the writer still runs"
wait "$HGPID" || die "2: the supervisor exited non-zero"
[ ! -e "$PENDING/$RID" ] || die "2: marker left"
[ "$(ls "$STATE/tx" | wc -l)" = 2 ] || { ls "$STATE/tx"; die "2: not exactly one rollback transaction"; }
treefp "$D" | diff "$S/before2.fp" - >&2 || die "2: the tree is not as before"
python3 - "$STATE/tx/$RID" <<'PY' || die "2: the reopened rollback"
import json, sys
rm = json.load(open(sys.argv[1] + "/meta.json"))
assert rm["status"] == "finished" and rm["resumes"] == 0 and "planned" not in rm, rm
evs = [json.loads(l) for l in open(sys.argv[1] + "/events.jsonl")]
stops = [e for e in evs if e["op"] == "exec" and e.get("argv", [""])[0] == "stop"]
assert len(stops) == 2, stops
assert [e["seq"] for e in evs] == list(range(len(evs))), "seq not continued"
PY
echo "2: killed before the signal: recover reopened the same rollback"
