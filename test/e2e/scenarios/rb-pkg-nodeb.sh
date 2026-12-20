# Package rollback without a .deb: big.bin (over --max-copy-size) cannot
# be put back. Every other file is; the rollback ends with exceptions
# (exit 4) and names the command that repairs it, again when run a second
# time (binary and rollback.sh).
source "$E2E/lib.sh"
setup rb-pkg-nodeb
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"

for how in binary sh; do
    hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    TX=$(basename "$(txdir)")
    pycheck <<'PY'
[d] = tx.meta['packages']['debs']
assert d['deb'] is None and d['source'] is None and d['error'], d
PY
    # A second run finds every step done and still reports the package.
    for run in 1 2; do
        rc=0
        if [ $how = binary ]; then rb "$TX" > "$S/rb.out" 2>&1 || rc=$?; else sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
        [ $rc = 4 ] || { cat "$S/rb.out"; die "$how run $run: rollback exit $rc, want 4"; }
        grep -q '^packages: hostgraph-testpkg 1.0: /usr/share/hostgraph-testpkg/big.bin not put back (its original was not saved; no .deb kept); to repair: apt-get install --reinstall hostgraph-testpkg=1.0$' "$S/rb.out" ||
            { cat "$S/rb.out"; die "$how run $run: no repair line"; }
    done
    [ "$(dpkg-query -W -f '${Version} ${db:Status-Status}' hostgraph-testpkg)" = "1.0 installed" ] || die "$how: database not back"
    [ -z "$(dpkg --audit 2>&1)" ] || die "$how: dpkg --audit not clean"
    dpkg --verify hostgraph-testpkg | grep -q '/usr/share/hostgraph-testpkg/big.bin$' || die "$how: big.bin should differ"
    dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
    systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || die "$how: package state differs after the repair"
done
