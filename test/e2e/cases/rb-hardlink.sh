# Hard links (rb-hardlink: the binary; rb-script: rollback.sh). The
# sourcing scenario sets D and defines case_ CMD [LINKED]: build the tree
# with base, run CMD in a session, roll it back, compare the tree; LINKED
# names (relative to D) must be one inode again.
#
# a, b and .c are one inode; sub/o and o2 another, in two directories.
# An original put back where the original inode is still under another
# name in the same directory, unchanged, is a hard link of it; otherwise
# (the other name changed too, or only in another directory) a copy: the
# content is right, the names are separate inodes (docs/rollback.md ->
# Limits).
base() {
    rm -rf "$D"
    mkdir -p "$D/sub"
    printf 'orig\n' > "$D/a"
    ln "$D/a" "$D/b"
    ln "$D/a" "$D/.c"
    printf 'other\n' > "$D/sub/o"
    ln "$D/sub/o" "$D/o2"
    touch -d '2021-01-02 03:04:05' "$D/a" "$D/sub/o" "$D/sub" "$D"
}
# Written in place: the inode keeps its names.
case_ "printf more >> $D/a" "a b .c"
# Replaced by rename (sed -i): linked back to b.
case_ "sed -i s/orig/new/ $D/a" "a b .c"
# A name removed, another replaced: both linked back to the third.
case_ "rm $D/b; sed -i s/orig/x/ $D/.c" "a b .c"
# Both names in the log, the inode written through one and the other
# replaced: both get the original back (the inode is not unchanged
# anywhere, so the replaced name is a copy).
case_ "printf more >> $D/a; sed -i s/orig/x/ $D/b" ""
# The other name is in another directory: a copy.
case_ "sed -i s/other/x/ $D/sub/o" ""
