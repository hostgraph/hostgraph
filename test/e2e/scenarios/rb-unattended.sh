# Unattended rollback (phase 3 step 4, D17), in a private network
# namespace (the host's network is never touched):
# 1. A conflict on a file and on a firewall chain: `--unattended expired`
#    forces the chain (an access object), skips the file, exits 4; the
#    first line goes to stdout and the journal; meta.json says
#    `unattended`. The dry run shows the same without changing anything.
# 2. The session still running (its root too): the whole session is ended
#    (SIGHUP to the root first), `end_reason` `stopped`, then rolled back.
# 3. `--unattended` does not combine with --force or --skip-conflicts.
# 4. Killed before its stop (before-stop), the session still running:
#    `recover` stays unattended (ends the session, forces the chain).
# 5. Killed before the network (before-net): `recover` still forces.
# 6. The session's own process holds dpkg's lock: no refusal before the
#    stop (the run after the stop takes the lock).
# Case 1 also forces a net.* key (ip_default_ttl, per namespace).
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
TTL0=$(nsrun sysctl -n net.ipv4.ip_default_ttl)
nshg -- sh -c "nft add table inet hgu; nft add chain inet hgu c; nft add rule inet hgu c tcp dport 22 drop; sysctl -qw net.ipv4.ip_default_ttl=$((TTL0 + 1)); echo a2 > $D/a.conf; echo b2 > $D/b.conf" || die "1: session failed"
TX=$(basename "$(txdir)")
nsrun nft add rule inet hgu c tcp dport 23 drop   # the chain changed after the session
nsrun sysctl -qw net.ipv4.ip_default_ttl=$((TTL0 + 2))   # the key too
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
[ "$(nsrun sysctl -n net.ipv4.ip_default_ttl)" = "$TTL0" ] || die "1: the net.* key with a conflict was not forced back"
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

# 4. Killed before its stop, the session still running; recover.
printf 'd1\n' > "$D/d.conf"
nsrun "$HG_BIN" trace --state-dir "$STATE" -- sh -c "nft add table inet hgw; nft add chain inet hgw c; echo d2 > $D/d.conf; sleep 300" > "$S/session4.out" 2>&1 &
HGPID=$!
for i in $(seq 100); do [ "$(cat "$D/d.conf")" = d2 ] && break; sleep 0.05; done
TX4=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
nsrun nft add rule inet hgw c tcp dport 24 drop   # a conflict, forced unattended only
rc=0; nsrb "$TX4" --unattended expired --test-crash-at before-stop > "$S/rb4.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb4.out"; die "4: not killed at before-stop (exit $rc)"; }
R4=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 -c 'import json,sys; u=json.load(open(sys.argv[1]))["unattended"]; assert u["reason"]=="expired", u' "$STATE/tx/$R4/meta.json" || die "4: the unplanned rollback does not say unattended"
rc=0; nsrun "$HG_BIN" recover > "$S/recover4.out" 2>&1 || rc=$?
cat "$S/recover4.out"
[ $rc = 0 ] || die "4: recover exit $rc"
wait "$HGPID" || true
! nsrun nft list table inet hgw > /dev/null 2>&1 || die "4: the chain with the conflict was not forced"
[ "$(cat "$D/d.conf")" = d1 ] || die "4: the file is not back"
python3 - "$STATE/tx/$TX4/meta.json" "$STATE/tx/$R4/meta.json" <<'PY' || die "4: meta.json"
import json, sys
m = json.load(open(sys.argv[1])); r = json.load(open(sys.argv[2]))
assert m["end_reason"] == "stopped", m.get("end_reason")
assert r["status"] == "finished" and r["unattended"]["reason"] == "expired", r
PY
echo "4: killed before the stop: recover stayed unattended"

# 5. Killed before the network; recover.
printf 'e1\n' > "$D/e.conf"
nshg -- sh -c "nft add table inet hgx; nft add chain inet hgx c; echo e2 > $D/e.conf" || die "5: session failed"
TX5=$(basename "$(txdir)")
nsrun nft add rule inet hgx c tcp dport 25 drop
rc=0; nsrb "$TX5" --unattended boot --test-crash-at before-net > "$S/rb5.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb5.out"; die "5: not killed at before-net (exit $rc)"; }
nsrun nft list table inet hgx > /dev/null || die "5: the network was changed before the failpoint"
rc=0; nsrun "$HG_BIN" recover > "$S/recover5.out" 2>&1 || rc=$?
cat "$S/recover5.out"
[ $rc = 0 ] || die "5: recover exit $rc"
! nsrun nft list table inet hgx > /dev/null 2>&1 || die "5: the resumed rollback did not force the chain"
[ "$(cat "$D/e.conf")" = e1 ] || die "5: the file is not back"
echo "5: killed before the network: recover still forced"

# 6. The session's own process holds dpkg's lock.
LOCKF=/var/lib/dpkg/lock-frontend
CLEANUP_HOOK="pkill -f hg-e2e-holds-dpkg-lock 2>/dev/null; rm -f /var/lib/dpkg/hg-e2e-unattended; ${CLEANUP_HOOK:-}"
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "touch /var/lib/dpkg/hg-e2e-unattended; exec python3 -c 'import fcntl,time,sys; f=open(\"$LOCKF\",\"w\"); fcntl.lockf(f, fcntl.LOCK_EX); open(\"$S/locked\",\"w\").close(); time.sleep(300)' hg-e2e-holds-dpkg-lock" > "$S/session6.out" 2>&1 &
HGPID=$!
for i in $(seq 100); do [ -e "$S/locked" ] && break; sleep 0.05; done
[ -e "$S/locked" ] || die "6: the session did not take the lock"
TX6=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
rc=0; rb "$TX6" > "$S/rb6u.out" 2>&1 || rc=$?
grep -q "is still running" "$S/rb6u.out" || { cat "$S/rb6u.out"; die "6: a user-run rollback was not refused"; }
rc=0; rb "$TX6" --unattended check-failed > "$S/rb6.out" 2>&1 || rc=$?
cat "$S/rb6.out"
[ $rc = 0 ] || die "6: exit $rc (refused for the session's own lock?)"
wait "$HGPID" || true
[ ! -e /var/lib/dpkg/hg-e2e-unattended ] || die "6: not rolled back"
echo "6: the session's own dpkg lock: no refusal"
