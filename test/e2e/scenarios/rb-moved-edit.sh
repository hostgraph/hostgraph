# Somebody edits, after the session, a file that lies beneath a directory the
# session renamed: the edit stays (docs/events.md -> End state: a `final` event at
# every name at the session's end; without one a rollback takes the file for
# unchanged and overwrites it). By hand and rollback.sh: exit 3; unattended: exit 4.
# The same sessions without the edit: exit 0, every name, content, mode, link count
# and mtime (directories too) as before the session.
# timeout: 600
source "$E2E/lib.sh"
setup rb-moved-edit
W=$S/w O=$S/o
export O H=$HG_HELPER
CLEANUP_HOOK=o_down
o_down() { ! mountpoint -q "$S/o" || umount "$S/o"; }
mkdir -p "$O"; truncate -s 32M "$S/img"; mkfs.ext4 -q -F "$S/img"; mount -o loop "$S/img" "$O"
all() { (cd "$W"; find . -printf '%p %y %m %U %G %n %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2; ls "$O"); }
new() { # SCRIPT
    local f
    rm -rf "$W" "$O"/d*; mkdir -p "$W/d/sub" "$W/e"
    for f in s d/f d/sub/g e/f; do echo "orig $f" > "$W/$f"; done
    find "$W" -depth -exec touch -h -d '2024-05-06 07:08:09.123456789' {} +
    all > "$S/before"
    (cd "$W"; hg --risk-zone none -- sh -c "$1") > "$S/session" 2>&1 || { cat "$S/session"; die "$1: the session failed"; }
    TX=$(hg_newtx)
}
roll() {
    rc=0
    case $how in
    hand) rb "$TX" ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
while IFS='|' read -r c f; do
    for how in hand unattended sh; do
        want=3; [ $how != unattended ] || want=4
        new "$c"
        p=$W/$f; case $f in '$O/'*) p=$O/${f#??/} ;; esac
        [ -e "$p" ] || die "$c: no $p after the session"
        echo somebody > "$p"; roll
        [ $rc = $want ] || bad "$how, $c, $f edited: exit $rc, want $want"
        grep -rqx somebody "$W" "$O" || bad "$how, $c, $f edited: the edit is gone (exit $rc)"
        new "$c"; roll
        [ $rc = 0 ] || { bad "$how, $c: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
        all | diff "$S/before" - > "$S/d" || { bad "$how, $c: not as before"; head -n 6 "$S/d" | cut -c1-140; }
    done
done << 'EOC'
echo a > d/f; mv d d2|d2/f
echo a > s; mv s e/s; mv e e2|e2/s
echo a > d/sub/g; mv d d2; mv d2 d3|d3/sub/g
echo a > d/sub/g; mv d/sub sub; mv sub e/sub|e/sub/g
echo a > d/n; mv d d2|d2/n
chmod 600 d/f; mv d d2|d2/f
echo a > d/f; mv d d2; mv d2 d|d/f
echo a > d/f; $H rename-exchange d e|e/f
echo a > d/f; mv d $O/d2|$O/d2/f
EOC
no_bad
echo "rb-moved-edit ok"
