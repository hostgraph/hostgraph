# Application data is a matter of the object, not of its path (invariant 6,
# docs/rollback.md -> Application data): what was in such a directory before
# the session, or was made in one, stays application data where the session
# moved or linked it. A rollback removes neither it nor its last name, and
# puts nothing else in its place without --force. Each case by hand,
# with --skip-conflicts, unattended and with --force, by the binary (b) and by
# rollback.sh (s), the two at the same time. /var/lib/cassandra and couchdb are
# the applications (on no test machine), /var/lib/hgt-object-* the new place on
# the same filesystem.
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
ALL="/var/lib/cassandra /var/lib/couchdb /var/lib/hgt-object-b /var/lib/hgt-object-s /var/cache/hgt-object-b /var/cache/hgt-object-s"
for d in $ALL; do [ ! -e $d ] || die "$d exists"; done
CLEANUP_HOOK="chattr -R -i $ALL 2> /dev/null || true; rm -rf $ALL"
gone() { chattr -i $R/n $R/t1 2> /dev/null || true; rm -rf "${D:?}" "${R:?}" "${C:?}" "${E:?}"; }
WHY="application data that the session moved here"
files() { [ ! -e "$1" ] || (if [ -d "$1" ]; then cd "$1"; set -- .; fi; find "$1" -printf '%p %y %m %U:%G\n' | LC_ALL=C sort && find "$1" -type f -exec sha256sum {} + | LC_ALL=C sort -k 2); }
all() { files $D; echo; files $R; echo; files $C; echo; files "$E"; }
prepare() {
    gone
    mkdir -p $D/data $D/notify $D/hints/deep/empty $R/empty $C/sub "$E"
    seq 100 > $D/data/t1
    seq 200 > $D/data/t2
    ln -s data/t1 $D/current
    chown -R 4242:4242 $D
    chmod 700 $D
    seq 50 > $R/t1
    echo other > $R/other
    echo c > $C/sub/c
    echo before > "$E/conf"
    all > "$S/before"
}
session() { # SCRIPT
    hg --risk-zone none -- bash -c "$1; echo new > $E/conf" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session [$1] failed"; }
    T=$(txdir)
    all > "$S/left"
}
roll() { # CASE WANT ARGS...
    local c=$1 want=$2 rc=0 x=rollback.sh
    shift 2
    if [ $how = b ]; then rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || rc=$?
    else
        [ "${1:-}" != --to ] || { x=rollback-to-$2.sh; shift 2; }
        sh "$T/$x" "$@" > "$S/rb.out" 2>&1 || rc=$?
    fi
    all > "$S/after"
    [ $rc = "$want" ] || { bad "$c: exit $rc, want $want"; tail -n 6 "$S/rb.out"; }
}
same() { diff "$S/$2" "$S/after" > "$S/d" || { bad "$1: not as $2"; head -n 8 "$S/d"; }; }
has() { grep -qF -- "$2" "$S/rb.out" || { bad "$1: no line: $2"; tail -n 12 "$S/rb.out"; }; }
conf() { [ "$(cat "$E/conf")" = "$2" ] || bad "$1: the configuration is $(cat "$E/conf")"; }
# try NAME WANT KEEP SAY SCRIPT [TO]: WANT 3: a conflict by hand, 4 otherwise,
# and KEEP (a tree) whole; WANT 0: exit 0 in every way, KEEP whole (none: all
# as before). SAY: a text of the report.
try() {
    local c w keep=$3 to=${6:-}
    for w in "" --skip-conflicts "--unattended expired"; do
        case $how$w in s--un*) continue ;; esac
        [ -z "$to" ] || case $w in --un*) continue ;; esac
        c="$1 ($how ${w:-by hand})"
        prepare
        session "$5"
        [ -z "$keep" ] || files "$keep" > "$S/keep"
        roll "$c" $([ $2 = 3 ] && [ -n "$w" ] && echo 4 || echo $2) $to $w
        [ -z "$4" ] || has "$c" "$4"
        if [ -z "$w" ] && [ $2 = 3 ]; then same "$c" left; continue; fi
        conf "$c" before
        if [ -z "$keep" ]; then same "$c" before; continue; fi
        files "$keep" | diff "$S/keep" - > "$S/d" || { bad "$c: $keep is not whole"; head -n 8 "$S/d"; }
    done
}
# renameat2(RENAME_EXCHANGE)
xchg() { echo "python3 -c 'import ctypes; exit(ctypes.CDLL(None).syscall(316, -100, b\"$1\", -100, b\"$2\", 2))'"; }
force() { # NAME WANT SCRIPT: with --force
    prepare
    session "$3"
    roll "$1 ($how --force)" $2 --force
    conf "$1 ($how --force)" before
}

# 5. The supervisor is killed: no `final` events.
crashed() { # SCRIPT
    rm -f "$S/ready"
    hg --risk-zone none -- bash -c "$1; echo new > $E/conf; touch $S/ready; exec sleep 120" > "$S/session.out" 2>&1 &
    local bg=$! c
    while [ ! -e "$S/ready" ]; do sleep 0.05; done
    T=$(txdir)
    kill -9 "$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['supervisor']['pid'])" "$T/meta.json")"
    c=/sys/fs/cgroup/hostgraph/$(basename "$T")
    [ ! -d "$c" ] || echo 1 > "$c/cgroup.kill"
    wait $bg 2> /dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ ! -d "$c" ] || rmdir "$c" 2> /dev/null || sleep 0.1; done
    all > "$S/left"
}
half() { # b|s
    how=$1 D=$2 R=/var/lib/hgt-object-$1 C=/var/cache/hgt-object-$1 S=$S/$1 E=$E/$1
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
    # Exchanged: swapped back whole, also when the older file was deleted then.
    prepare
    session "$(xchg $D/data/t1 $R/t1); echo x >> $R/t1"
    roll "3 exchanged ($how)" 0
    [ "$(wc -l < $D/data/t1) $(wc -l < $R/t1)" = "101 50" ] || bad "3 exchanged ($how): $(wc -l < $D/data/t1) $(wc -l < $R/t1) lines, want 101 50"
    prepare
    session "$(xchg $D/data $R/empty); echo y > $R/empty/t9; echo x >> $R/empty/t1"
    roll "3 a directory exchanged ($how)" 0
    [ "$(wc -l < $D/data/t1) $(cat $D/data/t9) $(ls -A $R/empty | wc -l)" = "101 y 0" ] || { bad "3 a directory exchanged ($how)"; files $D; files $R; }
    prepare
    session "$(xchg $D/data/t1 $R/t1); rm $D/data/t1"
    roll "3 exchanged, then the older file deleted ($how)" 0
    [ "$(wc -l < $D/data/t1) $(wc -l < $R/t1)" = "100 50" ] || bad "3 exchanged, then the older file deleted ($how): $(wc -l < $D/data/t1) $(wc -l < $R/t1) lines, want 100 50"
    try "3 exchanged, then moved on" 3 $R/n "" "$(xchg $D/data/t1 $R/t1); mv $R/t1 $R/n; rm $D/data/t1"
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
for x in "b /var/lib/cassandra" "s /var/lib/couchdb"; do
    (half $x; no_bad) > "$S/${x%% *}.out" 2>&1 &
done
rc=0
wait -n || rc=1
wait -n || rc=1
cat "$S/b.out" "$S/s.out"
[ $rc = 0 ] || die "see above"
echo "rb-app-object ok"
