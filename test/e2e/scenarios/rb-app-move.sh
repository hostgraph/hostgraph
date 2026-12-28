# Application data from before the session that the session deletes or moves
# to another disk (docs/rollback.md -> Conflicts, invariant 6). `mv` onto
# another filesystem is a copy and a delete: the originals are recorded and
# never restored, so the copy may be the only one. The rollback does not
# remove it: a conflict per file, by name, that --force overrides. By the
# binary (b) and by rollback.sh (s). /var/lib/cassandra is the application
# (on no test machine), a loop-mounted ext4 image the other disk.
# 1. `mv` onto it, a file grown there in the session, one over
#    --max-copy-size: by hand exit 3 and nothing changed; --skip-conflicts
#    and unattended: exit 4, every file there with its content, the
#    configuration back; --force: the copy goes.
#    The empty directories of the moved tree stay too (a database does not
#    start without them), also one two levels deep with no file beside it.
# 2. `cp -a`, then one original deleted (a `mv` killed half way): its copy
#    stays, with everything in the new directory that holds it, a new file
#    beside it too. The other directories of the copy go.
# 3. `cp -a` alone: the copy goes. `mv` within one filesystem: a rename,
#    no conflict; application data is never moved, so it stays, whole, at
#    its new name.
# 4. `rm -rf`: exit 0, and the report says what did not come back, in the
#    dry run too. New directories elsewhere with the names of deleted ones
#    (/etc/postgresql/16/main and /var/lib/postgresql/16/main) are no copy
#    of anything: they go, also with new files in them.
# 5. The other disk has an older copy of every file, or of some (`rsync`
#    yesterday, again today, then `rm`), written over by rename or in place:
#    the same conflict, whatever the older copy: by hand exit 3 and nothing
#    changed; --skip-conflicts and unattended: exit 4, the current content
#    stays; --force: the older content is back. Also with the older copy moved
#    to .bak first. No conflict where the content is the same: a mode changed,
#    the same bytes written again, a link's owner.
# 6. The copy written into an old temp file and renamed to its name: it stays,
#    whole, under that name; the old file's step says that it waits for the
#    rename. A link with another target.
# 7. Any other file that the session wrote to and renamed, and that a person
#    then deleted: --force puts it back, and so does an unattended rollback if
#    it decides who can log in.
# 8. A file of /etc, edited and moved out of it, with the name of a deleted one:
#    where it was before the session says what it is, so it goes back, exit 0.
#    A copy the session made in /etc and moved out is still the copy.
# timeout: 900
source "$E2E/lib.sh"
setup rb-app-move
D=/var/lib/cassandra M=$S/disk R=/var/lib/hgt-moved
[ ! -e $D ] && [ ! -e $R ] || die "$D or $R exists"
gone() { rm -rf "${D:?}" "${R:?}" "${M:?}/cassandra" "${E:?}"; }
m_cleanup() {
    gone
    umount "$M" 2> /dev/null || true
}
CLEANUP_HOOK=m_cleanup
mkdir "$M"
truncate -s 64M "$S/disk.img"
mkfs.ext4 -q "$S/disk.img"
mount -o loop "$S/disk.img" "$M"
# files DIR: every entry with its owner and mode, and every content.
files() { [ ! -e "$1" ] || (cd "$1" && find . -printf '%p %y %m %U:%G\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k 2); }
all() { files $D; echo; files "$M/cassandra"; echo; files $R; echo; files "$E"; }
prepare() {
    gone
    mkdir -p $D/data $D/commitlog $D/notify $D/hints/deep/empty "$E"
    echo 18 > $D/data/VERSION
    seq 100 > $D/data/t1
    seq 200 > $D/data/t2
    head -c 3000000 /dev/urandom > $D/data/big
    echo log > $D/commitlog/c1
    ln -s data/t1 $D/current
    chown -R 4242:4242 $D
    chmod 700 $D
    echo "data=$D" > "$E/conf"
    all > "$S/before"
}
session() { # SCRIPT
    hg --max-copy-size 1M -- bash -c "$1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session [$1] failed"; }
    T=$(txdir)
    all > "$S/left"
}
roll() { # CASE WANT HOW ARGS...: exit code WANT
    local c=$1 want=$2 how=$3 rc=0
    shift 3
    if [ $how = b ]; then rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || rc=$?
    else sh "$T/rollback.sh" "$@" > "$S/rb.out" 2>&1 || rc=$?; fi
    all > "$S/after"
    [ $rc = "$want" ] || { bad "$c: exit $rc, want $want"; tail -n 5 "$S/rb.out"; }
}
same() { diff "$S/$2" "$S/after" > "$S/d" || { bad "$1: not as $2"; head -n 8 "$S/d"; }; }
has() { grep -qF -- "$2" "$S/rb.out" || { bad "$1: no line: $2"; tail -n 20 "$S/rb.out"; }; }
WHY="the session deleted application data that has no copy: this may be the only one, or a part of it"
MOVE="mv $D $M/ && echo data=$M/cassandra > $E/conf && echo row >> $M/cassandra/data/t1"
conf_back() { grep -qx "data=$D" "$E/conf" || bad "$1: the configuration is not back"; }

for how in b s; do
    c="1$how mv"
    prepare
    session "$MOVE"
    files "$M/cassandra" > "$S/copy"
    [ "$(wc -l < "$S/copy")" = 18 ] || die "$c: the session did not move it: $(cat "$S/copy")"
    roll "$c, dry run" 3 $how --dry-run
    same "$c, dry run" left
    has "$c, dry run" "$WHY"
    roll "$c, by hand" 3 $how
    same "$c, by hand" left
    has "$c, by hand" "$WHY"
    has "$c, by hand" "  $D  (app-data, never restored: "
    ways=(--skip-conflicts)
    [ $how = s ] || ways+=("--unattended expired")
    for w in "${ways[@]}"; do
        prepare
        session "$MOVE"
        files "$M/cassandra" > "$S/copy"
        roll "$c $w" 4 $how $w
        files "$M/cassandra" | diff "$S/copy" - > "$S/d" || { bad "$c $w: the copy is not whole"; head -n 8 "$S/d"; }
        conf_back "$c $w"
        has "$c $w" "$WHY"
        has "$c $w" "$M/cassandra/data/big"
    done
    prepare
    session "$MOVE"
    roll "$c --force" 0 $how --force
    [ ! -e "$M/cassandra" ] || bad "$c --force: the copy is still there"
    conf_back "$c --force"

    c="2$how cp, one deleted"
    COPY="cp -a $D $M/ && echo x > $M/cassandra/data/unrelated && rm $D/data/t2 && echo data=$M/cassandra > $E/conf"
    prepare
    session "$COPY"
    roll "$c, by hand" 3 $how
    same "$c, by hand" left
    roll "$c --skip-conflicts" 4 $how --skip-conflicts
    [ "$(cd "$M/cassandra" && find . ! -type d | LC_ALL=C sort | paste -sd " ")" = "./data/VERSION ./data/big ./data/t1 ./data/t2 ./data/unrelated" ] || bad "$c: left of the copy: $(cd "$M" && find cassandra ! -type d | paste -sd ' ')"
    [ "$(sha256sum < "$M/cassandra/data/t2")" = "$(seq 200 | sha256sum)" ] || bad "$c: t2 has another content"
    conf_back "$c"

    prepare
    session "cp -a $D $M/ && echo data=$M/cassandra > $E/conf"
    roll "3$how cp" 0 $how
    same "3$how cp" before
    prepare
    files $D > "$S/copy"
    session "mv $D $R && echo data=$R > $E/conf"
    roll "3$how rename" 0 $how
    files $R | diff "$S/copy" - || bad "3$how rename: not whole at $R"
    conf_back "3$how rename"

    c="4$how rm"
    prepare
    session "rm -rf $D && echo data= > $E/conf"
    roll "$c, dry run" 0 $how --dry-run
    has "$c, dry run" "  $D  (app-data, never restored: 13 paths made, changed or deleted in the session)"
    roll "$c" 0 $how
    has "$c" "  $D  (app-data, never restored: 13 paths made, changed or deleted in the session)"
    conf_back "$c"
    [ ! -e $D ] || bad "$c: something is in $D"
    c="4$how rm, the names again elsewhere"
    prepare
    session "rm -rf $D && mkdir -p $E/app/data $E/app/hints/deep/empty $E/notify && echo x > $E/app/data/new.conf"
    roll "$c" 0 $how
    [ "$(find "$E" | wc -l)" = 2 ] || bad "$c: left: $(find "$E" | paste -sd ' ')"
    # 5.
    OLD=$M/cassandra/data
    older() { # all|some: as prepare, with an older copy on the other disk
        prepare
        mkdir -p "$OLD"
        echo 17 > "$OLD/VERSION"
        seq 50 > "$OLD/t1"
        seq 60 > "$OLD/t2"
        [ $1 = some ] || { rm $D/data/big $D/commitlog/c1; rm -r $D/hints $D/notify $D/commitlog $D/current; }
        chmod 640 "$OLD"/*
        all > "$S/before"
    }
    current() { # CASE: the content the application had when it was deleted
        [ "$(cat "$OLD/VERSION" "$OLD/t1" "$OLD/t2" | sha256sum)" = "$({ echo 18; seq 100; seq 200; } | sha256sum)" ] || bad "$1: the current content is gone: $(head -qn 1 "$OLD/VERSION"; wc -l "$OLD/t1" "$OLD/t2" | paste -sd ' ')"
    }
    for k in "all rename" "some rename" "all inplace" "some inplace" "all bak"; do
        case $k in
        *rename) cp="cp -a \$f $OLD/.x; mv $OLD/.x $OLD/\${f##*/}" ;;
        *inplace) cp="cat \$f > $OLD/\${f##*/}" ;;
        *bak) cp="mv $OLD/\${f##*/} $OLD/\${f##*/}.bak; cp -a \$f $OLD/" ;;
        esac
        c="5$how older copy, $k"
        move="for f in $D/data/*; do $cp; done; rm -rf $D; echo data=$M/cassandra > $E/conf"
        older ${k% *}
        session "$move"
        current "$c, session"
        roll "$c, dry run" 3 $how --dry-run
        roll "$c, by hand" 3 $how
        same "$c, by hand" left
        has "$c, by hand" "$WHY"
        for w in "${ways[@]}"; do
            [ "$w" = --skip-conflicts ] || { older ${k% *}; session "$move"; }
            roll "$c $w" 4 $how $w
            current "$c $w"
            conf_back "$c $w"
            has "$c $w" "$WHY"
        done
        older ${k% *}
        session "$move"
        roll "$c --force" 0 $how --force
        [ "$(cat "$OLD/VERSION")" = 17 ] && [ "$(wc -l < "$OLD/t1")" = 50 ] && [ ! -e "$OLD/t1.bak" ] || bad "$c --force: the older content is not back"
        conf_back "$c --force"
    done
    c="5$how the same content"
    older all
    seq 100 > "$OLD/t1"
    seq 200 > "$OLD/t2"
    all > "$S/before"
    session "chmod 600 $OLD/t1; cp -a $D/data/t2 $OLD/.x; mv $OLD/.x $OLD/t2; rm -rf $D; echo data= > $E/conf"
    roll "$c" 0 $how
    [ "$(stat -c %a:%u "$OLD/t1" "$OLD/t2" | paste -sd ' ')" = "640:0 640:0" ] || bad "$c: $(stat -c %a:%u "$OLD/t1" "$OLD/t2" | paste -sd ' ')"
    conf_back "$c"
    c="5$how a link's owner"
    older some
    ln -s releases/1 "$OLD/current"
    all > "$S/before"
    session "chown -h 4242 $OLD/current; rm -rf $D; echo data= > $E/conf"
    roll "$c" 0 $how
    [ "$(stat -c '%u %N' "$OLD/current")" = "0 '$OLD/current' -> 'releases/1'" ] || bad "$c: $(stat -c '%u %N' "$OLD/current")"
    conf_back "$c"

    # 6.
    for k in "no t1" "an old t1"; do
        c="6$how an old temp file, renamed, $k"
        temp() {
            older some
            echo unfinished > "$OLD/t1.tmp"
            [ "$k" != "no t1" ] || rm "$OLD/t1"
            all > "$S/before"
            session "cp $D/data/t1 $OLD/t1.tmp; mv $OLD/t1.tmp $OLD/t1; rm -rf $D; echo data=$M/cassandra > $E/conf"
        }
        temp
        roll "$c, dry run" 3 $how --dry-run
        roll "$c, by hand" 3 $how
        same "$c, by hand" left
        has "$c, by hand" "$WHY"
        has "$c, by hand" "depends on the conflict at $OLD/t1.tmp"
        ! grep -q "removed after the session" "$S/rb.out" || bad "$c: named as removed after the session"
        for w in "${ways[@]}"; do
            [ "$w" = --skip-conflicts ] || temp
            roll "$c $w" 4 $how $w
            [ "$(sha256sum < "$OLD/t1")" = "$(seq 100 | sha256sum)" ] && [ ! -e "$OLD/t1.tmp" ] || bad "$c $w: the current content is not at its name: $(wc -l "$OLD"/t1* | paste -sd ' ')"
            conf_back "$c $w"
        done
        temp
        roll "$c --force" 0 $how --force
        [ "$(cat "$OLD/t1.tmp")" = unfinished ] && [ "$([ ! -e "$OLD/t1" ] || wc -l < "$OLD/t1")" = "$([ "$k" = "no t1" ] || echo 50)" ] || bad "$c --force: not as before"
    done
    c="6$how a link with another target"
    older some
    ln -s releases/1 "$OLD/current"
    session "ln -sfn releases/2 $OLD/current; rm -rf $D; echo data= > $E/conf"
    roll "$c" 3 $how
    has "$c" "$WHY"
    roll "$c --skip-conflicts" 4 $how --skip-conflicts
    [ "$(readlink "$OLD/current")" = releases/2 ] || bad "$c: $(readlink "$OLD/current")"
    conf_back "$c"

    # 7.
    renamed() {
        prepare
        session "echo x >> $E/conf; mv $E/conf $E/conf.new"
        rm "$E/conf.new"
    }
    c="7$how edited, renamed, then deleted by a person"
    renamed
    roll "$c, by hand" 3 $how
    has "$c, by hand" "missing (removed after the session)"
    roll "$c --force" 4 $how --force
    conf_back "$c --force"
    [ $how = s ] || {
        renamed
        roll "$c, an access file, unattended" 4 b --unattended expired --test-ssh-units hgt-none.socket,hgt-none.service --test-sshd-config "$E/conf"
        conf_back "$c, an access file, unattended"
    }

    # 8.
    outof() { # SCRIPT
        prepare
        mkdir "$R"
        echo setting > "$E/VERSION"
        { files "$E"; files "$R"; } > "$S/before"
        session "$1; rm -rf $D"
    }
    for w in "" "${ways[@]}"; do
        c="8$how a file of /etc moved out of it ${w:-by hand}"
        outof "echo x >> $E/VERSION; mv $E/VERSION $R/VERSION"
        roll "$c" 0 $how $w
        { files "$E"; files "$R"; } | diff "$S/before" - > "$S/d" || { bad "$c: not as before"; cat "$S/d"; }
        c="8$how a copy made in /etc and moved out ${w:-by hand}"
        outof "cp $D/data/t1 $E/t1; mv $E/t1 $R/t1"
        roll "$c" $([ -z "$w" ] && echo 3 || echo 4) $how $w
        has "$c" "$WHY"
        [ "$(sha256sum < "$R/t1")" = "$(seq 100 | sha256sum)" ] || bad "$c: the copy is not whole"
    done
    echo "$how: done"
done
# The JSON has the same directories and counts.
prepare
session "rm -rf $D"
rb "$(basename "$T")" --dry-run --json > "$S/j" 2>&1 || true
python3 -c 'import json, sys; j = json.load(open(sys.argv[1])); assert j["app_data"] == [{"dir": sys.argv[2], "paths": 13}], j.get("app_data")' "$S/j" $D || bad "5: --json"
no_bad
