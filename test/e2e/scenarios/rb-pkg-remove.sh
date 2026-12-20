# Package rollback: dpkg --purge rolled back. The postrm removes the user
# and the unit's links; big.bin is over --max-copy-size, so it is put back
# from its member in the .deb kept from apt's archive cache (D24).
source "$E2E/lib.sh"
setup rb-pkg-remove
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"
grep -q '^user: hostgraph-testpkg' "$S/before" || die "no user before"

cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
hg --max-copy-size 1048576 -- dpkg --purge hostgraph-testpkg > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "purge failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
getent passwd hostgraph-testpkg > /dev/null && die "postrm did not remove the user"
pycheck <<'PY'
pk = tx.meta['packages']
assert pk['changes'] == [{'kind': 'purged', 'name': 'hostgraph-testpkg', 'arch': 'all', 'from': '1.0',
                          'from_state': 'installed', 'to': None}], pk
assert [d['source'] for d in pk['debs']] == ['archives'], pk
PY
rb "$TX" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "rollback exit $?"; }
grep -qx '  /usr/share/hostgraph-testpkg/big.bin  (hostgraph-testpkg 1.0)' "$S/rb.out" || { cat "$S/rb.out"; die "big.bin is not listed as from the package archive"; }
! grep -v "apt-get install --reinstall" "$S/rb.out" | grep -q reinstall || { cat "$S/rb.out"; die "a reinstall"; }
dpkg --verify hostgraph-testpkg > "$S/verify.out" 2>&1; [ ! -s "$S/verify.out" ] || { cat "$S/verify.out"; die "dpkg --verify differs"; }
pkgstate > "$S/after"
diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "package state differs after the rollback"; }
