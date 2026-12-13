# ufw on the host (phase 2 step 13): `ufw default deny incoming && ufw
# --force enable` without allowing SSH. A client outside the host (a
# network namespace on a veth, standing in for another machine) can no
# longer open an SSH connection, the runner's own connection survives;
# the rollback opens it again, ufw is inactive and /etc/ufw is as before.
# Changes the host's firewall: only on targets in test/e2e/net-allowed,
# behind the safety net (net_host_setup: heal at 3 min, reboot at 8 min).
source "$E2E/lib.sh"
setup rb-net-ufw
command -v ufw >/dev/null || skip "no ufw"
command -v nsenter >/dev/null || skip "no nsenter"
ufw status 2>/dev/null | grep -q "Status: inactive" || skip "ufw is active on this host"
net_host_setup
UFWBAK=$S/etc-ufw
cp -a /etc/ufw "$UFWBAK"
# The safety net also puts /etc/ufw back (ENABLED=yes there would enable
# ufw again at boot).
cat >> "$NETW/heal.sh" <<HEAL
[ -d "$UFWBAK" ] && rm -rf /etc/ufw && cp -a "$UFWBAK" /etc/ufw
HEAL
find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum > "$S/ufw-before.txt"

# The client: a namespace with a veth to the host.
ip netns del hgt-ufwc 2>/dev/null || true
ip link del hgtu0 2>/dev/null || true
ip netns add hgt-ufwc
ip link add hgtu0 type veth peer name hgtu1 netns hgt-ufwc
ip addr add 10.99.0.1/24 dev hgtu0
ip link set hgtu0 up
nsenter --net=/run/netns/hgt-ufwc ip addr add 10.99.0.2/24 dev hgtu1
nsenter --net=/run/netns/hgt-ufwc ip link set hgtu1 up
nsenter --net=/run/netns/hgt-ufwc ip link set lo up
CLEANUP_HOOK="ip link del hgtu0 2>/dev/null; ip netns del hgt-ufwc 2>/dev/null; ${CLEANUP_HOOK:-}"
conn() {
    nsenter --net=/run/netns/hgt-ufwc python3 -c '
import socket, sys
s = socket.socket()
s.settimeout(3)
try:
    s.connect(("10.99.0.1", 22))
except OSError:
    sys.exit(1)
'
}
conn || die "the client cannot reach SSH before the session"

hg -- sh -c "ufw default deny incoming && ufw --force enable" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
cat "$S/session.out"
! conn || die "ufw did not block the client"
TX=$(basename "$(txdir)")
"$HG_BIN" show --state-dir "$STATE" "$TX" > "$S/show.txt"
cat "$S/show.txt"
grep -q "network" "$S/show.txt" || die "show: no network changes"

RC=0
"$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/rb.out" 2>&1 || RC=$?
cat "$S/rb.out"
[ $RC = 0 ] || die "rollback: exit $RC"
conn || die "the client cannot reach SSH after the rollback"
ufw status | grep -q "Status: inactive" || die "ufw is still active"
find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum > "$S/ufw-after.txt"
diff -u "$S/ufw-before.txt" "$S/ufw-after.txt" || die "/etc/ufw is not as before"
net_host_pass
cleanup
