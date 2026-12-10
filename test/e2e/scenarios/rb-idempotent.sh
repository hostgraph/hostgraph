# A second rollback changes nothing; rolling back the rollback gives the
# session's end state (a rollback is a transaction, D3); rolling back that
# again gives the original state. A session directory moved back and then
# removed is done on a second run.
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

echo "--- a session directory moved back on its way out (dpkg's .dpkg-new)"
# The plan moves pkg back to pkg.dpkg-new, then removes it; a second run
# finds neither name: the move is done, not a conflict.
D=$E/t2
mkdir -p "$D"
hg -- bash -c "mkdir $D/pkg.dpkg-new; printf p > $D/pkg.dpkg-new/x; mv $D/pkg.dpkg-new $D/pkg"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/out" || { cat "$S/out"; die "rollback failed"; }
rb "$TX" > "$S/out" || { cat "$S/out"; die "second rollback failed"; }
grep -q 'nothing to do: every step is already done' "$S/out" || { cat "$S/out"; die "second rollback did something"; }

echo "--- a file moved back in two hops (its directory removed and recreated)"
D=$E/t3
mkdir -p "$D/sub"
printf 'x\n' > "$D/sub/x"
hg -- bash -c "chmod 700 $D/sub; mv $D/sub/x $D/x; rm -r $D/sub; mv $D/x $D/sub"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/out" || { cat "$S/out"; die "rollback failed"; }
rb "$TX" > "$S/out" || { cat "$S/out"; die "second rollback failed"; }
grep -q 'nothing to do: every step is already done' "$S/out" || { cat "$S/out"; die "second rollback did something"; }

echo "--- a directory recreated at an intermediate name, then moved back"
# mv d x; mkdir d; ...; rmdir x: the plan recreates the original d as x,
# moves the entries into it, removes the new d and moves x back to d. A
# second run finds the copy at d (a new inode), not at x: done, not a
# conflict; and the session's own d (same mode) is not taken for it.
D=$E/t4
mkdir -p "$D/d/deep"
printf 'f\n' > "$D/d/f"
printf 'g\n' > "$D/d/deep/g"
treefp "$D" > "$S/before4.fp"
hg -- bash -c "cd $D && mv d x && mkdir d && mv x/f d/f && mv x/deep d/deep && rmdir x"
TX=$(basename "$(txdir)")
rb "$TX" > "$S/out" || { cat "$S/out"; die "rollback failed"; }
treefp "$D" | diff "$S/before4.fp" - || die "rollback: not the original state"
rb "$TX" > "$S/out" || { cat "$S/out"; die "second rollback failed"; }
grep -q 'nothing to do: every step is already done' "$S/out" || { cat "$S/out"; die "second rollback did something"; }
