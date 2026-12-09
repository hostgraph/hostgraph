# Path classes in rollback: logs, caches and runtime files the session
# changed or created stay as they are (and are listed), a lock file in /etc
# stays, and a pre-session /etc file the session moved into /var/cache is
# moved back (class by its original name).
source "$E2E/lib.sh"
setup rb-classes
L=/var/log/hg-e2e-rb-classes
C=/var/cache/hg-e2e-rb-classes
R=/run/hg-e2e-rb-classes
CLEANUP_HOOK="rm -rf $L $C $R"
rm -rf "$L" "$C" "$R"
mkdir -p "$L" "$C" "$R"
printf 'l0\n' > "$L/app.log"
printf 'c0\n' > "$C/old.bin"
printf 'r0\n' > "$R/pid"
printf 'conf\n' > "$E/conf"
hg -- bash -c "printf l1 >> $L/app.log; printf new > $L/new.log; printf c1 > $C/old.bin
printf n > $C/new.bin; printf 2 > $R/pid; printf x > $E/x.lock; printf y >> $E/conf; mv $E/conf $C/conf"
TX=$(basename "$(txdir)")
# -v: paths left by design are listed only in the full plan.
rc=0; rb "$TX" -v > "$S/out" || rc=$?
cat "$S/out"
[ $rc = 0 ] || die "rollback exit $rc"
[ "$(cat "$L/app.log")" = "$(printf 'l0\nl1')" ] || die "log was restored"
[ -f "$L/new.log" ] || die "new log removed"
[ "$(cat "$C/old.bin")" = c1 ] || die "cache was restored"
[ -f "$C/new.bin" ] || die "new cache file removed"
[ "$(cat "$R/pid")" = 2 ] || die "runtime file restored"
[ -f "$E/x.lock" ] || die "lock file removed"
[ "$(cat "$E/conf")" = conf ] || die "/etc file not moved back and restored"
[ ! -e "$C/conf" ] || die "the moved file is still in the cache dir"
for p in "$L/app.log  (log, never restored)" "$L/new.log  (log, never restored)" "$C/old.bin  (cache, never restored)" \
         "$C/new.bin  (cache, never restored)" "$R/pid  (runtime, never restored)" "$E/x.lock  (runtime, never restored)"; do
    grep -qF "  $p" "$S/out" || die "not listed: $p"
done
