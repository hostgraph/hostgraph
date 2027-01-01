# A second rollback after one that put a package file back from a kept .deb (D24) and
# ended with 4 for another reason (here: a file of no package, over --max-copy-size,
# written in the session). The package file is back: what somebody writes to it between
# the two rollbacks is theirs. The second one has no step for it, no conflict, and ends
# with 4 for the same other file (docs/rollback.md -> Chains).
source "$E2E/lib.sh"
setup rb-pkg-again
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
BIG=/usr/share/hostgraph-testpkg/big.bin OTHER=$S/unsaved
SHA1=$(sha "$BIG")
head -c 1500000 /dev/urandom > "$OTHER"
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
hg --max-copy-size 1048576 -- sh -c "echo x >> $OTHER; dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "the session failed"; }
systemctl stop hostgraph-testpkg.service
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
[ -n "$(ls "$STATE/tx/$TX/debs")" ] || die "no .deb was kept"
rc=0; rb "$TX" > "$S/rb1" 2>&1 || rc=$?
[ $rc = 4 ] && [ "$(sha "$BIG")" = "$SHA1" ] || { cat "$S/rb1"; die "the first rollback: exit $rc, want 4 and big.bin back"; }
grep -q "^  $BIG  (not put back)" "$S/rb1" && { cat "$S/rb1"; bad "the first rollback: big.bin is back and named as not put back"; }
echo somebody > "$BIG"
rc=0; rb "$TX" > "$S/rb2" 2>&1 || rc=$?
[ $rc = 4 ] || { cat "$S/rb2"; bad "the second rollback: exit $rc, want 4"; }
[ "$(cat "$BIG")" = somebody ] || bad "the edit of big.bin is gone"
grep CONFLICT "$S/rb2" && bad "the second rollback has a conflict"
no_bad
echo "rb-pkg-again ok"
