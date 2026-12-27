#!/usr/bin/env bash
# A PostgreSQL that a session moves to another disk is not deleted by the
# session's rollback (invariant 6, docs/rollback.md -> Conflicts, the last
# copy), on a test machine as root, with the distribution's package and the
# default state dir. Installed before the session, a table with 1,000 rows; a
# first copy on the other filesystem, and after it a second table (w), so that
# the first copy is older. The session stops it, `rsync -a` to another filesystem (a loop mount), `rm
# -rf` of the old directory, data_directory changed, started, and more
# tables and new WAL files made there. Then `rollback
# --skip-conflicts`: exit 4, the configuration back, the data still on the
# other disk; moved back by hand and started: 1,000 rows. Then a cluster
# dropped and created again in a session (`pg_dropcluster`,
# `pg_createcluster`): no copy of any data, so its rollback has no conflict,
# exit 0, /etc/postgresql as before, by hand and with rollback.sh. At the end the
# packages are purged and the machine is as before (fingerprint.sh).
#
#   bash /root/hostgraph/test/goal/moved-database.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=$HERE/../../zig-out/bin/hostgraph
W=/var/tmp/hg-goal-move
MADE=
cleanup() {
    [ -n "$MADE" ] || return 0
    MADE=
    systemctl stop postgresql > /dev/null 2>&1
    [ -s "$W/new-pkgs" ] && apt-get purge -y -q $(cat "$W/new-pkgs") > "$W/purge.out" 2>&1
    rm -rf /var/lib/postgresql /var/log/postgresql /etc/postgresql
    # A purge leaves the users and groups the packages made.
    userdel postgres 2> /dev/null
    cut -d: -f1 /etc/group | LC_ALL=C sort | LC_ALL=C comm -13 "$W/groups" - | while read -r g; do groupdel "$g"; done
    for f in passwd group shadow gshadow; do [ ! -e "$W/$f-" ] || cp -p "$W/$f-" /etc/$f-; done
    umount /mnt/hgt-disk 2> /dev/null
    rmdir /mnt/hgt-disk
    systemctl daemon-reload
    systemctl reset-failed 'postgresql*' > /dev/null 2>&1
}
die() { echo "goal-move: $*" >&2; echo "goal-move result=fail kernel=$(uname -r) reason=\"$*\""; cleanup; exit 1; }
[ "$(id -u)" = 0 ] || { echo "must run as root" >&2; exit 2; }
for d in /var/lib/postgresql /var/log/postgresql /etc/postgresql /mnt/hgt-disk; do [ ! -e $d ] || die "$d is there already"; done
rm -rf /var/tmp/hg-goal-move
mkdir -p "$W"
export DEBIAN_FRONTEND=noninteractive
"$HG" recover --install-unit > /dev/null || die "recover --install-unit failed"
"$E2E/fingerprint.sh" > "$W/before.fp"
dpkg-query -W -f '${Package}\n' | LC_ALL=C sort > "$W/pkgs"
cut -d: -f1 /etc/group | LC_ALL=C sort > "$W/groups"
for f in passwd group shadow gshadow; do [ ! -e /etc/$f- ] || cp -p /etc/$f- "$W/"; done
getent passwd postgres > /dev/null && die "the user postgres is there already"
MADE=1
mkdir /mnt/hgt-disk
truncate -s 1G "$W/disk.img"
mkfs.ext4 -q "$W/disk.img"
mount -o loop "$W/disk.img" /mnt/hgt-disk || die "no loop mount"
apt-get update -qq > "$W/update.out" 2>&1 || die "apt-get update failed"
apt-get install -y -q --no-upgrade postgresql rsync > "$W/install.out" 2>&1 || { tail -n 5 "$W/install.out"; die "the install failed"; }
dpkg-query -W -f '${Package}\n' | LC_ALL=C sort | LC_ALL=C comm -13 "$W/pkgs" - > "$W/new-pkgs"
sql() { (cd / && su postgres -c "psql -Atqc \"$1\""); }
sql "create table t (a text); insert into t select 'row ' || g from generate_series(1, 1000) g" || die "no table made"
[ "$(sql 'select count(*) from t')" = 1000 ] || die "no 1000 rows before the session"
V=$(ls /etc/postgresql)
systemctl stop "postgresql@$V-main.service"
rsync -a /var/lib/postgresql /mnt/hgt-disk/ || die "no first copy"
systemctl start "postgresql@$V-main.service"
sql "create table w as select * from t" || die "no table made after the first copy"
sql checkpoint
CONF=/etc/postgresql/$V/main/postgresql.conf
UNIT=postgresql@$V-main.service
echo "# postgresql $(dpkg-query -W -f '${Version}' postgresql), $UNIT, $(find /var/lib/postgresql -type f | wc -l) files"
sha256sum < "$CONF" > "$W/conf"
"$HG" trace -- bash -ec "
    systemctl stop $UNIT
    rsync -a /var/lib/postgresql /mnt/hgt-disk/
    rm -rf /var/lib/postgresql
    sed -i 's#^data_directory = .*#data_directory = '\''/mnt/hgt-disk/postgresql/$V/main'\''#' $CONF
    systemctl start $UNIT
    cd /
    su postgres -c \"psql -qc 'create table u as select * from t' -c 'select pg_switch_wal()' -c 'create table v as select * from t' -c 'checkpoint'\"" > "$W/session.out" 2>&1 || { tail -n 20 "$W/session.out"; die "the session failed"; }
[ "$(sql 'show data_directory')" = "/mnt/hgt-disk/postgresql/$V/main" ] || die "it does not run in the new place"
[ "$(sql 'select count(*) from t')" = 1000 ] || die "no 1000 rows in the new place"
TX=$(ls /var/lib/hostgraph/tx | LC_ALL=C sort | tail -n 1)
rc=0
"$HG" rollback "${TX##*-}" > "$W/stop.out" 2>&1 || rc=$?
echo "rollback by hand: exit $rc; $(grep '^stopped before' "$W/stop.out")"
[ $rc = 3 ] || die "by hand: exit $rc, want 3"
[ "$(sql 'select count(*) from t')" = 1000 ] || die "the refused rollback changed something"
n=$(find /mnt/hgt-disk/postgresql -type f | wc -l)
(cd /mnt/hgt-disk/postgresql && find . | LC_ALL=C sort) > "$W/there"
rc=0
"$HG" rollback "${TX##*-}" --skip-conflicts > "$W/rollback.out" 2>&1 || rc=$?
echo "rollback --skip-conflicts: exit $rc; $(find /mnt/hgt-disk/postgresql -type f | wc -l) of $n files still on the other disk"
grep -E '^units: |app-data, never|^rolled back' "$W/rollback.out" | cut -c1-200
grep 'which has no copy' "$W/rollback.out" | head -n 2 | cut -c1-220
[ $rc = 4 ] || die "--skip-conflicts: exit $rc, want 4"
echo "removed on the other disk: $(diff "$W/there" <(cd /mnt/hgt-disk/postgresql && find . | LC_ALL=C sort) | sed -n 's/^< //p' | paste -sd ' ')"
sha256sum < "$CONF" | cmp -s - "$W/conf" || die "the configuration is not back"
systemctl stop $UNIT > /dev/null 2>&1
[ ! -e /var/lib/postgresql ] || { find /var/lib/postgresql | head; die "/var/lib/postgresql is there"; }
mv /mnt/hgt-disk/postgresql /var/lib/ || die "the data cannot be moved back"
systemctl reset-failed $UNIT > /dev/null 2>&1
systemctl start $UNIT || { journalctl -u $UNIT -n 12 -o cat --no-pager; die "it does not start with the data moved back"; }
rows=$(sql 'select count(*) from t')
[ "$(sql 'select count(*) from w')" = 1000 ] || die "the table made after the first copy is not whole"
[ "$(sql 'select count(*) from u, v where u.a = v.a')" = 1000 ] || die "a table made in the session is not whole"
echo "moved back and started: $rows rows in $(sql 'show data_directory')"
[ "$rows" = 1000 ] || die "rows are missing"
for how in hostgraph rollback.sh; do
    rm -rf /var/tmp/hg-goal-move/etc
    cp -a /etc/postgresql "$W/etc"
    "$HG" trace -- bash -ec "pg_dropcluster --stop $V main; pg_createcluster $V main -- --data-checksums; echo '# new' >> $CONF" > "$W/session.out" 2>&1 || { tail -n 20 "$W/session.out"; die "dropped and created again: the session failed"; }
    TX=$(ls /var/lib/hostgraph/tx | LC_ALL=C sort | tail -n 1)
    rc=0
    if [ $how = hostgraph ]; then "$HG" rollback "${TX##*-}"; else sh "/var/lib/hostgraph/tx/$TX/rollback.sh"; fi > "$W/again.out" 2>&1 || rc=$?
    echo "dropped and created again, $how: exit $rc; $(grep -c CONFLICT "$W/again.out") conflicts; diff of /etc/postgresql: $(diff -r "$W/etc" /etc/postgresql | wc -l) lines"
    [ $rc = 0 ] || { tail -n 12 "$W/again.out"; die "$how: exit $rc, want 0"; }
    diff -r "$W/etc" /etc/postgresql || die "$how: the old configuration is not back"
done
cleanup
"$E2E/fingerprint.sh" > "$W/after.fp"
diff -u "$W/before.fp" "$W/after.fp" > "$W/fp.diff" || { head -n 30 "$W/fp.diff"; die "the machine is not as before"; }
echo "goal-move result=ok kernel=$(uname -r) tx=$TX"
