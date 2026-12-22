# rollback.sh --dry-run of a crashed session with processes left, when
# end_state already holds the session's end E: the dry run judges by it
# what a process left holds open, as the real run does after its stop
# (docs/rollback.md -> The session's end). It once ignored E: "0
# conflicts", where the real run stopped with one.
source "$E2E/lib.sh"
setup rb-dry-end
CLEANUP_HOOK='pkill -f "^sleep 894$" 2> /dev/null'
D=$S/t; mkdir "$D"
echo orig > "$D/a"; echo orig > "$D/b"
"$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo new > $D/b; exec 8>> $D/a; echo new >&8; touch $S/ready; sleep 894" > "$S/trace.out" 2>&1 &
sup=$!
for _ in $(seq 100); do [ -e "$S/ready" ] && break; sleep 0.1; done
[ -e "$S/ready" ] || { cat "$S/trace.out"; die "the session did not get going"; }
sleep 0.5; kill -9 $sup; wait $sup 2> /dev/null || true
TX=$(hg_newtx) ES=$STATE/tx/$TX/end_state
rb "$TX" --script > /dev/null
printf 'v=1\nE|stopped|%s|%s0000000|%s|.\n' "$(date +%s%N)" "$(cut -d' ' -f1 /proc/uptime | tr -d .)" "$(cat /proc/sys/kernel/random/boot_id)" > "$ES"
cp "$ES" "$S/es"
sleep 0.3; echo "admin's" > "$D/a"
rc=0; sh "$STATE/tx/$TX/rollback.sh" --dry-run > "$S/dry" 2>&1 || rc=$?
cat "$S/dry"
[ $rc = 3 ] || die "dry run: exit $rc, want 3"
grep -q "restore .*$D/a .*CONFLICT" "$S/dry" || die "dry run: not the file somebody changed"
! grep -q "$D/b .*CONFLICT" "$S/dry" || die "dry run: the session's own change is a conflict"
cmp "$S/es" "$ES" || die "the dry run wrote end_state"
pgrep -f "^sleep 894$" > /dev/null || die "the dry run stopped the session's process"
rc=0; sh "$STATE/tx/$TX/rollback.sh" > "$S/run" 2>&1 || rc=$?
cat "$S/run"
[ $rc = 3 ] || die "run: exit $rc, want 3"
grep -q "restore .*$D/a .*CONFLICT" "$S/run" || die "run: another conflict"
[ "$(cat "$D/a" "$D/b" | tr '\n' ' ')" = "admin's new " ] || die "run: something was changed"
echo "the dry run and the run judge by the end on record"
