# Unattended rollback (D17) of a session that started a unit whose stop
# hangs (it ignores SIGTERM, TimeoutStopSec=300): the stop is reported
# at 30 s, the unit is killed (SIGKILL), and the rollback goes on: the
# network (a table in a private namespace) and the files go back; exit 4.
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
