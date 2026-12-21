# `confirm` from a pane (phase 3 step 5, D15), in a network namespace
# (trynet.sh): a confirm with no SSH login among its ancestors (here
# `setsid -f`, reparented as a tmux pane's server is) is refused with the
# `ssh HOST hostgraph confirm` hint; `--from-any` accepts it and records
# kind `none`.
source "$E2E/lib.sh"
setup try-confirm-pane
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
command -v setsid > /dev/null || skip "no setsid"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 15
F=$E/f
echo orig > "$F"
CF="$HG_BIN confirm --state-dir $STATE"

tn_ssh "$HG_BIN try --state-dir $STATE --test-confirm-ms 30000 -- sh -c 'echo new > $F'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
# Detached: setsid -f forks, the parent exits, the child is reparented.
tn_ssh "setsid -f sh -c '$CF $TX > $S/pane.out 2>&1; echo \$? > $S/pane.rc' < /dev/null > /dev/null 2>&1"
tn_wait 10 "the detached confirm did not end" test -s "$S/pane.rc"
[ "$(cat "$S/pane.rc")" != 0 ] && grep -q "no SSH login found above this shell (a tmux or screen pane?): run \`ssh HOST hostgraph confirm ${TX: -6}\` from your machine" "$S/pane.out" || { cat "$S/pane.out"; die "not refused as a pane"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "decided by a refused confirm"
tn_ssh "setsid -f sh -c '$CF $TX --from-any > $S/pane2.out 2>&1; echo \$? > $S/pane2.rc' < /dev/null > /dev/null 2>&1"
tn_wait 10 "the detached confirm --from-any did not end" test -s "$S/pane2.rc"
[ "$(cat "$S/pane2.rc")" = 0 ] || { cat "$S/pane2.out"; die "--from-any refused"; }
grep -q '"type":"confirmed".*"kind":"none"' "$STATE/tx/$TX/try.jsonl" || die "confirmed record: $(grep confirmed "$STATE/tx/$TX/try.jsonl")"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
echo "try-confirm-pane: ok"
