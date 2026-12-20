# Unattended rollback (phase 3 step 4, D17) with a package changed after
# the session: a user-run rollback stops before changing anything (exit
# 3, rb-pkg-conflict); unattended, the package steps are skipped and the
# network still goes back (a table in a private namespace).
source "$E2E/lib.sh"
setup rb-unattended-dpkg
command -v nsenter >/dev/null || skip "no nsenter"
command -v nft >/dev/null || skip "no nft"
pkg_setup
netns_setup
CLEANUP_HOOK="ip netns del $NETNS 2>/dev/null; pkg_cleanup"

nshg -- sh -c "nft add table inet hgd; nft add chain inet hgd c; dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
TX=$(basename "$(txdir)")
dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service

rc=0; nsrb "$TX" > "$S/user.out" 2>&1 || rc=$?
[ $rc = 3 ] || { cat "$S/user.out"; die "a user-run rollback: exit $rc, want 3"; }
nsrun nft list table inet hgd > /dev/null || die "a user-run rollback changed the network"

rc=0; nsrb "$TX" --unattended expired > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
[ $rc = 4 ] || die "exit $rc, want 4"
! nsrun nft list table inet hgd > /dev/null 2>&1 || die "the network did not go back"
grep -q "^packages: the package database changed after the session (/var/lib/dpkg/status): the package steps and the files they cover were skipped, nothing was reinstalled$" "$S/rb.out" || die "the package conflict is not reported"
[ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 2.0 ] || die "the package changed"
RID=$(ls "$STATE/tx" | LC_ALL=C sort | tail -n 1)
python3 - "$STATE/tx/$RID/meta.json" <<'PY' || die "meta.json"
import json, sys
m = json.load(open(sys.argv[1]))
assert m["packages"]["db_conflict"] == "/var/lib/dpkg/status", m["packages"]
assert m["packages"]["not_saved"] == [], m["packages"]
assert all(o["outcome"] == "done" for o in m["network"]["objects"]), m["network"]
PY
echo "a package changed after the session: the package steps skipped, the network back"
