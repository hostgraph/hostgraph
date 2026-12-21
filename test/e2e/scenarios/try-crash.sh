# A `try` whose supervisor is killed (phase 3 step 5; D18 for `try`), in a
# network namespace (trynet.sh). The session creates an nf_tables table
# in the namespace and writes a file, then sleeps; `kill -9` of the
# supervisor (the `try` process). The watcher finds it gone without an
# end: it takes the end snapshots the supervisor could not (units,
# sysctl, network in the session's namespace; `end_snapshots`, taken_by
# watcher, not late) and starts a `crash` clock. At the deadline the
# unattended rollback stops what still runs (the session's end E: the
# stop), deletes the table (known from the watcher's net/after.txt) and
# puts the file back; its report names who took the snapshots; no
# hostgraph/<txid> cgroup is left.
# 2. The same after the root's exit, with a `nohup` job still running
#    (the supervisor keeps supervising it): killed then, the watcher still
#    takes the end snapshots (the session did not end), the exit clock
#    keeps running, and the table goes back at the deadline.
# timeout: 400
source "$E2E/lib.sh"
setup try-crash
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v nft > /dev/null || skip "no nft"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 21
F=$E/f
NFT() { nsenter --net=/run/netns/$TN_NS nft "$@"; }

echo orig > "$F"
tn_bg c "$HG_BIN try --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'nft add table inet hgtcrash && nft add chain inet hgtcrash c && echo new > $F; sleep 600'"
tn_wait 20 "no change" grep -qx new "$F"
TX=$(tn_newtx)
NFT list table inet hgtcrash > /dev/null || die "no table in the namespace"
SUP=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
[ "$SUP" -gt 1 ] && grep -q hostgraph /proc/$SUP/comm || die "supervisor pid $SUP"
kill -9 "$SUP"
tn_wait 20 "no end snapshots" test -s "$STATE/tx/$TX/end_snapshots"
grep -qx taken_by=watcher "$STATE/tx/$TX/end_snapshots" && grep -qx late=0 "$STATE/tx/$TX/end_snapshots" || die "end_snapshots: $(cat "$STATE/tx/$TX/end_snapshots")"
grep -qx "parts=units,sysctl,network" "$STATE/tx/$TX/end_snapshots" || die "parts: $(cat "$STATE/tx/$TX/end_snapshots")"
grep -q "hgtcrash" "$STATE/tx/$TX/net/after.txt" || die "net/after.txt lacks the table"
tn_wait 10 "no crash clock" grep -q '"type":"clock".*"source":"crash"' "$STATE/tx/$TX/try.jsonl"
echo "the supervisor killed: the watcher took the end snapshots and started the crash clock"
tn_wait 120 "not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "the file is not back"
! NFT list table inet hgtcrash > /dev/null 2>&1 || die "the table is still there"
[ ! -e "/sys/fs/cgroup/hostgraph/$TX" ] || die "the session's cgroup is left"
RB=$(grep -l "\"rolls_back\":\"$TX\"" "$STATE"/tx/*/meta.json)
python3 -c 'import json, sys; m = json.load(open(sys.argv[1])); assert m["status"] == "finished" and m.get("exit_code") == 0, (m["status"], m.get("exit_code")); assert (m.get("session_end") or {}).get("case") == "stopped", m.get("session_end")' "$RB" || die "the rollback's meta.json"
tn_journal "$TX" | grep -q "its end snapshots (units,sysctl,network) were taken by its watcher at .*, after its supervisor died$" || { tn_journal "$TX" | tail -30; die "the report does not name the snapshots"; }
tn_kill c
echo "rolled back at the deadline: the table and the file; no cgroup left"

# 2. Killed after the root's exit, a job still running.
echo orig > "$F"
tn_bg c2 "$HG_BIN try --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'nft add table inet hgtcrash && echo new > $F; nohup sleep 600 > /dev/null 2>&1 &'"
tn_wait 20 "2: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 10 "2: no exit clock" grep -q '"type":"clock".*"source":"exit"' "$STATE/tx/$TX/try.jsonl"
SUP=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
grep -q hostgraph /proc/$SUP/comm || die "2: the supervisor is gone before the kill"
kill -9 "$SUP"
tn_wait 20 "2: no end snapshots" test -s "$STATE/tx/$TX/end_snapshots"
grep -q "hgtcrash" "$STATE/tx/$TX/net/after.txt" || die "2: net/after.txt lacks the table"
! grep -q '"source":"crash"' "$STATE/tx/$TX/try.jsonl" || die "2: a crash clock over the exit clock"
tn_wait 120 "2: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "2: the file is not back"
! NFT list table inet hgtcrash > /dev/null 2>&1 || die "2: the table is still there"
[ ! -e "/sys/fs/cgroup/hostgraph/$TX" ] || die "2: the session's cgroup is left"
tn_kill c2
echo "2: killed after the root's exit (a job running): snapshots taken, the table and the file back"
echo "try-crash: ok"
