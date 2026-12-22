# The directory sync of a small file in the rollback's transaction
# directory fails (EIO, by strace's fault injection): the file may be gone
# after a crash, so it was not written. `stepped` (the boot split's mark)
# comes before the first change: nothing is changed, the marker stays, and
# the next run finishes. It once went on, with the mark not durable.
source "$E2E/lib.sh"
setup rb-sync-fail
command -v strace > /dev/null || skip "no strace"
D=$S/t; mkdir "$D"
for f in a b c; do echo orig > "$D/$f"; done
treefp "$D" > "$S/before.fp"
hg -- sh -c "for f in a b c; do echo new > $D/\$f; done" > "$S/trace.out" 2>&1
TX=$(hg_newtx)
rc=0; rb "$TX" --test-crash-at after-wal:0 > "$S/crash" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/crash"; die "not killed at after-wal:0 (exit $rc)"; }
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
[ -e "/var/lib/hostgraph/pending/$RID" ] || die "no marker"
treefp "$D" > "$S/crashed.fp"
rc=0; strace -f -o "$S/strace" -P "$STATE/tx/$RID" -e trace=fsync,renameat,renameat2,rename -e inject=fsync:error=EIO \
    "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/eio" 2>&1 || rc=$?
cat "$S/eio"; cat "$S/strace"
grep -q "INJECTED" "$S/strace" || die "no sync failed"
[ $rc != 0 ] && [ $rc != 4 ] || die "the sync failed: exit $rc"
grep -q "cannot write .*/stepped durably" "$S/eio" || die "not said"
treefp "$D" | diff "$S/crashed.fp" - || die "a file was changed though the mark before it is not durable"
[ -e "/var/lib/hostgraph/pending/$RID" ] || die "the marker is gone"
rc=0; rb "$TX" > "$S/run" 2>&1 || rc=$?
cat "$S/run"
[ $rc = 0 ] || die "the next run: exit $rc"
treefp "$D" | diff "$S/before.fp" - || die "not the original state"
[ ! -e "/var/lib/hostgraph/pending/$RID" ] || die "the marker is left"
echo "a mark that is not durable: nothing changed, then finished"
