# A rollback of a package rollback (D24): an upgrade 1.0 -> 2.0 with
# big.bin over --max-copy-size (the 2.0 .deb in apt's cache, as apt
# leaves it); its rollback R puts 1.0 back, cannot save the 2.0 big.bin
# (the same limit) and at its end keeps the 2.0 .deb with big.bin's
# member (meta.json packages.debs); a rollback of R puts 2.0 back, big.bin
# from that member. By the binary, then by R's own rollback.sh (written
# by `hostgraph rollback R --script`). Without the 2.0 .deb in the cache
# R says that a rollback of it cannot put big.bin back, with the repair.
source "$E2E/lib.sh"
setup rb-pkg-rbrb
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
BIG=/usr/share/hostgraph-testpkg/big.bin
SHA1=$(sha "$BIG")
session() {
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" "$PKGS/hostgraph-testpkg_2.0_all.deb" /var/cache/apt/archives/
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    systemctl stop hostgraph-testpkg.service
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
}
for how in binary sh; do
    session
    SHA2=$(sha "$BIG")
    rb "$TX" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "$how: rollback"; }
    R=$(basename "$(txdir)")
    [ "$(sha "$BIG")" = "$SHA1" ] || die "$how: big.bin not back at 1.0"
    grep -q "^packages: hostgraph-testpkg 2.0: .deb kept (archives) for a rollback of this rollback: $BIG\$" "$S/rb.out" || { cat "$S/rb.out"; die "$how: R does not say it kept the 2.0 .deb"; }
    SHA2=$SHA2 R=$R pycheck <<'PY'
import os, json
r = json.load(open(os.path.join(os.environ['STATE'], 'tx', env('R'), 'meta.json')))
[d] = r['packages']['debs']
assert d['name'] == 'hostgraph-testpkg' and d['version'] == '2.0' and d['deb'] == 'debs/hostgraph-testpkg_2.0_all.deb' and d['source'] == 'archives', d
[mb] = d['members']
assert mb['path'] == '/usr/share/hostgraph-testpkg/big.bin' and mb['sha256'] == env('SHA2') and mb.get('error') is None, mb
assert 'not_saved' in r['packages'] and 'changes' in r['packages'], r['packages']
PY
    rm -f /var/cache/apt/archives/hostgraph-testpkg_2.0_all.deb
    rc=0
    if [ $how = binary ]; then
        rb "$R" > "$S/rbrb.out" 2>&1 || rc=$?
    else
        rb "$R" --script > "$S/script.out" 2>&1 || { cat "$S/script.out"; die "sh: rollback R --script"; }
        sh "$STATE/tx/$R/rollback.sh" > "$S/rbrb.out" 2>&1 || rc=$?
    fi
    [ $rc = 0 ] || { cat "$S/rbrb.out"; die "$how: rollback of the rollback exit $rc"; }
    grep -qx "  $BIG  (hostgraph-testpkg 2.0)" "$S/rbrb.out" || { cat "$S/rbrb.out"; die "$how: big.bin not from the 2.0 .deb"; }
    [ "$(sha "$BIG")" = "$SHA2" ] || die "$how: big.bin not back at 2.0"
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "$how: not back at 2.0"
    ! dpkg --verify hostgraph-testpkg | grep -q "$BIG\$" || die "$how: dpkg --verify reports big.bin"
    dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null 2>&1
    systemctl stop hostgraph-testpkg.service
done
# Without the 2.0 .deb anywhere (no download source for the test
# package): R says what a rollback of it cannot do, with the repair.
session
rm -f /var/cache/apt/archives/hostgraph-testpkg_2.0_all.deb
rb "$TX" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "nodeb: rollback"; }
grep -q "^packages: hostgraph-testpkg 2.0: no .deb kept (.*): a rollback of this rollback cannot put $BIG back; to repair after one: apt-get install --reinstall hostgraph-testpkg=2.0\$" "$S/rb.out" || { cat "$S/rb.out"; die "nodeb: R does not name what it could not keep"; }
echo "rb-pkg-rbrb ok"
