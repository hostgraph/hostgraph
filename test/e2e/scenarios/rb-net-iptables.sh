# Network rollback with iptables only (Debian 13's default: no nft
# installed; phase 2 step 13): nft is hidden from PATH. The session's
# iptables-nft creates the ip and ip6 filter tables, a chain with a jump to
# it, a rule and a policy; a second session changes the tables iptables
# created and only those changes go. iptables cannot delete
# a table, so the rollback deletes them over netlink, without nft. The
# rollback is killed after its first network action and `recover` finishes
# it: its own half-done work is not a conflict. A session that touches no
# path; a crashed session (nothing is put back).
# In a private network namespace (netns_setup): the host is never touched.
source "$E2E/lib.sh"
setup rb-net-iptables
command -v nsenter >/dev/null || skip "no nsenter"
command -v iptables-nft >/dev/null || skip "no iptables-nft"
NFT=$(command -v nft || true)
netns_setup

# PATH without nft.
mkdir -p "$S/bin"
for d in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        [ -e "$f" ] || continue
        n=${f##*/}
        [ "$n" = nft ] && continue
        [ -e "$S/bin/$n" ] || ln -s "$f" "$S/bin/$n"
    done
done
OLDPATH=$PATH
export PATH=$S/bin
CLEANUP_HOOK="export PATH=$OLDPATH; ${CLEANUP_HOOK:-}"
! command -v nft >/dev/null || die "nft is still in PATH"
iptables -V | qgrep nf_tables || skip "iptables is not iptables-nft"

nshg -- sh -c "
    set -e
    iptables -A INPUT -p tcp --dport 22 -j ACCEPT
    iptables -P INPUT DROP
    ip6tables -A INPUT -p tcp --dport 22 -j ACCEPT
    iptables -N HGT
    iptables -A HGT -s 192.0.2.0/24 -j DROP
    iptables -A INPUT -j HGT
" || die "session failed"
nsrun iptables -S | qgrep "dport 22" || die "the session's rule is not there"
TX=$(basename "$(txdir)")

pycheck <<'PY'
n = tx.meta['net']
# nft is not there (or nf_tables not loaded yet: no rules); iptables-nft is
# compared.
assert n['before']['nft.txt'] != 'saved' and n['after']['nft.txt'] != 'saved', n
assert n['after']['iptables-nft.txt'] == 'saved', n
assert n['before']['iptables-nft.txt'] in ('saved', 'nf_tables not loaded (no rules)'), n
ns = {e['object']: e for e in tx.find(op='netstate')}
for k in ('table ip filter', 'chain ip filter INPUT', 'chain ip filter HGT', 'table ip6 filter', 'chain ip6 filter INPUT'):
    assert k in ns and ns[k]['change'] == 'added' and ns[k]['by'] == 'process', (k, sorted(ns))
PY

# Killed before its second network action.
RC=0
nsrb "$TX" --test-crash-at after-net-action > "$S/rb.out" 2>&1 || RC=$?
cat "$S/rb.out"
[ $RC = 137 ] || die "failpoint: exit $RC, want a kill"
left=$(nsrun iptables-save | grep -c '^\*' || true)$(nsrun ip6tables-save | grep -c '^\*' || true)
[ "$left" = 01 ] || [ "$left" = 10 ] || die "the first action did not run alone (tables left: $left)"
nsrun "$HG_BIN" recover > "$S/recover.out" 2>&1 || { cat "$S/recover.out"; die "recover failed"; }
cat "$S/recover.out"
[ -z "$(nsrun iptables-save)" ] || die "ip filter is still there: $(nsrun iptables-save)"
[ -z "$(nsrun ip6tables-save)" ] || die "ip6 filter is still there"
if [ -n "$NFT" ]; then
    [ -z "$(nsrun "$NFT" list ruleset)" ] || die "nf_tables is not empty: $(nsrun "$NFT" list ruleset)"
fi
RTX=$(nsrun "$HG_BIN" list --state-dir "$STATE" --json | python3 -c 'import json,sys; print([t for t in json.load(sys.stdin) if t.get("kind") == "rollback"][0]["txid"])')
export RTX
pycheck <<'PY'
import json, os
meta = json.load(open(os.path.join(os.environ['STATE'], 'tx', os.environ['RTX'], 'meta.json')))
assert meta['status'] == 'finished', meta['status']
objs = {o['object']: o['outcome'] for o in meta['network']['objects']}
assert set(objs.values()) <= {'done', 'already'}, objs
assert 'netlink' in {a['backend'] for a in meta['network']['actions']}, meta['network']
PY

# Tables that exist before the session: exactly the session's rules and
# chain go (iptables-nft-restore --noflush, per table).
nsrun iptables -A INPUT -i lo -j ACCEPT
nsrun iptables -A OUTPUT -o lo -j ACCEPT
nsrun iptables-save | grep -v '^#' | sed 's/\[[0-9:]*\]//' > "$S/ipt-before.txt"
nshg -- sh -c "
    set -e
    iptables -N HGT2
    iptables -A HGT2 -p udp --dport 53 -j ACCEPT
    iptables -I INPUT 1 -j HGT2
    iptables -A INPUT -p tcp --dport 80 -j ACCEPT
" || die "session 3 failed"
TX3=$(basename "$(txdir)")
nsrb "$TX3" > "$S/rb3.out" 2>&1 || { cat "$S/rb3.out"; die "rollback 3 failed"; }
cat "$S/rb3.out"
nsrun iptables-save | grep -v '^#' | sed 's/\[[0-9:]*\]//' > "$S/ipt-after.txt"
diff -u "$S/ipt-before.txt" "$S/ipt-after.txt" || die "iptables is not as before session 3"

# A session that touches no path (output to /dev/null: no inherited fd,
# so no final events) still ended: the binary and rollback.sh roll it back.
nshg -- iptables -A INPUT -p tcp --dport 81 -j ACCEPT > /dev/null 2>&1 < /dev/null || die "session 5 failed"
T5=$(txdir)
grep -q '"op":"final"' "$T5/events.jsonl" && die "session 5 has final events: the case is not tested"
nsrun sh "$T5/rollback.sh" --dry-run > "$S/sh5.out" 2>&1 || { cat "$S/sh5.out"; die "rollback.sh --dry-run 5 failed"; }
cat "$S/sh5.out"
grep -q "did not end cleanly" "$S/sh5.out" && die "rollback.sh: a clean session without paths counts as crashed"
grep -q "network: firewall ip filter: chain INPUT: put back" "$S/sh5.out" || die "rollback.sh: session 5's chain is not in the plan"
nsrb "$(basename "$T5")" > "$S/rb5.out" 2>&1 || { cat "$S/rb5.out"; die "rollback 5 failed"; }
cat "$S/rb5.out"
nsrun iptables -S INPUT | qgrep "dport 81" && die "session 5's rule is still there"

# A crashed session (supervisor killed): no net/after.txt, its network
# changes are not known; nothing is put back, by the binary or the script.
rm -f "$S/ready"
# (nsenter execs the supervisor: $! is its pid, not a subshell's.)
nsenter --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "iptables -A INPUT -p tcp --dport 82 -j ACCEPT; touch $S/ready; exec sleep 60" > "$S/s6.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready" ] && break; sleep 0.1; done
[ -f "$S/ready" ] || die "6: session did not get going: $(cat "$S/s6.out")"
sleep 0.2
kill -KILL "$sup"
wait "$sup" || true
T6=$(txdir)
cg=/sys/fs/cgroup/hostgraph/$(basename "$T6")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
[ -e "$T6/net/after.txt" ] && die "6: a killed supervisor wrote net/after.txt"
RC=0
nsrb "$(basename "$T6")" --force > "$S/rb6.out" 2>&1 || RC=$?
cat "$S/rb6.out"
grep -q "no end snapshot of the network" "$S/rb6.out" || die "6: the binary does not say why the network is not put back"
nsrun iptables -S INPUT | qgrep "dport 82" || die "6: the binary removed the crashed session's rule"
[ $RC = 4 ] || die "6: the binary ends with $RC, want 4: the host is not as before the session"
"$HG_BIN" rollback --state-dir "$STATE" "$(basename "$T6")" --script > /dev/null 2>&1 || die "6: --script failed"
RC=0
nsrun sh "$T6/rollback.sh" --force > "$S/sh6.out" 2>&1 || RC=$?
cat "$S/sh6.out"
grep -q "no end snapshot of the network" "$S/sh6.out" || die "6: rollback.sh does not say why the network is not put back"
nsrun iptables -S INPUT | qgrep "dport 82" || die "6: rollback.sh removed the crashed session's rule"
[ $RC = 4 ] || die "6: rollback.sh ends with $RC, want 4"
nsrun iptables -D INPUT -p tcp --dport 82 -j ACCEPT

# rollback.sh without nft: the tables iptables created cannot be deleted
# (a documented limit): their chains are emptied, exit 4.
# (No tables before it: emptied with the real nft, outside any session.)
[ -n "$NFT" ] || { export PATH=$OLDPATH; cleanup; exit 0; }
nsrun "$NFT" flush ruleset
nshg -- sh -c "iptables -A INPUT -p tcp --dport 22 -j ACCEPT; iptables -N HGT; iptables -A INPUT -j HGT" || die "session 4 failed"
T4=$(txdir)
RC=0
nsrun sh "$T4/rollback.sh" > "$S/sh.out" 2>&1 || RC=$?
cat "$S/sh.out"
[ $RC = 4 ] || die "rollback.sh without nft: exit $RC, want 4"
grep -q "cannot delete table ip filter" "$S/sh.out" || die "rollback.sh: the limit is not reported"
! nsrun iptables -S | qgrep -- "-A\|-N" || die "rollback.sh: rules or chains are left: $(nsrun iptables -S)"
export PATH=$OLDPATH
cleanup
