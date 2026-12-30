# A file, made by the session or there before it, that may be the only copy of one over
# 1 MiB that was not saved (over --max-copy-size) and is gone or rewritten (invariant 3;
# docs/rollback.md -> The last copy). By hand and rollback.sh: exit 3, nothing changed; then --skip-conflicts: the
# copy stays, the rest is back, exit 4; --force removes it. Unattended: it stays, exit 4.
# Where nothing is lost the copy goes. Compared: content, mode, owner, size, mtime and
# number of names of every file.
source "$E2E/lib.sh"
setup rb-last-copy
bad() { echo "BAD: $*"; touch "$S/bad"; }
W=$S/w M=$S/m THP=/sys/kernel/mm/transparent_hugepage/enabled
CLEANUP_HOOK=down
down() { ! mountpoint -q "$M" || umount "$M"; }
# Another filesystem for `mv` and `ln` (ext4: it has birth times on every kernel).
mkdir -p "$M"; truncate -s 64M "$S/img"; mkfs.ext4 -q -F "$S/img"; mount -o loop "$S/img" "$M"; rmdir "$M/lost+found"
all() { (cd "$S"; find w m -type d -printf '%p dir %m\n' -o -type f -printf '%p %m %U %G %s %T@ %n ' -exec sh -c 'sha256sum < "$1"' - {} \;) | sort; }
new() { # SCRIPT: a session in $W; $old: a file that was there before, older than the copy
    rm -rf "$W" "$M"/*; mkdir -p "$W/dir" "$W/sub" "$W/app"; echo older > "$W/app/big.old"
    head -c 1200000 /dev/urandom > "$W/big"; cp "$W/big" "$W/dir/deep"; cp "$W/big" "$W/app/big"; echo orig > "$W/small"
    echo port 1 > "$W/sub/big.conf"; head -c 5000 /dev/urandom > "$W/s1"; echo s2 > "$W/s2"
    [ -z "$old" ] || echo older > "$S/$old"
    chmod 640 "$W/big"; chown 7:8 "$W/big"
    touch -d '2024-05-06 07:08:09.123456789' "$W"/* "$W/dir/deep" "$W/sub/big.conf" "$W"/app/*
    all > "$S/before"; SHA=$(sha256sum < "$W/big")
    (cd "$W"; hg --max-copy-size 1K -- bash -c "$1; echo x > small") > "$S/session" 2>&1 || case $1 in *kill*) ;; *) bad "$how, $1: the session failed" ;; esac
    TX=$(hg_newtx); all > "$S/left"
    # (No end of the session, so no rollback.sh: written from its log.)
    case $how$1 in sh*kill*) hgr_script "$TX" ;; esac
}
hgr_script() { "$HG_BIN" rollback --state-dir "$STATE" "$1" --script > "$S/script" 2>&1 || bad "$how: --script: $(tail -n 1 "$S/script")"; }
roll() { # [OPTION]
    rc=0
    case $how in
    hand) rb "$TX" "$@" ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" "$@" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
want() { # CASE CODE FILE: exit CODE, all as in FILE but for the lines $skip matches
    [ $rc = "$2" ] || { bad "$how, $1: exit $rc, want $2"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-250; }
    diff <(grep -vE "$skip" "$S/$3") <(all | grep -vE "$skip") > "$S/d" || { bad "$how, $1: not as $3"; head -n 6 "$S/d" | cut -c1-140; }
}
copy() { # CASE there|gone: the session's copy
    if [ $2 = gone ]; then [ -n "$old" ] || [ ! -e "$S/$at" ] || bad "$how, $1: $at is still there"; return 0; fi
    [ "$(case $at in *.gz) gzip -dc "$S/$at" ;; *) cat "$S/$at" ;; esac 2> /dev/null | sha256sum)" = "$SHA" ] || bad "$how, $1: the data is not at $at"
}
for how in hand unattended sh; do
    while IFS='|' read -r at old c; do
        c=${c//@/$M}
        new "$c"
        copy "$c, the session" there
        if [ $how != unattended ]; then
            skip='^$'; roll; want "$c" 3 left
            grep -qF "this may be the only copy of $W/big, a file that could not be saved; --skip-conflicts keeps it" "$S/out" || bad "$how, $c: the message"
            roll --skip-conflicts
        else
            roll
        fi
        # (`w/big`: gone, or what the session wrote; `d`: holds the copy.)
        skip="^(w/big|w/d|${at//./\\.}) "; want "$c, kept" 4 before; copy "$c, kept" there
        grep -q "/w/big  (original not saved" "$S/out" || bad "$how, $c: big is not named"
        [ $how != unattended ] || { echo "$how, $c: exit $rc, $at there"; continue; }
        new "$c"; skip="^w/big "; roll --force; want "$c, --force" 4 before; copy "$c, --force" gone
        echo "$how, $c: 3, 4 with --skip-conflicts, $rc with --force"
    done << 'EOC'
m/big||mv big @/
m/other||mv big @/other
m/c||ln big @/c || cp -p big @/c; rm big
w/big.old||cp big big.old; echo x >> big
w/big.old||cp big big.old; echo x > n; mv n big
w/big.old|w/big.old|cp big big.old; echo x >> big
w/big.old|w/big.old|cp big big.old; rm big
w/other|w/other|cp big n; mv n other; rm big
w/big.gz||gzip big
w/d/big||mkdir d; cp big d/; rm big
EOC
    old=
    # Nothing is lost: the copy goes. (Its mode is not put back: exit 4.)
    while IFS='|' read -r code c; do
        c=${c//@/$THP}
        [ -e $THP ] || case $c in *$THP*) continue ;; esac
        new "$c"; skip='^$'; [ $code = 0 ] || skip='^w/big '
        roll; want "$c" $code before
        [ "$(sha256sum < "$W/big")" = "$SHA" ] || bad "$how, $c: big changed"
        echo "$how, $c: exit $rc"
    done << 'EOC'
0|cp big c
4|chmod 600 big; cp big c
0|: >> big; cp big c
0|v=$(sed 's/.*\[//; s/\].*//' @); echo $v > @; head -c 4096 /dev/urandom > c
EOC
    # A known gap (docs/notes.md): another name and another size. It goes, and is named.
    c="tar czf b.tgz dir; rm -r dir"
    new "$c"; roll; skip='^w/dir/deep '; want "$c" 4 before
    grep -q "/w/dir/deep  (original not saved" "$S/out" || bad "$how, $c: deep is not named"
    # No copy, whatever its name: it goes back. (The unsaved file: exit 4.)
    while IFS='|' read -r left c; do
        new "$c"; roll; skip="^w/$left "; want "$c" 4 before
        grep -q "/w/$left  (original not saved" "$S/out" || bad "$how, $c: $left is not named"
        echo "$how, $c: exit $rc"
    done << 'EOC'
big|echo x >> big; echo unit > sub/big.service
big|echo x > n; mv n big; echo port 2 > n2; mv n2 sub/big.conf
big|echo x >> big; echo port 2 > sub/big.conf
big|echo x >> big; mkdir n; echo x > n/big
big|chmod 600 app/big.old; mv app app2; echo x >> big
big|chmod 600 app/big.old; echo x >> big; echo y > small; sleep 0.3; /bin/true; kill -9 $PPID; exit 0
s1|echo x >> s1; head -c 5000 /dev/urandom > s2
s1|echo x >> s1; head -c 5000 /dev/urandom > s3
EOC
    # The size is not known, the directory was renamed after the write: held if the
    # session wrote to the file, in whatever way (above, `chmod` alone: not held).
    while read -r c; do
        c="$c; mv app app2; rm app2/big"
        new "$c"; roll
        if [ $how != unattended ]; then
            skip='^$'; want "$c" 3 left
            grep -qF "this may be the only copy of $W/app/big, a file" "$S/out" || bad "$how, $c: the message"
            roll --skip-conflicts
        fi
        at=$(cd "$S"; echo w/app*/big.old)
        skip='^w/app2?(/big|/big.old)? '; want "$c, kept" 4 before; copy "$c, kept" there
        grep -q "/w/app/big  (original not saved" "$S/out" || bad "$how, $c: app/big is not named"
        echo "$how, $c: exit $rc, $at there"
    done << 'EOC'
python3 -c 'import mmap; d = open("app/big", "rb").read(); f = open("app/big.old", "r+b"); f.truncate(len(d)); m = mmap.mmap(f.fileno(), len(d)); m[:] = d; m.flush()'
cp app/big app/n; mv app/n app/big.old
ln app/big.old app/k; cp app/big app/k; rm app/k
EOC
    # The supervisor killed: no end states in the log, the event of the write is there.
    # (The pause: else the changes are too close to the end to tell whose they are.)
    while IFS='|' read -r at old c; do
        c="${c//@/$M}; echo y > small; sleep 0.3; /bin/true; kill -9 \$PPID; exit 0"
        new "$c"; roll
        if [ -n "$at" ]; then
            copy "$c" there; grep -qF "only copy of $W/big," "$S/out" || bad "$how, $c: the message"
            if [ $how != unattended ]; then
                skip='^$'; want "$c" 3 left; roll --skip-conflicts; copy "$c, kept" there
            fi
        fi
        skip="^(w/big|${at//./\\.}) "; want "$c" 4 before
        echo "$how, supervisor killed, $c: exit $rc"
    done << 'EOC'
w/big.old|w/big.old|cp big big.old; echo x >> big
w/big.bak||cp big big.bak; echo x >> big
m/big||mv big @/
||echo x >> big; echo unit > sub/big.service; echo port 2 > sub/big.conf
EOC
    old=
    echo "$how: done"
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-last-copy ok"
