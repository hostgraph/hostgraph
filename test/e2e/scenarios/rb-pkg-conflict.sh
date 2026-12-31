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
    grep -q '^  move back /var/lib/dpkg/status-old -> /var/lib/dpkg/status  .*\[CONFLICT, cannot be forced: ' "$S/rb.out" || { cat "$S/rb.out"; die "rollback $mode: the database's conflict can be forced"; }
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

# A package file changed after the session (not the database):
# --skip-conflicts leaves it as it is and names the command that repairs
# it, like a file without a .deb (binary, then rollback.sh).
for how in bin sh; do
    dpkg -i --force-confold "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null
    systemctl stop hostgraph-testpkg.service
    hg -- dpkg -i --force-confold "$PKGS/hostgraph-testpkg_2.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$how: session failed"; }
    systemctl stop hostgraph-testpkg.service
    echo "changed after the session" >> /usr/share/hostgraph-testpkg/one.txt
    rc=0
    if [ $how = bin ]; then
        rb "$(basename "$(txdir)")" --skip-conflicts > "$S/rb.out" 2>&1 || rc=$?
    else
        sh "$(txdir)/rollback.sh" --skip-conflicts > "$S/rb.out" 2>&1 || rc=$?
    fi
    [ $rc = 4 ] || { cat "$S/rb.out"; die "$how: exit $rc, want 4"; }
    grep -qx 'packages: hostgraph-testpkg 1.0: 1 file skipped, not put back (/usr/share/hostgraph-testpkg/one.txt); to repair: apt-get install --reinstall hostgraph-testpkg=1.0' "$S/rb.out" ||
        { cat "$S/rb.out"; die "$how: no repair line for the skipped file"; }
    grep -q 'changed after the session' /usr/share/hostgraph-testpkg/one.txt || die "$how: the skipped file was changed"
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$how: not back at 1.0"
    systemctl stop hostgraph-testpkg.service 2> /dev/null || true
done
