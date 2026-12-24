# The session's `end_state` cannot be read (ELOOP: a link to itself) or is
# malformed (a line this version does not know): docs/rollback.md ->
# Hostgraph's own files that cannot be read. Unattended the rollback goes on
# after the bounded retry, or a host locked out stays so for as long as the
# file is bad: access objects are forced whatever it says. Nothing is
# judged anew, nothing written to the file. By hand: refused.
#   Two cases, each with `rollback --unattended` and with `recover --late`:
#   finals     a session with `final` events that left nothing running: the
#              file can only hold directory times. By the finals: what
#              somebody changed later is a conflict, the rest goes back;
#              directory times kept, said
#   unknown    a crashed session: what it left is not known. An object
#              that is not its original is a conflict: the access file (a
#              stands for sshd_config) forced, b skipped, the file named,
#              exit 4
#   left       `final` events, but processes were left running: as unknown
#   early      the early boot part leaves it to the late one; that one puts
#              the file back and wants its reboot; the next boot ends it
#   resumed    such a rollback, killed after its first change, goes on when
#              the file can be read again: by the same rule, not refused
#   byhand     such a rollback, killed after its first change, continued by
#              a person with the file still bad: it stays unattended (as
#              any resume of one), so it goes on as well
#   byhand_skip, byhand_force  the same, the person naming a mode: the
#              choice is the rollback's, not the run's
#   goodbad    judged by the file and killed after its first change; the
#              file bad, killed again; the file good: by the file, whole
#   filebad    judged by the file and killed after its first change, the
#              file bad now: by hand with a mode refused (this run changed
#              nothing); without one it is unattended and goes on
#   started    the same, started by a person: refused with and without a
#              mode, the next boot goes on
#   marked     without the file, stopped after its `stepped` mark and before
#              its first action was durable: later runs still go without it
#   stopped    a person's rollback, started without a mode: the next boot stops at the
#              conflict (a person is needed); no later boot is promised then
#   hand       refused, both ways, also the dry run; nothing changed
# timeout: 900
source "$E2E/lib.sh"
setup rb-end-unread
PENDING=/var/lib/hostgraph/pending
CLEANUP_HOOK='pkill -f "^sleep 7433$"; grep -l "^state_dir=$S/" $PENDING/* 2> /dev/null | xargs -r rm -f; for t in "$S"/*/tx/20*; do rmdir "/sys/fs/cgroup/hostgraph/${t##*/}" 2> /dev/null; done'
FAILED=
unread() { [ ! -e "$1" ] || mv "$1" "$1.aside"; ln -s "${1##*/}" "$1"; ! cat "$1" > /dev/null 2>&1 || die "$1 can still be read"; }
readable() { rm -f "$1"; [ ! -e "$1.aside" ] || mv "$1.aside" "$1"; }
malformed() { [ -s "$1" ] || echo v=1 > "$1"; echo 'Q|what is this|.' >> "$1"; }
session() { # CMD: sets TX, TD, ES
    hg --risk-zone none -- sh -c "$1" > "$S/$L.trace" 2>&1 || { cat "$S/$L.trace"; die "session failed"; }
    TX=$(hg_newtx); TD=$STATE/tx/$TX; ES=$TD/end_state
}
crashed() { # CMD: the same, its supervisor killed after the writes
    "$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- sh -c "$1; sleep 1 && sleep 3" > /dev/null 2>&1 &
    local sup=$! n=0
    until grep -q '"argv":\["sleep","3"' "$STATE"/tx/*/events.jsonl 2> /dev/null; do n=$((n + 1)); [ $n -lt 100 ] || die "no session"; sleep 0.1; done
    kill -9 $sup; wait $sup 2> /dev/null || true; sleep 4
    TX=$(hg_newtx); TD=$STATE/tx/$TX; ES=$TD/end_state
}
run() { # WANT CMD...: output in $O, exit code checked
    local want=$1 rc=0; shift
    "$@" > "$O" 2>&1 || rc=$?
    [ $rc = "$want" ] || { cat "$O"; die "$* : exit $rc, want $want"; }
}
said() { grep -q -- "$1" "$O" || { cat "$O"; die "not said: $1"; }; }
is() { [ "$(cat "$D/$1" 2> /dev/null)" = "$2" ] || { cat "$O"; die "$1 is '$(cat "$D/$1" 2> /dev/null)', want '$2'"; }; }
SSHD="--test-ssh-units hgt-endu-none.socket,hgt-endu-none.service --test-sshd-config"
# interrupted: its unattended rollback killed before it acts.
interrupted() {
    run 137 rb "$TX" --unattended boot $SSHD "$D/a" --test-crash-at before-units
    M=$(grep -lx "rolls_back=$TX" $PENDING/* 2> /dev/null | head -n 1); RID=${M##*/}
    [ -n "$RID" ] || die "no pending marker"
}
untouched() { # the bad file is as it was
    if [ -h "$ES" ]; then [ ! -e "$ES.aside" ] || [ "$(sha256sum < "$ES.aside")" = "$SUM" ]; else [ "$(sha256sum < "$ES")" = "$SUM" ]; fi || die "end_state was written to"
}
bad() { # unread|malformed
    "$1" "$ES"
    if [ -h "$ES" ]; then SUM=$([ ! -e "$ES.aside" ] || sha256sum < "$ES.aside"); else SUM=$(sha256sum < "$ES"); fi
}
# go cmd|late: the unattended rollback.
go() {
    case $1 in
    cmd) run 4 rb "$TX" --unattended expired $SSHD "$D/a" ;;
    late)
        rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
        [ $rc = 0 ] || [ $rc = 4 ] || { cat "$O"; die "recover --late: exit $rc"; }
        [ ! -e "$M" ] || { cat "$O"; die "the marker is left"; }
        [ ! -e "$STATE/tx/$RID/needs_person" ] || { cat "$O"; die "needs_person"; } ;;
    esac
    said "$ES cannot be read"
    untouched
}
files() { mkdir -p "$D/n"; for f in a b c; do echo ${f}1 > "$D/$f"; done; touch -d '2020-01-01 00:00:00' "$D"; }

finals() { # cmd|late unread|malformed
    files
    session "echo a2 > $D/a; echo b2 > $D/b; echo c2 > $D/c; echo n > $D/new"
    echo b3 > "$D/b"
    [ "$1" = cmd ] || interrupted
    bad "$2"
    go "$1"
    is a a1; is b b3; is c c1; [ ! -e "$D/new" ] || die "new is still there"
    said "$D/b .*changed after the session"
    [ "$(stat -c %Y "$D")" != "$(date -d '2020-01-01 00:00:00' +%s)" ] || die "the directory's times went back"
    said "$D .*its times are kept"
}
unknown() { # cmd|late unread|malformed crashed|left
    files
    if [ "$3" = crashed ]; then crashed "echo a2 > $D/a; echo b2 > $D/b"
    else
        "$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- sh -c "echo a2 > $D/a; echo b2 > $D/b; sleep 7433 &" > "$S/$L.trace" 2>&1 &
        n=0; until grep -q '"op":"left"' "$STATE"/tx/*/events.jsonl 2> /dev/null; do n=$((n + 1)); [ $n -lt 100 ] || die "nothing left"; sleep 0.1; done
        TX=$(hg_newtx); TD=$STATE/tx/$TX; ES=$TD/end_state
    fi
    [ "$1" = cmd ] || interrupted
    bad "$2"
    go "$1"
    is a a1; is b b2
    said "$D/a .*forced"
    said "$D/b .*what the session left is not known"
}
leg_finals_cmd() { finals cmd unread; }
leg_finals_late() { finals late malformed; }
leg_unknown_cmd() { unknown cmd malformed crashed; }
leg_unknown_late() { unknown late unread crashed; }
leg_left() { unknown cmd unread left; }
leg_early() {
    files; session "echo a2 > $D/a"
    sed -i "s/$(cat /proc/sys/kernel/random/boot_id)/00000000-0000-4000-8000-0000000000ab/" "$TD/meta.json"
    interrupted; bad unread
    rc=0; "$HG_BIN" recover --boot --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
    said "$ES cannot be read.*left to hostgraph-recover-late.service"
    is a a2; untouched; [ -e "$M" ] || die "the marker is gone"
    rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
    is a a1; [ -e "$M" ] || { cat "$O"; die "the boot changed a file, but the marker is gone"; }
    said "test: the reboot is not requested"
    # The next boot (rb-bootsplit's next_boot), the file still bad.
    for f in early files_done stepped rebooted; do
        [ ! -e "$STATE/tx/$RID/$f" ] || sed -i "s/$(cat /proc/sys/kernel/random/boot_id)/00000000-0000-4000-8000-0000000000ac/g" "$STATE/tx/$RID/$f"
    done
    "$HG_BIN" recover --boot --test-crash-at no-reboot > "$O" 2>&1 || true
    "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || true
    is a a1; untouched; [ ! -e "$M" ] || { cat "$O"; die "the marker is left after a clean boot"; }
    [ ! -e "$STATE/tx/$RID/needs_person" ] || { cat "$O"; die "needs_person"; }
}
leg_resumed() {
    files; crashed "echo b2 > $D/b; echo a2 > $D/a"
    bad unread
    # a was written last: the plan's first step.
    run 137 rb "$TX" --unattended boot $SSHD "$D/a" --test-crash-at before-rb-done:0
    is a a1; is b b2
    M=$(grep -lx "rolls_back=$TX" $PENDING/* | head -n 1); RID=${M##*/}
    readable "$ES"
    rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
    ! grep -q "has no record of the session's end state" "$O" || { cat "$O"; die "refused"; }
    is a a1; is b b2; [ ! -e "$M" ] || { cat "$O"; die "the marker is left"; }
    said "$D/b .*what the session left is not known"
}
leg_byhand() {
    files; crashed "echo b2 > $D/b; echo a2 > $D/a"
    bad unread
    run 137 rb "$TX" --unattended boot $SSHD "$D/a" --test-crash-at before-rb-done:0
    is a a1; is b b2
    M=$(grep -lx "rolls_back=$TX" $PENDING/* | head -n 1)
    run 4 rb "$TX"
    is a a1; is b b2; untouched; [ ! -e "$M" ] || { cat "$O"; die "the marker is left"; }
    said "$D/b .*what the session left is not known"
}
leg_byhand_skip() { byhand_mode --skip-conflicts b2; }
leg_byhand_force() { byhand_mode --force b1; }
byhand_mode() { # MODE B: b afterwards
    files; crashed "echo b2 > $D/b; echo a2 > $D/a"
    bad unread
    run 137 rb "$TX" --unattended boot $SSHD "$D/a" --test-crash-at before-rb-done:0
    is a a1; is b b2
    M=$(grep -lx "rolls_back=$TX" $PENDING/* | head -n 1)
    run 4 rb "$TX" $1
    is a a1; is b $2; untouched; [ ! -e "$M" ] || { cat "$O"; die "the marker is left"; }
}
# firstchange ARGS: by the good file, killed when a is back and b is not.
firstchange() {
    files; crashed "echo b2 > $D/b; echo a2 > $D/a"
    run 137 rb "$TX" "$@" --test-crash-at after-rename:0
    is a a1; is b b2
    M=$(grep -lx "rolls_back=$TX" $PENDING/* | head -n 1); RID=${M##*/}
    grep -q '^O|' "$ES" || die "not judged by the file"
}
unread_recorded() { grep -q '"unread"' "$STATE/tx/$RID/meta.json"; }
leg_goodbad() {
    firstchange --unattended boot $SSHD "$D/a"
    bad unread
    run 137 rb "$TX" --unattended boot --test-crash-at before-units
    said "end_state cannot be read"; is b b2
    ! unread_recorded || die "a run that could not read the file wrote so into the rollback's record"
    readable "$ES"
    run 0 rb "$TX" --unattended boot
    is a a1; is b b1; [ ! -e "$M" ] || die "the marker is left"
}
leg_marked() {
    files; crashed "echo b2 > $D/b; echo a2 > $D/a"; bad unread
    run 137 rb "$TX" --unattended boot $SSHD "$D/a" --test-crash-at before-units; is a a2; is b b2
    M=$(grep -lx "rolls_back=$TX" $PENDING/* | head -n 1); RID=${M##*/}
    unread_recorded || die "without the file, and not recorded"
    # Stopped between the mark and its first durable action (no failpoint is there).
    printf 'v=1\nboot=%s\nby=hostgraph\nat=%s\n' "$(cat /proc/sys/kernel/random/boot_id)" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" > "$STATE/tx/$RID/stepped"
    run 137 rb "$TX" --unattended boot --test-crash-at before-rb-done:0; is a a1; is b b2
    unread_recorded || die "the record that the rollback goes without the file is lost"
    readable "$ES"
    run 4 rb "$TX" --unattended boot
    is a a1; is b b2; [ ! -e "$M" ] || die "the marker is left"
}
leg_filebad() {
    local mode
    firstchange --unattended boot $SSHD "$D/a"
    bad unread
    for mode in --skip-conflicts --force; do
        run 1 rb "$TX" $mode
        said "this run changed nothing"; said "hostgraph rollback .* without a mode"
        is a a1; is b b2; untouched; [ -e "$M" ] || die "$mode: the marker is gone"
        ! unread_recorded || die "$mode: written into the rollback's record"
    done
    run 4 rb "$TX"
    is a a1; is b b2; untouched; [ ! -e "$M" ] || die "the marker is left"
    said "$D/b .*what the session left is not known"
}
leg_started() {
    local mode
    firstchange --skip-conflicts
    bad unread
    for mode in "" --force; do
        run 1 rb "$TX" $mode
        said "this run changed nothing"; said "the next boot goes on"
        is a a1; is b b2; untouched; [ -e "$M" ] || die "the marker is gone"
    done
    rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
    [ $rc = 0 ] || [ $rc = 4 ] || { cat "$O"; die "recover --late: exit $rc"; }
    is a a1; is b b2; untouched; [ ! -e "$M" ] || { cat "$O"; die "the marker is left"; }
}
leg_stopped() {
    firstchange
    bad unread
    rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$O" 2>&1 || rc=$?
    [ -e "$STATE/tx/$RID/needs_person" ] && [ ! -e "$M" ] || { cat "$O"; die "recover --late: exit $rc, and not left to a person"; }
    run 1 rb "$TX" --skip-conflicts
    said "this run changed nothing"; ! grep -q "next boot" "$O" || { cat "$O"; die "promises a boot that does nothing"; }
    is a a1; is b b2; untouched
    readable "$ES"
    run 0 rb "$TX"
    is a a1; is b b1
}
leg_hand() {
    local how
    for how in unread malformed; do
        files; session "echo a2 > $D/a"
        bad $how
        run 1 rb "$TX"; said "end_state cannot be read.*this run changed nothing"; is a a2
        run 1 rb "$TX" --dry-run; is a a2
        untouched
    done
}

leg() {
    (trap - EXIT; set -e; L=$1 D=$E/$1 STATE=$S/$1 O=$S/out-$1; export STATE; mkdir -p "$D" "$STATE"; "leg_$1") > "$S/leg-$1.out" 2>&1
    echo $? > "$S/leg-$1.rc"
}
par="finals_cmd unknown_cmd left hand byhand_skip byhand_force goodbad filebad marked"
seq="finals_late unknown_late early resumed byhand started stopped" # they use the host's pending/ as a whole
set +e
for l in $par; do leg $l & done
wait
for l in $seq; do leg $l; done
set -e
for l in $par $seq; do
    cat "$S/leg-$l.out"
    if [ "$(cat "$S/leg-$l.rc")" = 0 ]; then echo "leg $l: ok"; else FAILED="$FAILED $l"; echo "leg $l: FAILED"; fi
done
[ -z "$FAILED" ] || die "legs:$FAILED"
echo "rb-end-unread: ok"
