# Package rollback: dpkg -i of a new package (a system user, an enabled
# unit, app-data written by its postinst) rolled back by the binary and
# by rollback.sh; both refuse while dpkg's lock is held; show names the
# package; the binary names the app-data write and a process that holds a
# removed package file; --to a checkpoint between two versions.
source "$E2E/lib.sh"
setup rb-pkg-install
pkg_setup
pkgstate > "$S/before"

# holdlock FILE: hold an fcntl lock on dpkg's frontend lock (as apt does)
# until FILE is removed.
holdlock() {
    touch "$1"
    python3 - "$1" <<'PY' &
import fcntl, os, sys, time
fd = os.open('/var/lib/dpkg/lock-frontend', os.O_RDWR | os.O_CREAT, 0o640)
fcntl.lockf(fd, fcntl.LOCK_EX)
open(sys.argv[1] + '.held', 'w').close()
while os.path.exists(sys.argv[1]):
    time.sleep(0.05)
PY
    while [ ! -e "$1.held" ]; do sleep 0.05; done
}

for how in binary sh; do
    hg -- dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "dpkg -i failed"; }
    TX=$(basename "$(txdir)")
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "not installed"
    getent passwd hostgraph-testpkg > /dev/null || die "postinst did not add the user"

    if [ $how = binary ]; then
        # meta.json and show: what changed, per step too.
        pycheck <<'PY'
pk = tx.meta['packages']
assert pk['changes'] == [{'kind': 'installed', 'name': 'hostgraph-testpkg', 'arch': 'all', 'from': None,
                          'to': '1.0', 'to_state': 'installed'}], pk
assert pk['debs'] == [], pk
assert tx.meta['stats']['final_saved'] == 1, tx.meta['stats']
# The end state of dpkg's status is saved (txpkg: what changed).
fin = tx.final('/var/lib/dpkg/status')
tx.check_blob(fin['sha256'], fin['size'])
PY
        "$HG_BIN" show --state-dir "$STATE" "$TX" > "$S/show.out"
        grep -q '^packages 1 installed (hostgraph-testpkg 1.0)$' "$S/show.out" || { cat "$S/show.out"; die "show: no packages line"; }
        "$HG_BIN" show --state-dir "$STATE" "$TX" --tree > "$S/tree.out"
        grep -q '^  packages: 1 installed (hostgraph-testpkg 1.0)$' "$S/tree.out" || { cat "$S/tree.out"; die "show --tree: no step packages line"; }
        rb "$TX" --dry-run > "$S/dry.out" 2>&1 || { cat "$S/dry.out"; die "dry run failed"; }
        grep -q '^  packages: 1 installed (hostgraph-testpkg 1.0): back as before the session$' "$S/dry.out" || { cat "$S/dry.out"; die "dry run: no packages line"; }
    fi

    # dpkg or apt running: refused, nothing changed.
    holdlock "$S/lock"
    rc=0
    if [ $how = binary ]; then rb "$TX" > "$S/rb.out" 2>&1 || rc=$?; else sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
    rm -f "$S/lock"
    wait
    rm -f "$S/lock.held"
    [ $rc = 2 ] || { cat "$S/rb.out"; die "$how: rollback while dpkg's lock is held: exit $rc, want 2"; }
    grep -q 'dpkg or apt is running' "$S/rb.out" || { cat "$S/rb.out"; die "$how: no lock message"; }
    [ "$(dpkg-query -W -f '${Version}' hostgraph-testpkg)" = 1.0 ] || die "$how: refused rollback changed the package"

    # A process outside the session that holds a package file open.
    sleep 600 < /usr/share/hostgraph-testpkg/one.txt &
    holder=$!
    rc=0
    if [ $how = binary ]; then rb "$TX" > "$S/rb.out" 2>&1 || rc=$?; else sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
    kill $holder; wait $holder 2>/dev/null || true
    [ $rc = 0 ] || { cat "$S/rb.out"; die "$how: rollback exit $rc"; }
    [ -e /var/mail/hostgraph-testpkg ] || die "$how: app-data written by the postinst was rolled back"
    rm -f /var/mail/hostgraph-testpkg
    if [ $how = binary ]; then
        grep -q '^packages: dpkg-query -W: as before the session$' "$S/rb.out" || { cat "$S/rb.out"; die "no dpkg-query check"; }
        grep -q '^packages: package hostgraph-testpkg wrote 1 path under /var/mail (app-data), not restored$' "$S/rb.out" || { cat "$S/rb.out"; die "no app-data line"; }
        grep -q '^packages: processes still using files the rollback replaced or removed (restart them):$' "$S/rb.out" || { cat "$S/rb.out"; die "no processes line"; }
        grep -q "^  pid $holder (sleep): /usr/share/hostgraph-testpkg/one.txt\$" "$S/rb.out" || { cat "$S/rb.out"; die "the holder is not named"; }
        pycheck <<PY
import json, glob
r = [m for m in (json.load(open(p)) for p in glob.glob('$STATE/tx/*/meta.json')) if m.get('rolls_back') == '$TX']
assert len(r) == 1, r
pk = r[0]['packages']
assert pk['dpkg_query'] == 'as before' and pk['dpkg_audit'] == 'clean', pk
assert pk['dpkg_verify_problems'] == [] and pk['not_saved'] == [], pk
PY
    fi
    # The postinst started the service: the rollback stops it before its
    # unit file goes.
    grep -qx 'units: stopped hostgraph-testpkg.service (its unit file goes)' "$S/rb.out" || { cat "$S/rb.out"; die "$how: no stop line"; }
    ! systemctl is-active --quiet hostgraph-testpkg.service || die "$how: the service still runs after the rollback"
    pkgstate > "$S/after"
    diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "$how: package state differs after the rollback"; }
done

# --to: 1.0 installed, checkpoint, upgrade to 2.0. rollback --to 1 leaves
# 1.0 as it was at the checkpoint; then the full rollback removes it.
hg -- bash -c "dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb > /dev/null && systemctl stop hostgraph-testpkg.service && $HG_BIN checkpoint mid && dpkg -i --force-confold $PKGS/hostgraph-testpkg_2.0_all.deb > /dev/null && systemctl stop hostgraph-testpkg.service" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "--to session failed"; }
TX=$(basename "$(txdir)")
rc=0
rb "$TX" --to 1 > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "--to 1: exit $rc"; }
grep -q '^  packages: 1 upgraded (hostgraph-testpkg 1.0 -> 2.0): back as at checkpoint 1$' "$S/rb.out" || { cat "$S/rb.out"; die "--to 1: no packages line"; }
grep -q '^packages: dpkg-query -W: as at checkpoint 1$' "$S/rb.out" || { cat "$S/rb.out"; die "--to 1: no dpkg-query line"; }
[ "$(dpkg-query -W -f '${Version} ${db:Status-Status}' hostgraph-testpkg)" = "1.0 installed" ] || die "--to 1: not 1.0"
[ -z "$(dpkg --verify hostgraph-testpkg 2>&1)" ] || die "--to 1: dpkg --verify not clean"
rc=0
rb "$TX" > "$S/rb.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb.out"; die "full rollback after --to 1: exit $rc"; }
! systemctl is-active --quiet hostgraph-testpkg.service || die "full rollback after --to 1: the service still runs"
pkgstate > "$S/after"
diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "full rollback after --to 1: package state differs"; }

# A conffile of an installed package changed in the session: both the
# binary and rollback.sh restart the service its package ships (the
# script without `systemctl show`: the conffile's owner in dpkg's status).
dpkg -i "$PKGS/hostgraph-testpkg_1.0_all.deb" > /dev/null 2>&1 || die "conffile: install failed"
systemctl start hostgraph-testpkg.service
for how in binary sh; do
    pid=$(systemctl show -p MainPID --value hostgraph-testpkg.service)
    hg -- sed -i 's/^/# /' /etc/hostgraph-testpkg/testpkg.conf > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "conffile session failed"; }
    T=$(txdir)
    rc=0
    if [ $how = binary ]; then rb "$(basename "$T")" > "$S/rb.out" 2>&1 || rc=$?
    else sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
    [ $rc = 0 ] || { cat "$S/rb.out"; die "conffile $how: exit $rc"; }
    grep -qxF "units: restarted hostgraph-testpkg.service (/etc/hostgraph-testpkg/testpkg.conf of its package hostgraph-testpkg put back)" "$S/rb.out" ||
        { cat "$S/rb.out"; die "conffile $how: no restart line"; }
    [ "$(systemctl show -p MainPID --value hostgraph-testpkg.service)" != "$pid" ] || die "conffile $how: not restarted"
    [ -z "$(dpkg --verify hostgraph-testpkg 2>&1)" ] || die "conffile $how: dpkg --verify not clean"
done
# The same for a file ucf manages for the package (as sshd_config for
# openssh-server): its registry names the owner. The registry entry is
# added here and the registry put back after.
REG=/var/lib/ucf/registry
if [ -f $REG ]; then
    cp -a $REG "$S/ucf-registry"
    ucf_restore() { cat "$S/ucf-registry" > $REG; rm -f /etc/hostgraph-testpkg/ucf.conf; pkg_cleanup; }
    CLEANUP_HOOK=ucf_restore
    echo "a = 1" > /etc/hostgraph-testpkg/ucf.conf
    printf 'hostgraph-testpkg\t/etc/hostgraph-testpkg/ucf.conf\n' >> $REG
    for how in binary sh; do
        pid=$(systemctl show -p MainPID --value hostgraph-testpkg.service)
        hg -- sed -i 's/1/2/' /etc/hostgraph-testpkg/ucf.conf > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "ucf session failed"; }
        T=$(txdir)
        rc=0
        if [ $how = binary ]; then rb "$(basename "$T")" > "$S/rb.out" 2>&1 || rc=$?
        else sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
        [ $rc = 0 ] || { cat "$S/rb.out"; die "ucf $how: exit $rc"; }
        grep -qxF "units: restarted hostgraph-testpkg.service (/etc/hostgraph-testpkg/ucf.conf of its package hostgraph-testpkg put back)" "$S/rb.out" ||
            { cat "$S/rb.out"; die "ucf $how: no restart line"; }
        [ "$(systemctl show -p MainPID --value hostgraph-testpkg.service)" != "$pid" ] || die "ucf $how: not restarted"
        [ "$(cat /etc/hostgraph-testpkg/ucf.conf)" = "a = 1" ] || die "ucf $how: not put back"
    done
    cat "$S/ucf-registry" > $REG
    rm -f /etc/hostgraph-testpkg/ucf.conf
    CLEANUP_HOOK=pkg_cleanup
fi
systemctl stop hostgraph-testpkg.service
dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || die "conffile: purge failed"
