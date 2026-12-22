# A process of a crashed session that the stop cannot end (uninterruptible
# sleep: a write to a frozen loop filesystem of the scenario's own).
#   1  rollback.sh: cannot stop it, says so, does not start (exit 1)
#   2  the binary, unattended: goes on (docs/rollback.md -> The session's
#      end, "The cgroup does not empty"): what that process may still
#      change is a conflict (`running` in the end record), left as it is;
#      everything else goes back; the rollback ends (exit 4). It once
#      tried the stop again for ever and changed nothing.
source "$E2E/lib.sh"
setup rb-unkillable
CLEANUP_HOOK='fsfreeze -u "$S/mnt" 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "^python3 $S/w.py" > /dev/null || break; pkill -f "^python3 $S/w.py"; sleep 0.3; done; umount "$S/mnt" 2>/dev/null'
truncate -s 32M "$S/img"
mkfs.ext4 -q "$S/img"
mkdir "$S/mnt"
mount -o loop "$S/img" "$S/mnt"
echo orig > "$S/mnt/f"
echo orig > "$S/a"
cat > "$S/w.py" <<PY
import os, time
f = os.open("$S/mnt/f", os.O_WRONLY | os.O_APPEND)
os.write(f, b"new")
open("$S/ready", "w").close()
time.sleep(1.5)
while True:
    os.write(f, b"x" * 4096)
    time.sleep(0.05)
PY
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo new > $S/a; python3 $S/w.py; :" > "$S/trace.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -e "$S/ready" ] && break; sleep 0.1; done
[ -e "$S/ready" ] || die "the session did not get going"
fsfreeze -f "$S/mnt"
sleep 2.5
kill -9 $sup
wait $sup 2> /dev/null || true
TX=$(hg_newtx)
P=$(pgrep -f "^python3 $S/w.py")
[ "$(cut -d' ' -f3 "/proc/$P/stat")" = D ] || die "pid $P does not sleep uninterruptibly: $(cat "/proc/$P/stat")"
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --script > /dev/null

rc=0; timeout 60 sh "$STATE/tx/$TX/rollback.sh" --skip-conflicts > "$S/sh.out" 2>&1 || rc=$?
cat "$S/sh.out"
[ $rc = 1 ] || die "1: rollback.sh exit $rc, want 1"
grep -q "the session's processes could not be stopped: $P (python3): .*not started, nothing was changed" "$S/sh.out" || die "1: not said"
[ "$(cat "$S/a")" = new ] || die "1: something was changed"
[ ! -e "$STATE/tx/$TX/rollback.sh.end_record" ] && [ ! -e "$STATE/tx/$TX/rollback.sh.session_end" ] || die "1: a record was written"
echo "1: rollback.sh does not start"

rc=0; timeout 60 "$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 4 ] || die "2: exit $rc, want 4"
[ "$(grep -c 'sent SIGTERM' "$S/rb.out")" = 1 ] || die "2: the stop was not tried once"
[ "$(cat "$S/a")" = orig ] || die "2: the other file is not back"
grep -q "restore .*/mnt/f .*SKIPPED: a process of the session that could not be stopped may still change it" "$S/rb.out" || die "2: its file"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
grep -q '|c|running|' "$STATE/tx/$RID/end_record" || die "2: the record: $(cat "$STATE/tx/$RID/end_record")"
[ -z "$(grep -l "^state_dir=$STATE$" /var/lib/hostgraph/pending/* 2> /dev/null)" ] || die "2: the marker is left"
echo "2: unattended: goes on without that process's file"
