# The `decision` of a `try` is there and cannot be read (ELOOP): what it
# was follows from the evidence, read after 30 s of trying again: the
# pending marker (its rollback started), the record in try.jsonl, the
# armed marker; none and not armed: nothing runs unattended. The watcher
# was stopped, the backstop starts it again.
#   armed      only the armed marker: rolled back, long before the
#              deadline; by hand `confirm` and `rollback` refuse, name the
#              file and change nothing
#   record     try.jsonl says confirmed (a confirm that died before it
#              removed the marker): kept, the marker goes
#   pending    a rollback is pending: it goes on, although a record says
#              confirmed (the order)
#   none       a running watcher, the marker gone: nothing runs, said
# timeout: 900
source "$E2E/lib.sh"
setup try-unread-decision
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
source "$E2E/tryunread.sh"
CLEANUP_HOOK='legs_clean; tn_disarm'

undecided() { # MS: a try whose clock runs, its watcher stopped
    started "$1" "echo new > $F"
    tn_wait 20 "no clock" clock_runs
    systemctl stop "$(tn_unit "$TX")"
}
confirmed_record() { echo '{"v":1,"seq":90,"ts":"2026-01-01T00:00:00.000Z","type":"confirmed","kind":"new"}' >> "$TD/try.jsonl"; }

leg_armed() {
    undecided 600000
    unread "$TD/decision"
    rc=0; "$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/c" 2>&1 || rc=$?
    [ $rc != 0 ] && grep -q "$TD/decision cannot be read (errno 40): nothing was confirmed" "$S/c" || { cat "$S/c"; die "armed: confirm ($rc)"; }
    rc=0; rb "$TX" > "$S/r" 2>&1 || rc=$?
    [ $rc = 2 ] && grep -q "$TD/decision cannot be read (errno 40)" "$S/r" || { cat "$S/r"; die "armed: rollback by hand ($rc)"; }
    kept "armed: by hand"
    backstop || die "armed: backstop"
    tn_wait 90 "armed: not rolled back" is_orig
    tn_wait 20 "armed: the marker is left" disarmed
    grep -q '"type":"rolled_back"' "$TD/try.jsonl" || die "armed: no record"
    echo "armed: nothing says confirmed, still armed: rolled back"
}
leg_record() {
    undecided 600000
    confirmed_record
    unread "$TD/decision"
    backstop || die "record: backstop"
    tn_wait 45 "record: the marker is left" disarmed
    sleep 3
    kept record
    [ "$(tn_rec "$TX" rolled_back)" = 0 ] || die "record: rolled back"
    echo "record: try.jsonl says confirmed: kept, disarmed"
}
leg_pending() {
    undecided 600000
    rc=0; rb "$TX" --unattended expired --test-crash-at before-units > "$S/r" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/r"; die "pending: not killed ($rc)"; }
    ! no_pending || die "pending: no marker"
    kept "pending: before"
    confirmed_record
    unread "$TD/decision"
    backstop || die "pending: backstop"
    tn_wait 90 "pending: not rolled back" is_orig
    tn_wait 20 "pending: the armed marker is left" disarmed
    no_pending || die "pending: its marker is left"
    echo "pending: its rollback had started: it went on"
}
leg_none() {
    started 600000 "echo new > $F"
    tn_wait 20 "no clock" clock_runs
    unread "$TD/decision"
    disarm "$TX"
    tn_wait 60 "none: not said" say "not armed any more: nothing runs unattended"
    tn_wait 10 "none: the watcher still runs" sh -c "! systemctl is-active --quiet $(tn_unit "$TX")"
    kept none
    no_pending || die "none: a rollback is pending"
    echo "none: no evidence, not armed: nothing ran"
}
for l in ${LEGS:-armed record pending none}; do leg $l; done
legs_done
echo "try-unread-decision: ok"
