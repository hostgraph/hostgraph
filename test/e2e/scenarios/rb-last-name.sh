# Names of files whose content was not saved (over --max-copy-size): `ln big c;
# rm big` is undone like `mv big c`, the last name of the data is never removed
# (docs/rollback.md -> The plan). By hand, unattended, rollback.sh.
#   back    all is as before the session, exit 0: content, mode, owner, size, mtime
#           and number of names of every file, the inode of those not saved, the
#           mode of every directory
#   left    the data or a name is gone, or stays elsewhere: the exit code, what is
#           there, and the name in the report; everything else is back
source "$E2E/lib.sh"
setup rb-last-name
bad() { echo "BAD: $*"; touch "$S/bad"; }
C=/var/cache/hgt-last-name W=$S/w
CLEANUP_HOOK=c_cleanup
c_cleanup() { rm -rf "$C"; }
all() { (cd "$W"; find . -type d -printf '%p dir %m\n' -o -type f -printf '%i %p %m %U %G %s %T@ %n ' -exec sh -c 'sha256sum < "$1"' - {} \;) | sed -E 's/^[0-9]+ (\.\/(small|n) )/- \1/' | sort -k 2; }
roll() {
    rc=0
    case $how in
    hand) rb "$TX" ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
new() { # SCRIPT: a session in $W
    rm -rf "$W" "$C"; mkdir -p "$W/p" "$C"
    for f in big p/big one n; do head -c 5000 /dev/urandom > "$W/$f"; done
    ln "$W/one" "$W/two"; echo orig > "$W/small"; echo orig > "$W/n"; chmod 640 "$W/big"; chown 7:8 "$W/big"
    touch -d '2024-05-06 07:08:09.123456789' "$W"/* "$W/p/big"
    all > "$S/before"; sha256sum < "$W/p/big" > "$S/p"
    (cd "$W"; hg --max-copy-size 1K -- sh -c "$1; echo x > small") > "$S/session" 2>&1 || bad "$how, $1: the session failed"
    TX=$(hg_newtx)
}
for how in hand unattended sh; do
    while IFS= read -r c; do
        new "$c"; roll
        [ $rc = 0 ] || { bad "$how, back, $c: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
        all | diff "$S/before" - > "$S/d" || { bad "$how, back, $c"; head -n 6 "$S/d" | cut -c1-120; }
        rm -f $(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2> /dev/null)
    done << 'EOC'
ln big c; rm big
mkdir d; ln big d/two; rm big
: >> big; ln big c; mv c d; rm d
ln big c; mv c big2; rm big
mv big c; ln c e; rm c
mv big c; ln c big; rm c
ln big c; rm big; echo x > big
ln big c; echo x > x; mv x big
ln big c; rm big; mkdir big; echo x > big/y
ln big c; ln c d; rm big c
ln p/big x; mv p q; rm q/big
ln big c; mv p q; mv c q/c; rm big
mkdir d; mv big d/c; mv d d2
mkdir d; mv one d/c; mv d d2
ln one c; rm one
ln one c; : >> two; rm one
ln one c; ln two e; rm one two
: >> big; ln big c
ln big c; : >> big
: >> big; ln big c; rm c
ln one c; mv n c; : >> one
: >> big; ln big /dev/shm/hgt-last-name || true
: >> big; mkdir d; ln big d/c; rm -r d
: >> big; ln big p/c; mv p q; rm q/c
mkdir d; ln big d/c; mv d d2
mkdir d; echo 1 > d/a; ln d/a d/b; mv d d2
mkdir d; ln big d/c; mv d d2; rm big
EOC
    while IFS='|' read -r want there named c; do
        new "$c"; roll
        [ $rc = $want ] || { bad "$how, left, $c: exit $rc, want $want"; tail -n 4 "$S/out" | cut -c1-200; }
        got=$(cd "$W"; find . "$C" -type f ! -name small ! -name n ! -path ./p/big | sed 's/^\.\///' | sort | paste -sd' ')
        [ "$got" = "${there//@/$C}" ] || bad "$how, left, $c: there: $got, want $there"
        for f in $named; do grep -qF "  ${f//@/$C}  (" <(sed "s|$W/||" "$S/out") || { bad "$how, left, $c: $f is not named"; grep -A5 '^left' "$S/out" | cut -c1-150; }; done
        [ "$(cat "$W/small")" = orig ] && grep -qF "$(sed 's/ .*//' "$S/p")" <(sha256sum "$W/p/big") || bad "$how, left, $c: the rest is not back"
        echo "$how, $c: exit $rc, there: $got"
    done << 'EOC'
4|one two|big|mv big c; rm c
4|one two|big|rm big
4|big|two|mv two c; rm one; mv c two; mv two x; rm x
4|big one|two|ln one c; mv n c; rm two
4|big two|one|mv two c; rm one
4|big one|two|ln one c; rm one two
4|big one|two|mv two c; ln c two; rm c two
4|one two|big|mv big c; ln c big; rm c big
4|two|big one|mv one c; mv big one; rm one; mv c one; rm one
4|one two|big|ln big /dev/shm/hgt-last-name || true; rm big
4|big two|one|ln one /dev/shm/hgt-last-name || true; rm one
4|one two|big|ln big one || true; rm big
4|one two|big|ln big p/big || true; mv p q; rm big
EOC
    # One that needs a person (docs/notes.md -> Known gaps): a name in a directory
    # the session made and removed.
    case $how in unattended) want=4 ;; *) want=3 ;; esac
    new "mkdir d; mv big d/two; ln d/two e; rm -r d"; roll
    [ $rc = $want ] && [ -s "$W/e" ] || bad "$how, gap: exit $rc, want $want and the data at e"
    if [ $how != unattended ]; then
        rc=0; if [ $how = sh ]; then sh "$STATE/tx/$TX/rollback.sh" --skip-conflicts; else rb "$TX" --skip-conflicts; fi > "$S/out" 2>&1 || rc=$?
        [ $rc = 4 ] || bad "$how, gap, --skip-conflicts: exit $rc, want 4"
    fi
    mv "$W/e" "$W/big"; all | diff "$S/before" - || bad "$how, gap: not as before after mv e big"
    echo "$how: done"
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-last-name ok"
