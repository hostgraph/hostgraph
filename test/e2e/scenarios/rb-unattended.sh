# Unattended rollback (phase 3 step 4, D17), in a private network
# namespace (the host's network is never touched):
# 1. A conflict on a file and on a firewall chain: `--unattended expired`
#    forces the chain (an access object), skips the file, exits 4; the
#    first line goes to stdout and the journal; meta.json says
#    `unattended`. The dry run shows the same without changing anything.
# 2. The session still running (its root too): the whole session is ended
#    (SIGHUP to the root first), `end_reason` `stopped`, then rolled back.
# 3. `--unattended` does not combine with --force or --skip-conflicts.
source "$E2E/lib.sh"
setup rb-unattended
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
netns_setup
D=$E/demo
mkdir -p "$D"
printf 'a1\n' > "$D/a.conf"
printf 'b1\n' > "$D/b.conf"

# 1.
nshg -- sh -c "nft add table inet hgu; nft add chain inet hgu c; nft add rule inet hgu c tcp dport 22 drop; echo a2 > $D/a.conf; echo b2 > $D/b.conf" || die "1: session failed"
TX=$(basename "$(txdir)")
nsrun nft add rule inet hgu c tcp dport 23 drop   # the chain changed after the session
echo a3 > "$D/a.conf"                            # the file too
rc=0; nsrb "$TX" --unattended expired --dry-run > "$S/dry.out" 2>&1 || rc=$?
cat "$S/dry.out"
nsrun nft list table inet hgu > /dev/null || die "1: the dry run removed the table"
grep -q "restore   $D/a.conf .*\[CONFLICT" "$S/dry.out" || die "1: the dry run does not show the file's conflict"
T0=$(date '+%Y-%m-%d %H:%M:%S')
rc=0; nsrb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 4 ] || die "1: exit $rc, want 4 (the file skipped)"
head -n 1 "$S/rb.out" | grep -qx "hostgraph: ${TX: -6} was not confirmed in time: rolling back (unattended)" || die "1: first line"
! nsrun nft list table inet hgu > /dev/null 2>&1 || die "1: the table with the conflict is still there (not forced)"
grep -q "network: .*hgu.*forced: it changed after the session" "$S/rb.out" || die "1: the forced chain is not reported"
[ "$(cat "$D/a.conf")" = a3 ] || die "1: the file with the conflict was overwritten"
[ "$(cat "$D/b.conf")" = b1 ] || die "1: the other file is not back"
if command -v journalctl > /dev/null; then
    ok=0
    for i in 1 2 3 4 5 6 7 8 9 10; do
        journalctl -q -t hostgraph --since "$T0" -o cat 2>/dev/null | grep -qx "hostgraph: ${TX: -6} was not confirmed in time: rolling back (unattended)" && { ok=1; break; }
        sleep 0.5
    done
    [ $ok = 1 ] || die "1: the first line is not in the journal"
    journalctl -q -t hostgraph --since "$T0" -o cat | grep -q "^hostgraph: rolled back with exceptions ${TX: -6}: .*(unattended; hostgraph show" || die "1: the summary is not in the journal"
fi
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$RID/meta.json" <<'PY' || die "1: meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
u = m["unattended"]
assert u["reason"] == "expired" and u["at"] and u["accounts"] == [], u
assert m["conflicts"] == "skip_conflicts" and m["exit_code"] == 4, m
objs = m["network"]["objects"]
assert any(o.get("forced") for o in objs), objs
assert all(o["outcome"] in ("done", "already") for o in objs), objs
PY
echo "1: the chain forced, the file skipped, exit 4"

# 2. The session still running.
printf 'c1\n' > "$D/c.conf"
nsrun "$HG_BIN" trace --state-dir "$STATE" -- sh -c "nft add table inet hgv; echo c2 > $D/c.conf; sleep 300" > "$S/session2.out" 2>&1 &
HGPID=$!
CLEANUP_HOOK="kill $HGPID 2>/dev/null; pkill -f 'sleep 300' 2>/dev/null; ${CLEANUP_HOOK:-}"
for i in $(seq 100); do [ "$(cat "$D/c.conf")" = c2 ] && break; sleep 0.05; done
TX2=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
rc=0; nsrb "$TX2" > "$S/refused.out" 2>&1 || rc=$?
grep -q "is still running (pid [0-9]*); end it first" "$S/refused.out" || { cat "$S/refused.out"; die "2: a user-run rollback was not refused"; }
rc=0; nsrb "$TX2" --unattended check-failed > "$S/rb2.out" 2>&1 || rc=$?
cat "$S/rb2.out"
[ $rc = 0 ] || die "2: exit $rc"
grep -q "the session is still running; it is ended first (SIGHUP to its root" "$S/rb2.out" || die "2: the stop is not reported"
head -n 1 "$S/rb2.out" | grep -qx "hostgraph: ${TX2: -6} failed its health checks: rolling back (unattended)" || die "2: first line"
wait "$HGPID" || true
! pgrep -f 'sleep 300' > /dev/null || die "2: the session's command still runs"
! nsrun nft list table inet hgv > /dev/null 2>&1 || die "2: the table is still there"
[ "$(cat "$D/c.conf")" = c1 ] || die "2: the file is not back"
[ ! -d "/sys/fs/cgroup/hostgraph/$TX2" ] || die "2: the session's cgroup is left"
python3 - "$STATE/tx/$TX2/meta.json" <<'PY' || die "2: meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "finished" and m["end_reason"] == "stopped", (m["status"], m.get("end_reason"))
PY
echo "2: the running session ended (SIGHUP to its root) and rolled back"

# 3.
for f in --force --skip-conflicts; do
    rc=0; nsrb "$TX" --unattended boot $f > /dev/null 2>&1 || rc=$?
    [ $rc = 2 ] || die "3: --unattended with $f: exit $rc, want 2 (usage)"
done
rc=0; nsrb "$TX" --unattended later > /dev/null 2>&1 || rc=$?
[ $rc = 2 ] || die "3: an unknown reason: exit $rc, want 2"
echo "3: usage"
