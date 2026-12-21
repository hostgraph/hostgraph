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
# Both times processes of the session still run when the watcher takes
# them: the rollback that stops them takes them again at E.
# 3. A unit a leftover starts through D-Bus after the supervisor died
#    goes back (the snapshots at E).
# timeout: 600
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
tn_bg c "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'nft add table inet hgtcrash && nft add chain inet hgtcrash c && echo new > $F; sleep 600'"
tn_wait 20 "no change" grep -qx new "$F"
TX=$(tn_newtx)
NFT list table inet hgtcrash > /dev/null || die "no table in the namespace"
SUP=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
[ "$SUP" -gt 1 ] && grep -q hostgraph /proc/$SUP/comm || die "supervisor pid $SUP"
kill -9 "$SUP"
tn_wait 20 "no end snapshots" test -s "$STATE/tx/$TX/end_snapshots"
grep -qx taken_by=watcher "$STATE/tx/$TX/end_snapshots" && grep -qx late=0 "$STATE/tx/$TX/end_snapshots" && grep -qx cgroup_empty=0 "$STATE/tx/$TX/end_snapshots" || die "end_snapshots: $(cat "$STATE/tx/$TX/end_snapshots")"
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
# The watcher's came while `sleep 600` ran: the rollback that stopped it
# (E, case 2) took them again, before acting (Q1 of step 6's review).
grep -qx taken_by=rollback "$STATE/tx/$TX/end_snapshots" && grep -qx replaced=watcher "$STATE/tx/$TX/end_snapshots" && grep -qx after=stop "$STATE/tx/$TX/end_snapshots" || die "end_snapshots after the rollback: $(cat "$STATE/tx/$TX/end_snapshots")"
tn_journal "$TX" | grep -q "its end snapshots (units,sysctl,network) were taken again by rollback [0-9a-f]\{6\} at .*, its end (it emptied the session's cgroup); its watcher's, at .*, came while processes of the session still ran$" || { tn_journal "$TX" | tail -30; die "the report does not name the snapshots"; }
tn_kill c
echo "rolled back at the deadline: the table and the file; the end snapshots taken again at E; no cgroup left"

# 2. Killed after the root's exit, a job still running.
echo orig > "$F"
tn_bg c2 "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'nft add table inet hgtcrash && echo new > $F; nohup sleep 600 > /dev/null 2>&1 &'"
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
grep -qx taken_by=rollback "$STATE/tx/$TX/end_snapshots" && grep -qx replaced=watcher "$STATE/tx/$TX/end_snapshots" || die "2: end_snapshots after the rollback: $(cat "$STATE/tx/$TX/end_snapshots")"
tn_kill c2
echo "2: killed after the root's exit (a job running): snapshots taken, again at E; the table and the file back"

# 3. A leftover changes a unit through D-Bus after the supervisor died,
#    during the clock (Q1 of step 6's review). The session names the unit
#    (`systemctl is-active`, D6) and leaves a process with no filtered
#    call left to make: it connects to systemd's private bus and starts
#    the unit once told. The watcher's end snapshot (taken before) has the
#    unit inactive; the rollback that stops the leftover takes them again
#    at E, sees it active, and stops it.
U=hgt-crash-dbus
UD=/usr/local/lib/systemd/system
made_ud=; [ -d $UD ] || made_ud=1
crash_units_cleanup() {
    systemctl stop $U.service > /dev/null 2>&1 || true
    rm -f $UD/$U.service
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    systemctl daemon-reload || true
    systemctl reset-failed $U.service > /dev/null 2>&1 || true
}
CLEANUP_HOOK='tn_disarm; crash_units_cleanup'
mkdir -p $UD
printf '[Service]\nExecStart=/bin/sleep 600\n' > $UD/$U.service
systemctl daemon-reload
[ "$(systemctl is-active $U.service)" != active ] || die "3: $U active before"
TRIG=$E/dbus-go
rm -f "$TRIG"
cat > "$E/dbus.py" <<'PY'
# StartUnit over /run/systemd/private (peer to peer, no bus daemon), once
# sys.argv[2] exists. Everything it needs is loaded first: after the
# supervisor died, only unfiltered calls work (stat, sleep, AF_UNIX).
import os, socket, struct, sys, time
unit, trig = sys.argv[1], sys.argv[2]
def pad(b, n): return b + b"\0" * ((-len(b)) % n)
def call(member, args):
    body = b""
    for x in args:
        body = pad(body, 4); xb = x.encode(); body += struct.pack("<I", len(xb)) + xb + b"\0"
    f = b""
    for code, sig, val in ((1, "o", "/org/freedesktop/systemd1"), (2, "s", "org.freedesktop.systemd1.Manager"),
                           (3, "s", member), (6, "s", "org.freedesktop.systemd1"), (8, "g", "s" * len(args))):
        f = pad(f, 8) + bytes([code, len(sig)]) + sig.encode() + b"\0"
        vb = val.encode()
        f = (pad(f, 4) + struct.pack("<I", len(vb)) if sig != "g" else f + bytes([len(vb)])) + vb + b"\0"
    return pad(b"l\x01\x00\x01" + struct.pack("<III", len(body), 1, len(f)) + f, 8) + body
msg = call("StartUnit", [unit, "replace"])
auth = b"\0AUTH EXTERNAL " + str(os.getuid()).encode().hex().encode() + b"\r\n"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
while not os.path.exists(trig):
    time.sleep(0.1)
s.connect("/run/systemd/private")
s.sendall(auth)
assert s.recv(4096).startswith(b"OK"), "no auth"
s.sendall(b"BEGIN\r\n" + msg)
r = s.recv(4096)
print("dbus.py: reply type", r[1] if len(r) > 1 else None, flush=True)
time.sleep(600)
PY
echo orig > "$F"
tn_bg c3 "$TN_TRY --state-dir $STATE --test-confirm-ms 20000 -- sh -c 'systemctl is-active $U.service; echo new > $F; python3 $E/dbus.py $U.service $TRIG & sleep 600'"
tn_wait 20 "3: no change" grep -qx new "$F"
TX=$(tn_newtx)
tn_wait 10 "3: no leftover" pgrep -f "$E/dbus.py" > /dev/null
SUP=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")
grep -q hostgraph /proc/$SUP/comm || die "3: supervisor pid $SUP"
kill -9 "$SUP"
tn_wait 20 "3: no end snapshots" test -s "$STATE/tx/$TX/end_snapshots"
grep -qx taken_by=watcher "$STATE/tx/$TX/end_snapshots" && grep -qx cgroup_empty=0 "$STATE/tx/$TX/end_snapshots" || die "3: end_snapshots: $(cat "$STATE/tx/$TX/end_snapshots")"
! grep -q "$U.service.*active running" "$STATE/tx/$TX/systemd-after.txt" || die "3: the watcher's snapshot has the unit active"
touch "$TRIG"
tn_wait 10 "3: the leftover did not start the unit" sh -c "[ \"\$(systemctl is-active $U.service)\" = active ]"
grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl" && die "3: rolled back before the leftover's change"
tn_wait 120 "3: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(systemctl is-active $U.service)" != active ] || { tn_journal "$TX" | tail -30; die "3: the unit the leftover started is still active"; }
[ "$(cat "$F")" = orig ] || die "3: the file is not back"
grep -qx taken_by=rollback "$STATE/tx/$TX/end_snapshots" && grep -qx replaced=watcher "$STATE/tx/$TX/end_snapshots" || die "3: end_snapshots after the rollback: $(cat "$STATE/tx/$TX/end_snapshots")"
tn_journal "$TX" | grep -q "taken again by rollback" || { tn_journal "$TX" | tail -30; die "3: the report does not say the snapshots were taken again"; }
tn_kill c3
crash_units_cleanup
echo "3: a unit a leftover started through D-Bus after the supervisor died is stopped (snapshots at E)"
echo "try-crash: ok"
