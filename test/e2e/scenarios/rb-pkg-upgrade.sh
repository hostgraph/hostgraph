# Package rollback: an upgrade 1.0 -> 2.0 with the conffile edited in the
# session and big.bin (2 MiB) over --max-copy-size: its original is not
# saved, so session end keeps the 1.0 .deb from apt's archive cache and
# rollback reinstalls it after the files (binary and rollback.sh).
source "$E2E/lib.sh"
setup rb-pkg-upgrade
pkg_setup
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"

for how in binary sh; do
    cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
    # The service starts and stops many times here: systemd's start limit
    # (5 in 10 s) would fail it.
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
    # The session stops the service after the upgrade: inactive before and
    # after it, so only the 1.0 reinstall's postinst starts it.
    hg --max-copy-size 1048576 -- bash -c "echo '# local' >> /etc/hostgraph-testpkg/testpkg.conf; dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
    rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "not upgraded"
    pycheck <<'PY'
import hashlib, os
pk = tx.meta['packages']
assert pk['changes'] == [{'kind': 'upgraded', 'name': 'hostgraph-testpkg', 'arch': 'all', 'from': '1.0',
                          'from_state': 'installed', 'to': '2.0', 'to_state': 'installed'}], pk
[d] = pk['debs']
assert d['path'] == '/usr/share/hostgraph-testpkg/big.bin' and d['source'] == 'archives' and d['error'] is None, d
assert d['deb'] == 'debs/hostgraph-testpkg_1.0_all.deb', d
data = open(os.path.join(tx.dir, d['deb']), 'rb').read()
assert hashlib.sha256(data).hexdigest() == d['sha256']
assert tx.one(op='uncaptured', path='/usr/share/hostgraph-testpkg/big.bin')
PY
    rc=0
    if [ $how = binary ]; then
        # --json: one JSON document, the packages in it.
        rb "$TX" --json > "$S/rb.out" 2> "$S/rb.err" || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out" "$S/rb.err"; die "binary: rollback exit $rc"; }
        python3 - "$S/rb.out" <<'PY' || { cat "$S/rb.out"; die "binary: --json output"; }
import json, sys
r = json.load(open(sys.argv[1]))
[q] = r['packages']['reinstall']
assert q['outcome'] == 'reinstalled' and q['path'] == '/usr/share/hostgraph-testpkg/big.bin', q
assert r['packages']['dpkg_query'] == 'as before' and r['exit'] == 0, r['packages']
acts = [(x['action'], x['unit'], x['reason'], x['outcome']) for x in r['units']['actions']]
assert ('stop', 'hostgraph-testpkg.service', 'started by the reinstall, inactive before the session', 'done') in acts, acts
PY
    else
        sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        [ $rc = 0 ] || { cat "$S/rb.out"; die "sh: rollback exit $rc"; }
        grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from .*/debs/hostgraph-testpkg_1.0_all.deb (/usr/share/hostgraph-testpkg/big.bin was not saved)$' "$S/rb.out" ||
            { cat "$S/rb.out"; die "sh: no reinstall line"; }
    fi
    # Started by the 1.0 reinstall's postinst: stopped.
    ! systemctl is-active --quiet hostgraph-testpkg.service || { cat "$S/rb.out"; die "$how: the service still runs after the rollback"; }
    if [ $how = sh ]; then
        grep -qx 'units: stopped hostgraph-testpkg.service (started by the reinstall, inactive before the session)' "$S/rb.out" || { cat "$S/rb.out"; die "sh: no stop line"; }
    fi
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "$how: package state differs after the rollback"; }
    grep -qx 'setting = 1' /etc/hostgraph-testpkg/testpkg.conf || die "$how: conffile not back"
done

# At boot: the rollback crashes after its last step (killed at a
# failpoint); `recover --boot` finishes it without the reinstall
# (maintainer scripts expect a running system) and says how to do it; the
# next rollback reinstalls.
cp "$PKGS/hostgraph-testpkg_1.0_all.deb" /var/cache/apt/archives/
systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
hg --max-copy-size 1048576 -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "upgrade failed"; }
rm -f /var/cache/apt/archives/hostgraph-testpkg_1.0_all.deb
TX=$(basename "$(txdir)")
rc=0
rb "$TX" --test-crash-at after-end-times > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/rb.out"; die "boot: rollback exit $rc, want the kill (137)"; }
"$HG_BIN" recover --boot > "$S/recover.out" 2>&1 || true
grep -q '^packages: hostgraph-testpkg 1.0: not reinstalled at boot (/usr/share/hostgraph-testpkg/big.bin was not saved); to repair: dpkg -i --force-confold .*/debs/hostgraph-testpkg_1.0_all.deb$' "$S/recover.out" ||
    { cat "$S/recover.out"; die "boot: no at-boot line"; }
dpkg --verify hostgraph-testpkg | grep -q '/usr/share/hostgraph-testpkg/big.bin$' || die "boot: big.bin should still differ"
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "boot: the rollback after recover: exit $rc"; }
grep -q '^packages: hostgraph-testpkg 1.0 reinstalled from ' "$S/rb.out" || { cat "$S/rb.out"; die "boot: no reinstall after recover"; }
! systemctl is-active --quiet hostgraph-testpkg.service || { cat "$S/rb.out"; grep -H testpkg "$S"/state/tx/*/systemd-*.txt; die "boot: the service still runs"; }
pkgstate > "$S/after"
diff "$S/before" "$S/after" || die "boot: package state differs"
