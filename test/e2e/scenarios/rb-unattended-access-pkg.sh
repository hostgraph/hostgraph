# Unattended rollback (phase 3 step 4, D17): access before package. The
# session upgrades hostgraph-testpkg 1.0 -> 2.0, which changes its
# /etc/security file (an access object; no PAM module reads it); a hold
# set after the session changes the package database, so the package
# steps conflict. The package steps are skipped, the /etc/security file
# goes back anyway (1.0's content), and the report says that the package
# database and it now disagree.
source "$E2E/lib.sh"
setup rb-unattended-access-pkg
pkg_setup
CLEANUP_HOOK='echo hostgraph-testpkg install | dpkg --set-selections; pkg_cleanup'
SEC=/etc/security/hostgraph-testpkg.conf
[ ! -e $SEC ] || die "$SEC exists before the test"
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
grep -qx 'setting = 1' $SEC || die "1.0 did not install $SEC"

hg -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
TX=$(basename "$(txdir)")
systemctl stop hostgraph-testpkg.service
grep -qx 'setting = 2' $SEC || die "2.0 did not change $SEC"
echo hostgraph-testpkg hold | dpkg --set-selections   # the package database changes

rc=0; rb "$TX" --unattended expired --dry-run > "$S/dry.out" 2>&1 || rc=$?
cat "$S/dry.out"
grep -E "  (restore|replace) +$SEC " "$S/dry.out" | grep -vq CONFLICT || die "dry run: $SEC is held back"
grep -q "/usr/share/hostgraph-testpkg/one.txt .*CONFLICT, cannot be forced: depends on the conflict at /var/lib/dpkg/status" "$S/dry.out" || die "dry run: a package file is not held back"
grep -qx 'setting = 2' $SEC || die "the dry run changed $SEC"

rc=0; rb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 4 ] || die "exit $rc, want 4"
grep -qx 'setting = 1' $SEC || die "$SEC did not go back"
grep -qx "packages: put back anyway (access objects): $SEC; the package database and these files now disagree" "$S/rb.out" || die "the disagreement is not reported"
[ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "the package changed"
grep -q '2.0' /usr/share/hostgraph-testpkg/one.txt || die "a package file went back"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$RID/meta.json" <<'PY' || die "meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["packages"]["access_forced"] == ["/etc/security/hostgraph-testpkg.conf"], m["packages"]
PY
echo "the access file back, the package steps skipped, the disagreement reported"
