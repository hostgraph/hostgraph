# Application data is a property of the object (invariant 6), whatever renames
# and names it has seen (docs/rollback.md -> Application data). Helpers and
# places as in rb-app-object; each case by hand, with --skip-conflicts,
# unattended, by the binary (b) and by rollback.sh (s) at the same time.
# 1. A data directory that dpkg made in the session (`<dir>.dpkg-new`,
#    renamed), then moved: kept, also with a checkpoint after the move, --to 1
#    with rows written since, then everything.
# 2. Made elsewhere (a backup unpacked), moved in, the directory moved.
# 3. Data moved away and back: a new file at the place it left goes.
# 4. A rename that failed (an immutable file) moved nothing: before the
#    checkpoint and in the range. A directory moved to another disk and made
#    anew under its old name. A directory moved out, its parent replaced by the
#    new one: the later renames of directories are no sign of a failed one.
# 5. A file and a directory from elsewhere, moved in and written to, with and
#    without moving them out again: back in their place with what was written.
#    A file of /etc: back with its old content. The same by --to 1 and then
#    everything. In a new directory of the session's on its way: no home of the
#    data, so that directory goes with what else is in it.
# 6. A copy of deleted data in a directory of the session's: what the session
#    makes there after it is kept with it (`cp -a`, `mv` to another disk,
#    `cp -al`).
# 7. A package's file over --max-copy-size, moved in and written to, its package
#    removed: back in its place with what was written, not the version from the
#    kept .deb over it; exit 4, the package's file is not as the package has it.
# timeout: 900
source "$E2E/lib.sh"
setup rb-app-property
ALL="/var/lib/cassandra /var/lib/libvirt /var/lib/hgt-property-b /var/cache/hgt-property-b /var/cache/hgt-property-s"
for d in $ALL /opt/hgt-property /var/lib/cassandra.dpkg-new; do [ ! -e $d ] || die "$d exists"; done
p_cleanup() {
    chattr -R -i $ALL 2> /dev/null || true
    dpkg --purge hgt-property > /dev/null 2>&1 || true
    rm -rf /opt/hgt-property /var/cache/apt/archives/hgt-property_1.0_all.deb
    rm -rf $ALL /var/lib/cassandra.dpkg-new
    umount "$S/b/disk" "$S/s/disk" 2> /dev/null || true
}
CLEANUP_HOOK=p_cleanup
source "$E2E/appobject.sh"
for h in b s; do
    mkdir -p "$S/$h/disk"
    truncate -s 32M "$S/$h/disk.img"
    mkfs.ext4 -q "$S/$h/disk.img"
    mount -o loop "$S/$h/disk.img" "$S/$h/disk"
    rmdir "$S/$h/disk/lost+found"
done
# lines FILE WANT CASE: its content on one line
lines() { [ "$(paste -sd ' ' "$1" 2> /dev/null)" = "$2" ] || bad "$3 ($how): $1 is '$(paste -sd ' ' "$1" 2>&1 | cut -c1-80)', want '$2'"; }
half() { # b|s
    how=$1 D=$2 R=$(dirname $2)/hgt-property-$1 C=/var/cache/hgt-property-$1 S=$S/$1 E=$E/$1
    M=$S/disk STATE=$S/state
    # 1.
    PKG="mkdir $D.dpkg-new; mv $D.dpkg-new $D; mkdir $D/main; echo rows > $D/main/t1; mv $D $R/pg"
    BARE=1
    try "1 made by dpkg, moved" 0 $R/pg "app-data" "$PKG"
    try "1 a checkpoint after the move, --to 1" 0 $R/pg "app-data" "$PKG; $HG_BIN checkpoint c; echo more >> $R/pg/main/t1; echo n > $R/pg/main/t2" "--to 1"
    prepare
    session "$PKG; $HG_BIN checkpoint c; echo more >> $R/pg/main/t1; echo n > $R/pg/main/t2"
    roll "1 --to 1, first" 0 --to 1
    roll "1 everything, second" 0
    lines $R/pg/main/t1 "rows more" "1 second"
    lines $R/pg/main/t2 n "1 second"
    BARE=
    # 2.
    try "2 made elsewhere, moved in, moved" 0 $R/pg "app-data" "mkdir -p $R/tmp/main; echo rows > $R/tmp/main/t1; mv $R/tmp/main $D/main; mv $D $R/pg"
    # 3.
    try "3 moved away and back, a new file there" 0 "" "" "mv $D/data $R/my; mv $R/my $D/data; mkdir $R/my; echo x > $R/my/my.conf"
    # 4.
    FAIL="chattr +i $D/data/t1; mv $D/data/t1 $R/t1; chattr -i $D/data/t1"
    try "4 failed before the checkpoint, --to 1" 0 "" "" "$FAIL; $HG_BIN checkpoint c; echo edited > $R/t1" "--to 1"
    try "4 failed in the range, --to 1" 0 "" "" "$HG_BIN checkpoint c; $FAIL; echo edited > $R/t1" "--to 1"
    try "4 failed" 0 "" "" "$FAIL; echo edited > $R/t1"
    try "4 to another disk, made anew" 0 "" "" "mv $R/empty $M/empty; mkdir $R/empty; echo x > $R/empty/f; mv $C/sub $M/sub; mv $M/sub $C/sub"
    PRE="mkdir $R/empty/data; echo a > $R/empty/data/f"
    try "4 the parent replaced" 0 "" "" "mkdir $R/new; mv $R/empty/data $R/new/data; mv $R/empty $R/old; mv $R/new $R/empty"
    PRE=
    prepare
    session "mkdir $R/new; mv $D/data $R/new/data; mv $D $D.dpkg-new; mv $R/new $D"
    files $D/data > "$S/keep"
    roll "4 the application's parent replaced" 0
    conf "4 the application's parent replaced" before
    [ "$(find $D $D.dpkg-new $R -name t2 -exec sha256sum {} + | cut -d ' ' -f 1)" = "$(seq 200 | sha256sum | cut -d ' ' -f 1)" ] || { bad "4 the application's parent replaced ($how): t2 is not there once"; files $D; files $R; }
    rm -rf $D.dpkg-new
    # 5.
    for out in "" "; mv $D/n $R/out"; do
        c="5 a file from elsewhere${out:+, moved out again}"
        prepare
        session "mv $R/other $D/n; echo more >> $D/n$out"
        roll "$c" 0
        lines $R/other "other more" "$c"
        [ ! -e $D/n ] && [ ! -e $R/out ] || bad "$c ($how): its other name is still there"
        conf "$c" before
        c="5 a directory from elsewhere${out:+, moved out again}"
        prepare
        mkdir $R/backup
        echo b > $R/backup/f
        session "mv $R/backup $D/n; echo more >> $D/n/f; echo n > $D/n/g$out"
        roll "$c" $([ $how = b ] && echo "0 --unattended expired" || echo 0)
        lines $R/backup/f "b more" "$c"
        conf "$c" before
    done
    # In two rollbacks: the first undoes the move, the second must still know.
    PRE="mkdir $R/backup; echo b > $R/backup/f"
    prepare
    session "$HG_BIN checkpoint c; mv $R/other $D/n; echo more >> $D/n; mv $R/backup $D/m; echo more >> $D/m/f"
    roll "5 --to 1, first" 0 --to 1
    for c in "5 everything, second" "5 everything, again"; do
        roll "$c" 0
        lines $R/other "other more" "$c"
        lines $R/backup/f "b more" "$c"
    done
    PRE=
    for out in "" "; mv $D/n $R/out"; do
        c="5 a file of /etc${out:+, moved out again}"
        prepare
        echo old > "$E/f"
        session "mv $E/f $D/n; echo more >> $D/n$out"
        roll "$c" 0
        lines "$E/f" old "$c"
        conf "$c" before
    done
    c="5 by way of a new directory"
    for w in "" "--unattended expired"; do
        [ -z "$w" ] || [ $how = b ] || continue
        prepare
        session "mkdir $R/tmp; mv $R/other $D/w; echo more >> $D/w; mv $D/w $R/tmp/w; echo n > $R/tmp/n"
        roll "$c" 0 $w
        lines $R/other "other more" "$c"
        [ ! -e $R/tmp ] || bad "$c ($how $w): $R/tmp is still there"
        conf "$c" before
    done
    # 6.
    MORE="echo n > \$N/new; mkdir \$N/newdir; echo m > \$N/newdir/f"
    try "6 cp -a" 3 $R/nd "may be the only one" "cp -a $D/data $R/nd; rm -rf $D; N=$R/nd; $MORE"
    try "6 mv to another disk" 3 $M/data "may be the only one" "mv $D/data $M/data; N=$M/data; $MORE"
    try "6 cp -al" 3 $R/nd "" "cp -al $D/data $R/nd; rm -rf $D; N=$R/nd; $MORE"
}
for x in "b /var/lib/cassandra" "s /var/lib/libvirt/images"; do
    (half $x; no_bad) > "$S/${x%% *}.out" 2>&1 &
done
rc=0
wait -n || rc=1
wait -n || rc=1
cat "$S/b.out" "$S/s.out"
[ $rc = 0 ] || bad "one of the halves, see above"
# 7. Not in the halves: there is one dpkg.
O=/opt/hgt-property D=/var/lib/cassandra DEB=/var/cache/apt/archives/hgt-property_1.0_all.deb
mkdir -p "$S/pkg/DEBIAN" "$S/pkg$O"
printf 'Package: hgt-property\nVersion: 1.0\nArchitecture: all\nMaintainer: Hostgraph tests <root@localhost>\nDescription: test package\n' > "$S/pkg/DEBIAN/control"
head -c 2000000 /dev/zero > "$S/pkg$O/seed.db"
echo small > "$S/pkg$O/small"
dpkg-deb --root-owner-group -b "$S/pkg" "$S/hgt-property_1.0_all.deb" > /dev/null
for out in "" "; mkdir -p $O; mv $D/seed.db $O/seed.db"; do
    for how in "" "--unattended expired" rollback.sh; do
        c="7 a package's file${out:+, moved back} (${how:-by hand})"
        dpkg --purge hgt-property > /dev/null 2>&1 || true
        rm -rf $D $O
        mkdir -p $D
        cp "$S/hgt-property_1.0_all.deb" $DEB
        dpkg -i $DEB > /dev/null
        echo before > "$E/conf"
        hg --max-copy-size 1M -- bash -c "mv $O/seed.db $D/seed.db; echo rows >> $D/seed.db; dpkg -r hgt-property$out; echo new > $E/conf" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: the session failed"; }
        T=$(txdir) rc=0
        if [ "$how" = rollback.sh ]; then sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        else rb "$(basename "$T")" $how > "$S/rb.out" 2>&1 || rc=$?; fi
        [ $rc = 4 ] || { bad "$c: exit $rc, want 4"; tail -n 6 "$S/rb.out"; }
        [ "$(tail -c 5 $O/seed.db)" = rows ] && [ "$(stat -c %s $O/seed.db)" = 2000005 ] || bad "$c: seed.db is $(stat -c %s $O/seed.db) bytes: what was written is gone"
        [ "$(cat $O/small)" = small ] && [ ! -e $D/seed.db ] && [ "$(cat "$E/conf")" = before ] || bad "$c: the rest is not back"
        [ "$(dpkg-query -W -f '${db:Status-Status}' hgt-property)" = installed ] || bad "$c: the package is not back"
    done
done
no_bad
echo "rb-app-property ok"
