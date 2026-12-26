#!/usr/bin/env bash
# A database server installed in a session keeps its data (invariant 6), on a
# test machine as root, with the real package and the default state dir:
# `apt-get install -y PKG` in a session; after its end a table with rows; its
# rollback by hand: exit 0, no file of the data directory missing, the rows in
# it, the package and everything else as before (fingerprint.sh). The rollback
# stops the server, so the data is compared after that stop: by name with what a
# stop and a start without a rollback leave, and by the rows in the table's own file
# (written out at that stop). The rollback's file steps start only when the
# server is down (docs/rollback.md -> Units, item 1; for PostgreSQL also by
# time, pgwatch.py), and no unit is failed after it that was not before.
# Then the script removes the data it made. Changes the host (test machines
# only).
#
#   [FIXED=BINARY] bash /root/hostgraph/test/goal/databases.sh postgresql|mariadb-server
set -uo pipefail
PKG=${1:?package}
HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=${HG:-$HERE/../../zig-out/bin/hostgraph}
W=/var/tmp/hg-goal-db
TXD=/var/lib/hostgraph/tx
ROW=hgtrow$$x$(date +%s)
die() { echo "goal-db: $*" >&2; echo "goal-db package=$PKG result=fail kernel=$(uname -r) reason=\"$*\""; cleanup; exit 1; }
DATA="/var/lib/postgresql /var/lib/mysql /var/lib/mariadb"
MADE=
profiles() { sed 's/ ([a-z]*)$//' /sys/kernel/security/apparmor/profiles 2> /dev/null | LC_ALL=C sort; }
cleanup() { # only what the script made: it starts with none of them there
    [ -n "$MADE" ] || return 0
    # A session not rolled back yet: a purge alone leaves the user and /etc.
    # (A run that shows an old version's fault: FIXED, a binary without it.)
    dpkg-query -W -f '${db:Status-Status}' $PKG 2> /dev/null | grep -q . && [ -n "${TX:-}" ] &&
        { "${FIXED:-$HG}" rollback "${TX##*-}" --force > "$W/fixed.out" 2>&1 || cat "$W/fixed.out"; }
    dpkg-query -W -f '${db:Status-Status}' $PKG 2> /dev/null | grep -q . && [ -s "$W/new-pkgs" ] && apt-get purge -y -q $(cat "$W/new-pkgs") > "$W/purge.out" 2>&1
    rm -rf $DATA /var/log/postgresql /var/log/mysql
    # The AppArmor profile the package loaded stays in the kernel (docs/notes.md
    # -> Known gaps): the next install's mariadb-install-db is refused by it.
    profiles | LC_ALL=C comm -13 "$W/profiles" - | while read -r x; do printf %s "$x" > /sys/kernel/security/apparmor/.remove; done
}
[ "$(id -u)" = 0 ] || { echo "must run as root" >&2; exit 2; }
for d in $DATA /var/log/postgresql /var/log/mysql; do [ ! -e $d ] || die "$d is there already"; done
dpkg-query -W -f '${db:Status-Status}' $PKG 2> /dev/null | grep -q . && die "$PKG is known to dpkg"
rm -rf "$W"; mkdir -p "$W"
"$HG" recover --install-unit > /dev/null || die "recover --install-unit failed"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq > "$W/update.out" 2>&1 || { tail -n 5 "$W/update.out"; die "apt-get update failed"; }
apt-get install -y -q --download-only $PKG > "$W/download.out" 2>&1 || { tail -n 5 "$W/download.out"; die "the download failed"; }
failed_units() { systemctl list-units --all --failed --plain --no-legend --full | awk '{print $1}' | LC_ALL=C sort; }
failed_units > "$W/failed-before"
"$E2E/fingerprint.sh" > "$W/before.fp"
dpkg-query -W -f '${Package}\n' | LC_ALL=C sort > "$W/pkgs"
profiles > "$W/profiles"
MADE=1
"$HG" trace -- apt-get install -y -q --no-download $PKG > "$W/session.out" 2>&1 || { tail -n 20 "$W/session.out"; die "the session failed"; }
dpkg-query -W -f '${Package}\n' | LC_ALL=C sort | LC_ALL=C comm -13 "$W/pkgs" - > "$W/new-pkgs"
TX=$(ls "$TXD" | LC_ALL=C sort | tail -n 1)
case $PKG in
postgresql)
    (cd / && su postgres -c "psql -qc \"create table t (a text)\" -c \"insert into t select '$ROW-' || (1000 + g) || '#' from generate_series(1, 1000) g\"") || die "no table made"
    TABLE=$(cd / && su postgres -c "psql -Atc \"select setting || '/' || pg_relation_filepath('t') from pg_settings where name = 'data_directory'\"") ;;
mariadb-server)
    mariadb -e "create database hgt; use hgt; create table t (a text); insert into t select concat('$ROW-', 1000 + seq, '#') from seq_1_to_1000" || die "no table made"
    TABLE=$(mariadb -Ne "select @@datadir")hgt/t.ibd ;;
esac
[ -f "$TABLE" ] || die "no table file: $TABLE"
DIR=$(for d in $DATA; do [ -d $d ] && echo $d; done)
files() { find $DIR -printf '%p %y %m %U:%G\n' | LC_ALL=C sort; }
# What is there after a stop of the server's own, without a rollback.
files > "$W/data-running"
case $PKG in postgresql) unit=$(systemctl list-units --plain --no-legend 'postgresql@*' | awk '{print $1}') ;; *) unit=mariadb.service ;; esac
systemctl stop $unit || die "$unit does not stop"
files > "$W/data-stopped"
systemctl start $unit || die "$unit does not start again"
# (A start removes files too: PostgreSQL's pg_internal.init, a cache.)
files > "$W/data-started"
LC_ALL=C comm -12 "$W/data-stopped" "$W/data-started" > "$W/data-before"
echo "(its own stop removes: $(LC_ALL=C comm -23 "$W/data-running" "$W/data-stopped" | sed 's/ .*//; s/.*\///' | tr '\n' ' '); its start: $(LC_ALL=C comm -23 "$W/data-stopped" "$W/data-started" | sed 's/ .*//; s/.*\/main\///' | tr '\n' ' '))"
echo "# $PKG $(dpkg-query -W -f '${Version}' $PKG) in $(echo $DIR): $(wc -l < "$W/data-before") paths; hostgraph rollback ${TX##*-}"
rc=0 watch=
if [ $PKG = postgresql ]; then
    PGLOG=$(ls /var/log/postgresql/*.log)
    python3 "$HERE/pgwatch.py" watch "$W/watch" postgres &
    watch=$!
    sleep 0.3
fi
"$HG" rollback "${TX##*-}" > "$W/rollback.out" 2>&1 || rc=$?
[ -z "$watch" ] || { kill $watch; wait $watch; }
failed_units > "$W/failed-after"
echo "failed units before the session: $(paste -sd ' ' "$W/failed-before" | grep . || echo none); after the rollback: $(paste -sd ' ' "$W/failed-after" | grep . || echo none)"
grep -E '^units: stopped|app-data, never restored|^packages: |CONFLICT|SKIPPED|^stopped before|^rolled back' "$W/rollback.out" | cut -c1-220 | head -n 12
files > "$W/data-after" 2> /dev/null
LC_ALL=C comm -23 "$W/data-before" "$W/data-after" > "$W/missing"
echo "after it: $(wc -l < "$W/data-after") paths, $(wc -l < "$W/missing") of those before missing or with another owner or mode"
head -n 5 "$W/missing"
rows=$(grep -aoE "$ROW-[0-9]{4}#" "$TABLE" 2> /dev/null | sort -u | wc -l)
echo "rows found in the table's file $TABLE: $rows of 1000"
[ -z "$watch" ] || python3 "$HERE/pgwatch.py" order "$W/watch" "$TXD/$(ls "$TXD" | LC_ALL=C sort | tail -n 1)" "$PGLOG" || BAD="files went while the server ran, or it was not stopped by its own command"
cmp -s "$W/failed-before" "$W/failed-after" || BAD="${BAD:-}${BAD:+; }a failed unit is left"
[ $rc = 0 ] || die "rollback: exit $rc"
[ ! -s "$W/missing" ] || die "files of the database are missing"
[ "$rows" = 1000 ] || die "rows are missing"
timeout 60 systemctl is-system-running --wait > /dev/null 2>&1 || true
dpkg-query -W -f '${db:Status-Status}' $PKG 2> /dev/null | grep -q . && die "$PKG is still known to dpkg"
[ -z "${BAD:-}" ] || die "$BAD"
cleanup
"$E2E/fingerprint.sh" > "$W/after.fp"
diff -u "$W/before.fp" "$W/after.fp" > "$W/fp.diff" || { head -n 30 "$W/fp.diff"; die "the machine is not as before"; }
echo "goal-db package=$PKG result=ok kernel=$(uname -r) tx=$TX"
