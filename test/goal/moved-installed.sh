#!/usr/bin/env bash
# A PostgreSQL that a session installs and whose data directory it then moves
# on the same filesystem keeps its rows when the session is rolled back
# (invariant 6), on a test machine as root, with the distribution's package:
# dpkg makes /var/lib/postgresql itself, as postgresql.dpkg-new and a rename.
# The session installs it, writes 1,000 rows, stops it, `mv
# /var/lib/postgresql /srv/hgt-pg`, changes data_directory, starts it, writes
# 1,000 more and stops it. Its rollback, by hand, unattended and with
# rollback.sh: exit 0, every file of /srv/hgt-pg whole, the package gone. At
# the end the machine is as before (fingerprint.sh).
#
#   bash /root/hostgraph/test/goal/moved-installed.sh [hand|unattended|script]...
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=$HERE/../../zig-out/bin/hostgraph
W=/var/tmp/hg-goal-inst N=/srv/hgt-pg
MADE=
known() { dpkg-query -W -f '${db:Status-Status}' postgresql-common 2> /dev/null | grep -q .; }
cleanup() {
    [ -n "$MADE" ] || return 0
    MADE=
    systemctl stop postgresql > /dev/null 2>&1
    known && apt-get purge -y -q $(cat "$W/new-pkgs") > "$W/purge.out" 2>&1
    rm -rf $N /var/lib/postgresql /var/log/postgresql /etc/postgresql
    userdel postgres 2> /dev/null
    cut -d: -f1 /etc/group | LC_ALL=C sort | LC_ALL=C comm -13 "$W/groups" - | while read -r g; do groupdel "$g"; done
    for f in passwd group shadow gshadow; do [ ! -e "$W/$f-" ] || cp -p "$W/$f-" /etc/$f-; done
    systemctl daemon-reload
    systemctl reset-failed 'postgresql*' > /dev/null 2>&1
}
die() { echo "goal-installed: $*" >&2; echo "goal-installed result=fail kernel=$(uname -r) reason=\"$*\""; cleanup; exit 1; }
[ "$(id -u)" = 0 ] || { echo "must run as root" >&2; exit 2; }
for d in $N /var/lib/postgresql /var/log/postgresql /etc/postgresql; do [ ! -e $d ] || die "$d is there already"; done
known && die "postgresql-common is known to dpkg"
rm -rf /var/tmp/hg-goal-inst
mkdir -p "$W"
export DEBIAN_FRONTEND=noninteractive
"$HG" recover --install-unit > /dev/null || die "recover --install-unit failed"
apt-get update -qq > "$W/update.out" 2>&1 || die "apt-get update failed"
apt-get install -y -q --download-only postgresql > "$W/download.out" 2>&1 || die "the download failed"
"$E2E/fingerprint.sh" > "$W/before.fp"
dpkg-query -W -f '${Package}\n' | LC_ALL=C sort > "$W/pkgs"
cut -d: -f1 /etc/group | LC_ALL=C sort > "$W/groups"
for f in passwd group shadow gshadow; do [ ! -e /etc/$f- ] || cp -p /etc/$f- "$W/"; done
cat > "$W/session.sh" << 'S'
set -e
sql() { (cd / && su postgres -c "psql -qc \"$1\""); }
apt-get install -y -q --no-download postgresql
sql "create table t as select 'row ' || g from generate_series(1, 1000) g"
systemctl stop postgresql
mv /var/lib/postgresql /srv/hgt-pg
sed -i 's|/var/lib/postgresql|/srv/hgt-pg|' /etc/postgresql/*/main/postgresql.conf
systemctl start postgresql
sql "create table u as select 'more ' || g from generate_series(1, 1000) g"
systemctl stop postgresql
S
files() { (cd $N && find . -printf '%p %y %m %U:%G\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k 2); }
[ $# -gt 0 ] || set -- hand unattended script
for how; do
    MADE=1
    "$HG" trace -- bash "$W/session.sh" > "$W/session.out" 2>&1 < /dev/null || { tail -n 20 "$W/session.out"; die "the session failed"; }
    dpkg-query -W -f '${Package}\n' | LC_ALL=C sort | LC_ALL=C comm -13 "$W/pkgs" - > "$W/new-pkgs"
    TX=$(ls /var/lib/hostgraph/tx | LC_ALL=C sort | tail -n 1)
    grep -q '"to":"/var/lib/postgresql"' "/var/lib/hostgraph/tx/$TX/events.jsonl" || die "dpkg did not make /var/lib/postgresql by a rename"
    files > "$W/left"
    rc=0
    case $how in
    hand) "$HG" rollback "$TX" > "$W/rb.out" 2>&1 || rc=$? ;;
    unattended) "$HG" rollback "$TX" --unattended expired > "$W/rb.out" 2>&1 || rc=$? ;;
    script) sh "/var/lib/hostgraph/tx/$TX/rollback.sh" > "$W/rb.out" 2>&1 || rc=$? ;;
    esac
    files > "$W/after" 2> /dev/null
    echo "$how: exit $rc, $(grep -c . "$W/left") lines of $N before, $(grep -c . "$W/after") after: $(cmp -s "$W/left" "$W/after" && echo the same || echo NOT THE SAME)"
    cmp -s "$W/left" "$W/after" || BAD="${BAD:-}${BAD:+; }$how: the data is not whole"
    [ $rc = 0 ] || { grep -E 'CONFLICT|SKIPPED|differ|stopped|rolled' "$W/rb.out" | head -n 8 | cut -c1-220; BAD="${BAD:-}${BAD:+; }$how: exit $rc"; }
    ! known || BAD="${BAD:-}${BAD:+; }$how: postgresql-common is still there"
    cleanup
done
"$E2E/fingerprint.sh" > "$W/after.fp"
diff -u "$W/before.fp" "$W/after.fp" > "$W/fp.diff" || { head -n 30 "$W/fp.diff"; BAD="${BAD:-}${BAD:+; }the machine is not as before"; }
[ -z "${BAD:-}" ] || die "$BAD"
echo "goal-installed result=ok kernel=$(uname -r)"
