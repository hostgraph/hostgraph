# Rollback across directory renames: changes beneath renamed directories, a
# directory moved into a new directory that is then renamed, a directory
# renamed back and forth, and a rename into a directory that is then
# removed by name of its parent.
source "$E2E/lib.sh"
setup rb-dirrename
D=$E/t
base() {
    rm -rf "$D"
    mkdir -p "$D/d/deep"
    printf 'f\n' > "$D/d/f"
    printf 'k\n' > "$D/d/deep/k"
    printf 'o\n' > "$D/o"
    touch -d '2021-01-02 03:04:05' "$D/d/f" "$D/d/deep/k" "$D/o"
}
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
}
case_ "mv $D/d $D/d2; printf x >> $D/d2/f; mkdir $D/d2/n; mv $D/d2 $D/d3; printf y >> $D/d3/deep/k"
case_ "mkdir $D/n; mv $D/d $D/n/d; mv $D/n $D/m; printf z >> $D/m/d/f"
case_ "mv $D/d $D/e; mv $D/e $D/d; printf w >> $D/d/f; mv $D/d $D/e"
case_ "mv $D/d/deep $D/deep; rm -r $D/d; mv $D/deep $D/d; mv $D/o $D/d/o"
case_ "mv $D/d $D/x; mkdir $D/d; mv $D/x/f $D/d/f; mv $D/x/deep $D/d/deep; rmdir $D/x"
