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
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
}
source "$E2E/cases/rb-ops.sh"
echo "all cases rolled back"
