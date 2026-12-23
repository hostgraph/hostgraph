# `try.jsonl` is there and cannot be read (ELOOP), so no clock can be
# seen, started or remembered: one full --confirm period, once, in the
# armed marker (`deadline_boot_ns`), where the watcher, the backstop and
# `confirm` read it.
#   restarts   the command still runs, the watcher is restarted twice: one
#              deadline, rolled back at it
#   running    a running watcher: the same, without a restart
#   confirm    the clock already runs: its deadline goes into the marker;
#              `confirm` from a new login succeeds, judged by the log
#   unsecured  the same, and the marker cannot be removed (its directory
#              immutable): the decision is written, `confirm` says that it
#              could not be secured, no "it will not be rolled back", and
#              does not exit 0
# timeout: 900
source "$E2E/lib.sh"
setup try-unread-records
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
source "$E2E/tryunread.sh"
CLEANUP_HOOK='legs_clean; tn_disarm'
tn_up 27
CF="$HG_BIN confirm --state-dir $STATE"

leg_restarts() {
    started 45000 "echo new > $F; sleep 600"
    systemctl stop "$(tn_unit "$TX")"
    unread "$TD/try.jsonl"
    backstop || die "restarts: backstop"
    tn_wait 45 "restarts: no deadline in the marker" has_deadline
    D1=$(marker_deadline)
    left=$(((D1 - $(tn_boot_ns)) / 1000000000))
    [ $left -ge 35 ] && [ $left -le 45 ] || die "restarts: $left s left of 45"
    tn_wait 5 "restarts: not announced" say "cannot be read (errno 40): when its command ends would not be seen, so it rolls back in"
    systemctl stop "$(tn_unit "$TX")"
    sleep 3
    backstop || die "restarts: second backstop"
    systemctl is-active --quiet "$(tn_unit "$TX")" || die "restarts: the second watcher does not run"
    sleep 3
    [ "$(marker_deadline)" = "$D1" ] || die "restarts: a new deadline: $(marker_deadline), was $D1"
    kept "restarts: before the deadline"
    tn_until_boot "$D1"
    tn_wait 30 "restarts: not rolled back" is_orig
    grep -qx kind=expired "$TD/decision" || die "restarts: decision"
    tn_wait 20 "restarts: the marker is left" disarmed
    echo "restarts: two restarts, one deadline"
}
leg_running() {
    started 5000 "echo new > $F; sleep 600"
    unread "$TD/try.jsonl"
    tn_wait 45 "running: no deadline in the marker" has_deadline
    kept running
    tn_wait 40 "running: not rolled back" is_orig
    tn_wait 20 "running: the marker is left" disarmed
    echo "running: a running watcher set the deadline and kept it"
}
# exited MS: the command ended, its clock runs; then try.jsonl is lost
# and the clock's deadline is in the marker.
exited() {
    started "$1" "echo new > $F"
    tn_wait 20 "no clock" clock_runs
    set -- $(tn_clock "$TX"); CLOCK=$4
    unread "$TD/try.jsonl"
    tn_wait 45 "no deadline in the marker" has_deadline
    [ "$(marker_deadline)" = "$CLOCK" ] || die "the marker has $(marker_deadline), the clock $CLOCK"
}
leg_confirm() {
    exited 60000
    tn_ssh "$CF $TX" > "$S/c" 2>&1 || { cat "$S/c"; die "confirm: refused"; }
    grep -q "it will not be rolled back" "$S/c" || { cat "$S/c"; die "confirm: said"; }
    disarmed || die "confirm: the marker is left"
    grep -qx kind=confirmed "$TD/decision" || die "confirm: decision"
    tn_until_boot "$CLOCK"; sleep 3
    kept confirm
    echo "confirm: judged by the marker and the log: confirmed, kept past the deadline"
}
leg_unsecured() {
    exited 300000
    chattr +i /var/lib/hostgraph/armed || { echo "unsecured: not tested (no chattr here)"; return 0; }
    rc=0; tn_ssh "$CF $TX" > "$S/c" 2>&1 || rc=$?
    cat "$S/c"
    [ $rc != 0 ] || die "unsecured: exit 0"
    grep -q "the decision is written ($TD/decision) but could not be secured" "$S/c" && grep -q "may still be rolled back" "$S/c" || die "unsecured: not said"
    ! grep -q "it will not be rolled back" "$S/c" || die "unsecured: promised"
    grep -qx kind=confirmed "$TD/decision" || die "unsecured: decision"
    chattr -i /var/lib/hostgraph/armed
    backstop || true
    tn_wait 45 "unsecured: the marker is left once it can go" disarmed
    kept unsecured
    echo "unsecured: said, not exit 0"
}
for l in ${LEGS:-restarts running confirm unsecured}; do leg $l; done
legs_done
echo "try-unread-records: ok"
