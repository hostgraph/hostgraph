# Rollback of the network of a session whose supervisor died (phase 3 step
# 12, D18; docs/rollback.md -> Network -> No end snapshot): the live state
# stands for the end snapshot it lacks, and the nf_tables generation says
# whether its log has every commit.
#   1   a rule and the default route: the firewall is known, the route a
#       conflict: exit 3 and nothing changed, --skip-conflicts 4, --force 0
#   2   only the route: 3, --skip-conflicts 3 (nothing else to do), --force 0
#   3   commands that only read, then others change the network: not ours, 0
#   4   a commit the supervisor did not live to log: a conflict, named;
#       4l: with a process left running, which the rollback stops: put back
#   5   after the crash a foreign rule in the session's chain and a foreign
#       chain in its table: conflicts, named, forced away; a foreign chain
#       that the log explains stays
#   6   unattended: the default route and the rule not logged go back
#   7   legacy iptables, ipset
#   8   from another network namespace: nothing touched there, exit 4 (8f:
#       the same for a session that ended)
#   9   iptables-restore commits *nat (logged) and *filter (not): one
#       process, one socket; unattended, its DROP goes
#   10  every commit logged, nothing changed since: 0 without --force
#   11  10, then a foreign commit: a conflict, named
#   12  a finished session, foreign commits all the while: theirs stay
#   13  the command ended, a process it left commits by a socket it had:
#       not logged; put back once the rollback stops it, else a conflict
#   14  a forced rollback crashes between two network steps and goes on
# Every leg in a private network namespace of its own.
source "$E2E/lib.sh"
setup rb-net-crashed
for t in nsenter nft iptables-nft-restore; do command -v $t >/dev/null || skip "no $t"; done
BAD=0
bad() { echo "BAD $LEG: $*"; BAD=$((BAD + 1)); [ ! -s "$S/o" ] || sed 's/^/    /' "$S/o"; }
CLEANUP_HOOK='exec 7>&-; [ -z "${SUP:-}" ] || kill -9 $SUP 2>/dev/null; pkill -f "^sleep 887$"; ip netns del hgt-rb-net-other 2>/dev/null'
export HOME=$S/home; mkdir "$HOME"
netns_setup

# A namespace as before every session: a link with the default route, a table.
netns_up() {
    ip netns del "$1" 2>/dev/null || true
    ip netns add "$1"
    nsenter --net="/run/netns/$1" sh -c 'ip link set lo up; ip link add hgd0 type dummy
        ip addr add 192.0.2.2/24 dev hgd0; ip link set hgd0 up; ip route add default via 192.0.2.1
        nft "add table inet own; add chain inet own c { type filter hook input priority 0; }"'
}
leg() {
    LEG=$1; echo "== $LEG"; : > "$S/o"
    # (The cgroups of the last leg's crashed sessions go with its state dir.)
    for t in "$STATE"/tx/*; do [ ! -d "/sys/fs/cgroup/hostgraph/${t##*/}" ] || rmdir "/sys/fs/cgroup/hostgraph/${t##*/}" || true; done
    rm -rf "$STATE" "$S/in"; mkfifo "$S/in"; echo a > "$E/f"
    netns_up "$NETNS"; now > "$S/start"
}
now() {
    nsrun nft -s list ruleset; nsrun ip route; nsrun ip -o -4 addr | awk '{print $2, $4}'
    if [ "$LEG" = 7 ]; then nsrun iptables-legacy -S; nsrun ipset save; fi
}
is_start() { now | diff "$S/start" - || bad "$1: the network is not as before the session"; }
# (`grep` without qgrep's name, for a wait.)
till() { for _ in $(seq 100); do "$@" > /dev/null 2>&1 && return; sleep 0.1; done; bad "waited for: $*"; }
logged() { [ "$(grep -c '"via":"nf_tables"' "$(txdir)/events.jsonl")" -ge "$1" ]; }
live() { nsrun nft list ruleset | grep "$1"; }
dead() { grep -q 'populated 0' "/sys/fs/cgroup/hostgraph/$TX/cgroup.events"; }
# The session is SCRIPT; then its shell kills its supervisor. (A file written
# within the coarse clock's window before the last event would be a conflict:
# hence the pauses after a write.)
crash() {
    nshg -- sh -c "$1; sleep 0.4; kill -9 \$PPID" > /dev/null 2>&1 < /dev/null || true
    TX=$(basename "$(txdir)")
}
# The session runs SCRIPT with the fifo as its input; ($! is the supervisor).
start() {
    exec 7<> "$S/in"
    nsenter --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "$1" < "$S/in" > /dev/null 2>&1 7>&- &
    SUP=$!
    till test -d "$STATE/tx"; till txdir; till test -s "$(txdir)/events.jsonl"; TX=$(basename "$(txdir)")
}
# TEXT is committed (REGEX is live) with the supervisor stopped, then killed.
unlogged() {
    kill -STOP $SUP; printf '%s\n' "$1" >&7; till live "$2"
    kill -9 $SUP; wait $SUP 2>/dev/null || true; SUP=
}
roll() {
    local want=$1 rc=0; shift
    nsrb "$TX" "$@" > "$S/o" 2>&1 || rc=$?
    [ $rc = "$want" ] || bad "rollback $*: exit $rc, want $want"
}
says() { grep -q -- "$1" "$S/o" || bad "does not say: $1"; }
silent() { ! grep -q -- "$1" "$S/o" || bad "says: $1"; }
RULE='nft add rule inet own c tcp dport 22 drop'

leg 1
crash "echo b > $E/f; sleep 0.1; $RULE; ip route del default"; till dead; now > "$S/crashed"
for o in --dry-run ""; do
    roll 3 $o
    says "network: .*default.*: a conflict: what the session left is not known"
    says "network: restore firewall inet own: chain c"; silent "lacks"
    now | cmp -s - "$S/crashed" && [ "$(cat "$E/f")" = b ] || bad "exit 3, but something changed"
done
roll 4 --skip-conflicts
! live dport > /dev/null || bad "--skip-conflicts: the rule is still there"
[ "$(cat "$E/f")" = a ] || bad "--skip-conflicts: the file is not back"
nsrun ip route | grep -q default && bad "--skip-conflicts: the route is back"
roll 0 --force; is_start forced
says "default.*: forced: what the session left is not known"

leg 2
crash "ip route del default"; till dead
roll 3; roll 3 --skip-conflicts
nsrun ip route | grep -q default && bad "the route is back without --force"
roll 0 --force; is_start forced

leg 3
crash "echo b > $E/f; sleep 0.1; ip addr show; ip route; nft list ruleset; iptables-nft -nL"; till dead
nsrun nft add table inet theirs; nsrun ip route add 198.51.100.0/24 via 192.0.2.9; now > "$S/start"
roll 0; is_start "theirs"; silent "network:"

for LG in 4 4l; do
    leg $LG
    start "[ $LG = 4 ] || sleep 887 & exec nft -i"
    echo 'add chain inet own one' >&7; till logged 1
    unlogged 'add chain inet own two' 'chain two'; exec 7>&-
    if [ $LG = 4 ]; then
        till dead; roll 3
        says "the log lacks 1 nf_tables commit: the session's last one, or somebody's since"
        says "firewall inet own: chain two: no commit in the log explains it"
        silent "chain one: no commit"; live 'chain two' > /dev/null || bad "exit 3, but the chain went"
        roll 0 --force
    else
        pkill -x nft || true; roll 0
    fi
    is_start "not logged"
done

leg 5
start "nft add rule inet own c tcp dport 9 drop; exec cat"; till logged 1
nsrun nft add chain inet own known; till logged 2
kill -9 $SUP; wait $SUP 2>/dev/null || true; exec 7>&-; till dead
nsrun nft add rule inet own c tcp dport 4444 accept
nsrun nft add chain inet own since; now > "$S/crashed"
roll 3
says "the log lacks 2 nf_tables commits"; says "chain c: a conflict: what the session left is not known"
says "chain since: no commit in the log explains it"; silent "chain known"
now | cmp -s - "$S/crashed" || bad "exit 3, but the network changed"
roll 0 --force
live 'dport' > /dev/null && bad "--force: a rule is left"
live 'chain since' > /dev/null && bad "--force: the chain no commit explains is left"
live 'chain known' > /dev/null || bad "--force took a chain that the log says is not the session's"
grep -q 'dport 4444' "$STATE"/tx/*/net/before.txt || bad "what was overwritten is not in the rollback's net/before.txt"

leg 6
start "ip route del default; exec nft -i"
echo 'add chain inet own one' >&7; till logged 1
unlogged 'add rule inet own c tcp dport 22 drop' 'dport 22'; exec 7>&-; till dead
roll 0 --unattended expired; is_start unattended

if command -v iptables-legacy > /dev/null && command -v ipset > /dev/null; then
    leg 7
    nsrun iptables-legacy -A OUTPUT -j ACCEPT; nsrun ipset create s hash:ip; nsrun ipset add s 192.0.2.7; now > "$S/start"
    crash "iptables-legacy -A INPUT -p tcp --dport 22 -j DROP; ipset add s 192.0.2.8"; till dead
    roll 3; says "INPUT.*a conflict: what the session left is not known"; says "192.0.2.8.*a conflict: what the session left"
    roll 0 --force; is_start forced
else echo "leg 7: no iptables-legacy or ipset"; fi

for LG in 8 8f; do
    leg $LG
    A=$NETNS; B=hgt-rb-net-other; netns_up $B
    SES="echo b > $E/f; sleep 0.1; $RULE; ip route del default; sysctl -q -w net.ipv4.ip_forward=1"
    if [ $LG = 8 ]; then crash "$SES"; till dead; else nshg -- sh -c "$SES" > "$S/o" 2>&1; TX=$(basename "$(txdir)"); fi
    now > "$S/crashed"
    NETNS=$B; nsrun nft add rule inet own c tcp dport 22 drop; nsrun sysctl -q -w net.ipv4.ip_forward=1; now > "$S/other"
    roll 4 --force
    says "network: this is not the network namespace the session ran in"
    now | cmp -s - "$S/other" || bad "the other namespace was changed"
    [ "$(nsrun sysctl -n net.ipv4.ip_forward)" = 1 ] || bad "the other namespace's ip_forward was changed"
    [ "$(cat "$E/f")" = a ] || bad "the file is not back"
    NETNS=$A; now | cmp -s - "$S/crashed" || bad "the session's namespace was changed"
    ip netns del $B
done

leg 9
start "exec iptables-nft-restore --noflush"
# (The tcp match in *nat too: loading it opens a socket, which would wait
# for the stopped supervisor.)
printf '*nat\n-A POSTROUTING -p tcp --dport 80 -j ACCEPT\nCOMMIT\n' >&7; till logged 1
unlogged "$(printf '*filter\n-A INPUT -p tcp --dport 22 -j DROP\nCOMMIT')" 'dport 22'; exec 7>&-; till dead
roll 0 --unattended requested; is_start unattended

leg 10
crash "$RULE; nft add table inet new"; till dead
roll 0; is_start "all logged"; silent "lacks\|a conflict"

leg 11
crash "$RULE; nft add table inet new"; till dead
nsrun nft add rule inet own c tcp dport 4444 accept; now > "$S/crashed"
roll 3; says "firewall inet own: chain c: a conflict"; says "lacks 1 nf_tables commit:"
now | cmp -s - "$S/crashed" || bad "exit 3, but the network changed"

leg 12
nsrun nft add table inet theirs
( trap 'exit 0' TERM; i=0; while :; do i=$((i + 1)); nsrun nft add chain inet theirs c$i; done ) & LOOP=$!
sleep 0.2
nshg -- sh -c "$RULE" > "$S/o" 2>&1 || bad "the session failed"
kill $LOOP; wait $LOOP || true
TX=$(basename "$(txdir)"); live 'chain c[0-9]' | sort > "$S/theirs"
[ "$(wc -l < "$S/theirs")" -gt 5 ] || bad "only $(wc -l < "$S/theirs") foreign commits"
roll 0; silent "lacks\|a conflict\|theirs"
live 'chain c[0-9]' | sort | cmp -s - "$S/theirs" || bad "foreign chains went"
live 'dport 22' > /dev/null && bad "the session's rule is left"

for LG in 13 13e; do
    leg $LG
    # (dash gives a background command /dev/null for its input: 6 is the fifo.)
    start "exec 6<&0; nft -i <&6 & sleep 0.5"
    echo 'add chain inet own one' >&7; till logged 1; till test -s "$(txdir)/net/left.txt"; till grep -q '"op":"left"' "$(txdir)/events.jsonl"
    unlogged 'add rule inet own c tcp dport 22 drop' 'dport 22'
    if [ $LG = 13e ]; then
        exec 7>&-; till dead; roll 3; says "chain c: no commit in the log explains it"; roll 0 --force
    else roll 0; exec 7>&-; fi
    is_start "after its command"
done

leg 14
start "ip route del default; exec nft -i"
echo 'add chain inet own one' >&7; till logged 1
unlogged 'add rule inet own c tcp dport 22 drop' 'dport 22'; exec 7>&-; till dead
rc=0; nsrb "$TX" --force --test-crash-at after-net-action > "$S/o" 2>&1 || rc=$?
[ $rc = 137 ] || bad "the failpoint: exit $rc"
roll 0; is_start "gone on with"

[ $BAD = 0 ] || die "$BAD of the checks above"
