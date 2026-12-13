# ipset rollback, element by element (phase 2 step 13): the session
# creates a set with entries and adds an entry to an existing set; a
# fail2ban-like helper outside the session adds an entry to that set after
# the session. After the rollback the new set is gone and the existing set
# holds its own entry and the helper's, not the session's.
# (ipset sends no change notifications: an entry added by another process
# while the session runs is attributed by step, to the session's ipset
# steps; docs/rollback.md -> Network.)
# In a private network namespace (netns_setup): the host is never touched.
source "$E2E/lib.sh"
setup rb-net-ipset
command -v nsenter >/dev/null || skip "no nsenter"
command -v ipset >/dev/null || skip "no ipset"
netns_setup

nsrun ipset create hgtban hash:ip timeout 0
nsrun ipset add hgtban 192.0.2.1
nshg -- sh -c "
    set -e
    ipset create hgtnew hash:net
    ipset add hgtnew 198.51.100.0/24
    ipset add hgtnew 203.0.113.0/24
    ipset add hgtban 192.0.2.2
" || die "session failed"
TX=$(basename "$(txdir)")
nsrun ipset add hgtban 192.0.2.3

pycheck <<'PY'
ns = {e['object']: e for e in tx.find(op='netstate')}
for k in ('ipset hgtnew', 'ipset hgtnew element 198.51.100.0/24', 'ipset hgtban element 192.0.2.2'):
    # Four ipset steps: any of them (ipset has no change notifications).
    assert k in ns and ns[k]['change'] == 'added' and ns[k]['by'] == 'steps', (k, ns.get(k), sorted(ns))
PY
nsrb "$TX" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "rollback failed"; }
cat "$S/rb.out"
! nsrun ipset list hgtnew >/dev/null 2>&1 || die "the session's set is still there"
members=$(nsrun ipset list hgtban | sed -n '/^Members:/,$p' | tail -n +2 | awk '{print $1}' | sort | tr '\n' ' ')
[ "$members" = "192.0.2.1 192.0.2.3 " ] || die "hgtban: $members"
cleanup
