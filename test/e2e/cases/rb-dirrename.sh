# Rollback cases across directory renames (rb-dirrename, rb-script). The
# sourcing scenario sets D and defines case_ CMD (see cases/rb-ops.sh).
base() {
    rm -rf "$D"
    mkdir -p "$D/d/deep"
    printf 'f\n' > "$D/d/f"
    printf 'k\n' > "$D/d/deep/k"
    printf 'o\n' > "$D/o"
    touch -d '2021-01-02 03:04:05' "$D/d/f" "$D/d/deep/k" "$D/o"
}
case_ "mv $D/d $D/d2; printf x >> $D/d2/f; mkdir $D/d2/n; mv $D/d2 $D/d3; printf y >> $D/d3/deep/k"
case_ "mkdir $D/n; mv $D/d $D/n/d; mv $D/n $D/m; printf z >> $D/m/d/f"
case_ "mv $D/d $D/e; mv $D/e $D/d; printf w >> $D/d/f; mv $D/d $D/e"
case_ "mv $D/d/deep $D/deep; rm -r $D/d; mv $D/deep $D/d; mv $D/o $D/d/o"
case_ "mv $D/d $D/x; mkdir $D/d; mv $D/x/f $D/d/f; mv $D/x/deep $D/d/deep; rmdir $D/x"
# Directories the session created and renamed: they stay at their name at
# the end unless an original needs one of their names.
case_ "mkdir $D/d/n.new; printf a > $D/d/n.new/a; mv $D/d/n.new $D/d/n; mv $D/d $D/d2"
case_ "mv $D/d $D/d2; mkdir $D/d2/n.new; printf a > $D/d2/n.new/a; mv $D/d2/n.new $D/d2/n"
case_ "mv $D/d $D/d.old; mkdir $D/d.new; mv $D/d.new $D/d; mv $D/d.old/f $D/d/f"
