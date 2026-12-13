#!/usr/bin/env bash
# The phase 2b Goal (docs/phases/phase-2.md -> Goal -> 2b), on a test
# machine as root: `apt-get install -y apache2` in a session with the
# default state dir, then its rollback. Afterwards fingerprint.sh (/etc,
# packages, enabled units, sysctl) equals its output before the install, no
# apache2 process runs and nothing listens on port 80. Prints the real
# output and one `goal-2b ...` result line with the rollback's duration;
# exits non-zero when a check fails. Changes the host (test machines only).
#
#   bash /root/hostgraph/test/goal/apache2.sh
#
# The debs are downloaded before the session (`--download-only`), so the
# session does not depend on the mirror; they stay in apt's cache.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
E2E=$HERE/../e2e
HG=${HG:-$HERE/../../zig-out/bin/hostgraph}
W=/var/tmp/hg-goal-2b
TXD=/var/lib/hostgraph/tx

die() { echo "goal-2b: $*" >&2; echo "goal-2b result=fail kernel=$(uname -r) reason=\"$*\""; exit 1; }
now() { date +%s.%N; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'; }

[ "$(id -u)" = 0 ] || die "must run as root"
[ -x "$HG" ] || die "no binary at $HG"
[ "$(stat -f -c %T /var/tmp)" != tmpfs ] || die "/var/tmp is tmpfs"
if dpkg-query -W -f '${db:Status-Status}' apache2 2> /dev/null | grep -q .; then
    die "apache2 is known to dpkg; purge it first"
fi
rm -rf "$W"
mkdir -p "$W"

"$HG" recover --install-unit > /dev/null || die "recover --install-unit failed"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q --download-only apache2 > "$W/download.out" 2>&1 ||
    { cat "$W/download.out"; die "downloading apache2 failed"; }
"$E2E/fingerprint.sh" > "$W/before.fp"
dpkg-query -W | LC_ALL=C sort > "$W/pkgs-before"
last_before=$(ls "$TXD" 2> /dev/null | LC_ALL=C sort | tail -n 1)

echo "# hostgraph trace -- apt-get install -y apache2"
t0=$(now)
DEBIAN_FRONTEND=noninteractive "$HG" trace -- apt-get install -y -q --no-download apache2 > "$W/session.out" 2>&1 ||
    { tail -n 30 "$W/session.out"; die "the session failed"; }
t1=$(now)
tail -n 3 "$W/session.out"
TX=$(ls "$TXD" | LC_ALL=C sort | tail -n 1)
[ -n "$TX" ] && [ "$TX" != "$last_before" ] || die "no new transaction in $TXD"
pgrep -x apache2 > /dev/null || die "no apache2 process after the install"
ss -Hltn 'sport = :80' | grep -q . || die "nothing listens on port 80 after the install"
npkg=$(LC_ALL=C comm -13 "$W/pkgs-before" <(dpkg-query -W | LC_ALL=C sort) | wc -l)
echo "(session $(secs "$t0" "$t1") s: $npkg packages installed, apache2 running, port 80 open)"

echo "# hostgraph rollback ${TX##*-}"
t2=$(now)
rc=0
"$HG" rollback "${TX##*-}" > "$W/rollback.out" 2>&1 || rc=$?
t3=$(now)
cat "$W/rollback.out"
[ $rc = 0 ] || die "rollback: exit $rc"

# Units the rollback stopped with --no-block (none expected here) and
# apache2's own shutdown: settle first.
timeout 60 systemctl is-system-running --wait > /dev/null 2>&1 || true
"$E2E/fingerprint.sh" > "$W/after.fp"
if ! diff -u "$W/before.fp" "$W/after.fp" > "$W/fp.diff"; then
    head -n 40 "$W/fp.diff"
    die "fingerprint differs from before the install"
fi
pgrep -a -x apache2 && die "an apache2 process runs after the rollback"
ss -Hltn 'sport = :80' | grep -q . && die "port 80 is still in use after the rollback"
dpkg-query -W | LC_ALL=C sort | diff "$W/pkgs-before" - > /dev/null || die "dpkg-query -W differs from before"
[ -z "$(dpkg --audit 2>&1)" ] || die "dpkg --audit is not clean"
paths=$(sed -n 's/.*[ ;]\([0-9][0-9]*\) paths verified.*/\1/p' "$W/rollback.out" | tail -n 1)
echo "goal-2b result=ok kernel=$(uname -r) packages=$npkg session_s=$(secs "$t0" "$t1") rollback_s=$(secs "$t2" "$t3") paths_verified=${paths:-?} tx=$TX"
