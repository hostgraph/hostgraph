# Unattended rollback (phase 3 step 5's first half, D17) is not refused
# for what refuses a user-run one:
# 1. dpkg or apt holds its lock outside the session (here a process holds
#    lock-frontend as apt does): the package part is left (package steps
#    and the files they cover), the rest goes back, exit 4, the report
#    names `hostgraph rollback TX`, which finishes it once the lock is
#    free. A user-run rollback is refused meanwhile (exit 2).
# 2. An unrelated session is open in the state dir: the unattended run
#    goes on and says so; a user-run one is refused.
#    The open session's risk-zone rescan logs the rollback's change as
#    `external`, attributed to the rollback "running at the same time"
#    (EXPECT_EXTERNAL).
# 3. Another rollback holds the state dir's lock: exit 5 (retried by the
#    watcher), a journal line; a user-run one exits 2.
source "$E2E/lib.sh"
EXPECT_EXTERNAL=1
setup rb-unattended-busy
pkg_setup
D=$E/demo
mkdir -p "$D"
CLEANUP_HOOK='[ -n "${HOLD:-}" ] && kill "$HOLD" 2>/dev/null; [ -n "${OTHER:-}" ] && kill $(cat "/sys/fs/cgroup/hostgraph/$OTHER/cgroup.procs" 2>/dev/null) 2>/dev/null; [ -n "${HGPID:-}" ] && wait "$HGPID" 2>/dev/null; pkg_cleanup'

# 1. dpkg's lock held outside.
printf 'a1\n' > "$D/a.conf"
hg -- sh -c "dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null; echo a2 > $D/a.conf" > "$S/session1.out" 2>&1 || { cat "$S/session1.out"; die "1: session failed"; }
TX=$(basename "$(txdir)")
systemctl stop hostgraph-testpkg.service 2>/dev/null || true
python3 -c 'import fcntl,time,sys; f=open("/var/lib/dpkg/lock-frontend","w"); fcntl.lockf(f, fcntl.LOCK_EX); open(sys.argv[1],"w").close(); time.sleep(300)' "$S/held" &
HOLD=$!
for i in $(seq 100); do [ -e "$S/held" ] && break; sleep 0.05; done
[ -e "$S/held" ] || die "1: the lock is not held"
rc=0; rb "$TX" > "$S/user1.out" 2>&1 || rc=$?
[ $rc = 2 ] && grep -q "dpkg or apt is running (pid $HOLD holds /var/lib/dpkg/lock-frontend)" "$S/user1.out" || { cat "$S/user1.out"; die "1: a user-run rollback: exit $rc, want 2"; }
rc=0; rb "$TX" --unattended expired > "$S/rb1.out" 2>&1 || rc=$?
cat "$S/rb1.out"
[ $rc = 4 ] || die "1: exit $rc, want 4"
[ "$(cat "$D/a.conf")" = a1 ] || die "1: the file outside the package is not back"
dpkg-query -W -f '${Status}' hostgraph-testpkg 2>/dev/null | grep -q 'install ok installed' || die "1: the package was changed while dpkg's lock was held"
grep -q "^packages: dpkg or apt is running (pid $HOLD holds /var/lib/dpkg/lock-frontend): the package steps and the files they cover were left, nothing was reinstalled; \`hostgraph rollback ${TX##*-}\` finishes the package part once it is done$" "$S/rb1.out" || die "1: the left package part is not reported"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$RID/meta.json" <<'PY' || die "1: meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "incomplete", m["status"]
assert m["packages"]["left"].startswith("dpkg or apt is running"), m["packages"]
assert m["packages"]["not_saved"] == [], m["packages"]
PY
kill "$HOLD"; wait "$HOLD" 2>/dev/null || true; HOLD=
rc=0; rb "$TX" > "$S/rb1b.out" 2>&1 || rc=$?
cat "$S/rb1b.out"
[ $rc = 0 ] || die "1: the user-run rollback after the lock was freed: exit $rc"
! dpkg-query -W -f '${Status}' hostgraph-testpkg 2>/dev/null | grep -q 'install ok installed' || die "1: the package part was not finished"
echo "1: dpkg's lock held outside: the package part left, then finished by hand"

# 2. An unrelated session open.
printf 'b1\n' > "$D/b.conf"
hg -- sh -c "echo b2 > $D/b.conf" > "$S/session2.out" 2>&1 || die "2: session failed"
TX2=$(basename "$(txdir)")
hg -- sleep 300 > "$S/other.out" 2>&1 &
HGPID=$!
for i in $(seq 100); do grep -lq '"status": *"running"' "$STATE"/tx/*/meta.json 2>/dev/null && break; sleep 0.05; done
OTHER=$(grep -l '"status": *"running"' "$STATE"/tx/*/meta.json | head -n 1)
[ -n "$OTHER" ] || die "2: the other session did not start"
OTHER=$(basename "$(dirname "$OTHER")")
rc=0; rb "$TX2" > "$S/user2.out" 2>&1 || rc=$?
[ $rc = 2 ] && grep -q "sessions are running" "$S/user2.out" || { cat "$S/user2.out"; die "2: a user-run rollback: exit $rc, want 2"; }
rc=0; rb "$TX2" --unattended check-failed > "$S/rb2.out" 2>&1 || rc=$?
cat "$S/rb2.out"
[ $rc = 0 ] || die "2: exit $rc"
[ "$(cat "$D/b.conf")" = b1 ] || die "2: not rolled back"
grep -q "other sessions are open (${OTHER##*-} (pid [0-9]*)): what they changed shows up as conflicts" "$S/rb2.out" || die "2: the open session is not named"
kill -0 "$HGPID" || die "2: the unrelated session was ended"
kill $(cat "/sys/fs/cgroup/hostgraph/$OTHER/cgroup.procs"); wait "$HGPID" 2>/dev/null || true; HGPID=
RID2=$(ls "$STATE/tx" | LC_ALL=C sort | grep -v "$OTHER" | tail -n 1)
python3 - "$STATE/tx/$OTHER/events.jsonl" "$D/b.conf" "$RID2" <<'PY' || die "2: the open session's record of the rollback's change"
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1])]
ext = [e for e in ev if e["op"] == "external" and e["path"] == sys.argv[2]]
assert ext and all(sys.argv[3] in e.get("reason", "") and "running at the same time" in e["reason"] for e in ext), ext
PY
echo "2: an unrelated session open: the unattended rollback went on"

# 3. Another rollback holds the lock.
printf 'c1\n' > "$D/c.conf"
hg -- sh -c "echo c2 > $D/c.conf" > "$S/session3.out" 2>&1 || die "3: session failed"
TX3=$(basename "$(txdir)")
rm -f "$S/held"
python3 -c 'import fcntl,time,sys; f=open(sys.argv[1],"a"); fcntl.flock(f, fcntl.LOCK_EX); open(sys.argv[2],"w").close(); time.sleep(300)' "$STATE/rollback.lock" "$S/held" &
HOLD=$!
for i in $(seq 100); do [ -e "$S/held" ] && break; sleep 0.05; done
rc=0; rb "$TX3" > "$S/user3.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/user3.out"; die "3: a user-run rollback: exit $rc, want 2"; }
SINCE=$(date '+%Y-%m-%d %H:%M:%S')
rc=0; rb "$TX3" --unattended expired > "$S/rb3.out" 2>&1 || rc=$?
cat "$S/rb3.out"
[ $rc = 5 ] || die "3: exit $rc, want 5"
grep -q "unattended rollback deferred: another rollback is running on this host; it is retried" "$S/rb3.out" || die "3: no deferral line"
! grep -q "rolling back (unattended)" "$S/rb3.out" || die "3: a deferred run announced a rollback"
[ "$(cat "$D/c.conf")" = c2 ] || die "3: changed while deferred"
for i in $(seq 20); do journalctl -q --since "$SINCE" -t hostgraph -o cat 2>/dev/null | grep -q "${TX3##*-}: unattended rollback deferred" && break; sleep 0.2; done
journalctl -q --since "$SINCE" -t hostgraph -o cat | grep -q "${TX3##*-}: unattended rollback deferred" || die "3: no journal line"
kill "$HOLD"; wait "$HOLD" 2>/dev/null || true; HOLD=
rc=0; rb "$TX3" --unattended expired > "$S/rb3b.out" 2>&1 || rc=$?
[ $rc = 0 ] && [ "$(cat "$D/c.conf")" = c1 ] || { cat "$S/rb3b.out"; die "3: the retry: exit $rc"; }
echo "3: another rollback holding the lock: exit 5, journal line; the retry rolled back"
