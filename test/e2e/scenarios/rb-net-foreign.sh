# Somebody outside the session commits to a chain that the session changed
# too, while it runs: the rollback puts the chain back as it was at the start,
# so their rule goes with it. The dry run and the report say so, with the
# chain, the tool and, if the commit came from a service that could still be
# asked, the service (docs/rollback.md -> Network): a note, no conflict, exit
# 0. By hand, unattended and by rollback.sh, for iptables-nft and nft. A chain
# that only the session changed gets no note. A private network namespace.
source "$E2E/lib.sh"
setup rb-net-foreign
command -v nsenter > /dev/null || skip "no nsenter"
command -v nft > /dev/null || skip "no nft"
nft_only=; iptables --version | grep -q nf_tables || nft_only=1
netns_setup
bad() { echo "BAD: $*"; touch "$S/bad"; }
# A service whose main process commits; it is gone soon after, and may be
# asked (not always: then only the tool is named).
U=hgt-foreign.service
CLEANUP_HOOK="systemctl stop $U 2>/dev/null; systemctl reset-failed $U 2>/dev/null"
rules() { nsrun nft -s list ruleset; }
for how in hand unattended sh; do
    nsrun nft flush ruleset
    nsrun nft 'add table inet c; add chain inet c a { type filter hook input priority 0; }; add chain inet c b { type filter hook output priority 0; }'
    [ -n "$nft_only" ] || nsrun iptables -A INPUT -i lo -j ACCEPT
    rules > "$S/before"
    rm -f "$S/go" "$S/done"
    (
        for _ in $(seq 200); do [ -e "$S/go" ] && break; sleep 0.05; done
        [ -n "$nft_only" ] || nsrun iptables -A INPUT -p tcp --dport 2375 -j ACCEPT
        systemd-run --quiet --collect --wait --unit=$U -p NetworkNamespacePath=/run/netns/$NETNS \
            nft add rule inet c a tcp dport 2376 accept
        touch "$S/done"
    ) &
    nshg -- sh -c "
        [ -n '$nft_only' ] || iptables -A INPUT -p tcp --dport 10 -j DROP
        nft add rule inet c a tcp dport 10 drop; nft add rule inet c b tcp dport 11 drop
        touch '$S/go'
        for i in \$(seq 200); do [ -e '$S/done' ] && break; sleep 0.05; done
    " || die "$how: session failed"
    wait
    rules | grep -q 2376 && [ -e "$S/done" ] || die "$how: the outside change did not happen"
    TX=$(hg_newtx)
    grep -o '"outside_name":"[^"]*"' "$STATE/tx/$TX/events.jsonl" | sort -u
    case $how in
    hand) run() { nsrb "$TX" "$@"; } ;;
    unattended) run() { nsrb "$TX" --unattended expired "$@"; } ;;
    sh) run() { nsrun sh "$STATE/tx/$TX/rollback.sh" "$@"; } ;;
    esac
    for o in --dry-run ""; do
        rc=0; run $o > "$S/out" 2>&1 || rc=$?
        grep network "$S/out" | sed "s/^/$how $o: /" || true
        [ $rc = 0 ] || { bad "$how $o: exit $rc, want 0"; tail -n 5 "$S/out"; }
        for c in ${nft_only:-INPUT} a; do
            [ "$c" != 1 ] || continue
            tool=nft; [ $c = a ] || tool=iptables
            grep "chain $c" "$S/out" | grep -q "also changed outside the session, by $tool.*: their rules there go too" || bad "$how $o: chain $c: no note"
        done
        ! grep "chain b" "$S/out" | grep -q "also changed" || bad "$how $o: a note for a chain nobody else changed"
    done
    rules | cmp -s "$S/before" - || bad "$how: not as before the session"
    # The service, wherever the log has it.
    ! grep -q "\"outside_name\":\"nft ($U)\"" "$STATE/tx/$TX/events.jsonl" || grep -q "by nft ($U)" "$S/out" || bad "$how: the service is not named"
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-net-foreign ok"
