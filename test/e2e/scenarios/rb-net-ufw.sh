# ufw on the host (phase 2 step 13): `ufw default deny incoming && ufw
# --force enable` without allowing SSH. A client outside the host (a
# network namespace on a veth, standing in for another machine) can no
# longer open an SSH connection, the runner's own connection survives;
# the rollback opens it again, ufw is inactive and /etc/ufw is as before.
# Then the same session rolled back by rollback.sh, without the binary.
# The provider's Ubuntu images ship an `allow 22/tcp` user rule ("in case
# ufw is enabled without allowing SSH first"): there the session deletes
# it first, as a real lockout would, and the rollback must put it back.
# Changes the host's firewall: only on targets in test/e2e/net-allowed,
# behind the safety net (net_host_setup: heal at 3 min, reboot at 8 min).
source "$E2E/lib.sh"
setup rb-net-ufw
command -v ufw >/dev/null || skip "no ufw"
command -v nsenter >/dev/null || skip "no nsenter"
ufw status 2>/dev/null | qgrep "Status: inactive" || skip "ufw is active on this host"
net_host_setup
# The safety net (net_host_setup) puts /etc/ufw and ufw's sysctl keys back
# too: ENABLED=yes there would enable ufw again at boot.
UFWCMD="ufw default deny incoming && ufw --force enable"
if ufw show added | qgrep -E "^ufw allow 22/tcp( |$)"; then
    UFWCMD="ufw delete allow 22/tcp && $UFWCMD"
fi
echo "session: $UFWCMD"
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

hg -- sh -c "$UFWCMD" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
cat "$S/session.out"
! conn || die "ufw did not block the client"
TX=$(basename "$(txdir)")
"$HG_BIN" show --state-dir "$STATE" "$TX" > "$S/show.txt"
cat "$S/show.txt"
grep -q "network" "$S/show.txt" || die "show: no network changes"

RC=0
t0=$(date +%s%N)
"$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/rb.out" 2>&1 || RC=$?
echo "rollback took $(( ($(date +%s%N) - t0) / 1000000 )) ms"
cat "$S/rb.out"
[ $RC = 0 ] || die "rollback: exit $RC"
conn || die "the client cannot reach SSH after the rollback"
ufw status | qgrep "Status: inactive" || die "ufw is still active"
find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum > "$S/ufw-after.txt"
diff -u "$S/ufw-before.txt" "$S/ufw-after.txt" || die "/etc/ufw is not as before"

# The same with rollback.sh, without the binary.
hg -- sh -c "$UFWCMD" > "$S/session2.out" 2>&1 || { cat "$S/session2.out"; die "session 2 failed"; }
! conn || die "2: ufw did not block the client"
T2=$(txdir)
RC=0
t0=$(date +%s%N)
sh "$T2/rollback.sh" > "$S/sh.out" 2>&1 || RC=$?
echo "rollback.sh took $(( ($(date +%s%N) - t0) / 1000000 )) ms"
cat "$S/sh.out"
[ $RC = 0 ] || die "rollback.sh: exit $RC"
conn || die "2: the client cannot reach SSH after rollback.sh"
ufw status | grep "Status: inactive" > /dev/null || die "2: ufw is still active"
find /etc/ufw -type f | LC_ALL=C sort | xargs sha256sum > "$S/ufw-after2.txt"
diff -u "$S/ufw-before.txt" "$S/ufw-after2.txt" || die "2: /etc/ufw is not as before"
net_host_pass
cleanup
