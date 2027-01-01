# One session that changes packages, a service, the network, kernel parameters and a file
# with two names, with two checkpoints: `--to 2`, `--to 1`, then the whole rollback
# (docs/rollback.md -> Chains). After each: the package's files and dpkg's word on it, the
# service, the links, addresses and routes, the parameters and the files are as at that
# checkpoint, after the whole one as before the session. Exit 0 each time. By hand,
# unattended, and the whole one killed at its first step and finished by its own
# `rollback.sh --pending`. In a private network namespace: the host's is never touched.
# timeout: 600
source "$E2E/lib.sh"
setup rb-chain-host
command -v nsenter > /dev/null || skip "no nsenter"
netns_setup
NETHOOK=$CLEANUP_HOOK
pkg_setup
# (A session that still waits when the scenario fails ends with it.)
CLEANUP_HOOK='echo 1 2> /dev/null > "/sys/fs/cgroup/hostgraph/$(basename "$(txdir)")/cgroup.kill"; wait; pkg_cleanup; '$NETHOOK
W=$S/w U=hostgraph-testpkg.service PENDING=/var/lib/hostgraph/pending
state() {
    pkgstate
    echo "$U: $(systemctl is-active $U)"
    nsrun ip -o link show dev hgr0 2> /dev/null | sed -E 's/^[0-9]+: //; s/ qlen [0-9]+//; s/ state [A-Z]+//' || true
    nsrun ip -o addr show dev hgr0 2> /dev/null | awk '$3 == "inet" {print $2, $4}' || true
    nsrun ip route show table 4244 2> /dev/null || true
    nsrun sysctl net.ipv4.ip_forward net.ipv4.conf.default.rp_filter
    (cd "$W"; find . -printf '%p %y %m %n\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2; { stat -c %i o o2 2> /dev/null || :; } | uniq | wc -l)
}
at() { # N: the session waits at checkpoint N until its state is taken
    timeout 60 sh -c ': > "$1"' - "$S/at" || { cat "$S/session"; die "no checkpoint $1"; }
    state > "$S/state$1"
    timeout 20 sh -c ': > "$1"' - "$S/go"
}
SESSION="
    set -e
    dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb
    ip link add hgr0 type dummy; ip link set hgr0 up; ip addr add 192.0.2.24/24 dev hgr0
    sysctl -w net.ipv4.ip_forward=1
    echo 1 > x; ln o o3
    $HG_BIN checkpoint one; read x < $S/at || :; read x < $S/go || :
    dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb
    echo 'setting = 7' > /etc/hostgraph-testpkg/testpkg.conf
    systemctl stop $U; systemctl disable $U
    ip route add 203.0.113.0/24 dev hgr0 table 4244; ip link set hgr0 mtu 1400
    sysctl -w net.ipv4.conf.default.rp_filter=2
    rm o; chmod 600 o2; mv d e
    $HG_BIN checkpoint two; read x < $S/at || :; read x < $S/go || :
    dpkg --purge hostgraph-testpkg
    ip link del hgr0
    sysctl -w net.ipv4.ip_forward=0
    echo 7 > o3; rm o2; ln -f e/f x
"
for how in hand unattended sh; do
    rm -rf "$W" "$S/at" "$S/go"; mkdir -p "$W/d"
    for f in x o d/f; do echo "orig $f" > "$W/$f"; done
    ln "$W/o" "$W/o2"; mkfifo "$S/at" "$S/go"
    nsrun sysctl -q -w net.ipv4.ip_forward=0 net.ipv4.conf.default.rp_filter=0
    state > "$S/state0"
    (cd "$W"; nshg -- bash -c "$SESSION") > "$S/session" 2>&1 &
    pid=$!
    at 1; at 2
    wait $pid || { cat "$S/session"; die "$how: the session failed"; }
    TX=$(hg_newtx)
    for n in 2 1 0; do
        rc=0
        case $how$n in
        *[12]) what="--to $n"; nsrb "$TX" --to $n ;;
        hand0) what="the whole one"; nsrb "$TX" ;;
        unattended0) what="the whole one"; nsrb "$TX" --unattended expired ;;
        sh0)
            what="killed, finished by rollback.sh --pending"; nsrb "$TX" --test-crash-at after-wal:1 || rc=$?
            m=$(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null) || m=
            [ $rc = 137 ] && [ -n "$m" ] || bad "$how: not killed: exit $rc"
            rc=0; nsrun sh "$STATE/tx/${m##*/}/rollback.sh" --pending "$m"
            ;;
        esac > "$S/out" 2>&1 || rc=$?
        [ $rc = 0 ] || { bad "$how, $what: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 12 | cut -c1-200; }
        state | diff "$S/state$n" - > "$S/d" || { bad "$how, $what: not as it was (exit $rc)"; head -n 12 "$S/d" | cut -c1-160; }
    done
    rm -f /var/mail/hostgraph-testpkg
    echo "$how: done"
done
no_bad
echo "rb-chain-host ok"
