# What rb-left checks for files, for what has no ctime: a kernel
# parameter, a link's MTU, units (docs/rollback.md -> The session's end,
# rows 10 to 12). The session's command sets all three and leaves a
# process running; at L the supervisor takes a snapshot of them. What
# nothing left running changed after L is judged by that snapshot, not by
# the live state nor by the one at the session's end.
#   s  nobody else changed anything: everything goes back, no conflict
#   t  an admin changes them after L: exit 3, nothing stopped;
#      --skip-conflicts keeps the admin's; --force puts back the parameter
#      and the MTU; the admin's unit states are left in every mode
#   w  as t, then the leftover ends by itself: the end snapshots hold the
#      admin's changes, they are conflicts all the same
#   k  as t, then the supervisor is killed and the leftover ends
#   l  the leftover changes them after L: the session's, all go back
# In t, w and k the admin also sets a parameter the session never touched
# (it started a unit, so changes from outside could be a daemon's): left.
# After these: a session killed before L (nol), and a link only the
# leftover changed, with no snapshot at the end (nete: a conflict).
# All but t also by rollback.sh. The link is in a private network
# namespace; the parameters are harmless ones, put back on exit.
# timeout: 400
source "$E2E/lib.sh"
setup rb-left-state
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
command -v nsenter > /dev/null || skip "no nsenter"
K1=/proc/sys/vm/vfs_cache_pressure K2=/proc/sys/vm/dirty_expire_centisecs
O1=$(cat $K1) O2=$(cat $K2)
U=hgt-rls UD=/run/systemd/system
state_cleanup() {
    local x
    pkill -f "^sleep 89[0-9]$" 2> /dev/null
    for x in a b c; do
        systemctl stop $U-$x.service; systemctl disable --runtime $U-$x.service; systemctl disable $U-$x.service
        rm -f $UD/$U-$x.service
    done > /dev/null 2>&1
    systemctl daemon-reload
    echo "$O1" > $K1; echo "$O2" > $K2
    return 0
}
CLEANUP_HOOK=state_cleanup
netns_setup
for x in a b c; do
    printf '[Unit]\nDescription=Hostgraph e2e %s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' $x > $UD/$U-$x.service
done
systemctl daemon-reload
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
reset() {
    systemctl stop $U-a.service $U-b.service > /dev/null 2>&1
    systemctl disable --runtime $U-c.service > /dev/null 2>&1
    echo 100 > $K1; echo 3000 > $K2
    nsrun ip link del hgls0 2> /dev/null || true
    nsrun ip link add hgls0 type dummy
}
# The values: parameter, MTU, other parameter, unit a (named, its state as
# before), unit b (started), unit c's enablement (named, as before).
now() { echo "$(cat $K1) $(nsrun ip -o link show dev hgls0 | sed 's/.* mtu \([0-9]*\) .*/\1/') $(cat $K2) $(systemctl is-active $U-a.service) $(systemctl is-active $U-b.service) $(systemctl is-enabled $U-c.service 2> /dev/null)"; }
is() { local n; n=$(now); [ "$n" = "$1" ] || bad "$W $M: '$n', want '$1'"; }
session() { # LEFTOVER
    D=$S/$W; mkdir -p "$D"; STATE=$S/state/$W; export STATE
    reset
    # Not through a function: $! is then the supervisor, not a subshell.
    nsenter --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 101 > $K1; ip link set hgls0 mtu 1400
        systemctl start $U-a.service; systemctl stop $U-a.service; systemctl start $U-b.service
        systemctl enable --runtime $U-c.service; systemctl disable --runtime $U-c.service
        { $1; } > /dev/null 2>&1 & sleep 0.3" > "$D/trace.out" 2>&1 &
    SUP=$!
    local i=0
    until grep -q '"leftover_pids"' "$STATE"/tx/*/meta.json 2> /dev/null; do i=$((i + 1)); [ $i -lt 150 ] || { cat "$D/trace.out"; die "$W: not ready"; }; sleep 0.1; done
    TX=$(hg_newtx); sleep 0.7
}
ended() { pkill -f "^sleep 89[0-9]$" || true; wait $SUP 2> /dev/null || true; }
run() { # WANT ARGS...
    local want=$1 rc=0; shift; M=$*
    if [ $BY = bin ]; then nsrb "$TX" "$@" > "$D/o" 2>&1 || rc=$?
    else nsrun sh "$STATE/tx/$TX/rollback.sh" "$@" > "$D/o" 2>&1 || rc=$?; fi
    sed "s/^/$W $M: /" "$D/o"
    [ $rc = "$want" ] || bad "$W $M: exit $rc, want $want"
}
for BY in bin sh; do
    for L in s t w k l; do
        W=$L-$BY M=
        [ $W != t-sh ] || continue
        if [ $L = l ]; then
            session "until [ -e $S/$W/go ]; do sleep 0.1; done; echo 102 > $K1; ip link set hgls0 mtu 1450; systemctl start $U-a.service; systemctl enable --runtime $U-c.service; sleep 891"
            is "101 1400 3000 inactive active disabled"
            touch "$D/go"; sleep 1.5
        else
            session "sleep 892"
            is "101 1400 3000 inactive active disabled"
        fi
        case $L in
        t | w | k)
            echo 103 > $K1; nsrun ip link set hgls0 mtu 1460; echo 3001 > $K2
            systemctl start $U-a.service; systemctl enable --runtime $U-c.service 2> /dev/null
            sleep 0.3 ;;
        esac
        [ $L != k ] || { kill -9 $SUP; ended; [ $BY = bin ] || nsrb "$TX" --script > /dev/null; }
        case $L:$BY in w:* | *:sh) ended ;; esac
        case $L in
        s | l) run 0; is "100 1500 3000 inactive inactive disabled" ;;
        *)
            run 3; is "103 1460 3001 active active enabled-runtime"
            [ $L != t ] || kill -0 $SUP 2> /dev/null || bad "$W: the refusal stopped the session's processes"
            run 4 --skip-conflicts; is "103 1460 3001 active inactive enabled-runtime"
            run 0 --force; is "100 1500 3001 active inactive enabled-runtime" ;;
        esac
        ended
    done
done
# A parameter set before a checkpoint, the supervisor killed: after
# `--to 1` the full rollback knows the value from the checkpoint (it was
# once "the value the session left is unknown", a conflict).
W=cp; STATE=$S/state/$W; export STATE; mkdir -p "$S/$W"; echo orig > "$S/$W/f"; echo 100 > $K1
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 101 > $K1; $HG_BIN checkpoint one; echo new > $S/$W/f; touch $S/$W/ready; sleep 893" > "$S/$W/trace.out" 2>&1 &
SUP=$!
for i in $(seq 100); do [ -e "$S/$W/ready" ] && break; sleep 0.1; done
sleep 0.5; kill -9 $SUP; wait $SUP 2> /dev/null || true
TX=$(hg_newtx)
for x in "--to 1" ""; do
    rc=0; rb "$TX" $x > "$S/$W/o" 2>&1 || rc=$?
    sed "s/^/$W $x: /" "$S/$W/o"
    [ $rc = 0 ] || bad "$W $x: exit $rc, want 0"
    [ "$x" = "" ] || [ "$(cat $K1)" = 101 ] || bad "$W $x: $(cat $K1)"
done
[ "$(cat $K1)" = 100 ] || bad "$W: the parameter did not go back: $(cat $K1)"
# The supervisor killed before L, the rollback stops what is left and takes
# the end snapshots: the parameter is judged by them, in the same run (it
# was "unknown", a conflict, and known to the next run).
W=nol; STATE=$S/state/$W; export STATE; mkdir -p "$S/$W"; echo 100 > $K1
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo 101 > $K1; touch $S/$W/ready; sleep 893" > "$S/$W/trace.out" 2>&1 &
SUP=$!
for i in $(seq 100); do [ -e "$S/$W/ready" ] && break; sleep 0.1; done
sleep 0.5; kill -9 $SUP; wait $SUP 2> /dev/null || true
TX=$(hg_newtx)
rc=0; rb "$TX" > "$S/$W/o" 2>&1 || rc=$?
sed "s/^/$W: /" "$S/$W/o"
[ $rc = 0 ] || bad "$W: exit $rc, want 0"
[ "$(cat $K1)" = 100 ] || bad "$W: the parameter did not go back: $(cat $K1)"
# Only the leftover changes the link, after L; the supervisor is killed,
# the leftover ends by itself: nobody knows the link's state at the end.
# The binary: a conflict, the live state stands for the end (row 11);
# rollback.sh leaves it and says so.
W=nete BY=bin; reset; D=$S/$W; mkdir -p "$D"; STATE=$S/state/$W; export STATE
nsenter --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo a > $D/f; { until [ -e $D/go ]; do sleep 0.1; done; ip link set hgls0 mtu 1450; sleep 891; } > /dev/null 2>&1 & sleep 0.3" > "$D/trace.out" 2>&1 &
SUP=$!
for i in $(seq 150); do grep -q '"leftover_pids"' "$STATE"/tx/*/meta.json 2> /dev/null && break; sleep 0.1; done
TX=$(hg_newtx); sleep 0.5; touch "$D/go"; sleep 1; kill -9 $SUP; ended; sleep 0.3
nsrb "$TX" --script > /dev/null
mtu() { [ "$(nsrun ip -o link show dev hgls0 | sed 's/.* mtu \([0-9]*\) .*/\1/')" = "$1" ] || bad "$W $BY: the MTU is not $1"; }
mtu 1450
BY=sh; run 0 --dry-run; run 4
grep -q "network: .*link hgls0.*: left: what the session left running" "$D/o" || bad "$W $BY: the link is not named"
mtu 1450
BY=bin
for o in --dry-run ""; do
    run 3 $o
    grep -q "network: link: hgls0: a conflict: what the session left is not known" "$D/o" || bad "$W $BY $o: the link is not named"
done
mtu 1450
run 0 --force; mtu 1500
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "a parameter, a link, units: after the session's command ended, only what the leftover changed is the session's"
