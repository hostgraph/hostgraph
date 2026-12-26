# Network state at session end (phase 2 step 13): snapshots at start and
# end, one `netstate` event per changed object, attribution (exact for
# nf_tables commits and legacy replaces, by step for ipset and routes), a
# change made outside the session while it ran (external), and `show`.
# Hostgraph runs in a private network namespace (netns_setup): its
# snapshots, its listener and the changes are all that namespace's; the
# host's firewall is never touched.
source "$E2E/lib.sh"
setup net-state
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
netns_setup
LEGACY=0; command -v iptables-legacy >/dev/null && LEGACY=1
IPSET=0; command -v ipset >/dev/null && IPSET=1
export LEGACY IPSET

# Before the session: a table with two chains and a set, a route.
nsrun nft -f - <<'NFT'
table inet hgt {
    set s { type ipv4_addr; elements = { 10.0.0.1 } }
    chain mine { type filter hook input priority 0; policy accept; }
    chain theirs { }
}
NFT
nsrun ip route add blackhole 198.51.100.1 table 4242

# Outside the session, while it runs: a rule in the other chain.
(
    for _ in $(seq 200); do [ -e "$S/go" ] && break; sleep 0.05; done
    nsrun nft add rule inet hgt theirs counter
    touch "$S/done"
) &
helper=$!

nshg -- sh -c "
    nft add rule inet hgt mine tcp dport 9 drop
    nft add element inet hgt s { 10.0.0.2 }
    iptables -N HGT
    iptables -A INPUT -j HGT
    if [ $LEGACY = 1 ]; then iptables-legacy -A INPUT -p tcp --dport 7 -j DROP; fi
    if [ $IPSET = 1 ]; then ipset create hgtset hash:ip; ipset add hgtset 192.0.2.7; fi
    ip link add hgt0 type dummy
    ip addr add 192.0.2.10/24 dev hgt0
    ip link set hgt0 up
    ip route add 203.0.113.0/24 via 192.0.2.1 table 4242
    ip route del blackhole 198.51.100.1 table 4242
    ip rule add priority 4242 lookup 4242
    touch '$S/go'
    for i in \$(seq 200); do [ -e '$S/done' ] && break; sleep 0.05; done
" || die "session failed"
wait $helper
[ -e "$S/done" ] || die "the outside change did not happen"
nsrun "$HG_BIN" show --state-dir "$STATE" "$(basename "$(txdir)")" --tree > "$S/tree.txt"
nsrun "$HG_BIN" show --files --state-dir "$STATE" "$(basename "$(txdir)")" > "$S/show.txt"
cat "$S/tree.txt"

pycheck <<'PY'
import os
def step_of(word):
    """The step of the exec (not the session's sh) whose argv contains `word`."""
    for e in tx.find(op='exec'):
        if e['step'] > 0 and word in ' '.join(e.get('argv') or []):
            return e['step']
    raise AssertionError('no exec with ' + word)
ns = {e['object']: e for e in tx.find(op='netstate')}
def one(obj, change, by, steps=None):
    e = ns.get(obj)
    assert e is not None, (obj, sorted(ns))
    assert e['change'] == change and e['by'] == by, e
    assert e['path'] is None and e['op'] == 'netstate', e
    if steps is not None:
        assert e.get('steps') == steps, (e, steps)
    return e
one('chain inet hgt mine', 'changed', 'process', [step_of('dport 9')])
one('set inet hgt s element 10.0.0.2', 'added', 'process', [step_of('10.0.0.2')])
t = one('chain inet hgt theirs', 'changed', 'external')
assert t['outside'] == ['nft'] and 'steps' not in t, t
assert 'set inet hgt s element 10.0.0.1' not in ns and 'table inet hgt' not in ns, sorted(ns)
h = one('chain ip filter HGT', 'added', 'process')
assert step_of('-N HGT') in h['steps'], h
i = ns['chain ip filter INPUT']
assert i['by'] == 'process' and step_of('-j HGT') in i['steps'], i
assert i['source'] == 'iptables_nft', i
if env('LEGACY') == '1':
    l = one('legacy chain ip filter INPUT', 'added', 'process', [step_of('dport 7')])
    assert l['source'] == 'legacy', l
if env('IPSET') == '1':
    ipset_steps = [step_of('ipset create'), step_of('ipset add')]
    one('ipset hgtset', 'added', 'steps', ipset_steps)
    one('ipset hgtset element 192.0.2.7', 'added', 'steps', ipset_steps)
# By what each ip command acts on: a link step can also change addresses
# and routes (a link removed or set down takes them along), an address
# step routes.
link_steps = sorted([step_of('link add hgt0'), step_of('hgt0 up')])
addr_step = step_of('addr add')
route_steps = sorted([step_of('route add'), step_of('route del')])
one('link hgt0', 'added', 'steps', link_steps)
one('addr hgt0 192.0.2.10/24', 'added', 'steps', sorted(link_steps + [addr_step]))
one('route4 4242 unicast 203.0.113.0/24 metric 0', 'added', 'steps', sorted(link_steps + [addr_step] + route_steps))
one('route4 4242 blackhole 198.51.100.1 metric 0', 'removed', 'steps', sorted(link_steps + [addr_step] + route_steps))
r = [k for k in ns if k.startswith('rule4 ') and '"priority":4242' in k]
assert len(r) == 1 and ns[r[0]]['change'] == 'added', sorted(ns)
assert ns[r[0]]['by'] == 'step' and ns[r[0]]['steps'] == [step_of('rule add')], ns[r[0]]
assert not [k for k in ns if k.startswith('link lo') or k.startswith('addr lo')], sorted(ns)
# The kernel's own IPv6 link-local address of the new link is not an object.
assert not [k for k in ns if k.startswith('addr hgt0 fe80:')], sorted(ns)
# netstate events come before the final events, after everything else.
seqs = [e['seq'] for e in tx.events if e['op'] == 'netstate']
first_final = min(e['seq'] for e in tx.events if e['op'] == 'final')
assert max(seqs) < first_final, (seqs, first_final)
n = tx.meta['net']
assert isinstance(n['netns_cookie'], int), n
# The log has every nf_tables generation from the start snapshot to the end.
def gen(tag):
    for l in open(f'{tx.dir}/net/{tag}.txt'):
        if l.startswith('part\tnf_tables.generation\t0\t'):
            return int(l.split('\t')[3])
commits = [e for e in tx.events if e['op'] == 'net' and e.get('via') == 'nf_tables']
gens = [e['gen'] for e in commits]
assert set(range(gen('before') + 1, gen('after') + 1)) <= set(gens), (gen('before'), gen('after'), gens)
assert len([e for e in commits if 'outside_pid' not in e]) >= 3, commits
assert [e for e in commits if 'outside_pid' in e], commits
assert n['before']['nft.txt'] == 'saved' and n['after']['nft.txt'] == 'saved', n
tree = open(env('S') + '/tree.txt').read()
assert 'firewall inet hgt: changed chain mine' in tree, tree
assert 'firewall inet hgt: added set s element 10.0.0.2' in tree, tree
assert '  by steps ' in tree and '    firewall ip filter: added chain INPUT' in tree, tree
assert 'network changes outside the session (rollback leaves them):\n  firewall inet hgt: changed chain theirs\n  firewall inet hgt: also changed outside the session by nft\n' in tree, tree
assert 'route: added 203.0.113.0/24 table 4242' in tree and 'route: removed blackhole 198.51.100.1 table 4242' in tree, tree
assert tree.count('route: added 203.0.113.0/24 table 4242') == 1, tree
assert 'rule: added priority 4242 lookup 4242' in tree, tree
show = open(env('S') + '/show.txt').read()
assert 'network (rolled back with the session)' in show, show
PY
cleanup
