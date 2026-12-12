# The package database changed after the session (an outside upgrade):
# the rollback stops before changing anything, whatever the mode (binary
# and rollback.sh): maintainer scripts changed files no package lists
# (/etc/passwd, unit links), so no mode splits packages from files.
source "$E2E/lib.sh"
setup rb-pkg-conflict
pkg_setup

hg -- bash -c "echo note > $E/note; dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session failed"; }
TX=$(basename "$(txdir)")
dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > /dev/null
systemctl stop hostgraph-testpkg.service
pkgstate > "$S/before"

for mode in "" --skip-conflicts --force; do
    rc=0
    rb "$TX" $mode > "$S/rb.out" 2>&1 || rc=$?
    [ $rc = 3 ] || { cat "$S/rb.out"; die "rollback $mode: exit $rc, want 3"; }
    grep -q '^  replace   /var/lib/dpkg/status  .*\[CONFLICT, cannot be forced: ' "$S/rb.out" || { cat "$S/rb.out"; die "rollback $mode: the database's conflict can be forced"; }
    grep -q 'CONFLICT, cannot be forced: depends on the conflict at /var/lib/dpkg/status (packages changed after the session: roll that change back first)' "$S/rb.out" ||
        { cat "$S/rb.out"; die "rollback $mode: no package unit line"; }
    grep -q '^  the package database changed after the session (/var/lib/dpkg/status): roll that change back first; no mode splits packages from files$' "$S/rb.out" ||
        { cat "$S/rb.out"; die "rollback $mode: no stop line"; }
    rc=0
    sh "$(txdir)/rollback.sh" $mode > "$S/sh.out" 2>&1 || rc=$?
    [ $rc = 3 ] || { cat "$S/sh.out"; die "rollback.sh $mode: exit $rc, want 3"; }
    grep -q 'the package database changed after the session' "$S/sh.out" || { cat "$S/sh.out"; die "rollback.sh $mode: no message"; }
    [ -e "$E/note" ] || die "$mode: something was rolled back"
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || die "$mode: package state changed"
done
