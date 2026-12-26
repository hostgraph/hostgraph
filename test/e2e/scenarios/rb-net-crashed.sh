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
#       chain in its table: conflicts, named, forced away; the same for a
#       foreign chain in the log, which lacks a commit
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
#   15  nf_tables not loaded at the start, somebody else's first table made
#       before the session's: theirs stays, ours goes. 15 finished, 15c
#       crashed, 15u unattended, 15o a finished record without generations;
#       15m crashed with a commit not logged, unattended: theirs goes too
#   16  nf_tables and ip_set built into the kernel (16s: rollback.sh; 16n:
#       a kernel without modules.builtin): what the session did goes
#   17  a log that lacks a commit proves nothing: the session's rule, not
#       logged, in a table somebody else made during the session. 17 by hand:
#       a conflict, named; 17u unattended: the start. 17n, 17nu: nf_tables not
#       loaded at the start, the table there before the session's first socket
#   18  a finished session whose log lacks a commit, a foreign table in it:
#       by hand a conflict (18s: rollback.sh)
# Every leg in a private network namespace of its own.
source "$E2E/lib.sh"
setup rb-net-crashed
for t in nsenter nft iptables-nft-restore; do command -v $t >/dev/null || skip "no $t"; done
BAD=0
bad() { echo "BAD $LEG: $*"; BAD=$((BAD + 1)); [ ! -s "$S/o" ] || sed 's/^/    /' "$S/o"; }
CLEANUP_HOOK='exec 7>&-; [ -z "${SUP:-}" ] || kill -9 $SUP 2>/dev/null; [ -z "${MNT:-}" ] || kill $MNT; pkill -f "^sleep 887$"; ip netns del hgt-rb-net-other 2>/dev/null'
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
# Every command from here on in a mount namespace whose kernel has the loaded
# modules it has, but nf_tables and ip_set (a tmpfs over /sys/module).
MNT=
nsrun() { nsenter ${MNT:+-t $MNT -m} --net="/run/netns/$NETNS" "$@"; }
unloaded() {
    ls /sys/module > "$S/modules"
    unshare -m --propagation private sh -c "mount -t tmpfs none /sys/module; cd /sys/module; grep -vx 'nf_tables\|ip_set' $S/modules | xargs mkdir; ${1-} : > $S/mnt; exec sleep 887" &
    MNT=$!; till test -e "$S/mnt"; rm "$S/mnt"
}
loaded() { kill $MNT; wait $MNT 2>/dev/null || true; MNT=; }
is_start() { now | diff "$S/start" - || bad "$1: the network is not as before the session"; }
# (`grep` without qgrep's name, for a wait.)
till() { for _ in $(seq 100); do "$@" > /dev/null 2>&1 && return; sleep 0.1; done; bad "waited for: $*"; }
logged() { [ "$(grep -c '"via":"nf_tables"' "$(txdir)/events.jsonl")" -ge "$1" ]; }
logs() { grep -q -- "$1" "$(txdir)/events.jsonl"; }
live() { nsrun nft list ruleset | grep "$1"; }
dead() { grep -q 'populated 0' "/sys/fs/cgroup/hostgraph/$TX/cgroup.events"; }
dead_or_gone() { [ ! -e "/sys/fs/cgroup/hostgraph/$TX" ] || dead; }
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
    nsenter ${MNT:+-t $MNT -m} --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "$1" < "$S/in" > /dev/null 2>&1 7>&- &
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
says "chain since: no commit in the log explains it"
says "chain known: a conflict: what the session left is not known"
says "chain known: nft changed it too; the last change may be the session's"; silent "chain known: no commit"
now | cmp -s - "$S/crashed" || bad "exit 3, but the network changed"
roll 0 --force
live 'dport' > /dev/null && bad "--force: a rule is left"
live 'chain since' > /dev/null && bad "--force: the chain no commit explains is left"
live 'chain known' > /dev/null && bad "--force: the chain is left whose last change may be the session's"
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

for LG in 15 15c 15u 15o 15m; do
    leg $LG
    ip netns del "$NETNS"; ip netns add "$NETNS"; unloaded
    case $LG in 15m) end='exec nft -i' ;; 15c | 15u) end='nft add table inet mine; sleep 0.4; kill -9 $PPID' ;; *) end='nft add table inet mine' ;; esac
    start "read -r x; $end"
    grep -q 'nf_tables not loaded' "$(txdir)/net/before.txt" || bad "nf_tables was loaded at the start"
    nsrun sh -c 'mkdir /sys/module/nf_tables; nft "add table ip theirs; add chain ip theirs c"'; echo go >&7
    if [ $LG = 15m ]; then
        echo 'add table inet mine' >&7; till logged 1; till live mine
        unlogged 'add chain inet mine two' 'chain two'
    else wait $SUP 2>/dev/null || true; SUP=; fi
    exec 7>&-; till dead_or_gone
    live mine > /dev/null || bad "the session's table is not there"
    # (As v0.1.0-alpha.1 wrote it: only commits the listener saw have one.)
    [ $LG != 15o ] || sed -i -e '/^part\tnf_tables.generation/d' -e '/"via":"netlink-netfilter"/s/,"gen":[0-9]*//' \
        -e '/"outside_pid":0,/s/"via":"nf_tables"/"via":"-"/' -e 's/"netns_cookie":[0-9]*/"x":0/' "$(txdir)"/{net/*.txt,events.jsonl,meta.json}
    case $LG in 15u | 15m) roll 0 --unattended expired ;; *) roll 0 ;; esac
    if [ $LG = 15m ]; then
        live 'table ip theirs' > /dev/null && bad "the table is left whose last change may be the session's"
        says "firewall ip theirs: chain c: no commit in the log explains it"
    else
        live 'table ip theirs' > /dev/null || bad "somebody else's table is gone"
        live 'chain c' > /dev/null || bad "somebody else's chain is gone"
    fi
    live mine > /dev/null && bad "the session's table is left"
    loaded
done

for LG in 16 16s 16n; do
    leg $LG
    K=/lib/modules/$(uname -r); echo kernel/net/netfilter/nf_tables.ko > "$S/builtin"
    ! command -v ipset > /dev/null || echo kernel/net/netfilter/ipset/ip_set.ko >> "$S/builtin"
    # (Loaded in fact: nothing in that namespace can load it.)
    ! command -v ipset > /dev/null || nsrun ipset create old hash:ip
    if [ $LG = 16n ]; then unloaded "mount -t tmpfs none $K;"; else unloaded "mount --bind $S/builtin $K/modules.builtin;"; fi
    start "$RULE; ! command -v ipset || ipset create new hash:ip"
    wait $SUP 2>/dev/null || true; SUP=; exec 7>&-
    live 'dport 22' > /dev/null || bad "the session's rule is not there"
    if [ $LG = 16s ]; then nsrun sh "$(txdir)/rollback.sh" > "$S/o" 2>&1 || bad "rollback.sh: exit $?"; else roll 0; fi
    is_start "built in"
    ! command -v ipset > /dev/null || [ "$(nsrun ipset list -n)" = old ] || bad "ipset: $(nsrun ipset list -n | tr '\n' ' ')"
    loaded
done

THEIRS='add table ip filter; add chain ip filter INPUT { type filter hook input priority 0; }'
for LG in 17 17u 17n 17nu; do
    leg $LG
    if [[ $LG = 17n* ]]; then ip netns del "$NETNS"; ip netns add "$NETNS"; now > "$S/start"; unloaded; fi
    start "read -r x; exec nft -i"
    if [[ $LG = 17n* ]]; then nsrun mkdir /sys/module/nf_tables; fi
    # (17: somebody else's commit is in the log, 17n: it is not.)
    [[ $LG = 17n* ]] || { echo go >&7; till logs netlink-netfilter; }
    nsrun nft "$THEIRS"; if [[ $LG = 17n* ]]; then echo go >&7; else till logged 1; fi
    echo 'add table inet mine' >&7; till logs '"table inet mine"'
    unlogged 'add rule ip filter INPUT tcp dport 22 drop' 'dport 22'; exec 7>&-; till dead_or_gone
    if [[ $LG = *u ]]; then roll 0 --unattended expired
    else
        now > "$S/crashed"; roll 3
        says "INPUT: a conflict: what the session left is not known"; says "the log lacks 1 nf_tables commit"
        now | cmp -s - "$S/crashed" || bad "exit 3, but the network changed"
        roll 0 --force
    fi
    if [[ $LG = 17n* ]]; then says "INPUT: no commit in the log explains it"
    else says "INPUT: nft changed it too; the last change may be the session's"; silent "INPUT: no commit"; fi
    is_start "not logged, in somebody else's table"
    [ -z "$MNT" ] || loaded
done

for LG in 18 18s; do
    leg $LG
    start "nft add table inet mine; read -r x; $RULE"; till logged 1
    nsrun nft 'add table ip theirs; add chain ip theirs c'; till logged 2; echo go >&7
    wait $SUP 2>/dev/null || true; SUP=; exec 7>&-; T=$(txdir)
    [ -s "$T/net/after.txt" ] || bad "no end snapshot"
    sed -i '/"via":"nf_tables".*"chain inet own c"/d' "$T/events.jsonl"; logged 3 && bad "the line is still in the log"
    now > "$S/crashed"
    if [ $LG = 18 ]; then
        roll 3; says "theirs: chain c: nft changed it too; the last change may be the session's"
        says "theirs: chain c: a conflict: what the session left is not known"
    else
        roll 0 --script; nsrun sh "$T/rollback.sh" > "$S/o" 2>&1 && bad "rollback.sh: exit 0" || [ $? = 3 ] || bad "rollback.sh: not exit 3"
        says "theirs: a conflict: what the session left is not known"
    fi
    now | cmp -s - "$S/crashed" || bad "exit 3, but the network changed"
    if [ $LG = 18 ]; then roll 0 --force
    else nsrun sh "$T/rollback.sh" --force > "$S/o" 2>&1 || bad "rollback.sh --force: exit $?"; fi
    is_start forced
done

[ $BAD = 0 ] || die "$BAD of the checks above"
