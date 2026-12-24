# Hostgraph's own files that are there and cannot be read (ELOOP: a link
# to itself) or are damaged (docs/notes.md -> Hostgraph's own files that
# cannot be read): only ENOENT means absent. By hand: refused (exit 2),
# the file and the errno named, nothing changed. Unattended:
#   other      a later transaction's meta.json: the rollback goes on,
#              what it cannot judge is a conflict, the file is named; by
#              `rollback --unattended` and by the late boot part
#   log        this session's log: again for 30 s, then its rollback.sh
#   damaged    one line of it damaged: the same
#   heals      readable again within that time: the binary goes on
#   snapshot   a snapshot of the session, by hand
#   crashed    a crashed session has no rollback.sh: a person is needed
#   own        its rollback's meta.json, or its log: the script goes on
#   view       `list` says unreadable, `show` names the file (exit 1);
#              never "crashed" or "no changes"
#   completed  a script's end record: finished, how is not known, said;
#              not resumed
#   marker     a damaged pending marker: its rollback is found by its name
#              (default state dir)
#   list       the list of pending/: an error of the unit
#   marks      the boot marks: `early` unreadable: no early part;
#              `rebooted`: no reboot, a person is needed (binary, script)
# timeout: 900
source "$E2E/lib.sh"
setup rb-own-files
PENDING=/var/lib/hostgraph/pending
default_clean() {
    local id
    [ ! -h /var/lib/hostgraph/pending ] || { rm -f /var/lib/hostgraph/pending; mv /var/lib/hostgraph/pending.hgt-aside /var/lib/hostgraph/pending; }
    for id in $(cat "$S/default-tx" 2> /dev/null); do
        case $id in 20*) ;; *) continue ;; esac
        rm -f "/var/lib/hostgraph/pending/${id:?}"
        rm -rf "/var/lib/hostgraph/tx/${id:?}"
    done
    true
}
CLEANUP_HOOK=default_clean
FAILED=
leg() {
    local rc=0
    D=$E/$1; STATE=$S/$1; export STATE
    mkdir -p "$D" "$STATE"; echo a1 > "$D/a"; echo b1 > "$D/b"
    (trap - EXIT; set -e; "leg_$1") > "$S/leg-$1.out" 2>&1
    rc=$?
    echo $rc > "$S/leg-$1.rc"
}
unread() { [ ! -e "$1" ] || mv "$1" "$1.aside"; ln -s "${1##*/}" "$1"; ! cat "$1" > /dev/null 2>&1 || die "$1 can still be read"; }
readable() { mv -f "$1.aside" "$1"; }
# The legs run side by side: no risk zone, or each would record the others.
session() { # CMD: sets TX
    hg --risk-zone none -- sh -c "$1" > "$S/$NAMEL.trace" 2>&1 || { cat "$S/$NAMEL.trace"; die "session failed"; }
    TX=$(hg_newtx); TD=$STATE/tx/$TX
}
# run WANT CMD...: its output in $O, its exit code checked.
run() {
    local want=$1 rc=0; shift
    "$@" > "$O" 2>&1 || rc=$?
    [ $rc = "$want" ] || { cat "$O"; die "$* : exit $rc, want $want"; }
}
said() { grep -q -- "$1" "$O" || { cat "$O"; die "not said: $1"; }; }
is() { [ "$(cat "$D/$1")" = "$2" ] || { cat "$O"; die "$1 is $(cat "$D/$1"), want $2"; }; }
marker_of() { grep -lx "rolls_back=$1" $PENDING/* 2> /dev/null | head -n 1; }
# interrupted REASON: its unattended rollback killed before it acts.
interrupted() {
    run 137 rb "$TX" --unattended "$1" --test-crash-at before-units
    M=$(marker_of "$TX"); RID=${M##*/}; RD=$STATE/tx/$RID
    [ -n "$RID" ] || die "no pending marker"
}
FAKE=00000000-0000-4000-8000-0000000000aa
fake_boot() { sed -i "s/$(cat /proc/sys/kernel/random/boot_id)/$FAKE/" "$TD/meta.json"; }

leg_other() {
    session "echo a2 > $D/a; echo b2 > $D/b"; T1=$TX
    session "echo b3 > $D/b"; T2=$TX; X=$TD/meta.json
    unread "$X"
    TX=$T1
    run 2 rb "$T1"; said "cannot read $X (errno 40)"; is a a2; is b b3
    run 3 rb "$T1" --unattended expired --dry-run
    said "$D/b.*$X cannot be read: whether that later transaction changed it is not known"
    run 4 rb "$T1" --unattended expired
    said "$X cannot be read (errno 40): another transaction's"
    is a a1; is b b3
    echo "other: named by hand; unattended the rest went back"
}
leg_log() {
    session "echo a2 > $D/a"
    unread "$TD/events.jsonl"
    run 2 rb "$TX"; said "cannot read $TD/events.jsonl (errno 40)"; is a a2
    run 0 rb "$TX" --unattended expired
    said "cannot read $TD/events.jsonl (errno 40): .*rollback.sh goes on with it"
    is a a1; [ -z "$(marker_of "$TX")" ] || die "the marker is left"
    echo "log: rollback.sh went on"
}
leg_damaged() {
    session "echo a2 > $D/a"
    sed -i '2s/^{/#/' "$TD/events.jsonl"
    run 2 rb "$TX"; said "cannot read $TD/events.jsonl (damaged: 1 line)"; is a a2
    run 0 rb "$TX" --unattended expired
    said "damaged: 1 line): .*rollback.sh goes on with it"; is a a1
    echo "damaged: a line that does not parse is not skipped"
}
leg_heals() {
    session "echo a2 > $D/a"
    unread "$TD/events.jsonl"
    { sleep 5; readable "$TD/events.jsonl"; } &
    run 0 rb "$TX" --unattended expired; wait $!
    ! grep -q "goes on with it" "$O" || die "handed over"
    is a a1
    echo "heals: read again, the binary went on"
}
leg_snapshot() {
    session "echo a2 > $D/a"
    unread "$TD/sysctl-before.txt"
    run 2 rb "$TX"; said "cannot read .*sysctl-before.txt (errno 40)"; is a a2
    readable "$TD/sysctl-before.txt"
    unread "$TD/end_state"
    run 1 rb "$TX"; said "end_state cannot be read (errno 40).*this run changed nothing"; is a a2
    echo "snapshot: refused by name"
}
leg_crashed() {
    "$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- sh -c "echo a2 > $D/a; sleep 1 && sleep 3" > /dev/null 2>&1 &
    local sup=$! n=0
    until grep -q '"argv":\["sleep","3"' "$STATE"/tx/*/events.jsonl 2> /dev/null; do n=$((n + 1)); [ $n -lt 100 ] || die "no session"; sleep 0.1; done
    kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
    TX=$(hg_newtx); TD=$STATE/tx/$TX
    unread "$TD/meta.json"
    run 2 rb "$TX" --unattended expired
    said "cannot read $TD/meta.json (errno 40), and it has no rollback.sh: a person is needed"; is a a2
    readable "$TD/meta.json"
    run 0 rb "$TX" --unattended expired; is a a1
    echo "crashed: a person is needed; readable again, rolled back"
}
leg_own() {
    local f
    for f in meta.json events.jsonl; do
        echo a1 > "$D/a"
        session "echo a2 > $D/a"
        interrupted expired
        unread "$RD/$f"
        run 2 rb "$TX"; said "cannot read .*$RID/$f (errno 40)"; is a a2
        run 0 rb "$TX" --unattended expired
        said "cannot read .*$RID/$f (errno 40): .*rollback.sh goes on with it"; is a a1
        [ ! -e "$M" ] || die "$f: the marker is left"
    done
    echo "own: its rollback's script went on"
}
leg_view() {
    local f
    session "echo a2 > $D/a"
    for f in meta.json events.jsonl; do
        unread "$TD/$f"
        run 0 "$HG_BIN" list --state-dir "$STATE"; said "unreadable"
        run 1 "$HG_BIN" show --state-dir "$STATE" "$TX"; said "$TD/$f (errno 40)"
        readable "$TD/$f"
    done
    run 0 "$HG_BIN" show --state-dir "$STATE" "$TX"; said "$D/a"
    echo "view: said, not guessed"
}
leg_completed() {
    session "echo a2 > $D/a"
    interrupted expired
    run 0 sh "$RD/rollback.sh" --pending "$M"; is a a1
    [ -f "$RD/completed" ] || die "no completed"
    unread "$RD/completed"
    run 0 "$HG_BIN" list --state-dir "$STATE"; said "finished, unknown"; said "rolled back, unknown"
    echo a9 > "$D/a"
    rc=0; rb "$TX" > "$O" 2>&1 || rc=$?
    ! grep -q resuming "$O" || { cat "$O"; die "resumed"; }
    is a a9
    echo "completed: there is enough"
}

# One after the other: they use the host's pending/ as a whole.
leg_late() {
    session "echo a2 > $D/a; echo b2 > $D/b"; T1=$TX
    interrupted boot; M1=$M
    session "echo b3 > $D/b"; X=$TD/meta.json
    unread "$X"
    rc=0; "$HG_BIN" recover --late > "$O" 2>&1 || rc=$?
    said "$X cannot be read (errno 40): another transaction's"
    is a a1; is b b3; [ ! -e "$M1" ] || die "the marker is left"
    echo "late: another transaction's file does not stop the boot part (exit $rc)"
}
leg_marker() {
    STATE=/var/lib/hostgraph
    session "echo a2 > $D/a"; echo "$TX" >> "$S/default-tx"
    interrupted expired; echo "$RID" >> "$S/default-tx"
    echo garbage > "$M"
    run 0 "$HG_BIN" recover --late; is a a1
    [ ! -e "$M" ] || die "the marker is left"
    echo "marker: its rollback was found by its name"
}
leg_list() {
    session "echo a2 > $D/a"
    interrupted expired
    mv /var/lib/hostgraph/pending /var/lib/hostgraph/pending.hgt-aside
    ln -s pending /var/lib/hostgraph/pending
    rc=0; "$HG_BIN" recover --late > "$O" 2>&1 || rc=$?
    default_clean
    [ $rc = 1 ] || { cat "$O"; die "exit $rc, want 1"; }
    said "cannot read /var/lib/hostgraph/pending (errno 40): whether a rollback was interrupted is not known"; is a a2
    run 0 "$HG_BIN" recover --late; is a a1
    echo "list: an error, and the next run finds it"
}
leg_marks() {
    local how
    for how in bin sh; do
        echo a1 > "$D/a"
        session "echo a2 > $D/a"; fake_boot
        interrupted boot
        unread "$RD/early"; unread "$RD/rebooted"
        if [ $how = bin ]; then
            run 0 "$HG_BIN" recover --boot --test-crash-at no-reboot
            said "early part skipped (a mark of its earlier runs cannot be read"; is a a2
            run 4 "$HG_BIN" recover --late --test-crash-at no-reboot
        else
            run 4 sh "$RD/rollback.sh" --pending "$M" --at-boot
        fi
        is a a1
        ! grep -q "the reboot is not requested" "$O" || die "$how: it wants a reboot"
        grep -qx reason=limit "$RD/needs_person" || { cat "$O"; die "$how: no needs_person"; }
        [ ! -e "$M" ] || die "$how: the marker is left"
    done
    echo "marks: put back, no reboot, a person is needed"
}

par="other log damaged heals snapshot crashed own view completed"
set +e
for l in $par; do (NAMEL=$l O=$S/out-$l; leg $l) & done; wait
for l in late marker list marks; do NAMEL=$l O=$S/out-$l; leg $l; done
set -e
for l in $par late marker list marks; do
    cat "$S/leg-$l.out"
    [ "$(cat "$S/leg-$l.rc")" = 0 ] || { FAILED="$FAILED $l"; echo "leg $l: FAILED"; }
done
[ -z "$FAILED" ] || die "legs:$FAILED"
echo "rb-own-files: ok"
