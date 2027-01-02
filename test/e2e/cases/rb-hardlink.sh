# Hard links (rb-hardlink: the binary; rb-script: rollback.sh). The
# sourcing scenario sets D and LINKS_OUT (the rollback's output) and
# defines case_ CMD [LINKED]: build the tree with base, run CMD in a
# session, roll it back, compare the tree; LINKED names (relative to D)
# must be one inode again.
#
# a, b and .c are one inode; sub/o and o2 another, in two directories;
# p1, sub/p2 and sub/p3 a third.
# An original put back where the original inode is still under another
# name in the same directory, unchanged, is a hard link of it; else a
# name an earlier step of the same file put back, in any directory, is
# linked to (every name in the log changed). A name the log never mentions:
# the binary (BY_HANDLE=1) opens the file by its handle, and it is one file again;
# rollback.sh cannot: listed as not proven (docs/rollback.md -> Limits).
base() {
    rm -rf "$D"
    mkdir -p "$D/sub"
    printf 'orig\n' > "$D/a"
    ln "$D/a" "$D/b"
    ln "$D/a" "$D/.c"
    printf 'other\n' > "$D/sub/o"
    ln "$D/sub/o" "$D/o2"
    printf 'p\n' > "$D/p1"
    ln "$D/p1" "$D/sub/p2"
    ln "$D/p1" "$D/sub/p3"
    touch -d '2021-01-02 03:04:05' "$D/a" "$D/sub/o" "$D/p1" "$D/sub" "$D"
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
# The other name, o2, is in another directory and not in the log.
if [ -n "${BY_HANDLE:-}" ]; then
    case_ "sed -i s/other/x/ $D/sub/o" "sub/o o2"
    ! grep -q "^names of one file before the session" "$LINKS_OUT" || { cat "$LINKS_OUT"; die "one file again, yet listed"; }
else
    # A copy; the report lists it as not proven.
    case_ "sed -i s/other/x/ $D/sub/o" ""
    grep -qxF "  $D/sub/o: 2 names before the session, 1 now; 1 name the log never mentions: not linked, not proven" "$LINKS_OUT" ||
        { cat "$LINKS_OUT"; die "the name the log never mentions is not listed"; }
fi
# Every name replaced: the first put back, the others linked to it.
case_ "sed -i s/orig/x/ $D/a $D/b $D/.c" "a b .c"
! grep -q "^names of one file before the session" "$LINKS_OUT" || { cat "$LINKS_OUT"; die "every name linked, yet listed"; }
# Both names replaced, in two directories: linked across them.
case_ "sed -i s/other/x/ $D/sub/o $D/o2" "sub/o o2"
# Two names replaced in two directories, the third unchanged beside the
# second: both linked to the original inode (the directories of every
# name in the plan are searched), not one to a new copy.
case_ "sed -i s/p/x/ $D/p1 $D/sub/p2" "p1 sub/p2 sub/p3"
! grep -q "^names of one file before the session" "$LINKS_OUT" || { cat "$LINKS_OUT"; die "linked to the original, yet listed"; }
