# After a reboot nothing of the session's runtime state is left to undo:
# network, kernel parameters and configuration in /run are reported, left
# as the boot made them, and do not make the rollback incomplete (the
# network did: every run ended with exit 4 for good, and a rollback
# further back was refused for ever). By the binary and by rollback.sh.
#   f  a session with its end snapshots, a full rollback, twice
#   c  the supervisor killed: no end snapshot of the network
#   t  `--to 1`, then all the way back (the binary; the script knows no
#      earlier run)
# In the session's own boot an object that cannot go back still counts
# (rb-net, rb-net-units). The later boot is a time namespace with another
# boot id (rb-session-end), so the values themselves stay the session's:
# that they are left is seen.
source "$E2E/lib.sh"
setup rb-reboot-state
unshare --mount --time --fork --boottime -1 true 2> /dev/null || skip "no time namespaces (unshare --boottime)"
K=/proc/sys/vm/vfs_cache_pressure O=$(cat $K) RUN=/run/systemd/system/hgt-rrs.service
CLEANUP_HOOK="echo $O > $K; rm -f $RUN"
netns_setup
echo 11111111-2222-3333-4444-555555555555 > "$S/boot_id"
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
later() { # CMD...: in a boot that started a second ago
    nsenter --net="/run/netns/$NETNS" unshare --mount --time --fork --boottime -$(($(cut -d. -f1 /proc/uptime) - 1)) sh -c \
        'mount --bind "$0" /proc/sys/kernel/random/boot_id && exec "$@"' "$S/boot_id" "$@"
}
run() { # WANT ARGS...
    local want=$1 rc=0; shift
    if [ $BY = bin ]; then later "$HG_BIN" rollback --state-dir "$STATE" "$TX" "$@" > "$D/o" 2>&1 || rc=$?
    else later sh "$STATE/tx/$TX/rollback.sh" "$@" > "$D/o" 2>&1 || rc=$?; fi
    sed "s/^/$W $*: /" "$D/o"
    [ $rc = "$want" ] || bad "$W $*: exit $rc, want $want"
}
is() { # FILES MTU PARAMETER
    local n; n="$(cat "$D/t/a" "$D/t/b" | tr '\n' ' ')$(nsrun ip -o link show dev hgrs0 | sed 's/.* mtu \([0-9]*\) .*/\1/') $(cat $K) $([ -e $RUN ] && echo run)"
    [ "$n" = "$1 $2 $3 run" ] || bad "$W: '$n', want '$1 $2 $3 run'"
}
says() { grep -q "network: .*the host rebooted since the session" "$D/o" || bad "$W $1: does not say why the network is left"; }
for BY in bin sh; do
    for L in f c t; do
        W=$L-$BY D=$S/$L-$BY STATE=$S/state/$L-$BY; export STATE
        [ $W != t-sh ] || continue
        mkdir -p "$D/t"; echo A > "$D/t/a"; echo B > "$D/t/b"
        echo 100 > $K; rm -f $RUN
        nsrun ip link del hgrs0 2> /dev/null || true
        nsrun ip link add hgrs0 type dummy
        nsenter --net="/run/netns/$NETNS" "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo A1 > $D/t/a; echo 101 > $K
            ip link set hgrs0 mtu 1400; echo '[Unit]' > $RUN; $HG_BIN checkpoint one
            echo B2 > $D/t/b; ip link set hgrs0 mtu 1450; echo 102 > $K; touch $D/ready
            [ $L != c ] || exec sleep 894" > "$D/trace.out" 2>&1 &
        SUP=$!
        for i in $(seq 100); do [ -e "$D/ready" ] && break; sleep 0.1; done
        if [ $L = c ]; then sleep 0.4; kill -9 $SUP; fi
        wait $SUP 2> /dev/null || true
        TX=$(hg_newtx)
        # That boot starts after the session's end.
        [ $L != c ] || { pkill -f "^sleep 894$" || true; sleep 2.5; }
        [ $W != c-sh ] || nsrb "$TX" --script > /dev/null
        is "A1 B2" 1450 102
        if [ $L = t ]; then run 0 --to 1; says "--to 1"; is "A1 B" 1450 102; fi
        run 0 --dry-run; run 0; says ""; is "A B" 1450 102
        run 0; is "A B" 1450 102
    done
done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "after a reboot the session's runtime state is reported, and the rollback is complete"
