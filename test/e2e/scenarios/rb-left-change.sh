# Exit 4 when a change of the session stays because its original was not
# saved (docs/rollback.md -> Commands): over --max-copy-size, by hand,
# unattended, rollback.sh; the rest goes back, the file is named; also when
# there is nothing else to do. Unattended it is an end: no marker is left. A
# change is: the file is gone, or its size, mtime, mode, owner, group or number of
# names is not what it was (one of two names gone: the other is there). So
# exit 0 for a file that was only opened, for one in /proc, and for one held open
# since before the session ("inherited writable fd"), unless it was removed.
source "$E2E/lib.sh"
setup rb-left-change
bad() { echo "BAD: $*"; touch "$S/bad"; }
roll() {
    rc=0
    case $1 in
    hand) rb "$TX" ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
for how in hand unattended sh; do
    for with in rest alone; do
        rm -f "$E"/*; head -c 4096 /dev/urandom > "$E/large"; echo orig > "$E/small"
        c="echo x > $E/large"; [ $with = alone ] || c="$c; echo y > $E/small"
        hg --max-copy-size 1K -- sh -c "$c"; TX=$(hg_newtx)
        for run in 1 2; do
            roll $how
            [ $rc = 4 ] || { bad "$how, $with, run $run: exit $rc, want 4"; tail -n 4 "$S/out"; }
            grep -qF "$E/large  (original not saved: " "$S/out" || bad "$how, $with, run $run: the file is not named"
        done
        [ "$(cat "$E/small")" = orig ] && [ "$(cat "$E/large")" = x ] || bad "$how, $with: not as expected"
        ! grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2> /dev/null || bad "$how, $with: a marker is left"
    done
    echo before > "$E/log"; echo orig > "$E/small"
    hg -- sh -c "echo line; echo y > $E/small" >> "$E/log"; TX=$(hg_newtx)
    roll $how
    [ $rc = 0 ] && grep -q "inherited writable fd" "$S/out" || { bad "$how, inherited: exit $rc, want 0 and the file named"; tail -n 4 "$S/out"; }
    while read -r want name c; do
        rm -f "$E"/*; head -c 4096 /dev/urandom > "$E/large"; echo orig > "$E/small"; echo before > "$E/log"
        head -c 5000 /dev/urandom > "$E/one"; ln "$E/one" "$E/two"
        c=${c//@/$E}
        if [ "${name#held}" != "$name" ]; then hg --max-copy-size 1K -- sh -c "$c; echo y > $E/small" >> "$E/log"
        else hg --max-copy-size 1K -- sh -c "$c; echo y > $E/small"; fi
        TX=$(hg_newtx)
        roll $how
        [ $rc = $want ] || { bad "$how, $name: exit $rc, want $want"; tail -n 3 "$S/out"; }
        grep -q "original not saved: " "$S/out" || bad "$how, $name: not named"
        [ "$(cat "$E/small")" = orig ] || bad "$how, $name: the rest is not back"
        echo "$how, $name: exit $rc"
    done << EOC
0 proc echo 0 > /proc/self/oom_score_adj
0 opened : >> @/large
4 appended echo x >> @/large
4 removed rm @/large
4 replaced echo x > @/n; mv @/n @/large
4 mode chmod 666 @/large
4 opened-mode : >> @/large; chmod 666 @/large
4 owner chown 65534 @/large
4 group chgrp 65534 @/large
4 name-gone mv @/two @/c; rm @/one
0 opened-linked : >> @/one; ln @/one @/c
0 linked-opened ln @/one @/c; : >> @/one
0 link-and-gone : >> @/one; ln @/one @/c; rm @/c
0 held echo line
4 held-removed rm @/log
EOC
    echo "$how: done"
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-left-change ok"
