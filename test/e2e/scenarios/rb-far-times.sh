# Files with times far away: before 1970, before the year 0, after the year
# 9999 (tmpfs and btrfs hold them). Everything goes back, such a file too:
#   plain    the session ended: by the binary and by rollback.sh
#   crashed  its supervisor was killed: what the rollback writes into end_state
#            it reads again at the next run
#   deb      a package file not saved by the session, packed with an mtime
#            before 1970: taken from the kept .deb
# timeout: 120
source "$E2E/lib.sh"
setup rb-far-times
T=$S/t
P=hgt-oldpkg
AR=/var/cache/apt/archives
far_cleanup() {
    umount "$T" 2> /dev/null || true
    ! dpkg -s $P > /dev/null 2>&1 || dpkg -P $P > /dev/null 2>&1 || true
    rm -f $AR/${P}_1_all.deb
}
CLEANUP_HOOK=far_cleanup
mkdir -p "$T"
mount -t tmpfs none "$T"
for sec in -1 -99999999999 999999999999; do
    for how in bin sh crashed; do
        echo a > "$T/f"
        echo a > "$S/k"
        rm -f "$S/z"
        touch -d @$sec "$T/f"
        end=
        # (It leaves such a time too; the last recorded change is another file's.)
        [ $how != crashed ] || end="; touch -d @$sec $T/f; sleep 0.1; echo b > $S/z; kill -9 \$PPID"
        hg --risk-zone none -- sh -c "echo b > $T/f; echo b > $S/k$end" > "$S/session.out" 2>&1 || [ $how = crashed ] || { bad "$sec $how: the session: $(tail -n 3 "$S/session.out")"; continue; }
        t=$(hg_newtx)
        rc=0
        if [ $how = sh ]; then
            sh "$STATE/tx/$t/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        else
            # Twice: the second reads what the first wrote down.
            f=
            [ $how != crashed ] || { f=--skip-conflicts; rb "$t" > "$S/rb0.out" 2>&1 || true; }
            rb "$t" $f > "$S/rb.out" 2>&1 || rc=$?
            [ $how$rc != crashed4 ] || ! grep -q "$S/z .*CONFLICT" "$S/rb.out" || rc=0
        fi
        got="$rc $(cat "$T/f" "$S/k" | tr '\n' ' ')$(stat -c %Y "$T/f")"
        # uutils' touch cannot set a time after 9999 with its nanoseconds.
        [ $how = sh ] && [ "${got%% *}" = 1 ] && grep -q "FAILED: set times of" "$S/rb.out" && ! touch -d @$sec.000000000 "$S/x" 2> /dev/null && continue
        [ "$got" = "0 a a $sec" ] || { bad "$sec $how: exit, contents, mtime: $got, want 0 a a $sec"; cat "$S/rb.out"; }
    done
done

mk() { # VERSION MTIME
    rm -rf "$S/p"
    mkdir -p "$S/p/DEBIAN" "$S/p/usr/share/$P"
    printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: x <x@example.org>\nDescription: x\n' $P "$1" > "$S/p/DEBIAN/control"
    head -c 3000000 /dev/urandom > "$S/p/usr/share/$P/big"
    touch -d "$2" "$S/p/usr/share/$P/big"
    dpkg-deb -b "$S/p" "$S/${P}_$1_all.deb" > /dev/null
}
mk 1 1960-01-01
mk 2 2020-01-01
cp "$S/${P}_1_all.deb" $AR/
dpkg -i "$S/${P}_1_all.deb" > /dev/null
of() { sha256sum < /usr/share/$P/big; stat -c %Y /usr/share/$P/big; }
of > "$S/big.before"
hg --risk-zone none --max-copy-size 2000000 -- dpkg -i "$S/${P}_2_all.deb" > "$S/session.out" 2>&1 || bad "deb: the session: $(tail -n 3 "$S/session.out")"
rc=0
rb "$(hg_newtx)" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] && of | cmp -s "$S/big.before" - || { bad "deb: exit $rc, $(of)"; cat "$S/rb.out"; }
no_bad
