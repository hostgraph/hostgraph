# Rollback of network state (phase 2 step 13): a session changes nf_tables
# (native tables, iptables-nft, a table iptables-nft creates), legacy
# iptables, ipset, links, addresses, routes and rules; the rollback puts
# every object back, and the namespace's state is as before the session
# (compared with the tools' own output, not Hostgraph's snapshots).
# (A table iptables-nft creates: mangle, not nat, which would load
# nf_conntrack for the whole host.)
# Then a conflict: a chain changed after the session stops the rollback;
# --skip-conflicts leaves that table whole and puts back the rest;
# --force puts it back too.
# All in a private network namespace (netns_setup): the host is never
# touched.
source "$E2E/lib.sh"
setup rb-net
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
netns_setup
LEGACY=0; command -v iptables-legacy >/dev/null && LEGACY=1
IPSET=0; command -v ipset >/dev/null && IPSET=1
export LEGACY IPSET

# The namespace's state, normalized (indexes, counters, lifetimes; an
# empty legacy table that accepts everything is no table: it cannot be
# removed once used).
netdump() {
    NETNS=$NETNS python3 - <<'PY'
import os, re, subprocess
ns = ['nsenter', '--net=/run/netns/' + os.environ['NETNS']]
def run(*a):
    r = subprocess.run(ns + list(a), capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else ''
out = []
# Tables in name order (nft lists them in creation order).
blocks, cur = [], []
for l in run('nft', '-s', 'list', 'ruleset').splitlines():
    if not l.strip():
        continue
    cur.append(l)
    if l == '}':
        blocks.append('\n'.join(cur))
        cur = []
out += sorted(blocks) + cur
def legacy(text):
    tables, cur = [], None
    for l in text.splitlines():
        if l.startswith('#') or not l.strip():
            continue
        if l.startswith('*'):
            cur = [l]
            continue
        if l == 'COMMIT':
            body = cur[1:]
            empty = all(x.startswith(':') and x.split()[1] == 'ACCEPT' for x in body)
            if not empty:
                tables += cur
            continue
        cur.append(re.sub(r' \[\d+:\d+\]', '', l))
    return tables
if os.environ.get('LEGACY') == '1':
    out += legacy(run('iptables-legacy-save'))
if os.environ.get('IPSET') == '1':
    out += run('ipset', 'save').splitlines()
for l in run('ip', '-d', '-o', 'link', 'show').splitlines():
    l = re.sub(r'^\d+: ', '', l)
    l = re.sub(r' (qlen|numtxqueues|numrxqueues|gso_max_size|gso_max_segs|tso_max_size|tso_max_segs|gro_max_size|gso_ipv4_max_size|gro_ipv4_max_size|parentbus|parentdev) \S+', '', l)
    out.append(l)
for l in run('ip', '-o', 'addr', 'show').splitlines():
    if ' fe80:' in l:
        continue
    l = re.sub(r'^\d+: ', '', l)
    out.append(re.sub(r'\\\s+valid_lft.*', '', l))
for fam in ('-4', '-6'):
    for l in run('ip', fam, 'route', 'show', 'table', 'all').splitlines():
        if l.startswith('local ') or 'proto kernel' in l or l.startswith('multicast ') or 'fe80::' in l:
            continue
        out.append(fam + ' ' + l)
    out += [fam + ' ' + l for l in run('ip', fam, 'rule', 'show').splitlines()]
print('\n'.join(out))
PY
}

# Before the session.
nsrun nft -f - <<'NFT'
table inet hgt {
    set s { type ipv4_addr; elements = { 10.0.0.1 } }
    chain mine { type filter hook input priority 0; policy accept; ip saddr @s accept; }
    chain gone { counter; }
}
table inet doomed {
    set d { type inet_service; elements = { 22, 80 } }
    chain c { type filter hook output priority 0; policy accept; tcp dport @d accept; }
}
NFT
nsrun iptables -A INPUT -i lo -j ACCEPT
if [ $IPSET = 1 ]; then nsrun ipset create old hash:ip; nsrun ipset add old 192.0.2.99; fi
nsrun ip link add hgtpre type dummy
nsrun ip addr add 198.18.0.1/24 dev hgtpre
nsrun ip link set hgtpre up
nsrun ip route add blackhole 198.51.100.1 table 4242
nsrun ip rule add priority 4000 lookup 4000
echo orig > "$S/conf"
[ "$(nsrun sysctl -n net.ipv4.ip_forward)" = 0 ] || die "ip_forward is not 0 in a new namespace"
netdump > "$S/before.txt"

SESSION1="
    set -e
    nft add rule inet hgt mine tcp dport 9 drop
    nft add element inet hgt s { 10.0.0.2 }
    nft delete chain inet hgt gone
    nft delete table inet doomed
    nft add table inet fresh
    nft add chain inet fresh c { type filter hook input priority 10\; }
    iptables -N HGT
    iptables -A INPUT -j HGT
    iptables -t mangle -A PREROUTING -i lo -j ACCEPT
    if [ $LEGACY = 1 ]; then iptables-legacy -A INPUT -p tcp --dport 7 -j DROP; fi
    if [ $IPSET = 1 ]; then ipset create new hash:ip; ipset add new 192.0.2.7; ipset destroy old; fi
    ip link add hgt0 type dummy
    ip addr add 192.0.2.10/24 dev hgt0
    ip link set hgt0 up
    ip route add 203.0.113.0/24 via 192.0.2.1 table 4242
    ip route del blackhole 198.51.100.1 table 4242
    ip link set hgtpre mtu 1400
    ip addr del 198.18.0.1/24 dev hgtpre
    ip rule add priority 4242 lookup 4242
    ip rule del priority 4000
    sysctl -q -w net.ipv4.ip_forward=1
    echo changed > '$S/conf'
"
nshg -- sh -c "$SESSION1" || die "session failed"
netdump > "$S/end.txt"
! cmp -s "$S/before.txt" "$S/end.txt" || die "the session changed nothing"
TX=$(basename "$(txdir)")

# Dry run: the plan, nothing changed.
nsrb "$TX" --dry-run > "$S/dry.txt" || die "dry run failed: $(cat "$S/dry.txt")"
cat "$S/dry.txt"
grep -q "network: remove firewall inet fresh: table" "$S/dry.txt" || die "dry run: no table removal"
grep -q "network: put back firewall inet doomed: table" "$S/dry.txt" || die "dry run: no table put back"
netdump | cmp -s - "$S/end.txt" || die "the dry run changed the network"

nsrb "$TX" > "$S/rb.txt" 2>&1 || die "rollback failed: $(cat "$S/rb.txt")"
cat "$S/rb.txt"
netdump > "$S/after.txt"
diff -u "$S/before.txt" "$S/after.txt" || die "the network is not as before the session"
[ "$(nsrun sysctl -n net.ipv4.ip_forward)" = 0 ] || die "ip_forward was not set back"
[ "$(cat "$S/conf")" = orig ] || die "the file was not put back"
RTX=$(nsrun "$HG_BIN" list --state-dir "$STATE" --json | python3 -c 'import json,sys; print([t for t in json.load(sys.stdin) if t.get("kind") == "rollback"][0]["txid"])')
export RTX
pycheck <<'PY'
import json, os
rdir = os.path.join(os.environ['STATE'], 'tx', os.environ['RTX'])
meta = json.load(open(os.path.join(rdir, 'meta.json')))
net = meta['network']
assert net['same_boot'] is True, net
outs = {o['object']: o['outcome'] for o in net['objects']}
bad = {k: v for k, v in outs.items() if v != 'done'}
assert not bad, bad
assert all(a['outcome'] == 'done' for a in net['actions']), net['actions']
backends = {a['backend'] for a in net['actions']}
assert {'nft', 'iptables_nft', 'netlink', 'ip'} <= backends, backends
# The rollback's own snapshots and the inputs it ran.
for f in ('before.txt', 'after.txt'):
    assert os.path.exists(os.path.join(rdir, 'net', f)), f
# Every action was logged (synced) before it ran, with its objects.
evs = [json.loads(l) for l in open(os.path.join(rdir, 'events.jsonl'))]
acts = [e for e in evs if e['op'] == 'exec' and e.get('objects') is not None]
assert len(acts) >= len(net['actions']), (len(acts), net['actions'])
# Order: the network, then the net.* keys, then the files.
fwd = [e for e in evs if e['op'] == 'sysctl' and e.get('key') == 'net.ipv4.ip_forward']
files = [e for e in evs if e.get('rb_step') is not None]
assert fwd and files and acts, (fwd, files)
assert max(e['seq'] for e in acts) < fwd[0]['seq'] < min(e['seq'] for e in files), (acts[-1], fwd, files[0])
assert meta['sysctl']['actions'][0]['outcome'] == 'done', meta['sysctl']
PY

# A conflict: a rule added to chain `mine` after the session.
nshg -- sh -c "nft add rule inet hgt mine tcp dport 10 drop; nft add element inet hgt s { 10.0.0.3 }; ip rule add priority 4300 lookup 4300" || die "session 2 failed"
TX2=$(basename "$(txdir)")
nsrun nft add rule inet hgt mine tcp dport 11 drop
set +e
nsrb "$TX2" > "$S/rb2.txt" 2>&1; rc=$?
set -e
cat "$S/rb2.txt"
[ $rc = 3 ] || die "a conflict: expected exit 3, got $rc"
nsrun ip rule show | qgrep 4300 || die "a conflict changed something"
set +e
nsrb "$TX2" --skip-conflicts > "$S/rb3.txt" 2>&1; rc=$?
set -e
cat "$S/rb3.txt"
[ $rc = 4 ] || die "--skip-conflicts: expected exit 4, got $rc"
! nsrun ip rule show | qgrep 4300 || die "--skip-conflicts: the rule is still there"
nsrun nft list chain inet hgt mine | qgrep "dport 10" || die "--skip-conflicts changed the table with the conflict"
grep -q "chain mine: not put back: it changed after the session" "$S/rb3.txt" || die "--skip-conflicts: no report of the conflict"
grep -q "set s element 10.0.0.3: not put back: inet hgt has a conflict" "$S/rb3.txt" || die "--skip-conflicts: no report of the table left"
SETS=$(nsrun nft list set inet hgt s)
case $SETS in *10.0.0.3*) ;; *) die "--skip-conflicts: an object of the table with the conflict was put back: $SETS" ;; esac
set +e
nsrb "$TX2" --force > "$S/rb4.txt" 2>&1; rc=$?
set -e
cat "$S/rb4.txt"
[ $rc = 0 ] || die "--force: expected exit 0, got $rc"
! nsrun nft list chain inet hgt mine | qgrep "dport 1[01]" || die "--force: the rules are still there"
! nsrun nft list set inet hgt s | qgrep "10.0.0.3" || die "--force: the element is still there"

# rollback.sh, without the binary: the first session again.
echo orig > "$S/conf"
netdump > "$S/before3.txt"
nshg -- sh -c "$SESSION1" || die "session 3 failed"
T3=$(txdir)
netdump | cmp -s - "$S/before3.txt" && die "session 3 changed nothing"
RC=0
nsrun sh "$T3/rollback.sh" --dry-run > "$S/sh-dry.txt" 2>&1 || RC=$?
cat "$S/sh-dry.txt"
[ $RC = 0 ] || die "rollback.sh --dry-run: exit $RC"
grep -q "network: firewall inet doomed: put back" "$S/sh-dry.txt" || die "rollback.sh --dry-run: no network plan"
nsrun sh "$T3/rollback.sh" > "$S/sh.txt" 2>&1 || { cat "$S/sh.txt"; die "rollback.sh failed"; }
cat "$S/sh.txt"
netdump > "$S/after3.txt"
diff -u "$S/before3.txt" "$S/after3.txt" || die "rollback.sh: the network is not as before the session"
[ "$(nsrun sysctl -n net.ipv4.ip_forward)" = 0 ] || die "rollback.sh: ip_forward was not set back"
[ "$(cat "$S/conf")" = orig ] || die "rollback.sh: the file was not put back"
# Again: everything is done.
nsrun sh "$T3/rollback.sh" > "$S/sh2.txt" 2>&1 || { cat "$S/sh2.txt"; die "rollback.sh again failed"; }
grep -q "nothing to do" "$S/sh2.txt" || { cat "$S/sh2.txt"; die "rollback.sh again: not nothing to do"; }

# Comments on a table, a chain, a set, an element and a rule (nft lists a
# chain's without a semicolon): changed chain, changed set, all flushed.
for c in "flush chain inet hgtc c; add rule inet hgtc c accept" "delete element inet hgtc s { 192.0.2.1 }" "delete chain inet hgtc c; delete set inet hgtc s" "flush ruleset"; do
    for how in bin sh; do
        nsrun nft -f - <<'EOF'
flush ruleset
table inet hgtc {
    comment "the table"
    set s { type ipv4_addr; comment "a set; of one"; elements = { 192.0.2.1 comment "x, y", 192.0.2.2 } }
    chain c { comment "the input chain"; type filter hook input priority 0; policy accept; tcp dport 9 drop comment "nine; {"; }
    chain plain { comment "no hook"; accept; }
}
EOF
        nsrun nft list ruleset > "$S/c.before"
        nshg -- nft "$c" > "$S/session.out" 2>&1 || die "comments, $c: $(cat "$S/session.out")"
        t=$(txdir)
        rc=0
        if [ $how = bin ]; then nsrb "$(basename "$t")" > "$S/c.txt" 2>&1 || rc=$?; else nsrun sh "$t/rollback.sh" > "$S/c.txt" 2>&1 || rc=$?; fi
        nsrun nft list ruleset | sort > "$S/c.after"
        [ $rc = 0 ] && sort "$S/c.before" | diff - "$S/c.after" || { cat "$S/c.txt"; die "comments, $how, $c: exit $rc"; }
    done
done
cleanup
