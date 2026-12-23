# The other files of an armed `try` that are there and cannot be read
# (ELOOP):
#   log      try.jsonl and the session's log: no login could be judged, so
#            no extra time: rolled back at once, by the session's
#            rollback.sh (the binary cannot plan without the log)
#   nowrite  try.jsonl, and the deadline cannot be written to the marker
#            (its directory immutable): rolled back now
#   checks   `checks`: `confirm` refuses, names the file and says when it
#            is rolled back, also with --from-any; the clock's deadline
#            stands over restarts, the watcher says it once
#   marker   the armed marker: the `armed` record has the times (default
#            state dir): rolled back at the clock's deadline
#   both     the marker and try.jsonl: rolled back at once
# timeout: 900
source "$E2E/lib.sh"
setup try-unread-marker
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
source "$E2E/tryunread.sh"
# The transactions made in the default state dir go with the scenario:
# the sessions noted in $S/default-tx, and their rollbacks.
default_clean() {
    local id r
    for id in $(cat "$S/default-tx" 2> /dev/null); do
        case $id in 20*) ;; *) continue ;; esac
        for r in $(grep -l "\"rolls_back\":\"$id\"" /var/lib/hostgraph/tx/*/meta.json 2> /dev/null | sed 's|/meta.json$||; s|.*/||'); do
            case $r in 20*) rm -rf "/var/lib/hostgraph/tx/${r:?}" ;; esac
        done
        rm -rf "/var/lib/hostgraph/tx/${id:?}"
    done
    true
}
CLEANUP_HOOK='legs_clean; tn_disarm; default_clean'

exited() { # MS [OPTION...]
    started "$1" "echo new > $F" "${@:2}"
    tn_wait 20 "no clock" clock_runs
    set -- $(tn_clock "$TX"); CLOCK=$4
}
ended() { grep -q '"status":"finished"' "$TD/meta.json"; }
leg_log() {
    exited 600000
    # Before its end there is no rollback.sh: a person is needed then.
    tn_wait 20 "log: the session does not end" ended
    unread "$TD/try.jsonl"; unread "$TD/events.jsonl"
    tn_wait 120 "log: not rolled back" is_orig
    tn_wait 20 "log: the marker is left" disarmed
    say "nor can the session's log" || die "log: not said why now"
    say "rollback.sh goes on with it" || die "log: not said who does it"
    no_pending || die "log: a pending marker is left"
    echo "log: nobody could confirm: rolled back at once, by rollback.sh"
}
leg_nowrite() {
    exited 600000
    chattr +i /var/lib/hostgraph/armed || { echo "nowrite: not tested (no chattr here)"; return 0; }
    unread "$TD/try.jsonl"
    tn_wait 60 "nowrite: not rolled back" is_orig
    chattr -i /var/lib/hostgraph/armed
    backstop || true
    tn_wait 45 "nowrite: the marker is left once it can go" disarmed
    say "its deadline cannot be written to the marker" || die "nowrite: not said"
    echo "nowrite: rolled back now"
}
leg_checks() {
    exited 45000 --check true
    unread "$TD/checks"
    systemctl stop "$(tn_unit "$TX")"; backstop || die "checks: backstop"
    rc=0; "$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/c" 2>&1 || rc=$?
    [ $rc != 0 ] && grep -q "$TD/checks, cannot be read (errno 40)" "$S/c" && grep -q "It is rolled back at" "$S/c" || { cat "$S/c"; die "checks: confirm ($rc)"; }
    systemctl stop "$(tn_unit "$TX")"; backstop || die "checks: second backstop"
    [ "$(grep -c checks_unreadable "$TD/try.jsonl")" = 1 ] || die "checks: said $(grep -c checks_unreadable "$TD/try.jsonl") times"
    set -- $(tn_clock "$TX"); [ "$4" = "$CLOCK" ] || die "checks: another deadline"
    kept checks
    tn_until_boot "$CLOCK"
    tn_wait 30 "checks: not rolled back" is_orig
    tn_wait 20 "checks: the marker is left" disarmed
    echo "checks: confirm refuses, the deadline stands"
}
leg_marker() {
    STATE=/var/lib/hostgraph
    exited 50000
    echo "$TX" >> "$S/default-tx"
    systemctl stop "$(tn_unit "$TX")"
    unread "$MARK"
    backstop || die "marker: backstop"
    [ "$(tn_boot_ns)" -ge "$CLOCK" ] || kept marker
    tn_until_boot "$CLOCK"
    tn_wait 60 "marker: not rolled back" is_orig
    tn_wait 20 "marker: it is left" disarmed
    echo "marker: the armed record covered for it"
}
leg_both() {
    STATE=/var/lib/hostgraph
    exited 600000
    echo "$TX" >> "$S/default-tx"
    systemctl stop "$(tn_unit "$TX")"
    unread "$MARK"; unread "$TD/try.jsonl"
    backstop || true
    tn_wait 120 "both: not rolled back" is_orig
    tn_wait 20 "both: the marker is left" disarmed
    echo "both: rolled back at once"
}
for l in ${LEGS:-log nowrite checks marker both}; do leg $l; done
legs_done
echo "try-unread-marker: ok"
