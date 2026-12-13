# Routing state (phase 2 step 13): a dummy link, an address on it, a
# checkpoint, then a route in a test table, a rule and a new MTU. The
# rollback removes them in dependency order (rules, routes, addresses,
# links); `--to 1` goes back to the checkpoint only (the link and its
# address stay, the MTU goes back). Then rollback.sh, without the binary:
# --to 1 the same, and a full run (--force: rollback.sh keeps no record of
# its --to run, so the full run sees the checkpoint's state as a
# conflict, docs/rollback.md -> rollback.sh).
# In a private network namespace (netns_setup): the host is never touched.
source "$E2E/lib.sh"
setup rb-net-route
command -v nsenter >/dev/null || skip "no nsenter"
netns_setup

SESSION="
    set -e
    ip link add hgr0 type dummy
    ip link set hgr0 up
    ip addr add 192.0.2.20/24 dev hgr0
    $HG_BIN checkpoint one
    ip route add 203.0.113.0/24 dev hgr0 table 4243
    ip rule add priority 4243 lookup 4243
    ip link set hgr0 mtu 1400
"
# The routing objects of the session (absent ones print nothing).
state() {
    {
        nsrun ip -o link show dev hgr0 2> /dev/null | sed -E 's/^[0-9]+: //; s/ qlen [0-9]+//; s/ state [A-Z]+//' || true
        nsrun ip -o addr show dev hgr0 2> /dev/null | awk '$3 == "inet" {print $2, $4}' || true
        nsrun ip route show table 4243 2> /dev/null || true
        nsrun ip rule show pref 4243 2> /dev/null || true
    } | LC_ALL=C sort
}
# order FILE A B C ...: the lines matching A, B, C appear in that order.
order() {
    local f=$1 last=0 n
    shift
    for p in "$@"; do
        n=$(grep -n -- "$p" "$f" | head -n 1 | cut -d: -f1)
        [ -n "$n" ] || die "order: no line '$p' in $f"
        [ "$n" -gt "$last" ] || die "order: '$p' (line $n) is not after line $last"
        last=$n
    done
}

state > "$S/s0.txt"
nshg -- sh -c "$SESSION" || die "session failed"
T=$(txdir)
[ -f "$T/net/cp-1.txt" ] || die "no checkpoint snapshot"
state > "$S/s2.txt"
nsrun ip -o link show dev hgr0 | qgrep "mtu 1400" || die "the session's MTU is not there"

# --to 1: the route, the rule and the MTU go; the link and address stay.
nsrb "$(basename "$T")" --to 1 > "$S/rb1.out" 2>&1 || { cat "$S/rb1.out"; die "rollback --to 1 failed"; }
cat "$S/rb1.out"
order "$S/rb1.out" "removed rule" "removed route" "link: hgr0"
nsrun ip -o link show dev hgr0 | qgrep "mtu 1500" || die "--to 1: the MTU is not back"
nsrun ip -o addr show dev hgr0 | qgrep "192.0.2.20/24" || die "--to 1: the address is gone"
[ -z "$(nsrun ip route show table 4243)" ] || die "--to 1: the route is still there"
! nsrun ip rule show | qgrep 4243 || die "--to 1: the rule is still there"
# Then the rest.
nsrb "$(basename "$T")" > "$S/rb2.out" 2>&1 || { cat "$S/rb2.out"; die "full rollback after --to failed"; }
cat "$S/rb2.out"
order "$S/rb2.out" "removed address" "removed link"
state | cmp -s - "$S/s0.txt" || { state; die "the routing state is not as before the session"; }

# The whole session at once: rules, routes, addresses, links in order.
nshg -- sh -c "$SESSION" || die "session 2 failed"
T2=$(txdir)
nsrb "$(basename "$T2")" > "$S/rb3.out" 2>&1 || { cat "$S/rb3.out"; die "rollback 2 failed"; }
cat "$S/rb3.out"
order "$S/rb3.out" "removed rule" "removed route" "removed address" "removed link"
state | cmp -s - "$S/s0.txt" || { state; die "2: the routing state is not as before the session"; }

# rollback.sh.
nshg -- sh -c "$SESSION" || die "session 3 failed"
T3=$(txdir)
nsrun sh "$T3/rollback.sh" --to 1 > "$S/sh1.out" 2>&1 || { cat "$S/sh1.out"; die "rollback.sh --to 1 failed"; }
cat "$S/sh1.out"
nsrun ip -o link show dev hgr0 | qgrep "mtu 1500" || die "sh --to 1: the MTU is not back"
nsrun ip -o addr show dev hgr0 | qgrep "192.0.2.20/24" || die "sh --to 1: the address is gone"
[ -z "$(nsrun ip route show table 4243)" ] || die "sh --to 1: the route is still there"
! nsrun ip rule show | qgrep 4243 || die "sh --to 1: the rule is still there"
RC=0
nsrun sh "$T3/rollback.sh" > "$S/sh2.out" 2>&1 || RC=$?
cat "$S/sh2.out"
[ $RC = 3 ] || die "rollback.sh full after its own --to: exit $RC, want 3 (no record of the --to run)"
nsrun sh "$T3/rollback.sh" --force > "$S/sh3.out" 2>&1 || { cat "$S/sh3.out"; die "rollback.sh --force failed"; }
cat "$S/sh3.out"
state | cmp -s - "$S/s0.txt" || { state; die "sh: the routing state is not as before the session"; }

# rollback.sh, the whole session at once, in order.
nshg -- sh -c "$SESSION" || die "session 4 failed"
T4=$(txdir)
nsrun sh "$T4/rollback.sh" > "$S/sh4.out" 2>&1 || { cat "$S/sh4.out"; die "rollback.sh 4 failed"; }
cat "$S/sh4.out"
state | cmp -s - "$S/s0.txt" || { state; die "sh 4: the routing state is not as before the session"; }
cleanup
