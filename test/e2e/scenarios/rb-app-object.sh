# Application data is a matter of the object, not of its path (invariant 6,
# docs/rollback.md -> Application data): what was in such a directory before
# the session, or was made in one, stays application data where the session
# moved or linked it. A rollback removes neither it nor its last name, and
# puts nothing else in its place without --force. Each case by hand,
# with --skip-conflicts, unattended and with --force, by the binary (b) and by
# rollback.sh (s), the two at the same time. /var/lib/cassandra and
# libvirt/images are the applications (on no test machine), hgt-object-* beside
# them the new place on the same filesystem: each half has its own parent
# directory, whose times the other must not change.
# 1. Files over older ones: `mv`, `ln -f`; made in the session; over a file the
#    session removed; other links left: the added link goes.
# 2. Links: `cp -al` and `ln`, then the original deleted.
# 3. Directories: moved, with files and directories made in them before and
#    after; over an empty one (cannot be forced), also one of a cache; into one
#    the session made. Exchanges, and immutable files.
# 4. --to 1: moved out of /etc over an older file; moved before the checkpoint.
# 5. A crashed session. 6. A second rollback after the first.
# timeout: 900
source "$E2E/lib.sh"
setup rb-app-object
ALL="/var/lib/cassandra /var/lib/libvirt /var/lib/hgt-object-b /var/cache/hgt-object-b /var/cache/hgt-object-s"
for d in $ALL; do [ ! -e $d ] || die "$d exists"; done
CLEANUP_HOOK="chattr -R -i $ALL 2> /dev/null || true; rm -rf $ALL"
source "$E2E/appobject.sh"
half() { # b|s
    how=$1 D=$2 R=$(dirname $2)/hgt-object-$1 C=/var/cache/hgt-object-$1 S=$S/$1 E=$E/$1
    STATE=$S/state
    mkdir -p "$S"
    # 1.
    try "1 mv over an older file" 3 $R/t1 "$WHY" "mv $D/data/t1 $R/t1"
    try "1 mv over an older file, then rm" 3 $R/t1 "$WHY" "mv $D/data/t1 $R/t1; rm -rf $D"
    try "1 mv over a file of another name" 3 $R/other "$WHY" "mv $D/data/t1 $R/other"
    try "1 ln -f over an older file, then rm" 3 $R/t1 "$WHY" "ln -f $D/data/t1 $R/t1; rm -rf $D"
    try "1 ln -f over an older file" 0 "" "" "ln -f $D/data/t1 $R/t1"
    try "1 made in the session, over an older file" 3 $R/t1 "$WHY" "echo n > $D/data/n; mv $D/data/n $R/t1"
    try "1 over a file the session removed" 3 $R/t1 "" "rm $R/t1; mv $D/data/t1 $R/t1"
    force "1 mv over an older file" 0 "mv $D/data/t1 $R/t1"
    [ "$(wc -l < $R/t1)" = 50 ] || bad "1 ($how --force): the older content is not back"
    # 2.
    try "2 cp -al, then rm" 3 $R/copy "app-data" "cp -al $D $R/copy; rm -rf $D"
    try "2 cp -al" 0 "" "" "cp -al $D $R/copy"
    try "2 ln, then rm" 0 $R/n "app-data" "ln $D/data/t1 $R/n; rm $D/data/t1"
    # Two names, one of them the plan's to take: the dry run knows it, too.
    try "2 two links, then rm" 0 $R/n "app-data" "ln $D/data/t1 $R/n; ln $D/data/t1 $R/n2; rm $D/data/t1"
    try "2 two links, the old name back" 0 "" "app-data" "ln $D/data/t1 $R/n; ln $D/data/t1 $R/n2; rm $D/data/t1; ln $R/n $D/data/t1; rm $R/n $R/n2"
    prepare
    session "ln $D/data/t2 $R/a; mv $R/a $R/t1; mv $D/data/t2 $R/other"
    roll "2 over two older files ($how --dry-run)" 3 --dry-run
    roll "2 over two older files ($how)" 3
    same "2 over two older files ($how)" left
    roll "2 over two older files ($how --skip-conflicts)" 4 --skip-conflicts
    [ "$(cat $R/other)" = other ] && [ "$(sha256sum < $R/t1)" = "$(seq 200 | sha256sum)" ] || bad "2 over two older files ($how): $(wc -l < $R/other) $(wc -l < $R/t1)"
    try "2 made in the session, copied, then rm" 3 $R/n "may be the only one" "echo n > $D/data/n; cp $D/data/n $R/n; rm $D/data/n"
    try "2 a copy named by a link, then rm" 3 $R/t2 "may be the only one" "cp $D/data/t2 $R/x; ln $R/x $R/t2; rm $R/x $D/data/t2"
    try "2 a copy in an old file, named by a link, then rm" 3 $R/t2 "may be the only one" "cat $D/data/t2 > $R/other; ln $R/other $R/t2; rm $R/other $D/data/t2"
    try "2 a link to an unchanged file of a deleted name" 0 "" "" "ln $R/other $R/t2; mv $D/data/t2 $D/data/t3; mv $D/data/t3 $D/data/t2"
    # 3.
    IN="echo x >> t1; chmod 640 t1; echo y > t9; mkdir a; echo z > a/f; mv a b"
    try "3 moved, changed after" 0 $R/new "app-data" "mv $D/data $R/new; cd $R/new; $IN"
    try "3 moved, changed before" 0 $R/new "app-data" "cd $D/data; $IN; mv $D/data $R/new"
    try "3 over an empty directory" 3 $R/empty "$WHY" "mv -T $D $R/empty"
    try "3 made in the session, over an empty directory" 3 $R/empty "$WHY" "mkdir $D/n; echo n > $D/n/f; mv -T $D/n $R/empty"
    try "3 a cache over an empty directory" 3 $R/empty "" "mv -T $C/sub $R/empty"
    try "3 into a new directory" 3 $R/x "" "mkdir $R/x; mv $D $R/x/"
    prepare
    session "mv -T $D $R/empty"
    files $R/empty > "$S/keep"
    roll "3 over an empty directory ($how --force)" 4 --force
    has "3 over an empty directory ($how --force)" "cannot be forced"
    conf "3 over an empty directory ($how --force)" before
    files $R/empty | diff "$S/keep" - || bad "3 over an empty directory ($how --force): not whole"
    # Exchanged: swapped back whole; the older file deleted then: as a `mv` over it.
    prepare
    session "$(xchg $D/data/t1 $R/t1); echo x >> $R/t1"
    roll "3 exchanged ($how)" 0
    [ "$(wc -l < $D/data/t1) $(wc -l < $R/t1)" = "101 50" ] || bad "3 exchanged ($how): $(wc -l < $D/data/t1) $(wc -l < $R/t1) lines, want 101 50"
    prepare
    session "$(xchg $D/data $R/empty); echo y > $R/empty/t9; echo x >> $R/empty/t1"
    roll "3 a directory exchanged ($how)" 0
    [ "$(wc -l < $D/data/t1) $(cat $D/data/t9) $(ls -A $R/empty | wc -l)" = "101 y 0" ] || { bad "3 a directory exchanged ($how)"; files $D; files $R; }
    try "3 exchanged, then the older file deleted" 3 $R/t1 "$WHY" "$(xchg $D/data/t1 $R/t1); rm $D/data/t1"
    try "3 exchanged by three mv" 0 "" "" "mv $D/data/t1 $R/tmp; mv $R/t1 $D/data/t1; mv $R/tmp $R/t1"
    # (The added name is no reason to put the older file over the data.)
    try "3 exchanged, the older file with a second name" 0 "" "" "ln $R/t1 $E/m; $(xchg $D/data/t1 $R/t1)"
    # The older file goes back; the data stays where it was moved.
    ALSO='[ "$(wc -l < $R/t1)" = 50 ] && cmp -s $R/t1 <(seq 50)'
    try "3 exchanged, then moved on" 0 $R/n "app-data" "$(xchg $D/data/t1 $R/t1); mv $R/t1 $R/n; rm $D/data/t1"
    ALSO=
    try "3 a copy exchanged, then rm" 3 $R/t1 "may be the only one" "cp $D/data/t1 $R/c; $(xchg $R/c $R/t1); rm $D/data/t1"
    # Immutable: the data, and the older file it lies over.
    try "3 an immutable data file, moved" 0 $R/n "app-data" "chattr +i $D/data/t1; chattr -i $D/data/t1; mv $D/data/t1 $R/n; chattr +i $R/n"
    case $(lsattr -d $R/n | cut -d ' ' -f 1) in *i*) ;; *) false ;; esac || bad "3 immutable ($how): $(lsattr -d $R/n)"
    try "3 an immutable data file over an older one" 3 $R/t1 "$WHY" "mv $D/data/t1 $R/t1; chattr +i $R/t1"
    try "3 an immutable data file, its last name a link" 0 $R/n "app-data" "ln $D/data/t1 $R/n; rm $D/data/t1; chattr +i $R/n"
    prepare
    chattr +i $R/t1
    session "chattr -i $R/t1; mv $D/data/t1 $R/t1"
    roll "3 over an immutable older file ($how)" 3
    roll "3 over an immutable older file ($how --skip-conflicts)" 4 --skip-conflicts
    [ "$(wc -l < $R/t1)" = 100 ] || bad "3 over an immutable older file ($how): not whole"
    case $(lsattr -d $R/t1 | cut -d ' ' -f 1) in *i*) bad "3 over an immutable older file ($how): the data is immutable now" ;; esac
    force "3 an immutable data file over an older one" 0 "mv $D/data/t1 $R/t1; chattr +i $R/t1"
    [ "$(wc -l < $R/t1)" = 50 ] || bad "3 immutable ($how --force): the older content is not back"
    # 4.
    try "4 --to 1, out of /etc" 3 $R/t1 "" "cp $D/data/t1 $E/t1; $HG_BIN checkpoint c; echo 101 >> $D/data/t1; cat $D/data/t1 > $E/t1; mv $E/t1 $R/t1; rm -rf $D; echo before > $E/conf" "--to 1"
    try "4 --to 1, moved before the checkpoint" 0 $R/new "app-data" "mv $D/data $R/new; cd $R/new; $HG_BIN checkpoint c; $IN; rm t2" "--to 1"
    # 5.
    prepare
    crashed "mv $D/data $R/new; cd $R/new; $IN; mv $D/notify $R/t1.d; ln -f t1 $R/t1; ln t2 $R/n; rm t2"
    files $R > "$S/keep"
    if [ $how = b ]; then roll "5 crashed" 4 --unattended expired; else
        rb "$(basename "$T")" --script > /dev/null
        roll "5 crashed" 4 --skip-conflicts
    fi
    files $R | grep -v ' \./t1$\|^\./t1 ' > "$S/d1"
    grep -v ' \./t1$\|^\./t1 ' "$S/keep" | diff - "$S/d1" || bad "5 crashed ($how): $R is not whole"
    [ $how = b ] || return 0
    # 6. Unattended, then again. t2's name $R/t1 goes: it has another one, its last then.
    prepare
    session "cp -al $D/data $R/copy; mv $D/data $R/new; cd $R/new; $IN; mv t2 $R/t1; mv t9 $R/other; rm -rf $D"
    roll "6 first" 4 --unattended expired
    for w in "" --skip-conflicts; do
        rc=0
        rb "$(basename "$T")" $w > "$S/rb.out" 2>&1 || rc=$?
        [ $rc = 3 ] || [ $rc = 4 ] || { bad "6 again ${w:-by hand}: exit $rc"; tail -n 5 "$S/rb.out"; }
    done
    [ "$(sha256sum < $R/copy/t2)" = "$(seq 200 | sha256sum)" ] && [ "$(wc -l < $R/new/t1)" = 101 ] && [ "$(cat $R/other)" = y ] && [ -e $R/new/b/f ] || { bad "6: the data is not whole"; files $R; }
    conf "6" before
    # Over older files: the first rollback takes $R/t1 back, the name left is
    # the last; the log of the second still knows the one before the mv.
    prepare
    session "ln $D/data/t2 $R/a; mv $R/a $R/other; mv $D/data/t2 $R/t1"
    roll "6 over older files, first" 4 --skip-conflicts
    for w in --dry-run "" --skip-conflicts; do
        roll "6 over older files, again ${w:-by hand}" 3 $w
        has "6 over older files, again ${w:-by hand}" "$WHY"
    done
    [ "$(sha256sum < $R/other)" = "$(seq 200 | sha256sum)" ] || bad "6 over older files: the data is not whole"
    [ "$(wc -l < $R/t1)" = 50 ] || bad "6 over older files: $R/t1 is not back"
}
for x in "b /var/lib/cassandra" "s /var/lib/libvirt/images"; do
    (half $x; no_bad) > "$S/${x%% *}.out" 2>&1 &
done
rc=0
wait -n || rc=1
wait -n || rc=1
cat "$S/b.out" "$S/s.out"
[ $rc = 0 ] || die "see above"
echo "rb-app-object ok"
