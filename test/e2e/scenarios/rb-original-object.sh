# The original belongs to the object, not to the path: a path whose original is saved
# gets another object (its directory swapped, a mount gone, a name made again), and the
# session changes that one too. `cur/f` and `new/f` have the same name in two directories.
# Every name, content, mode and time is back, exit 0: by hand, by rollback.sh, `--to` first.
# On a filesystem that numbers its files anew (vfat) or gives a file another birth time
# when it is written (overlayfs), the path alone decides: the session's own content is
# never taken for the original.
# timeout: 300
source "$E2E/lib.sh"
setup rb-original-object
W=$S/w L=/var/log/hostgraph-test-original.$$
CLEANUP_HOOK='umount -l "$S"/m-* "$S/w/m" 2> /dev/null || true; rm -f "$L"'
all() { (cd "$1"; find . -printf '%p %y %m %n %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2); }
new() {
    umount -l "$W/m" 2> /dev/null || true
    rm -rf "$W"; mkdir -p "$W/cur/s" "$W/new/s" "$W/m"
    for f in cur/f new/f cur/s/g new/s/g m/f x; do echo "orig $f" > "$W/$f"; done
    find "$W" -depth -exec touch -h -d '2024-05-06 07:08:09.123456789' {} +
    all "$W" > "$S/before"
}
session() { (cd "$W"; hg --risk-zone none -- sh -c "$1") > "$S/session" 2>&1 || { cat "$S/session"; die "$1: the session failed"; }; TX=$(hg_newtx); }
roll() { # HOW
    rc=0
    case $1 in
    hand) rb "$TX" ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    to) rb "$TX" --to 1 && rb "$TX" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
check() { # WHAT WANTED-EXIT
    [ $rc = "$2" ] || { bad "$1: exit $rc, want $2"; tail -n 5 "$S/out" | cut -c1-200; }
}
while read -r c; do
    for how in hand sh to; do
        new
        s=$c; [ $how != to ] || s="${c%; *}; $HG_BIN checkpoint one; ${c##*; }"
        session "$s"; roll $how; check "$how, $c" 0
        all "$W" | diff "$S/before" - > "$S/d" || { bad "$how, $c: not as before (exit $rc)"; head -n 6 "$S/d"; }
    done
done << 'EOC'
echo edit >> cur/f; mv cur old; mv new cur; echo changed > cur/f
sed -i s/orig/x/ cur/f; mv cur old; mv new cur; sed -i s/orig/y/ cur/f
rm -r cur; mv new cur; echo changed > cur/f; echo changed > cur/s/g
echo edit > cur/f; mv cur old; mv new cur; rm cur/f
echo edit > cur/f; mv cur old; mv new cur; mv cur/f cur/n
echo edit > cur/f; mv cur old; mv new cur; mv x cur/f
mkdir t; echo t > t/f; rm -r t; mv new t; echo changed > t/f; chmod 600 t/s/g
echo a > cur/f; $HG_HELPER rename-exchange cur new; echo b > cur/f; $HG_HELPER rename-exchange cur new; echo c > cur/f
echo a > cur/f; $HG_HELPER rename-exchange cur new; echo b > cur/f; echo c > new/f; rm -r new
chmod 700 cur/s; mv cur old; mv new cur; chmod 700 cur/s
EOC
echo "swapped directories: done"

# What is at the path changes without a call the log has for it.
new; session 'mount -t tmpfs none m; echo on-tmpfs > m/f; umount m; echo changed > m/f'
roll hand
[ "$(cat "$W/m/f")" = "orig m/f" ] || { bad "a mount gone: $(cat "$W/m/f"), exit $rc"; tail -n 5 "$S/out"; }

# A file linked through its descriptor, then changed through the new name.
new; session 'python3 -c "
import os, ctypes
l = ctypes.CDLL(None, use_errno=True); f = os.open(\"x\", os.O_RDONLY)
assert l.linkat(f, b\"\", -100, b\"n\", 0x1000) == 0
open(\"n\", \"w\").write(\"changed\n\")"'
roll hand; check "linked by its descriptor" 0
all "$W" | diff "$S/before" - || bad "linked by its descriptor: not as before"

# Two names of one file, one of them in /var/log: the other one is back, or named.
for how in hand sh; do
    new; rm -f "$L"; ln "$W/x" "$L" 2> /dev/null || { echo "(/var/log is another filesystem)"; break; }
    session "echo new > $L; rm x"; roll $how
    [ -e "$W/x" ] && [ $rc = 0 ] || { [ $rc = 4 ] && grep -q "$W/x" "$S/out"; } || bad "$how, a name in /var/log: x is missing, exit $rc, not named"
done

# Numbers that do not stay with the file.
fs() { # NAME: the filesystem is mounted on $S/m-NAME
    local m=$S/m-$1; W=$m/w; mkdir "$W"; echo orig > "$W/f"; sync -f "$W"
    session "echo one > f; sync -f f; echo 2 > /proc/sys/vm/drop_caches; echo two > f; chmod 600 f; echo three > f"
    roll hand
    [ "$(cat "$W/f")" = orig ] && [ $rc = 0 ] || { bad "$1: $(cat "$W/f"), exit $rc"; tail -n 5 "$S/out"; }
    ! grep -rlqx -e one -e two "$STATE/tx/$TX/undo" || bad "$1: the session's own content is saved as an original"
    echo "$1: done"
}
mkdir "$S/m-vfat" "$S/m-overlay" "$S/lower" "$S/upper" "$S/work"
truncate -s 40M "$S/img"
if mkfs.vfat "$S/img" > /dev/null 2>&1 && mount -o loop "$S/img" "$S/m-vfat" 2> /dev/null; then fs vfat; else echo "(no vfat here)"; fi
mkdir "$S/lower/w0"; echo lower > "$S/lower/w0/f"
if mount -t overlay overlay -o "lowerdir=$S/lower,upperdir=$S/upper,workdir=$S/work" "$S/m-overlay" 2> /dev/null; then
    fs overlay
    W=$S/m-overlay/w0; session "echo one > f; echo two > f"; roll hand # (written for the first time: copied up)
    echo "overlay, a file of the lower layer: $(cat "$W/f"), exit $rc"
    ! grep -rlqx one "$STATE/tx/$TX/undo" || bad "overlay: the session's own content is saved as an original"
    [ "$(cat "$W/f")" = lower ] || [ $rc != 0 ] || bad "overlay: $(cat "$W/f"), exit 0"
else echo "(no overlayfs here)"; fi
no_bad
echo "rb-original-object ok"
