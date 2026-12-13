# Network attribution events (phase 2 step 13): netlink sockets of the
# route and netfilter protocols (one `net` event per process and
# protocol), iptables-legacy's table replace (setsockopt), SIOC* socket
# ioctls (SIOCSIFMTU from python; SIOCADDRT, SIOCDELRT and SIOCSIFFLAGS
# from hg-testhelper, SIOCGIFFLAGS not notified); arptables/ebtables
# replaces and ARP ioctls are `uncaptured`.
# Everything runs in a private network namespace (`unshare -n`), so the
# host's network is never touched; the kernel may load nf_tables,
# ip_tables and ip6_tables for it. Commits in another namespace are not
# the host's: no nf_tables commit event.
source "$E2E/lib.sh"
setup net-events
command -v unshare >/dev/null || skip "no unshare"
command -v ip >/dev/null || skip "no ip"
LEGACY=0; command -v iptables-legacy >/dev/null && LEGACY=1
NFT=0; command -v nft >/dev/null && NFT=1
cat > "$E/net.py" <<'PY'
import fcntl, socket, struct, sys
mode = sys.argv[1]
if mode == "route2":
    # Two route sockets and a generic one in one process: one event.
    for proto in (0, 0, 16):
        socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, proto).close()
elif mode == "ioctl":
    s = socket.socket()
    # SIOCSIFMTU on lo (struct ifreq: name[16], int, padding).
    fcntl.ioctl(s, 0x8922, struct.pack("16si20x", b"lo", 1500))
    # SIOCDARP with an empty arpreq: fails, recorded anyway.
    try:
        fcntl.ioctl(s, 0x8953, bytes(68))
    except OSError:
        pass
    # The SIOCSIFMTU number on a regular file: another driver's, no event.
    with open(sys.argv[2], "rb") as f:
        try:
            fcntl.ioctl(f, 0x8922, bytes(40))
        except OSError:
            pass
elif mode == "ebt":
    r = socket.socket(socket.AF_INET, socket.SOCK_RAW, 255)
    try:
        r.setsockopt(0, 128, bytes(8))   # EBT_SO_SET_ENTRIES
    except OSError:
        pass
    # SO_SET_ADD_COUNTERS (65): not a replace, no event.
    try:
        r.setsockopt(0, 65, bytes(8))
    except OSError:
        pass
PY
printf 'x\n' > "$E/f"
hg -- unshare -n sh -c "
    ip link set lo up && ip addr add 10.9.9.1/32 dev lo &&
    python3 '$E/net.py' route2 && python3 '$E/net.py' ioctl '$E/f' && python3 '$E/net.py' ebt &&
    \"\$H\" net-ioctls &&
    if [ $LEGACY = 1 ]; then iptables-legacy -A INPUT -p tcp --dport 9 -j DROP && ip6tables-legacy -A INPUT -p tcp --dport 9 -j DROP; fi &&
    if [ $NFT = 1 ]; then nft add table inet hgt && nft add chain inet hgt c; fi
" || die "session failed"
LEGACY=$LEGACY NFT=$NFT pycheck <<'PY'
net = tx.find(op='net')
def by(name, via):
    return [e for e in net if e['chain'][-1] == name and e['via'] == via]
# ip: netlink-route once per process (two ip processes, each once).
ip = [e for e in net if e['chain'][-1] == 'ip']
assert len(ip) == 2 and all(e['via'] == 'netlink-route' for e in ip), ip
assert all(e['path'] is None and e['sys'] == 'socket' for e in ip), ip
py = [e for e in net if e['chain'][-1] == 'python3']
# route2: one route event; ioctl: SIOCSIFMTU (not the file's).
r = [e for e in py if e['via'] == 'netlink-route']
assert len(r) == 1, py
io = [e for e in py if e['via'] == 'ioctl']
assert len(io) == 1 and io[0]['ioctl'] == 'SIOCSIFMTU' and io[0]['sys'] == 'ioctl', io
th = [e for e in net if e['chain'][-1] == 'hg-testhelper']
assert [e['ioctl'] for e in th] == ['SIOCADDRT', 'SIOCDELRT', 'SIOCSIFFLAGS'], th
assert all(e['via'] == 'ioctl' and e['sys'] == 'ioctl' and e['path'] is None for e in th), th
unc = [e for e in tx.find(op='uncaptured') if e.get('for') == 'net']
arp = [e for e in unc if e.get('ioctl') == 'SIOCDARP']
assert len(arp) == 1 and arp[0]['for'] == 'net' and arp[0]['via'] == 'ioctl' and 'ARP' in arp[0]['reason'], unc
ebt = [e for e in unc if e.get('via') == 'ebtables-legacy']
assert len(ebt) == 1 and ebt[0]['for'] == 'net' and ebt[0]['sys'] == 'setsockopt', unc
assert len(unc) == 2, unc
if env('LEGACY') == '1':
    l4 = [e for e in net if e['via'] == 'iptables-legacy']
    l6 = [e for e in net if e['via'] == 'ip6tables-legacy']
    assert len(l4) >= 1 and len(l6) >= 1, net
    assert all(e['sys'] == 'setsockopt' for e in l4 + l6), net
    assert all(e['tables'] == ['ip filter'] for e in l4) and all(e['tables'] == ['ip6 filter'] for e in l6), net
if env('NFT') == '1':
    nf = [e for e in net if e['via'] == 'netlink-netfilter']
    assert len(nf) >= 2 and all(e['chain'][-1] == 'nft' for e in nf), nf
# Commits in the session's own namespace are not the host's.
assert not [e for e in net if e['via'] == 'nf_tables' and 'outside_pid' not in e], net
# Network snapshots at start and end.
n = tx.meta['net']
for k in ('before', 'after'):
    for part in ('link.json', 'addr.json', 'route4.json', 'route6.json', 'rule4.json', 'rule6.json'):
        assert n[k][part] == 'saved', (k, part, n[k])
import os
for tag in ('before', 'after'):
    t = open(os.path.join(tx.dir, 'net', tag + '.txt')).read()
    assert t.startswith('hostgraph net snapshot 1\n'), t[:80]
assert tx.meta['stats']['net_snapshots'] == 2, tx.meta['stats']
PY
cleanup
