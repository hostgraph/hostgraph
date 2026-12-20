# Package files from a kept .deb (D24, test/e2e/cases/pkg-member.sh):
# a.bin and b.bin over --max-copy-size; the admin edited b.bin before the
# session, so its size and mtime are not the member's: "the original was
# not the package's version; not restored", b.bin left as the session
# left it, exit 4 with the path named; a.bin comes back from the member.
# Binary and rollback.sh.
source "$E2E/lib.sh"
setup rb-pkg-notpkg
pkg_setup
source "$E2E/cases/pkg-member.sh"
member_build notpkg
for how in binary sh; do
    member_install
    echo "# admin" >> "$D/b.bin"
    member_session
    after=$(sha "$D/b.bin")
    member_rollback $how 4
    grep -q "$D/b.bin  (the original was not the package's version; not restored" "$S/rb.out" || { cat "$S/rb.out"; die "$how: b.bin is not named as not the package's version"; }
    grep -qx "  $D/a.bin  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "$how: a.bin not from the package archive"; }
    ! grep -qx "  $D/b.bin  (hostgraph-testpkg 1.0)" "$S/rb.out" || { cat "$S/rb.out"; die "$how: b.bin listed as from the package archive"; }
    [ "$(sha "$D/a.bin")" = "$(sed -n "s|^$D/a.bin=||p" "$S/sha")" ] || die "$how: a.bin is not the 1.0 content"
    [ "$(sha "$D/b.bin")" = "$after" ] || die "$how: b.bin changed by the rollback"
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$how: not back at 1.0"
    dpkg --purge hostgraph-testpkg > /dev/null
done
echo "rb-pkg-notpkg ok"
