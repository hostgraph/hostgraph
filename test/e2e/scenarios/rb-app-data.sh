# Application data is not ours (invariant 6), also in a directory the
# session created: a database it installed. dpkg makes a directory a package
# ships as D.dpkg-new and renames it; what is in it has no earlier name, so it
# is judged by where it is (docs/rollback.md -> The plan).
# 1. A package that, as postgresql-common, ships /var/lib/postgresql and
#    makes a cluster in its postinst (and /var/lib/mariadb, as mariadb-server
#    11.8), installed in a session. A process outside the session adds and
#    changes data during the session and after it (or nobody does). By hand, --skip-conflicts,
#    --force, --unattended expired and rollback.sh, for a session that ended
#    and for one whose supervisor was killed: exit 0, every file of the
#    databases as just before the rollback, the package gone, the report
#    names the directories. An ext4 image is /var/lib there (as in rb-reset).
# 2. The mapping that stays: what a rollback moves back is judged by its
#    earlier name. `mv /etc/app /var/cache/app`, a new file in it; and a
#    created directory that a pre-session one was moved into.
source "$E2E/lib.sh"
setup rb-app-data
PG=/var/lib/postgresql MA=/var/lib/mariadb OWN=/var/lib/hgt-db ST=/var/lib/hgt-state
CACHE=/var/cache/hgt-app
CLEANUP_HOOK='rm -rf "$CACHE" "$CACHE-new"; umount "$S/m" 2>/dev/null'
export HG_BIN S ST PG MA OWN

cat > "$S/on" <<X
#!/bin/sh
set -e
mount --make-rprivate /
mount -o loop "\$1" /var/lib
shift
exec "\$@"
X
on() { unshare -m sh "$S/on" "$@"; }
cat > "$S/data" <<X # the databases: every file and directory
find $PG $MA -type d -printf '%p %y %m %U:%G\n' | LC_ALL=C sort
find $PG $MA ! -type d -printf '%p %y %m %U:%G %s %T@\n' | LC_ALL=C sort
find $PG $MA -type f -exec sha256sum {} + | LC_ALL=C sort
X

D=$S/deb; mkdir -p "$D/DEBIAN" "$D$PG" "$D$OWN"
printf 'Package: hostgraph-testdb\nVersion: 1.0\nArchitecture: all\nMaintainer: none\nDescription: test\n' > "$D/DEBIAN/control"
cat > "$D/DEBIAN/postinst" <<X
#!/bin/sh
set -e
C=$PG/18/main
mkdir -p \$C/global \$C/base/1 $MA
echo 18 > \$C/PG_VERSION; echo control > \$C/global/pg_control; echo opts > \$C/postmaster.opts
for i in 112 113; do echo "table \$i" > \$C/base/1/\$i; done
echo tc > $MA/tc.log; echo ibdata > $MA/ibdata1
chown -R 4242:4242 $PG $MA; chmod 700 \$C $MA; chmod 600 \$C/base/1/*
X
chmod 755 "$D/DEBIAN/postinst"; echo packaged > "$D$OWN/file"
dpkg-deb --root-owner-group --build "$D" "$S/db.deb" > /dev/null
truncate -s 500M "$S/start.img"; mkfs.ext4 -q "$S/start.img"
mkdir "$S/m"; mount -o loop "$S/start.img" "$S/m"
cp -a /var/lib/dpkg "$S/m/dpkg"; umount "$S/m"
# (what of the package database a rollback must put back)
echo 'grep -v "^$" /var/lib/dpkg/status | sha256sum; ls /var/lib/dpkg/info | sha256sum; [ ! -e '"$OWN"' ] || echo '"$OWN"'' > "$S/what"
on "$S/start.img" sh "$S/what" > "$S/before"

# outside TAG: somebody else's data (not of the session's process tree).
cat > "$S/outside" <<X
C=$PG/18/main/base/1
echo "\$1: rows" >> \$C/112; echo "\$1: new table" > \$C/16384.\$1; echo "\$1" > $MA/t.\$1; echo "\$1" >> $MA/ibdata1
X
for kind in quiet ended killed; do # (quiet: nobody else writes there)
    cp --sparse=always "$S/start.img" "$S/$kind.img"
    tail=":"; [ $kind != killed ] || tail='sleep 0.3; /bin/true; kill -9 $PPID; sleep 1'
    during="sh $S/outside during" after="sh $S/outside after"
    hows=("" --skip-conflicts --force "--unattended expired" "sh" "sh --skip-conflicts" "sh --force")
    [ $kind != quiet ] || { during=: after=:; hows=("" sh); }
    on "$S/$kind.img" sh -c "
        (while [ ! -e /var/lib/installed ]; do sleep 0.05; done; $during; touch /var/lib/seen) &
        \"$HG_BIN\" trace --state-dir $ST -- sh -c 'dpkg -i $S/db.deb > /dev/null && touch /var/lib/installed; while [ ! -e /var/lib/seen ]; do sleep 0.05; done; $tail'
        wait; sleep 0.3; $after; sync" > "$S/session.out" 2>&1 || [ $kind = killed ] || { cat "$S/session.out"; die "$kind: the session failed"; }
    TX=$(on "$S/$kind.img" ls "$ST/tx")
    for how in "${hows[@]}"; do
        n="$kind, ${how:-by hand}"
        cp --sparse=always "$S/$kind.img" "$S/c.img"
        rc=0
        on "$S/c.img" bash -c 'tx=$1; shift; rc=0
            sh "$S/data" > "$S/d0"
            if [ "${1:-}" = sh ]; then
                shift
                [ -e "$ST/tx/$tx/rollback.sh" ] || "$HG_BIN" rollback --state-dir "$ST" "$tx" --script > /dev/null
                sh "$ST/tx/$tx/rollback.sh" "$@" || rc=$?
            else "$HG_BIN" rollback --state-dir "$ST" "$tx" "$@" || rc=$?; fi
            sh "$S/data" > "$S/d1" 2>&1; sh "$S/what" > "$S/after"; exit $rc' - "$TX" $how > "$S/rb.out" 2>&1 || rc=$?
        [ $rc = 0 ] || { bad "$n: exit $rc"; grep -m 3 -E 'CONFLICT|SKIPPED' "$S/rb.out" || tail -n 5 "$S/rb.out"; }
        [ "$(wc -l < "$S/d0")" -gt 15 ] || die "$n: the databases are not there before the rollback"
        diff "$S/d0" "$S/d1" > "$S/dd" || { bad "$n: the databases are not as just before the rollback: $(grep -c '^<.* f ' "$S/dd") of $(grep -c ' f ' "$S/d0") files gone or changed"; }
        diff "$S/before" "$S/after" > "$S/dd" || bad "$n: the package is not gone: $(tr '\n' ' ' < "$S/dd")"
        for d in $PG $MA; do grep -q "$d" "$S/rb.out" || bad "$n: the report does not name $d"; done
    done
    grep -h 'app-data, never restored: ' "$S/rb.out" || true
done

for how in binary sh; do
    for c in "mv $E/app $CACHE; echo n > $CACHE/new" "mkdir $E/new; mv $E/app $E/new/app; mv $E/new $CACHE-new; echo n > $CACHE-new/other; echo n > $CACHE-new/app/new"; do
        rm -rf "$E" "$CACHE" "$CACHE-new"; mkdir -p "$E/app/sub"; echo conf > "$E/app/conf"; echo s > "$E/app/sub/s"
        treefp "$E" > "$S/t0"
        hg -- sh -ec "$c" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "2: session [$c] failed"; }
        rc=0
        if [ $how = binary ]; then rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || rc=$?; else sh "$(txdir)/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?; fi
        [ $rc = 0 ] || { bad "2, $how: [$c]: exit $rc"; cat "$S/rb.out"; }
        treefp "$E" | diff "$S/t0" - || bad "2, $how: [$c]: /etc is not as before the session"
        [ ! -e $CACHE ] && [ ! -e $CACHE-new ] || bad "2, $how: [$c]: left in /var/cache"
    done
done
no_bad
