# Rollback restores full metadata: POSIX ACLs, file capabilities (dropped by
# the kernel on write), trusted.* and user.* xattrs, immutable and
# append-only flags (set and cleared in the session), setuid binaries after
# chown (which clears setuid), and mtimes.
source "$E2E/lib.sh"
setup rb-metadata
D=$E/t
ACL=02000000
ACL=${ACL}01000600ffffffff02000400e803000004000400ffffffff
ACL=${ACL}10000400ffffffff20000400ffffffff
CAP=0100000200040000000000000000000000000000
base() {
    chattr -R -i -a "$D" 2>/dev/null || true
    rm -rf "$D"
    mkdir -p "$D"
    printf 'bin\n' > "$D/f"
    "$H" setxattr-hex "$D/f" system.posix_acl_access "$ACL"
    "$H" setxattr-hex "$D/f" security.capability "$CAP"
    "$H" setxattr-hex "$D/f" trusted.hgtest 01ff
    "$H" setxattr-hex "$D/f" user.hgtest 6869
    printf 'suid\n' > "$D/s"
    chmod 4755 "$D/s"
    printf 'log\n' > "$D/app"
    chattr +a "$D/app"
    printf 'imm\n' > "$D/imm"
    chattr +i "$D/imm"
    touch -d '2021-01-02 03:04:05' "$D/f" "$D/s"
}
case_() {
    base
    echo "--- $1"
    rbcheck "$D" "$1"
}
case_ "printf more >> $D/f"
case_ "chown 1000:1000 $D/s"
case_ "printf x >> $D/app; chattr -a $D/app; printf y > $D/app; chattr +i $D/app"
case_ "chattr -i $D/imm; printf changed > $D/imm"
case_ "python3 -c \"import os; os.removexattr('$D/f', 'system.posix_acl_access'); os.setxattr('$D/f', 'trusted.hgtest', b'z')\""
case_ "touch -d 1999-01-01 $D/f $D/s"
