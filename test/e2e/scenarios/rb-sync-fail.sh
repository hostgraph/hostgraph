# The directory sync of a small file in the rollback's transaction
# directory fails (EIO, by strace's fault injection): the file may be gone
# after a crash, so it was not written. `stepped` (the boot split's mark)
# comes before the first change: nothing is changed, the marker stays, and
# the next run finishes, by the binary and by rollback.sh. Both once went
# on, with the mark not durable; rollback.sh did not sync it at all.
source "$E2E/lib.sh"
setup rb-sync-fail
command -v strace > /dev/null || skip "no strace"
for BY in bin sh; do
    D=$S/t-$BY; STATE=$S/state/$BY; export STATE; mkdir "$D"
    for f in a b c; do echo orig > "$D/$f"; done
    treefp "$D" > "$S/before.fp"
    hg -- sh -c "for f in a b c; do echo new > $D/\$f; done" > "$S/trace.out" 2>&1
    TX=$(hg_newtx)
    rc=0; rb "$TX" --test-crash-at after-wal:0 > "$S/crash" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/crash"; die "$BY: not killed at after-wal:0 (exit $rc)"; }
    RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
    M=/var/lib/hostgraph/pending/$RID
    [ -e "$M" ] || die "$BY: no marker"
    rm -f "$STATE/tx/$RID/stepped"
    treefp "$D" > "$S/crashed.fp"
    if [ $BY = bin ]; then set -- "$HG_BIN" rollback --state-dir "$STATE" "$TX"; else set -- sh "$STATE/tx/$RID/rollback.sh" --pending "$M"; fi
    # uutils' sync takes syncfs, GNU's fsync.
    rc=0; strace -f -o "$S/strace" -P "$STATE/tx/$RID" -e trace=fsync,syncfs,renameat,renameat2,rename \
        -e inject=fsync,syncfs:error=EIO "$@" > "$S/eio" 2>&1 || rc=$?
    sed "s/^/$BY: /" "$S/eio"; cat "$S/strace"
    grep -q "INJECTED" "$S/strace" || die "$BY: no sync failed"
    [ $rc != 0 ] && [ $rc != 4 ] || die "$BY: the sync failed: exit $rc"
    grep -q "cannot write .*/stepped durably" "$S/eio" || die "$BY: not said"
    treefp "$D" | diff "$S/crashed.fp" - || die "$BY: a file was changed though the mark before it is not durable"
    [ -e "$M" ] || die "$BY: the marker is gone"
    rc=0; "$@" > "$S/run" 2>&1 || rc=$?
    sed "s/^/$BY: /" "$S/run"
    [ $rc = 0 ] || die "$BY: the next run: exit $rc"
    treefp "$D" | diff "$S/before.fp" - || die "$BY: not the original state"
    [ ! -e "$M" ] || die "$BY: the marker is left"
done
echo "a mark that is not durable: nothing changed, then finished"
