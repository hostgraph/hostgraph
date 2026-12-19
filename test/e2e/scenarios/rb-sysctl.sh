# Kernel parameters (docs/rollback.md -> Sysctl). A write under /proc/sys
# is op sysctl with the value before; rollback writes it back when the
# live value is the one the session left (else a conflict, as with
# files), after the units, and checks it by reading back. A change made
# outside the session's tree (systemd-sysctl) goes back only if a step
# started or reloaded a service; otherwise it is reported. A write from another network
# namespace, or of a write-only key, is not covered. After a reboot
# nothing is written. rollback.sh does the same.
# Keys: vm.swappiness, kernel.printk (tab-separated fields),
# vm.vfs_cache_pressure, vm.dirty_expire_centisecs: harmless for a while.
source "$E2E/lib.sh"
setup rb-sysctl
K1=/proc/sys/vm/swappiness
K2=/proc/sys/kernel/printk
K3=/proc/sys/vm/vfs_cache_pressure
K4=/proc/sys/vm/dirty_expire_centisecs
CONF=/etc/sysctl.d/99-hgt-rbs.conf
O1=$(cat $K1) O2=$(cat $K2) O3=$(cat $K3) O4=$(cat $K4)
sysctl_cleanup() {
    rm -f $CONF /etc/sysctl.d/99-hgt-rbs-d4.conf
    printf '%s' "$O1" > $K1
    printf '%s' "$O2" > $K2
    printf '%s' "$O3" > $K3
    printf '%s' "$O4" > $K4
    return 0
}
CLEANUP_HOOK='sysctl_cleanup; for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && echo 1 > "$c/cgroup.kill" 2>/dev/null; sleep 0.2; rmdir "$c" 2>/dev/null; done'
# Values other than the current ones.
other() { if [ "$1" = "$2" ]; then echo "$3"; else echo "$2"; fi; }
V1=$(other "$O1" 17 18)
V1B=$(other "$O1" 23 24)
set -- $O2
P1=$(other "$1" 3 5)
V2="$P1 $2 $3 $4"
V3=$(other "$O3" 101 102)
V4=$(other "$O4" 2999 3001)
show() { printf '%s' "$1" | tr -s ' \t\n' '   ' | sed 's/ $//'; }

expect() {
    grep -qxF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line: $1"; }
}
expect_prefix() {
    grep -qF -- "$1" "$S/rb.out" || { cat "$S/rb.out"; die "$2: no line with: $1"; }
}
is() {
    [ "$(show "$(cat "$1")")" = "$(show "$2")" ] || die "$3: $1 is '$(cat "$1")', want '$2'"
}
session() {
    hg -- bash -c "$1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session [$1] failed"; }
    T=$(txdir)
}
# rollback HOW [ARGS...]: binary or rollback.sh; exit code in RC.
rollback() {
    local how=$1
    shift
    RC=0
    if [ "$how" = bin ]; then
        rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || RC=$?
    else
        sh "$T/rollback.sh" "$@" > "$S/rb.out" 2>&1 || RC=$?
    fi
}

# 1. Set by the session: written back, by binary and script; a rerun
#    finds it done. Events, snapshots, show.
for how in bin sh; do
    session "sysctl -q -w vm.swappiness=$V1 && printf '$V2' > $K2"
    is $K1 "$V1" "1 $how session"
    pycheck <<PY
e = tx.one(op='sysctl', path='$K1')
assert e['key'] == 'vm.swappiness' and e['value_before'] == '$O1', e
e = tx.one(op='sysctl', path='$K2')
assert e['key'] == 'kernel.printk' and e['value_before'].split() == '$O2'.split(), e
f = tx.one(op='final', path='$K2')
assert f['value'].split() == '$V2'.split(), f
assert tx.meta['sysctl'] == {'before': 'saved', 'after': 'saved'}, tx.meta.get('sysctl')
import os
for n in ('sysctl-before.txt', 'sysctl-after.txt'):
    t = open(os.path.join(tx.dir, n)).read()
    assert t.startswith('hostgraph sysctl snapshot 1\n'), n
    assert '\nvm/swappiness\t' in t, n
    assert '\nkernel/random/uuid\t' not in t, n
PY
    "$HG_BIN" show --state-dir "$STATE" "$(basename "$T")" > "$S/show.out"
    grep -qF "sysctl vm.swappiness: $O1 → $V1" "$S/show.out" || { cat "$S/show.out"; die "1: show"; }
    rollback $how
    [ $RC = 0 ] || { cat "$S/rb.out"; die "1 $how: exit $RC"; }
    expect "sysctl: set vm.swappiness back to $O1 (set by the session)" "1 $how"
    expect "sysctl: set kernel.printk back to \"$(show "$O2")\" (set by the session)" "1 $how"
    is $K1 "$O1" "1 $how"
    is $K2 "$O2" "1 $how"
    rollback $how
    [ $RC = 0 ] || { cat "$S/rb.out"; die "1 $how rerun: exit $RC"; }
    grep -q "^sysctl: set" "$S/rb.out" && { cat "$S/rb.out"; die "1 $how rerun: set again"; }
done
# The rollback logged its write (D3): value before and after, synced.
pycheck <<PY
import glob, json, os
rbs = [d for d in glob.glob('$STATE/tx/*') if json.load(open(d + '/meta.json')).get('kind') == 'rollback']
evs = [json.loads(l) for d in rbs for l in open(d + '/events.jsonl')]
w = [e for e in evs if e['op'] == 'sysctl' and e['path'] == '$K1']
assert w and w[0]['value_before'] == '$V1' and w[0]['value'] == '$O1', w
PY

# 2. Changed after the session: a conflict before anything changes (exit
#    3), --skip-conflicts leaves it (exit 4), --force writes it back.
for how in bin sh; do
    session "mkdir -p $E/c && echo x > $E/c/f && sysctl -q -w vm.swappiness=$V1"
    printf '%s' "$V1B" > $K1
    rollback $how
    [ $RC = 3 ] || { cat "$S/rb.out"; die "2 $how: exit $RC, want 3"; }
    expect_prefix "vm.swappiness: a conflict: changed after the session: now $V1B, the session left $V1" "2 $how"
    [ -f $E/c/f ] || die "2 $how: a file changed before the conflict stop"
    is $K1 "$V1B" "2 $how stop"
    rollback $how --skip-conflicts
    [ $RC = 4 ] || { cat "$S/rb.out"; die "2 $how skip: exit $RC, want 4"; }
    expect "sysctl: vm.swappiness: not set back: changed after the session: now $V1B, the session left $V1" "2 $how skip"
    [ -e $E/c ] && die "2 $how skip: the files did not go back"
    is $K1 "$V1B" "2 $how skip"
    printf '%s' "$O1" > $K1
done
for how in bin sh; do
    session "sysctl -q -w vm.swappiness=$V1"
    printf '%s' "$V1B" > $K1
    rollback $how --force
    [ $RC = 0 ] || { cat "$S/rb.out"; die "2 $how force: exit $RC"; }
    expect "sysctl: set vm.swappiness back to $O1 (forced: it had changed after the session)" "2 $how force"
    is $K1 "$O1" "2 $how force"
done

# 3. A file in /etc/sysctl.d applied in the session (sysctl -p): the file
#    goes, the value goes back.
for how in bin sh; do
    session "printf 'vm.vfs_cache_pressure = $V3\n' > $CONF && sysctl -q -p $CONF"
    is $K3 "$V3" "3 $how session"
    rollback $how
    [ $RC = 0 ] || { cat "$S/rb.out"; die "3 $how: exit $RC"; }
    [ -e $CONF ] && die "3 $how: $CONF is still there"
    is $K3 "$O3" "3 $how"
    # The rollback transaction: file steps, then the key's write (synced,
    # no rb_step) and its final.
    [ $how = bin ] && pycheck <<PY
assert tx.meta['kind'] == 'rollback', tx.meta['kind']
w = tx.one(op='sysctl', path='$K3')
assert w['value_before'] == '$V3' and w['value'] == '$O3' and 'rb_step' not in w, w
f = tx.one(op='final', path='$K3')
assert f['key'] == 'vm.vfs_cache_pressure' and f['value'] == '$O3' and f['seq'] > w['seq'], f
assert tx.meta['sysctl']['actions'][0]['outcome'] == 'done', tx.meta['sysctl']
PY
done

# 4. Applied by systemd-sysctl (outside the tree, a daemon client ran):
#    from the snapshots, written back.
if systemctl cat systemd-sysctl.service > /dev/null 2>&1; then
    for how in bin sh; do
        session "printf 'vm.vfs_cache_pressure = $V3\n' > $CONF && systemctl restart systemd-sysctl.service"
        is $K3 "$V3" "4 $how session"
        pycheck <<PY
tx.none(op='sysctl', path='$K3')
PY
        rollback $how --dry-run
        expect_prefix "sysctl: set vm.vfs_cache_pressure back to $O3 (changed outside the session during it; step" "4 $how dry"
        rollback $how
        [ $RC = 0 ] || { cat "$S/rb.out"; die "4 $how: exit $RC"; }
        expect_prefix "sysctl: set vm.vfs_cache_pressure back to $O3 (changed outside the session during it; step" "4 $how"
        is $K3 "$O3" "4 $how"
        [ $how = bin ] && pycheck <<PY
w = tx.one(op='sysctl', path='$K3')
assert w['value'] == '$O3', w
assert any(a['key'] == 'vm.vfs_cache_pressure' and a['external'] and a['outcome'] == 'done' for a in tx.meta['sysctl']['actions']), tx.meta['sysctl']
PY
    done
fi

# 5. Changed outside the session while it ran, no step started or reloaded
#    a service (systemctl status is read-only):
#    reported while still changed, left as it is.
for how in bin sh; do
    rm -f $S/go $S/done
    hg -- sh -c "touch $S/go; while [ ! -f $S/done ]; do sleep 0.05; done; systemctl status --no-pager systemd-sysctl > /dev/null 2>&1; echo x > $E/f5" > "$S/session.out" 2>&1 &
    pid=$!
    n=0
    while [ ! -f $S/go ] && [ $n -lt 200 ]; do sleep 0.05; n=$((n + 1)); done
    printf '%s' "$V4" > $K4
    touch $S/done
    wait $pid || { cat "$S/session.out"; die "5 $how: session failed"; }
    T=$(txdir)
    rollback $how
    [ $RC = 0 ] || { cat "$S/rb.out"; die "5 $how: exit $RC"; }
    expect "sysctl: vm.dirty_expire_centisecs: changed during the session, not by the session (no step started or reloaded a service), left as it is" "5 $how"
    is $K4 "$V4" "5 $how"
    printf '%s' "$O4" > $K4
done

# 6. Another network namespace: a net key's value there is not the
#    host's (not covered); a global key written from it is the host's
#    (restored).
if unshare -n true 2> /dev/null; then
    session "unshare -n sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward; echo $V1 > $K1'"
    pycheck <<'PY'
e = tx.one(op='uncaptured', path='/proc/sys/net/ipv4/ip_forward')
assert e['for'] == 'sysctl' and 'another net namespace' in e['reason'], e
tx.one(op='sysctl', path='/proc/sys/vm/swappiness')
PY
    rollback bin
    [ $RC = 0 ] || { cat "$S/rb.out"; die "6: exit $RC"; }
    is $K1 "$O1" "6"
fi

# 7. A write-only key (an action): not covered.
session "echo 1 > /proc/sys/vm/drop_caches"
pycheck <<'PY'
e = tx.one(op='uncaptured', path='/proc/sys/vm/drop_caches')
assert e['for'] == 'sysctl' and 'write-only' in e['reason'], e
PY
rollback bin
expect_prefix "sysctl vm.drop_caches: write-only sysctl" "7"

# 8. --to: the value at the checkpoint, then the rest. rollback.sh alone
#    leaves no record of its --to run: the full run sees a conflict
#    (docs/rollback.md -> Chains), --force goes on.
for how in bin sh; do
    session "sysctl -q -w vm.swappiness=$V1 && $HG_BIN checkpoint one && sysctl -q -w vm.swappiness=$V1B"
    [ -f "$T/sysctl-cp-1.txt" ] || die "8: no checkpoint snapshot"
    rollback $how --to 1
    [ $RC = 0 ] || { cat "$S/rb.out"; die "8 $how --to: exit $RC"; }
    is $K1 "$V1" "8 $how --to"
    rollback $how
    if [ $how = sh ]; then
        [ $RC = 3 ] || { cat "$S/rb.out"; die "8 sh: exit $RC, want 3"; }
        expect_prefix "vm.swappiness: a conflict: changed after the session: now $V1, the session left $V1B" "8 sh"
        rollback $how --force
    fi
    [ $RC = 0 ] || { cat "$S/rb.out"; die "8 $how: exit $RC"; }
    is $K1 "$O1" "8 $how"
done

# 9. After a reboot (boot_id differs): nothing written, said so.
for how in bin sh; do
    session "sysctl -q -w vm.swappiness=$V1 && echo x > $E/f9"
    if [ $how = bin ]; then
        python3 - "$T/meta.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
m['host']['boot_id'] = '00000000-0000-0000-0000-000000000000'
json.dump(m, open(sys.argv[1], 'w'))
PY
        rollback bin
    else
        sed 's/^S_BOOT=.*/S_BOOT=00000000-0000-0000-0000-000000000000/' "$T/rollback.sh" > "$T/rollback-reboot.sh"
        RC=0
        sh "$T/rollback-reboot.sh" > "$S/rb.out" 2>&1 || RC=$?
    fi
    [ $RC = 0 ] || { cat "$S/rb.out"; die "9 $how: exit $RC"; }
    expect "sysctl: the host rebooted since the session: runtime values were reset and are not written back; the restored files apply at the next boot ('sysctl --system' applies them now)" "9 $how"
    expect "sysctl: vm.swappiness: now $V1, $O1 before the session (not written back)" "9 $how"
    is $K1 "$V1" "9 $how"
    printf '%s' "$O1" > $K1
done

# 10. A crashed session (supervisor killed: no final events, no
#     sysctl-after.txt): the value it left is unknown, a conflict that
#     --force overrides. Binary, then rollback.sh (written by --script).
rm -f $S/ready
"$HG_BIN" trace --state-dir "$STATE" -- bash -c "sysctl -q -w vm.swappiness=$V1; touch $S/ready; exec sleep 60" > "$S/session.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -f "$S/ready" ] && break; sleep 0.1; done
[ -f "$S/ready" ] || die "10: session did not get going: $(cat "$S/session.out")"
sleep 0.2
kill -KILL "$sup"
wait "$sup" || true
T=$(txdir)
cg=/sys/fs/cgroup/hostgraph/$(basename "$T")
echo 1 > "$cg/cgroup.kill"
for _ in $(seq 50); do [ "$(sed -n 's/populated //p' "$cg/cgroup.events")" = 0 ] && break; sleep 0.1; done
rmdir "$cg"
[ -f "$T/sysctl-after.txt" ] && die "10: a killed supervisor wrote sysctl-after.txt"
rollback bin
[ $RC = 3 ] || { cat "$S/rb.out"; die "10 bin: exit $RC, want 3"; }
expect_prefix "vm.swappiness: a conflict: the session crashed: the value it left is unknown (now $V1)" "10 bin"
is $K1 "$V1" "10 bin"
rb "$(basename "$T")" --script > /dev/null 2>&1 || die "10: --script failed"
rollback sh
[ $RC = 3 ] || { cat "$S/rb.out"; die "10 sh: exit $RC, want 3"; }
expect_prefix "vm.swappiness: a conflict: the session crashed: the value it left is unknown (now $V1)" "10 sh"
rollback sh --force
[ $RC = 0 ] || { cat "$S/rb.out"; die "10 sh force: exit $RC"; }
is $K1 "$O1" "10 sh force"

# 11. Interrupted before the kernel parameters (files and units done):
#     `recover` writes them, exit 0; without the binary, rollback.sh
#     --pending does.
for how in bin sh; do
    session "echo x > $E/f11 && sysctl -q -w vm.swappiness=$V1"
    marker() { grep -lx "rolls_back=$(basename "$T")" /var/lib/hostgraph/pending/* 2> /dev/null | head -n 1; }
    rollback bin --test-crash-at before-sysctl
    [ $RC = 137 ] || { cat "$S/rb.out"; die "11 $how: exit $RC, want a kill"; }
    [ -e $E/f11 ] && die "11 $how: the file step did not run before the failpoint"
    is $K1 "$V1" "11 $how failpoint"
    M=$(marker)
    [ -n "$M" ] || die "11 $how: no pending marker"
    RC=0
    if [ $how = bin ]; then
        "$HG_BIN" recover > "$S/rb.out" 2>&1 || RC=$?
    else
        sh "$(sed -n 's/^rollback_sh=//p' "$M")" --pending "$M" > "$S/rb.out" 2>&1 || RC=$?
    fi
    [ $RC = 0 ] || { cat "$S/rb.out"; die "11 $how resume: exit $RC"; }
    expect "sysctl: set vm.swappiness back to $O1 (set by the session)" "11 $how resume"
    is $K1 "$O1" "11 $how resume"
    [ -z "$(marker)" ] || die "11 $how: marker left"
done

# 12. --to with outside changes (snapshots at the checkpoint): a change
#     before the checkpoint stays for --to and goes with the full
#     rollback; one after it goes with --to.
if systemctl cat systemd-sysctl.service > /dev/null 2>&1; then
    session "printf 'vm.vfs_cache_pressure = $V3\n' > $CONF && systemctl restart systemd-sysctl.service && $HG_BIN checkpoint one && printf 'vm.dirty_expire_centisecs = $V4\n' > /etc/sysctl.d/99-hgt-rbs-d4.conf && systemctl restart systemd-sysctl.service"
    [ -f "$T/sysctl-cp-1.txt" ] || die "12: no checkpoint snapshot"
    is $K3 "$V3" "12 session"
    is $K4 "$V4" "12 session"
    rollback bin --to 1
    [ $RC = 0 ] || { cat "$S/rb.out"; die "12 --to: exit $RC"; }
    expect_prefix "sysctl: set vm.dirty_expire_centisecs back to $O4 (changed outside the session during it; step" "12 --to"
    is $K4 "$O4" "12 --to"
    is $K3 "$V3" "12 --to"
    rollback bin
    [ $RC = 0 ] || { cat "$S/rb.out"; die "12: exit $RC"; }
    is $K3 "$O3" "12"
    [ -e $CONF ] && die "12: $CONF is still there"
    rm -f /etc/sysctl.d/99-hgt-rbs-d4.conf
fi
