# `try` expires (phase 3 step 5): in a network namespace (trynet.sh), a
# login across the veth runs `try` whose command adds an nft table with a
# chain and changes a file. Nobody confirms: at the deadline the watcher
# (in the namespace, NetworkNamespacePath) rolls back; the table is gone,
# the file back, the watcher's journal has the warning and the
# rollback's first line (both go to wall too), try.jsonl `expired` and
# `rolled_back`, the marker and the watcher gone.
source "$E2E/lib.sh"
setup try-expire
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v nft > /dev/null || skip "no nft"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 11
F=$E/f
echo orig > "$F"

tn_ssh "$HG_BIN try --state-dir $STATE --test-confirm-ms 4000 -- sh -c 'nft add table inet hgtexp && nft add chain inet hgtexp c && echo new > $F'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
[ -n "$TX" ] || die "no session"
ip netns exec $TN_NS nft list table inet hgtexp > /dev/null || die "the session's table is not there"
nft list table inet hgtexp > /dev/null 2>&1 && die "the table is in the host's namespace"
[ "$(cat "$F")" = new ] || die "the session did not write the file"
grep -q "^netns=/run/netns/$TN_NS\$" "/var/lib/hostgraph/armed/$TX" || die "marker: $(grep ^netns= /var/lib/hostgraph/armed/$TX)"
tn_wait 60 "not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
[ "$(cat "$F")" = orig ] || die "the file is not back"
ip netns exec $TN_NS nft list table inet hgtexp > /dev/null 2>&1 && die "the table is still there"
[ "$(tn_rec "$TX" expired)" = 1 ] && [ "$(tn_rec "$TX" rolled_back)" = 1 ] || die "records"
grep -q '"type":"rolled_back".*"exit_code":0' "$STATE/tx/$TX/try.jsonl" || die "rolled_back: $(grep rolled_back "$STATE/tx/$TX/try.jsonl")"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
J=$(tn_journal "$TX")
echo "$J" | grep -q "is not confirmed: it rolls back in" || { echo "$J"; die "no warning line"; }
echo "$J" | grep -q "hostgraph: ${TX: -6} was not confirmed in time: rolling back (unattended)" || { echo "$J"; die "no first line"; }
echo "$J" | grep -q "inet hgtexp" || { echo "$J"; die "the report does not name the table"; }
tn_wait 10 "the watcher stays" sh -c "! systemctl is-active --quiet $(tn_unit "$TX")"
echo "try-expire: ok"
