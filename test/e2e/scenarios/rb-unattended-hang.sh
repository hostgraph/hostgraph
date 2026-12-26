# Unattended rollback (D17) of a session that started a unit whose stop
# hangs (it ignores SIGTERM, TimeoutStopSec=300): the stop is reported
# at 30 s, the unit is killed (SIGKILL), and the rollback goes on: the
# network (a table in a private namespace) and the files go back; exit 4.
# The same for an instance of a template made in the session that nobody
# named (Wants= of a wrapper): killed at the limit, its files go after that.
source "$E2E/lib.sh"
setup rb-unattended-hang
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
netns_setup
U=hgt-hang.service
UF=/etc/systemd/system/$U
D=$E/demo
mkdir -p "$D"
CLEANUP_HOOK="systemctl kill --signal=SIGKILL $U > /dev/null 2>&1; systemctl stop $U > /dev/null 2>&1; rm -f $UF; systemctl daemon-reload; systemctl reset-failed $U > /dev/null 2>&1; ip netns del $NETNS 2>/dev/null; true"
[ ! -e "$UF" ] || die "$UF exists"
printf 'a1\n' > "$D/a.conf"
cat > "$S/unit" <<'UNIT'
[Unit]
Description=Hostgraph e2e: a unit whose stop hangs
[Service]
ExecStart=/bin/sh -c 'trap "" TERM; while :; do sleep 1; done'
TimeoutStopSec=300
UNIT
nshg -- sh -c "cp $S/unit $UF && systemctl daemon-reload && systemctl start $U && nft add table inet hgh && echo a2 > $D/a.conf" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
TX=$(basename "$(txdir)")
systemctl is-active --quiet $U || die "the unit is not running"
t0=$(date +%s)
rc=0; nsrb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
t1=$(date +%s)
cat "$S/rb.out"
echo "took $((t1 - t0)) s"
[ $rc = 4 ] || die "exit $rc, want 4"
[ $((t1 - t0)) -ge 30 ] && [ $((t1 - t0)) -lt 90 ] || die "took $((t1 - t0)) s"
grep -q "stop $U.*not stopped within 30 s: killed (SIGKILL), now inactive" "$S/rb.out" || die "the hanging stop is not reported"
! systemctl is-active --quiet $U || die "the unit still runs"
[ ! -e "$UF" ] || die "the unit file is still there"
! nsrun nft list table inet hgh > /dev/null 2>&1 || die "the network did not go back"
[ "$(cat "$D/a.conf")" = a1 ] || die "the file is not back"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$RID/meta.json" "$U" <<'PY' || die "meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
st = [x for x in m["units"]["actions"] if x["unit"] == sys.argv[2] and x["action"] == "stop"]
assert st and st[0]["outcome"] == "failed" and "30 s" in st[0].get("detail", ""), st
assert all(o["outcome"] == "done" for o in m["network"]["objects"]), m["network"]
PY
echo "a hanging stop: killed at 30 s, the network and the files went back"

T=/etc/systemd/system/hgt-hang@.service W=/etc/systemd/system/hgt-hangw.service
[ ! -e "$T" ] && [ ! -e "$W" ] || die "$T or $W exists"
CLEANUP_HOOK="systemctl kill --signal=SIGKILL 'hgt-hang@*' > /dev/null 2>&1; rm -f $T $W; systemctl stop 'hgt-hang*' > /dev/null 2>&1; $CLEANUP_HOOK"
# It says when its configuration goes while it runs.
cat > "$S/unit@" <<UNIT
[Service]
ExecStart=/bin/sh -c 'trap "" TERM; while :; do [ -e $D/new.conf ] || echo lost > $S/lost; sleep 0.1; done'
TimeoutStopSec=300
UNIT
printf '[Unit]\nWants=hgt-hang@1.service\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true\n' > "$S/unitw"
hg -- sh -c "echo new > $D/new.conf && cp $S/unit@ $T && cp $S/unitw $W && systemctl daemon-reload && systemctl start hgt-hangw" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "instance: session failed"; }
TX=$(basename "$(txdir)")
systemctl is-active --quiet hgt-hang@1 || die "the instance is not running"
rc=0; rb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 4 ] || die "instance: exit $rc, want 4"
grep -q "stop hgt-hang@1.service.*not stopped within 30 s: killed (SIGKILL), now inactive" "$S/rb.out" || die "instance: the hanging stop is not reported"
[ "$(systemctl show -p ActiveState --value hgt-hang@1)" != active ] || die "the instance still runs"
[ ! -e "$T" ] && [ ! -e "$W" ] && [ ! -e "$D/new.conf" ] || die "instance: a file is still there"
[ ! -e "$S/lost" ] || die "instance: its files went while it ran"
echo "a hanging instance: killed at 30 s, its files went after that"
