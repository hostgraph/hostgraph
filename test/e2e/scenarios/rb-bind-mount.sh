# A bind mount of the same filesystem: the log names a file beneath it by the
# mount of its device, `/` mostly; rollback.sh finds the same one
# (docs/rollback.md -> rollback.sh). The binary and rollback.sh, a bind mount
# with a space in its path, and another filesystem beneath one.
source "$E2E/lib.sh"
setup rb-bind-mount
D=$S/w
mkdir -p "$D"
down() { umount "$D/bind/tmp" "$D/bind" "$D/b d" 2> /dev/null || true; }
CLEANUP_HOOK=down
for w in bin sh; do
    down
    rm -rf "$D"
    mkdir -p "$D/src/tmp" "$D/b d" "$D/bind"
    echo old > "$D/src/conf"
    mount --bind "$D/src" "$D/b d"
    mount --bind "$D/src" "$D/bind"
    mount -t tmpfs none "$D/bind/tmp"
    echo old > "$D/bind/tmp/f"
    hg --risk-zone none -- sh -c "echo new > '$D/b d/conf'; echo new > '$D/bind/tmp/f'; echo x > '$D/b d/made'" > "$S/session.out" 2>&1 || die "session: $(cat "$S/session.out")"
    TX=$(hg_newtx)
    rc=0
    case $w in
    bin) "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/out" 2>&1 || rc=$? ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$? ;;
    esac
    [ $rc = 0 ] && [ "$(cat "$D/src/conf" "$D/bind/tmp/f" | tr '\n' ' ')" = "old old " ] && [ ! -e "$D/src/made" ] || { bad "$w: exit $rc"; cat "$S/out"; }
    echo "-- $w: exit $rc"
done
no_bad
