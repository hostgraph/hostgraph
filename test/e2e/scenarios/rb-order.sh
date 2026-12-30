# The plan's order holds for what is tried again (invariant 5; docs/rollback.md
# -> Batches): a step related to one that failed waits for it, in the same run
# and in a rerun. The files are on a small ext4 with 1 MiB free, the state
# directory elsewhere; by hand, unattended, rollback.sh.
#   link    two names of one file are removed, a large file is written between:
#           both come back, as one file; the binary needs one run,
#           rollback.sh (no passes) two
#   moved   a directory is renamed and made anew, a file is removed from the renamed one
#   never   the room does not come back: two names of one file, `moved`, two
#           directories that change places, a directory opened to everybody
#           with a file removed from it. Two runs end with exit 1; nothing is in a
#           wrong place or lost, that directory has its mode, and what is unrelated is
#           back: a file elsewhere, a service, a kernel parameter. Then room:
#           exit 0, all as before
#   flags   a directory (and a file) made +i or +a in the session, or +i since
#           before it, also beneath a renamed one: cleared before a file in it goes back. One run in all three
#           ways, exit 0, with the flags as before
source "$E2E/lib.sh"
setup rb-order
[ "$(cat /proc/1/comm)" = systemd ] || skip "needs systemd as PID 1"
command -v mkfs.ext4 > /dev/null || skip "no mkfs.ext4"
source "$E2E/fulldisk.sh"
U=hgt-order K=/proc/sys/vm/dirty_expire_centisecs
[ ! -e /etc/systemd/system/$U.service ] || die "$U.service exists"
VAL=$(cat $K) NEW=2719
o_cleanup() {
    ! mountpoint -q "$M" || chattr -R -i -a "$M" 2> /dev/null || true
    down
    printf '%s' "$VAL" > $K
    systemctl stop $U.service > /dev/null 2>&1 || true
    rm -f /etc/systemd/system/$U.service
    systemctl daemon-reload
}
CLEANUP_HOOK=o_cleanup
printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/$U.service
systemctl daemon-reload
new() { up ext4 60; STATE=$S/st; }
leave() { sync -f "$M"; fallocate -l $(($(stat -f -c '%a * %S' "$M") / 1048576 - 1))M "$M/fill"; sync -f "$M"; }
big() { local f; for f; do head -c 3000000 /dev/urandom > "$f"; done; }
dirs() { find "$M" -mindepth 1 -name lost+found -prune -o -type d -printf '%m %T@ %p\n' | sort -k 3; }
flags() { (cd "$M"; stat -c '%n %a' [dp] [dp]/*; lsattr -d d d/f p/d p/d/f | sed 's/e//'); }
marker() { grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2> /dev/null | head -n 1; }
one() { [ "$(stat -c %i "$M/a")" = "$(stat -c %i "$M/b")" ] || bad "$1: a and b are not one file"; }
misplaced() { # CASE: a file is as before the session or as the session left it, and none it left is lost
    state > "$S/now"
    sort "$S/before" "$S/left" | uniq > "$S/known"; sort "$S/now" | comm -23 - "$S/known" > "$S/d"
    [ ! -s "$S/d" ] || { bad "$1: in a wrong place"; cat "$S/d"; }
    cut -c1-64 "$S/before" | sort -u > "$S/orig"; cut -c1-64 "$S/left" | sort -u | comm -12 - "$S/orig" > "$S/had"
    cut -c1-64 "$S/now" | sort -u | comm -23 "$S/had" - > "$S/d"
    [ ! -s "$S/d" ] || { bad "$1: lost"; grep -f "$S/d" "$S/before"; }
}

for how in hand unattended sh; do
    new; big "$M/a"; ln "$M/a" "$M/b"
    session "link, $how" "rm $M/a; head -c 5000000 /dev/zero > $M/new; rm $M/b"
    leave; roll $how; runs=1
    [ $how != sh ] || { [ $rc = 1 ] || bad "link, sh: exit $rc, want 1"; roll sh; runs=2; }
    back "link, $how"; one "link, $how"
    echo "link, $how: exit $rc in $runs run(s): $(ls "$M" | grep -v 'fill\|lost' | paste -sd' ')"

    new; mkdir "$M/app"; echo keep > "$M/app/keep"; big "$M/app/f"; dirs > "$S/dirs"
    session "moved, $how" "mv $M/app $M/app.old; mkdir $M/app; rm $M/app.old/f"
    state > "$S/left"
    leave; roll $how
    [ $rc = 1 ] || bad "moved, $how: exit $rc, want 1"; misplaced "moved, $how"
    rm "$M/fill"; roll $how; back "moved, $how, room"
    dirs | diff "$S/dirs" - || bad "moved, $how: the directories"
    echo "moved, $how: exit $rc"

    new; mkdir "$M/app" "$M/web" "$M/web.new" "$M/ssh"; chmod 700 "$M/ssh"
    big "$M/a" "$M/app/f" "$M/web/f" "$M/web.new/f" "$M/ssh/key"; ln "$M/a" "$M/b"
    for d in app web web.new ssh; do echo "keep $d" > "$M/$d/keep"; done
    printf '%s' "$VAL" > $K; systemctl start $U.service
    dirs > "$S/dirs"
    session "never, $how" "rm $M/a $M/b; mv $M/app $M/app.old; mkdir $M/app; rm $M/app.old/f; mv $M/web $M/web.old; mv $M/web.new $M/web; rm $M/web/f
        chmod 777 $M/ssh; rm $M/ssh/key; echo changed > $E/f1; systemctl stop $U.service; echo $NEW > $K"
    state > "$S/left"
    leave
    for n in 1 2; do
        roll $how
        [ $rc = 1 ] || bad "never, $how, run $n: exit $rc, want 1"
        [ $n = 2 ] || grep 'FAILED\|SKIPPED' "$S/out" | cut -c1-170 | sed "s/^/never, $how:/"
        misplaced "never, $how, run $n"
        [ "$(stat -c %a "$M/ssh")" = 700 ] || bad "never, $how, run $n: ssh has mode $(stat -c %a "$M/ssh")"
        [ "$(cat "$E/f1")" = "orig 1" ] && [ "$(systemctl is-active $U.service)" = active ] && [ "$(cat $K)" = "$VAL" ] || bad "never, $how, run $n: what is unrelated is not back"
        [ $how = sh ] || [ -n "$(marker)" ] || bad "never, $how, run $n: no marker"
    done
    rm "$M/fill"; roll $how; back "never, $how, room"; one "never, $how"
    dirs | diff "$S/dirs" - || bad "never, $how: the directories"
    [ -z "$(marker)" ] || bad "never, $how: the marker is left"
    echo "never, $how: exit $rc"

    while IFS='|' read -r name pre c; do
        new; mkdir -p "$M/d" "$M/p/d"; echo orig > "$M/d/f"; echo orig > "$M/p/d/f"; chmod 755 "$M/d" "$M/p/d"
        [ -z "$pre" ] || chattr "$pre" "$M/d"
        flags > "$S/flags"
        session "$name, $how" "cd $M; $c"
        flags | diff "$S/flags" - > /dev/null && [ -z "$pre" ] && bad "$name, $how: the session changed no flag or mode"
        ! state | diff "$S/before" - > /dev/null || bad "$name, $how: the session did not change f"
        roll $how; back "$name, $how"
        flags | diff "$S/flags" - || bad "$name, $how: flags or mode"
        echo "$name, $how: exit $rc"
        chattr -R -i -a "$M/d" "$M/p"
    done << EOC
dir +i||echo new > d/f; chattr +i d
dir +a||chattr +a d; echo new >> d/f
file and dir +i||echo new > d/f; chattr +i d/f; chattr +i d
+i before|+i|chattr -i d; echo new > d/f; chattr +i d
mode and +i||echo x > d/f; chmod 777 d; chattr +i d
renamed after||echo x > p/d/f; chattr +i p/d; mv p q
renamed before||mv p q; echo x > q/d/f; chattr +i q/d
EOC
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-order ok"
