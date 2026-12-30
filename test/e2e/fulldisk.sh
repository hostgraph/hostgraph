# Helpers of rb-full-disk and rb-full-disk-writer: small loop filesystems, the
# state directory on them, a session, its rollback three ways. After `setup`.
M=$S/m; mkdir -p "$M" "$E"
bad() { echo "BAD: $*"; touch "$S/bad"; }
WPID=
down() {
    if [ -n "$WPID" ]; then kill "$WPID" 2> /dev/null || true; wait "$WPID" 2> /dev/null || true; WPID=; fi
    ! mountpoint -q "$M" || umount "$M"
    # A rollback that stopped on purpose or by a fault: its state dir goes.
    local f
    for f in /var/lib/hostgraph/pending/*; do
        [ -f "$f" ] && grep -qxF "state_dir=$M/st" "$f" && rm -f "$f"
    done
    return 0
}
CLEANUP_HOOK=down
up() { # FSTYPE MIB [mount options]
    down
    rm -f "$S/img"; truncate -s "$2M" "$S/img"
    case $1 in
    ext4) mkfs.ext4 -q -F -m ${ROOTS:-0} "$S/img" ;;
    *) mkfs.$1 -q -f "$S/img" > /dev/null ;;
    esac
    mount -o "loop${3:+,$3}" "$S/img" "$M"
    R=$M; [ "${3:-}" != prjquota ] || R=$M/q
    STATE=$R/st
    mkdir -p "$R" "$STATE"
    rm -rf "$E"; mkdir -p "$E/many"
    for n in 1 2 3; do echo "orig $n" > "$E/f$n"; done
    [ "${3:-}" = prjquota ] || echo "orig x" > "$R/x"
}
# (The state directory's own filesystem has x; what fills it is not listed.)
state() { (cd / && find "$E" "$R" -path "$STATE" -prune -o -type f ! -name 'fill*' ! -name other -exec sha256sum {} +) | LC_ALL=C sort -k 2; }
fill() {
    dd if=/dev/zero of="$R/fill1" bs=64k 2> /dev/null || true; sync -f "$M"
    dd if=/dev/zero of="$R/fill2" bs=1k 2> /dev/null || true; sync -f "$M"
}
CH="for n in 1 2 3; do echo changed > $E/f\$n; done; echo made > $E/made; rm $E/f3"
many() { echo "i=0; while [ \$i -lt $1 ]; do echo n > $E/many/\$i || exit 9; i=\$((i + 1)); done"; }
session() { # CASE SCRIPT
    state > "$S/before"
    rc=0; hg -- sh -c "$2" > "$S/session.out" 2>&1 || rc=$?
    TX=$(hg_newtx); [ -n "$TX" ] || { cat "$S/session.out"; die "$1: no session"; }
}
roll() { # HOW [ARGS]
    rc=0
    case $1 in
    hand) rb "$TX" ${2:-} ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
back() { # CASE
    [ $rc = 0 ] || { bad "$1: exit $rc, want 0"; grep -v ' \[done\]' "$S/out" | tail -n 5 | cut -c1-300; }
    state | diff "$S/before" - > "$S/d" || { bad "$1: not as before"; head -n 5 "$S/d"; }
}
in_log() { # CASE N: the log has the creation of N files, and the session's end
    local n; n=$(grep -c "\"op\":\"create\".*\"path\":\"$E/many/" "$STATE/tx/$TX/events.jsonl") || true
    [ "$n" = "$2" ] || bad "$1: $n of $2 files in the log"
    grep -q '"status":"finished"' "$STATE/tx/$TX/meta.json" || bad "$1: the session's end is not recorded"
}
