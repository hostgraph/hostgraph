# A crashed session rolled back by hand (docs/rollback.md -> The session's
# end): only when the boot before this one was the session's is this boot's
# start its end; else, also without an answer from the journal, the session's
# last event is, so that what somebody changed in the boots between is a
# conflict. A later boot is simulated (laterboot.py), with its journal.
#   next      the ordinary next boot: exit 0, no conflict
#   between   an edit in the boot after the crash, rolled back a boot later:
#             exit 3, the dry run too; the edit stays; --force takes it
#   silent    the same, and the journal gives no answer
# (What the session wrote right before its last event is a conflict too: the
# pauses in the session.) By the binary and by rollback.sh. Unattended (the binary) as before: the
# rollback runs in the next boot, and does not ask the journal.
source "$E2E/lib.sh"
setup rb-boots-between
python3 "$E2E/laterboot.py" 1 - true || skip "no time namespaces in this kernel"
echo 11111111-2222-3333-4444-555555555555 > "$S/boot_id"
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
later() { python3 "$E2E/laterboot.py" $(($(cut -d. -f1 /proc/uptime) - 1)) "$S/boot_id" "$@"; }
CLEANUP_HOOK='pkill -f "^sleep 889$"'
for by in bin sh unattended; do for c in next between silent; do
    W=$c-$by D=$S/$c-$by STATE=$S/state/$c-$by; export STATE
    mkdir -p "$D"; echo "orig a" > "$D/a"; echo "orig b" > "$D/b"
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo s > $D/a; echo s > $D/b; sleep 0.3; touch $D/ready; sleep 0.3; exec sleep 889" > "$S/trace.out" 2>&1 &
    SUP=$!
    for _ in $(seq 100); do [ -e "$D/ready" ] && break; sleep 0.1; done
    sleep 0.7; kill -9 $SUP; wait $SUP 2> /dev/null || true
    pkill -f "^sleep 889$" || true
    TX=$(hg_newtx); [ $by != sh ] || rb "$TX" --script > /dev/null
    unset LATERBOOT_PREV
    case $c in
    between) export LATERBOOT_PREV=99999999-2222-3333-4444-555555555555 ;;
    silent) export LATERBOOT_PREV= ;;
    esac
    [ $c = next ] || echo "somebody's" > "$D/a"
    sleep 2.2 # that boot starts after all of it
    run() { # ARGS: the rollback in the later boot
        rc=0
        case $by in
        bin) later "$HG_BIN" rollback --state-dir "$STATE" "$TX" "$@" ;;
        unattended) later "$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended boot "$@" ;;
        sh) later sh "$STATE/tx/$TX/rollback.sh" "$@" ;;
        esac > "$S/out" 2>&1 || rc=$?
        sed "s/^/$W $*: /" "$S/out"
    }
    if [ $c = next ] || [ $by = unattended ]; then
        run
        [ $rc = 0 ] && [ "$(cat "$D/a" "$D/b" | paste -sd,)" = "orig a,orig b" ] || bad "$W: exit $rc, want 0 and all back"
        continue
    fi
    run --dry-run; [ $rc = 3 ] || bad "$W: dry run exit $rc, want 3"
    run
    [ $rc = 3 ] && [ "$(cat "$D/a")" = "somebody's" ] || bad "$W: exit $rc, want 3 and the edit kept"
    grep -q "$D/a .*CONFLICT" "$S/out" || bad "$W: the edited file is not named"
    ! grep -q "$D/b .*CONFLICT" "$S/out" || bad "$W: a file nobody edited is a conflict"
    run --force
    [ $rc = 0 ] && [ "$(cat "$D/a" "$D/b" | paste -sd,)" = "orig a,orig b" ] || bad "$W: --force: exit $rc, or not back"
done; done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong"
echo "rb-boots-between ok"
