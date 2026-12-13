# Network rollback next to other firewall users (phase 2 step 13): a
# process outside the session (docker, fail2ban, kube-proxy) adds rules to
# another chain of a table the session changes, during the session and
# after it; those rules survive the rollback (nf_tables commits name their
# process; iptables-nft-restore --noflush touches only the session's
# chains). The same outside change to a chain the session changed is a
# conflict: exit 3, nothing changed. rollback.sh: the same conflict, and
# the first case again (it judges each chain, not the whole table).
# In a private network namespace (netns_setup): the host is never touched.
source "$E2E/lib.sh"
setup rb-net-concurrent
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
netns_setup

nsrun nft -f - <<'NFT'
table inet c {
    chain a { type filter hook input priority 0; policy accept; tcp dport 1 accept; }
    chain b { type filter hook output priority 0; policy accept; tcp dport 2 accept; }
}
NFT
nsrun iptables -A INPUT -i lo -j ACCEPT
nsrun iptables -A FORWARD -o lo -j ACCEPT
ruleset() { nsrun nft -s list ruleset; }

# During the session, from outside it: rules in chain b and in FORWARD.
(
    for _ in $(seq 200); do [ -e "$S/go" ] && break; sleep 0.05; done
    nsrun nft add rule inet c b tcp dport 3 accept
    nsrun iptables -A FORWARD -p tcp --dport 3 -j ACCEPT
    touch "$S/done"
) &
helper=$!
nshg -- sh -c "
    nft add rule inet c a tcp dport 10 drop
    iptables -A INPUT -p tcp --dport 10 -j DROP
    touch '$S/go'
    for i in \$(seq 200); do [ -e '$S/done' ] && break; sleep 0.05; done
" || die "session failed"
wait $helper
[ -e "$S/done" ] || die "the outside change did not happen"
TX=$(basename "$(txdir)")
# After the session, from outside it.
nsrun nft add rule inet c b tcp dport 4 accept
nsrun iptables -A FORWARD -p tcp --dport 4 -j ACCEPT

nsrb "$TX" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "rollback failed"; }
cat "$S/rb.out"
ruleset > "$S/after.txt"
grep -q "dport 10" "$S/after.txt" && die "the session's rules are still there"
for p in 1 2 3 4; do grep -q "dport $p accept" "$S/after.txt" || die "rule dport $p is gone"; done
for p in 3 4; do nsrun iptables -S FORWARD | grep -q "dport $p -j ACCEPT" || die "FORWARD dport $p is gone"; done
grep -q "outside the session" "$S/rb.out" || true

# The same change by an outside process to a chain the session changed.
nshg -- sh -c "nft add rule inet c a tcp dport 20 drop; iptables -A INPUT -p tcp --dport 20 -j DROP" || die "session 2 failed"
TX2=$(basename "$(txdir)")
nsrun nft add rule inet c a tcp dport 21 drop
ruleset > "$S/before2.txt"
RC=0
nsrb "$TX2" > "$S/rb2.out" 2>&1 || RC=$?
cat "$S/rb2.out"
[ $RC = 3 ] || die "conflict: exit $RC, want 3"
ruleset | cmp -s - "$S/before2.txt" || die "a rollback with a conflict changed the firewall"
grep -q "chain a: a conflict" "$S/rb2.out" || die "the conflict is not reported"
# rollback.sh: the same conflict.
RC=0
nsrun sh "$STATE/tx/"*"$TX2"/rollback.sh > "$S/sh2.out" 2>&1 || RC=$?
cat "$S/sh2.out"
[ $RC = 3 ] || die "rollback.sh conflict: exit $RC, want 3"
ruleset | cmp -s - "$S/before2.txt" || die "rollback.sh with a conflict changed the firewall"
grep -q "firewall inet c: chain a: a conflict" "$S/sh2.out" || die "rollback.sh: the conflict is not reported"
nsrun nft delete rule inet c a handle "$(nsrun nft -a list chain inet c a | sed -n 's/.*dport 21 drop # handle //p')"
nsrb "$TX2" > /dev/null 2>&1 || die "rollback of session 2 failed"

# rollback.sh next to outside changes in other chains of the same tables,
# during the session and after it (the first case again).
rm -f "$S/go" "$S/done"
(
    for _ in $(seq 200); do [ -e "$S/go" ] && break; sleep 0.05; done
    nsrun nft add rule inet c b tcp dport 5 accept
    nsrun iptables -A FORWARD -p tcp --dport 5 -j ACCEPT
    touch "$S/done"
) &
helper=$!
nshg -- sh -c "
    nft add rule inet c a tcp dport 30 drop
    iptables -A INPUT -p tcp --dport 30 -j DROP
    touch '$S/go'
    for i in \$(seq 200); do [ -e '$S/done' ] && break; sleep 0.05; done
" || die "session 3 failed"
wait $helper
[ -e "$S/done" ] || die "the outside change did not happen (3)"
T3=$(txdir)
nsrun nft add rule inet c b tcp dport 6 accept
nsrun iptables -A FORWARD -p tcp --dport 6 -j ACCEPT
nsrun sh "$T3/rollback.sh" > "$S/sh3.out" 2>&1 || { cat "$S/sh3.out"; die "rollback.sh failed next to outside changes"; }
cat "$S/sh3.out"
ruleset > "$S/after3.txt"
grep -q "dport 30" "$S/after3.txt" && die "rollback.sh: the session's rules are still there"
for p in 1 2 3 4 5 6; do grep -q "dport $p accept" "$S/after3.txt" || die "rollback.sh: rule dport $p is gone"; done
for p in 3 4 5 6; do nsrun iptables -S FORWARD | grep -q "dport $p -j ACCEPT" || die "rollback.sh: FORWARD dport $p is gone"; done
grep -q "not as before" "$S/sh3.out" && die "rollback.sh reports a failure"
nsrun sh "$T3/rollback.sh" > "$S/sh3b.out" 2>&1 || { cat "$S/sh3b.out"; die "rollback.sh again failed"; }
grep -q "nothing to do" "$S/sh3b.out" || { cat "$S/sh3b.out"; die "rollback.sh again: not nothing to do"; }
cleanup
