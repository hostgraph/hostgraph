# Hardlinks: an original with two names written in place gets its content
# back under both names (restored in place, same inode). The same file
# replaced by rename (sed -i) is restored as a new file: both names have the
# original content, but they are no longer one inode (Known limits).
source "$E2E/lib.sh"
setup rb-hardlink
D=$E/t
base() {
    rm -rf "$D"
    mkdir -p "$D"
    printf 'orig\n' > "$D/a"
    ln "$D/a" "$D/b"
    touch -d '2021-01-02 03:04:05' "$D/a"
}
base
INO=$(stat -c %i "$D/a")
rbcheck "$D" "printf more >> $D/a"
[ "$(stat -c %i "$D/a")" = "$INO" ] || die "in-place restore changed the inode"
[ "$(stat -c %h "$D/a")" = 2 ] || die "link count changed"
[ "$(cat "$D/b")" = orig ] || die "second name did not get the content back"

base
rbcheck "$D" "sed -i s/orig/new/ $D/a"
[ "$(cat "$D/b")" = orig ] || die "b changed"
echo "after sed -i and rollback: a and b link counts $(stat -c %h "$D/a") $(stat -c %h "$D/b") (known limit: no longer one inode)"
