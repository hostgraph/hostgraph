# Rollback of one session per op and variant: each session changes a small
# tree, `hostgraph rollback` undoes it, and the tree fingerprint (type, mode,
# owner, size, sha256, link target, xattrs, flags, mtime of non-directories)
# must be as before. Covers write, O_TRUNC, truncate(2), create, unlink,
# rename (to absent, over an original, over a session file, a session file
# over an original, exchange), mkdir/rmdir, chmod/chown with setuid,
# link/symlink, setxattr/removexattr, chattr, utimes, mknod fifo,
# O_TMPFILE + linkat, sed -i, the dpkg pattern by hand, directory renames
# and rm -r of a tree.
source "$E2E/lib.sh"
setup rb-ops
D=$E/t
base() {
    chattr -R -i -a "$D" 2>/dev/null || true
    rm -rf "$D"
    mkdir -p "$D/sub" "$D/empty"
    printf 'one\n' > "$D/f"
    printf 'two\n' > "$D/g"
    printf 's\n' > "$D/sub/x"
    mkfifo "$D/fifo"
    ln -s f "$D/lnk"
    python3 -c "import os; os.setxattr('$D/f', 'user.a', b'1')"
    touch -h -d '2021-01-02 03:04:05.5' "$D"/* "$D/sub/x"
}
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
}
case_ "printf more >> $D/f"
case_ "printf new > $D/f"
case_ "truncate -s 1 $D/f"
case_ "printf x > $D/new"
case_ "rm $D/f"
case_ "mv $D/f $D/h"
case_ "mv $D/f $D/g"
case_ "printf n > $D/n; mv $D/f $D/n"
case_ "printf t > $D/t; mv $D/t $D/f"
case_ "$H rename-exchange $D/f $D/g"
case_ "$H rename-exchange $D/f $D/sub"
case_ "mkdir $D/d2; rmdir $D/empty"
case_ "chmod 4755 $D/f; chown 1000:1000 $D/g"
case_ "ln $D/f $D/hard; ln -s g $D/s2"
case_ "python3 -c \"import os; os.setxattr('$D/f', 'user.b', b'x'); os.removexattr('$D/f', 'user.a')\""
case_ "chattr +i $D/f; chattr +a $D/g"
case_ "touch -d 2000-01-01 $D/f; touch -h -d 2000-01-01 $D/lnk"
case_ "mkfifo $D/p2; rm $D/fifo"
case_ "$H tmpfile-link $D $D/tl content empty"
case_ "sed -i s/one/uno/ $D/f"
case_ "mkdir $D/pkg.dpkg-new; printf p > $D/pkg.dpkg-new/x; mv $D/pkg.dpkg-new $D/pkg; printf n > $D/f.dpkg-new; mv $D/f.dpkg-new $D/f"
case_ "mv $D/sub $D/sub2; printf y >> $D/sub2/x; mkdir $D/sub2/n"
case_ "rm -r $D/sub $D/empty"
case_ "ln -sfn g $D/lnk"
case_ "rm $D/f; printf again > $D/f"
case_ "chmod 700 $D/sub; mv $D/sub/x $D/x; rm -r $D/sub; mv $D/x $D/sub"
echo "all cases rolled back"
