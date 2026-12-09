# A second rollback changes nothing; rolling back the rollback gives the
# session's end state (a rollback is a transaction, D3); rolling back that
# again gives the original state.
source "$E2E/lib.sh"
setup rb-idempotent
D=$E/t
mkdir -p "$D/d"
printf 'a\n' > "$D/a"
printf 'b\n' > "$D/d/b"
printf 'c\n' > "$D/c"
ln -s a "$D/l"
touch -h -d '2021-01-02 03:04:05' "$D/a" "$D/d/b" "$D/c" "$D/l"
treefp "$D" > "$S/before.fp"
hg -- bash -c "sed -i s/a/A/ $D/a; mv $D/d $D/d2; printf x >> $D/d2/b; rm $D/c; printf n > $D/new; chmod 600 $D/l 2>/dev/null; ln -sfn c $D/l; chattr +i $D/a"
TX=$(basename "$(txdir)")
treefp "$D" > "$S/end.fp"

rb "$TX" > "$S/out" || { cat "$S/out"; die "rollback failed"; }
treefp "$D" | diff "$S/before.fp" - || die "rollback: not the original state"
RB=$(basename "$(txdir)")

rb "$TX" > "$S/out" || { cat "$S/out"; die "second rollback failed"; }
grep -q 'nothing to do: every step is already done' "$S/out" || { cat "$S/out"; die "second rollback did something"; }

echo "--- rolling back the rollback"
rb "$RB" > "$S/out" || { cat "$S/out"; die "rollback of the rollback failed"; }
cat "$S/out"
treefp "$D" | diff "$S/end.fp" - || die "rollback of the rollback: not the session's end state"
RB2=$(basename "$(txdir)")

echo "--- and back again"
rb "$RB2" > "$S/out" || { cat "$S/out"; die "third rollback failed"; }
treefp "$D" | diff "$S/before.fp" - || die "not the original state again"
