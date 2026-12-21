# `confirm` from a login that never crossed the firewall (phase 3 step 5,
# D15), in a network namespace (trynet.sh): `ssh 127.0.0.1` and `ssh
# <the namespace's own address>` from inside it are refused ("comes from
# the host itself"); `--from-any` accepts it and records kind `local`.
source "$E2E/lib.sh"
setup try-confirm-local
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 13
F=$E/f
echo orig > "$F"
INNER="ssh -i $TN_DIR/id -p $TN_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"
CF="$HG_BIN confirm --state-dir $STATE"

tn_ssh "$HG_BIN try --state-dir $STATE --test-confirm-ms 30000 -- sh -c 'echo new > $F'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
for addr in 127.0.0.1 $TN_IP; do
    rc=0; tn_ssh "$INNER root@$addr '$CF $TX'" > "$S/c-$addr.out" 2>&1 || rc=$?
    [ $rc != 0 ] && grep -q "this login comes from the host itself ($addr" "$S/c-$addr.out" || { cat "$S/c-$addr.out"; die "$addr: not refused as local ($rc)"; }
done
[ ! -e "$STATE/tx/$TX/decision" ] || die "decided by a refused confirm"
tn_ssh "$INNER root@127.0.0.1 '$CF $TX --from-any'" > "$S/c-any.out" 2>&1 || { cat "$S/c-any.out"; die "--from-any refused"; }
grep -q '"type":"confirmed".*"kind":"local"' "$STATE/tx/$TX/try.jsonl" || die "confirmed record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
[ "$(cat "$F")" = new ] || die "the file changed"
echo "try-confirm-local: ok"
