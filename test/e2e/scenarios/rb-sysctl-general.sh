# Kernel parameters that change others: writing ip_forward sets forwarding of
# every interface. In a network namespace of its own; by binary and rollback.sh.
#   start     a key's first event is already another write's side effect: it
#             goes back to what the start snapshot has
#   order     the interface's key was written before the general one: it goes
#             back, or the rollback says that it did not
# timeout: 60
[ -n "${IN_NS-}" ] || exec unshare -n env IN_NS=1 bash "$0" "$@"
source "$E2E/lib.sh"
setup rb-sysctl-general
ip link set lo up
P=/proc/sys/net/ipv4
L=$P/conf/lo/forwarding
set_() { echo "$1" > $P/ip_forward; echo "$2" > $L; }
now() { echo "$(cat $P/ip_forward) $(cat $L)"; }
case_() { # HOW NAME BEFORE(fwd lo) SESSION; then RC, $S/rb.out
    # shellcheck disable=SC2086
    set_ $3
    hg --risk-zone none -- sh -c "$4" > "$S/session.out" 2>&1 || die "$2: $(cat "$S/session.out")"
    local t
    t=$(hg_newtx)
    [ -z "${AFTER-}" ] || sh -c "$AFTER"
    RC=0
    if [ "$1" = bin ]; then rb "$t" ${OPT-} > "$S/rb.out" 2>&1 || RC=$?; else sh "$STATE/tx/$t/rollback.sh" ${OPT-} > "$S/rb.out" 2>&1 || RC=$?; fi
}
for how in bin sh; do
    case_ $how start "0 0" "echo 1 > $P/ip_forward; echo 0 > $L"
    [ "$RC $(now)" = "0 0 0" ] || { bad "start, $how: exit $RC, ip_forward and lo.forwarding $(now), want 0 0"; cat "$S/rb.out"; }
    case_ $how order "0 1" "echo 0 > $L; echo 1 > $P/ip_forward"
    [ "$RC $(now)" = "0 0 1" ] || { [ $RC = 4 ] && grep -q "net.ipv4.conf.lo.forwarding: not set back" "$S/rb.out"; } || { bad "order, $how: exit $RC, $(now), want 0 1"; cat "$S/rb.out"; }
done
no_bad
