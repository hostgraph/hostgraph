# The legs of rb-incomplete (BY=bin) and rb-incomplete-sh (BY=sh), run
# with MODE=settled and kept. A rollback after an incomplete one (docs/notes.md -> A rollback after an
# incomplete one): a session with checkpoint 1; after it somebody is in
# the way of one of its changes; `--to 1 --skip-conflicts` leaves that one
# out (exit 4), by the binary or finished by rollback.sh (`--pending`).
# Then a full rollback, straight from there, never refused:
#   settled  somebody took their change away again: what the session left
#            is expected there: exit 0, no flag, the tree as before
#   kept     it is still there: exit 3 and the path is named; --force: as
#            before the session, exit 0
# Legs: file, new (made after 1), under (made in a directory renamed after
# 1, which goes back: the file moves with it), again (the same, --to 1 once
# more: never "finished"), ren, rendir, repl (replaced by rename), del,
# hard (a hard link; hardfin, hardtwo, hardfar, hardone: after a finished one), big (not saved at 1: --to cannot, a full rollback
# can; bigfull: with no rollback before it), key, mtu, unit (--no-units), start (a start that failed), three
# (--to 2, --to 1, full), resumed (an edit between the interruption and the
# resume is not what the rollback left).
source "$E2E/lib.sh"
setup $NAME_
command -v nsenter > /dev/null || skip "no nsenter"
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
K1=/proc/sys/vm/vfs_cache_pressure K2=/proc/sys/vm/dirty_expire_centisecs
O1=$(cat $K1) O2=$(cat $K2) U=hgt-$NAME_.service
CLEANUP_HOOK='systemctl stop $U 2> /dev/null; rm -f /run/systemd/system/$U; systemctl daemon-reload; echo $O1 > $K1; echo $O2 > $K2'
netns_setup
IFN=hgri
printf '[Unit]\nDescription=Hostgraph e2e\n[Service]\nExecStartPre=/bin/sh -c "[ ! -e %s/nostart ]"\nExecStart=/bin/sleep infinity\n' "$S" > /run/systemd/system/$U
systemctl daemon-reload
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
mtu() { nsrun ip -o link show dev $1 | sed 's/.* mtu \([0-9]*\) .*/\1/'; }
fp() { treefp "$D" --no-mtime . $(for x in $NM; do echo --no-mtime $x; done); }
OPTS=
begin() { # NAME: a fresh tree and host state
    W=$1-$MODE-$BY; D=$S/$W; STATE=$S/state/$W; export STATE; NM=; OPTS=; mkdir -p "$D/d" "$D/h"
    for x in f g x r t d/f d/k h/a; do echo orig > "$D/$x"; done
    find "$D" -exec touch -h -d '2021-03-04 05:06:07.123456789' {} +
    systemctl stop $U; echo 100 > $K1; echo 3000 > $K2
    nsrun ip link del $IFN 2> /dev/null || true; nsrun ip link add $IFN type dummy
}
session() { # BEFORE-1 AFTER-1
    fp > "$S/$W.before"
    nshg $OPTS -- sh -c "cd $D; $1; $HG_BIN checkpoint one > /dev/null; $2" > "$S/$W.trace" 2>&1 || { cat "$S/$W.trace"; bad "$W: session failed"; }
    TX=$(hg_newtx); sleep 0.2
}
run() { # WANT ARGS...: a rollback by the binary
    local want=$1 rc=0; shift
    nsrb "$TX" "$@" > "$S/o" 2>&1 || rc=$?
    sed "s/^/$W $*: /" "$S/o"; [ $rc = "$want" ] || bad "$W $*: exit $rc, want $want"
}
first() { # WANT ARGS...: the first one, by $BY
    local want=$1 rc=0 M SH; shift
    [ $BY = sh ] || { run "$want" "$@"; return; }
    nsrb "$TX" "$@" --test-crash-at before-units > "$S/o" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/o"; bad "$W $*: exit $rc, no kill"; return; }
    M=$(grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* | head -n 1); SH=$(sed -n 's/^rollback_sh=//p' "$M")
    rc=0; nsrun sh "$SH" --pending "$M" > "$S/o" 2>&1 || rc=$?
    sed "s/^/$W $* (script): /" "$S/o"; [ $rc = "$want" ] || bad "$W $* (script): exit $rc, want $want"
    [ ! -e "$M" ] || { bad "$W: marker left"; rm -f "$M"; }
}
asbefore() { fp | diff "$S/$W.before" - > "$S/diff" || { cut -c1-300 "$S/diff"; bad "$W: not as before the session: $(sed -n 's/^\([<>] [^ ]*\) .*/\1/p' "$S/diff" | sort -u | tr '\n' ' ')"; }; }
# finish PATH: the full rollback after it, by MODE
finish() {
    if [ $MODE = settled ]; then run 0; else
        run 3; grep -q "^  .*$1.*CONFLICT" "$S/o" || grep -q "$1" "$S/o" || bad "$W: the conflict on $1 is not named"
        run 0 --force
    fi
    asbefore
    run 0; grep -q "nothing to do" "$S/o" || bad "$W: again: something is left to do"
}
legs() {
    begin file; session "echo one > f; echo one > g" "echo two > f; echo two > g"
    cp -p "$D/f" "$S/keep"; echo admin > "$D/f"
    first 4 --to 1 --skip-conflicts; [ "$(cat "$D/g")" = one ] || bad "$W: g is not as at 1"
    [ $MODE = kept ] || { cat "$S/keep" > "$D/f"; touch -r "$S/keep" "$D/f"; }
    finish "$D/f"

    begin new; session "echo one > g" "echo two > n; echo two > g"
    cp -p "$D/n" "$S/keep"; echo admin > "$D/n"
    first 4 --to 1 --skip-conflicts
    [ $MODE = kept ] || { cat "$S/keep" > "$D/n"; touch -r "$S/keep" "$D/n"; }
    finish "$D/n"

    begin under; NM=d; session "echo one > g" "mv d d2; echo two > d2/n"
    cp -p "$D/d2/n" "$S/keep"; echo admin > "$D/d2/n"
    first 4 --to 1 --skip-conflicts; [ -e "$D/d/n" ] || bad "$W: d did not go back with n"
    [ $MODE = kept ] || { cat "$S/keep" > "$D/d/n"; touch -r "$S/keep" "$D/d/n"; }
    finish "$D/d/n"

    begin again; NM=d; session "echo one > g" "mv d d2; echo two > d2/n"
    cp -p "$D/d2/n" "$S/keep"; echo admin > "$D/d2/n"
    first 4 --to 1 --skip-conflicts
    if [ $MODE = kept ]; then
        run 3 --to 1; ! grep -q "nothing to do\|^rolled back" "$S/o" || bad "$W: --to 1 again says it is finished"
        run 3 --to 1 --skip-conflicts; [ "$(cat "$D/d/n")" = admin ] || bad "$W: somebody's n is gone"
        run 0 --to 1 --force
    else cat "$S/keep" > "$D/d/n"; touch -r "$S/keep" "$D/d/n"; run 0 --to 1; fi
    [ ! -e "$D/d/n" ] || bad "$W: n is still there"
    run 0; asbefore

    if [ $BY = sh ]; then # rollback.sh by hand, twice
        begin hand; NM=d; session "true" "mv d d2; echo two > d2/n"
        [ $MODE = settled ] || echo admin > "$D/d2/n"
        local rc=0; nsrun sh "$STATE/tx/$TX/rollback.sh" --skip-conflicts > "$S/o" 2>&1 || rc=$?
        [ $rc = $([ $MODE = kept ] && echo 4 || echo 0) ] || { sed "s/^/$W: /" "$S/o"; bad "$W: exit $rc"; }
        rc=0; nsrun sh "$STATE/tx/$TX/rollback.sh" > "$S/o" 2>&1 || rc=$?; sed "s/^/$W again: /" "$S/o"
        if [ $MODE = settled ]; then [ $rc = 0 ] || bad "$W again: exit $rc"; asbefore; else
            [ $rc = 3 ] && grep -q " $D/d/n .*CONFLICT" "$S/o" || bad "$W again: exit $rc, $D/d/n not named"
            [ "$(cat "$D/d/n")" = admin ] || bad "$W again: somebody's n is gone"
            run 3; grep -q " $D/d/n .*CONFLICT" "$S/o" || bad "$W: $D/d/n not named"
            [ "$(cat "$D/d/n")" = admin ] || bad "$W: somebody's n is gone"; fi
    fi

    begin ren; session "echo one > r" "mv r r2; echo two > g"
    mv "$D/r2" "$S/$W.away"; [ $MODE = settled ] || echo admin > "$D/r2"
    first 4 --to 1 --skip-conflicts
    [ $MODE = kept ] || { mv "$S/$W.away" "$D/r2"; }
    if [ $MODE = settled ]; then finish; else
        run 3; mv "$S/$W.away" "$D/r2"; run 0; asbefore; fi

    begin rendir; session "echo one > d/f" "mv d d2; echo two > d2/f; echo two > g"
    mv "$D/d2" "$S/$W.away"
    first 4 --to 1 --skip-conflicts; [ "$(cat "$D/g")" = orig ] || bad "$W: g did not go back"
    [ $MODE = settled ] || run 3
    mv "$S/$W.away" "$D/d2"; run 0; asbefore

    begin repl; session "echo one > f" "echo two > new; mv new f; echo two > g"
    cp -p "$D/f" "$S/keep"; echo admin > "$D/f"
    first 4 --to 1 --skip-conflicts
    [ $MODE = kept ] || { cat "$S/keep" > "$D/f"; touch -r "$S/keep" "$D/f"; }
    finish "$D/f"

    begin del; session "echo one > x" "rm x; echo two > g"
    echo admin > "$D/x"
    first 4 --to 1 --skip-conflicts
    if [ $MODE = settled ]; then rm "$D/x"; run 0; asbefore; else
        run 3; [ "$(cat "$D/x")" = admin ] || bad "$W: somebody's x is gone"; rm "$D/x"; run 0; asbefore; fi

    begin hard; NM=h; ln "$D/h/a" "$D/h/b"; session "echo one > h/a" "rm h/b; echo two > h/a; echo two > g"
    cp -p "$D/h/a" "$S/keep"; echo admin > "$D/h/a"
    first 4 --to 1 --skip-conflicts
    [ $MODE = kept ] || { cat "$S/keep" > "$D/h/a"; touch -r "$S/keep" "$D/h/a"; }
    finish "$D/h/a"

    if [ $MODE = settled ]; then
        begin big; OPTS="--max-copy-size 100"; session "head -c 200 /dev/zero > f; echo one > g" "echo two > f; echo two > g"
        first 4 --to 1 --skip-conflicts; [ "$(cat "$D/g")" = one ] || bad "$W: g is not as at 1"
        finish
        # The same with no rollback before it.
        begin bigfull; OPTS="--max-copy-size 100"; session "head -c 200 /dev/zero > f" "echo two > f"
        finish

        # After a finished one: a hard link's name that --to 1 made anew
        # is its own file, known to nothing before 1.
        begin hardfin; NM=h; ln "$D/h/a" "$D/h/b"; session "echo one > h/a" "rm h/b; echo two > h/a"
        first 0 --to 1; [ "$(cat "$D/h/a" "$D/h/b" | tr '\n' ' ')" = "one one " ] || bad "$W: h is not as at 1"
        finish
        begin hardtwo; NM=h; ln "$D/h/a" "$D/h/b"; session "echo one > h/a; chmod 600 h/b" "rm h/a h/b; echo two > g"
        first 0 --to 1; finish
        begin hardfar; NM=h; ln "$D/h/a" "$D/h/b"; session "echo one > h/a" "rm h/b; echo two > g"
        first 0 --to 1; finish
        begin hardone; NM=h; ln "$D/h/a" "$D/h/b"; session "echo one > h/b" "rm h/b; echo two > g"
        first 0 --to 1; finish
    fi

    begin key; session "echo 101 > $K1; echo 3001 > $K2" "echo 102 > $K1; echo 3002 > $K2"
    echo 103 > $K1
    first 4 --to 1 --skip-conflicts; [ "$(cat $K2)" = 3001 ] || bad "$W: $K2 is $(cat $K2)"
    [ $MODE = kept ] || echo 102 > $K1
    finish vfs_cache_pressure; [ "$(cat $K1) $(cat $K2)" = "100 3000" ] || bad "$W: $(cat $K1) $(cat $K2)"

    begin mtu; session "ip link set $IFN mtu 1401" "ip link set $IFN mtu 1402; echo two > g"
    nsrun ip link set $IFN mtu 1300
    first 4 --to 1 --skip-conflicts
    [ $MODE = kept ] || nsrun ip link set $IFN mtu 1402
    finish $IFN; [ "$(mtu $IFN)" = 1500 ] || bad "$W: mtu $(mtu $IFN)"

    if [ $MODE = settled ]; then
        begin unit; session "echo one > g" "systemctl start $U; echo two > g"
        systemctl is-active -q $U || bad "$W: not started"
        [ $BY = sh ] || { nsrb "$TX" --to 1 --no-units > "$S/o" 2>&1 || true; sed "s/^/$W: /" "$S/o"; run 0
            ! systemctl is-active -q $U || bad "$W: $U is still active, and nothing said so"; asbefore; }

        begin start; session "systemctl start $U; echo one > g" "systemctl stop $U; echo two > g"
        touch "$S/nostart"; first 4 --to 1; rm "$S/nostart"
        run 0; ! systemctl is-active -q $U || bad "$W: $U is active"; asbefore

        begin three
        session "echo one > f; echo one > g; echo one > x" "echo two > f; echo two > g; echo two > n; $HG_BIN checkpoint two > /dev/null; echo three > f; echo three > g; echo three > m"
        cp -p "$D/f" "$S/keep"; cp -p "$D/m" "$S/keepm"; echo admin > "$D/f"; echo admin > "$D/m"
        first 4 --to 2 --skip-conflicts; run 4 --to 1 --skip-conflicts
        [ "$(cat "$D/g")" = one ] && [ ! -e "$D/n" ] || bad "$W: g or n not as at 1"
        cat "$S/keep" > "$D/f"; touch -r "$S/keep" "$D/f"; cat "$S/keepm" > "$D/m"; touch -r "$S/keepm" "$D/m"
        run 0; asbefore
    elif [ $BY = bin ]; then
        # The full rollback dies before it changed anything, right after its
        # record exists: what --to 1 left out is still in its plan.
        begin dies; session "echo one > g" "echo two > n; echo two > g"
        cp -p "$D/n" "$S/keep"; echo admin > "$D/n"
        run 4 --to 1 --skip-conflicts; cat "$S/keep" > "$D/n"; touch -r "$S/keep" "$D/n"
        local rc=0; nsrb "$TX" --test-crash-at after-meta > "$S/o" 2>&1 || rc=$?
        [ $rc = 137 ] || bad "$W: exit $rc, no kill"
        run 0; asbefore

        # A directory on the way is a symlink by now: that step's conflict,
        # not the end of every rollback.
        begin sym; mkdir "$D/x.d"; mv "$D/d" "$D/x.d/d"; NM="x.d x.d/d"
        session "echo one > g" "mv x.d/d d2; echo two > d2/n; echo two > g"
        mv "$D/x.d" "$D/y"; ln -s y "$D/x.d"
        run 4 --to 1 --skip-conflicts
        run 3; grep -q "x.d/d.*CONFLICT.*symlink" "$S/o" || bad "$W: the symlink is not named"
        run 4 --skip-conflicts; [ "$(cat "$D/g")" = orig ] || bad "$W: g did not go back"
        rm "$D/x.d"; mv "$D/y" "$D/x.d"; run 0; asbefore

        begin resumed; session "echo one > f; echo one > g" "echo two > f; echo two > g"
        local rc=0; nsrb "$TX" --to 1 --test-crash-at after-rename:0 > "$S/o" 2>&1 || rc=$?
        [ $rc = 137 ] || bad "$W: exit $rc, no kill"
        for v in f g; do [ "$(cat "$D/$v")" != one ] || break; done
        [ "$(cat "$D/$v")" = one ] || bad "$W: no step was done"
        echo admin > "$D/$v"
        run 4 --to 1 --skip-conflicts; [ "$(cat "$D/$v")" = admin ] || bad "$W: somebody's $v is gone (resume)"
        run 3; [ "$(cat "$D/$v")" = admin ] || bad "$W: somebody's $v is gone"
        run 0 --force; asbefore
    fi
}
for MODE in settled kept; do legs; done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "a rollback after an incomplete one goes straight to its target"
