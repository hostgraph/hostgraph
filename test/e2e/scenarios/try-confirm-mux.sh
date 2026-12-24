# `confirm` over a multiplexed connection (phase 3 step 5, D15), in a
# network namespace (trynet.sh): a ControlMaster connection opened before
# the change carries a new channel after it; its sshd process is the old
# connection's, so `confirm` over it is refused ("older than the last
# change", a channel is no new login); a fresh connection is accepted.
source "$E2E/lib.sh"
setup try-confirm-mux
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm; [ -n "${TN_DIR:-}" ] && "${TN_SSH[@]}" -o ControlPath="$TN_DIR/cm" -O exit root@$TN_IP 2> /dev/null; true'
tn_up 14
F=$E/f
echo orig > "$F"
CF="$HG_BIN confirm --state-dir $STATE"

"${TN_SSH[@]}" -o ControlMaster=yes -o ControlPath="$TN_DIR/cm" -o ControlPersist=120 -fN root@$TN_IP || die "no control master"
sleep 1.1
tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 30000 -- sh -c 'echo new > $F'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
rc=0; tn_ssh_opts -o ControlMaster=no -o ControlPath="$TN_DIR/cm" -- "$CF $TX" > "$S/c-mux.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "this SSH connection is older than the last change (.*): confirm from a new one. .*ControlMaster) is no new login" "$S/c-mux.out" || { cat "$S/c-mux.out"; die "a channel over the old master was not refused ($rc)"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "decided by a refused confirm"
tn_ssh "$CF $TX" > "$S/c-new.out" 2>&1 || { cat "$S/c-new.out"; die "a fresh connection was refused"; }
grep -q '"type":"confirmed".*"kind":"new"' "$STATE/tx/$TX/try.jsonl" || die "confirmed record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
echo "try-confirm-mux: ok"
