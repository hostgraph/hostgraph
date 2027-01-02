# The four rules of docs/rollback.md -> What exit 0 means, on hard links and renamed
# directories: whether a call of the session failed is decided once; the end is
# recorded where the object is now; a file's last name goes only when what it holds
# is known; "done" is said of a name, not of an object. `o` and `o2` are one file
# before the session. Left of an @: before the checkpoint, right of it: after; with an
# @ the rollback is `--to 1` and then the full one. By hand, unattended and by
# rollback.sh (after `--to 1`: the full rollback killed at its start and finished by
# its own `rollback.sh --pending`).
#   edit  somebody writes the file after the session (or between the rollbacks): it
#         stays, exit 3 by hand, 4 unattended (3 after --to 1, if nothing
#         else is left to do); without the edit as `back`
#   skip  the same with --skip-conflicts by hand, and by rollback.sh
#   back  exit 0, every name with its content, mode and i/a flags as before
#         (from `mkdir t; mv o t/f` on: sessions whose rollback was refused although
#         nobody had edited anything)
#   every as `back`, and also every mtime, link count and link target
#   kept  the same of a file the session (or --to 1) only moved or gave a name: the edit
#         is at its own name afterwards, exit 0
#   moved somebody writes the file after the session: it goes home with the edit in it,
#         and the report says so; exit 0, as for a plain `mv`
#   name  as `every` by the binary (by the file's handle); by rollback.sh exit 4, and the
#         report names the file: a name of it that the log never mentions may still hold
#         what the session changed
#   again exit 0, and the rollback rolled back: exit 0, as the session left it
# timeout: 600
source "$E2E/lib.sh"
setup rb-names
W=$S/w PENDING=/var/lib/hostgraph/pending
STRAY="had another name, which the log never mentions"
FMT='%p %y %m %U %G\n'
all() { (cd "$W"; find . -printf "$FMT" | sort; find . -type f -exec sha256sum {} + | sort -k 2; flags); }
flags() { find . \( -type f -o -type d \) -exec lsattr -d {} + | awk '{ gsub(/[^ia]/, "", $1); if ($1 != "") print }' | sort; }
new() { # CASE
    local f; TO=
    [ ! -d "$W" ] || chattr -R -ia "$W" # (left by a failed run)
    rm -rf "$W"; mkdir -p "$W/d/sub" "$W/dd"
    for f in s x o d/k dd/q d/sub/h; do echo "orig $f" > "$W/$f"; done
    case $1 in "mv a q"*) mkdir -p "$W/a/s" ;; esac
    ln "$W/o" "$W/o2"
    find "$W" -depth -exec touch -h -d '2024-05-06 07:08:09.123456789' {} +
    all > "$S/before"; opts=
    case $1 in
    *" @ "*) TO=1; set -- "${1%% @ *}; $HG_BIN checkpoint one; ${1#* @ }" ;;
    esac
    (cd "$W"; hg --risk-zone none -- sh -c "$1; true") > "$S/session" 2>&1 || { cat "$S/session"; die "$c: the session failed"; }
    TX=$(hg_newtx); all > "$S/left"
    [ -n "$TO" ] || return 0
    rc=0; rb "$TX" --to 1 > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] || { bad "$how, $c: --to 1: exit $rc"; tail -n 4 "$S/out" | cut -c1-200; }
}
roll() {
    local m; rc=0
    case $how$TO in
    hand*) rb "$TX" $opts ;;
    unattended*) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" $opts ;;
    sh1)
        rb "$TX" $opts --test-crash-at after-wal:1 || rc=$?
        m=$(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null) || m=
        if [ $rc = 137 ] && [ -n "$m" ]; then rc=0; sh "$STATE/tx/${m##*/}/rollback.sh" --pending "$m"; fi
        ;;
    esac > "$S/out" 2>&1 || rc=$?
}
as() { # before|left
    [ $rc = 0 ] || { bad "$how, $c: exit $rc, want 0"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
    all | diff "$S/$1" - > "$S/d" || { bad "$how, $c: not as $1 (exit $rc)"; head -n 6 "$S/d" | cut -c1-140; }
}
while IFS='|' read -r kind c f; do
    case $kind in every | name) FMT='%p %y %m %U %G %n %T@ %l\n' ;; esac
    for how in hand unattended sh; do
        new "$c"
        case $kind in
        back | every) roll; as before ;;
        moved)
            roll; as before
            new "$c"; echo somebody > "$W/$f"; roll
            [ $rc = 0 ] && [ "$(cat "$W/x")" = somebody ] && grep -q "moved back with changes made after the session" "$S/out" ||
                bad "$how, $c, $f edited: exit $rc, want 0, the edit at its own name, and a word about it"
            ;;
        again)
            [ $how != sh ] || continue # (it keeps no log)
            roll; as before
            TX=$(ls "$STATE/tx" | sort | tail -n 1); how2=$how; how=hand; roll; as left; how=$how2
            ;;
        kept)
            roll; as before
            [ "$how$TO" != sh1 ] || continue # (as for edit)
            new "$c"; echo somebody > "$W/$f"; roll
            [ $rc = 0 ] && grep -rqx somebody "$W" || bad "$how, $c, $f edited: exit $rc, want 0 and the edit"
            ;;
        name)
            roll
            [ $how = sh ] || { as before; continue; }
            [ $rc = 4 ] && grep -q "/$f: .*$STRAY" "$S/out" || { bad "$how, $c: exit $rc, want 4 and $f named"; tail -n 4 "$S/out" | cut -c1-200; }
            ;;
        edit)
            roll; as before
            [ "$how$TO" != sh1 ] || continue # (a conflict: nothing starts, nothing to kill)
            new "$c"; echo somebody > "$W/$f"; roll
            want=3; [ $how != unattended ] || want=4
            [ $how$TO$rc != unattended13 ] || want=3 # (nothing else was left to do)
            [ $rc = $want ] || bad "$how, $c, $f edited: exit $rc, want $want"
            grep -rqx somebody "$W" || bad "$how, $c, $f edited: the edit is gone (exit $rc)"
            ;;
        skip)
            [ $how != unattended ] || continue # (it always skips)
            new "$c"; echo somebody > "$W/$f"; opts=--skip-conflicts; roll
            [ $rc = 3 ] || [ $rc = 4 ] || bad "$how, $c, $f edited, --skip-conflicts: exit $rc, want 3 or 4"
            grep -rqx somebody "$W" || bad "$how, $c, $f edited, --skip-conflicts: the edit is gone (exit $rc)"
            ;;
        esac
    done
    FMT='%p %y %m %U %G\n'
done << 'EOC'
edit|echo a > n; ln n n3; rm n|n3
edit|echo a > d/k; mv d d2; mv -T d2 dd|d2/k
kept|ln x x3 @ rm x|x3
edit|echo 1 > d/k @ mv d d2; rm d2/k|d/k
skip|echo 1 > d/k @ mv d d2; rm d2/k|d/k
edit|echo 1 > d/f @ mv d d2; rm d2/f|d/f
edit|echo 1 > d/k; mkdir e @ $HG_HELPER rename-exchange d e; rm e/k|d/k
skip|echo 1 > d/k; mkdir e @ $HG_HELPER rename-exchange d e; rm e/k|d/k
kept|mkdir e; mv o e/y @ $HG_HELPER rename-exchange d e; echo 32 > d/y; rm d/y; rm o2|e/y
edit|ln -f d/k o; chmod 600 o; mv o2 o|d/k
back|mv s x3 @ ln x3 s
back|chmod 600 o2; rm o
back|chmod 600 o2; rm o; ln o2 o
back|echo 57 > o2; mv o d/sub/g; ln d/sub/g o; rm -rf d
back|mv o n; mv o2 s; ln s o
back|mv o2 d/f; ln d/f d/n; chmod 600 d/n; rm d/n
back|ln o d/sub/s; mv -T d/sub d; mv -T d e
back|echo a > n; ln n t; mv t n3
back|rm o; mv o2 x
back|mv o a; mv o2 o; rm a
back|chmod 600 o2; rm o; mv o2 z
back|chmod 600 o2; mv o a; rm a; mv o2 z
back|ln -f x o2 @ ln -f s o2
back|ln -f x o2 @ mkdir e; mv o2 e/f; rm e/f
back|ln -f o2 x @ ln -f o2 f; mv s x; echo 90 > f
back|mkdir t; mv o t/f; rm -r t
back|mkdir t; mv t u; rm -r u
back|mkdir t; mv x t/x; mv t/x x; rmdir t
back|mkdir t; mv x t/x; mv s t/s; mv t/x s; rm -r t
back|mkdir t; mv o t/a; mv o2 t/b; mv t/a o2; mv t/b o; rmdir t
back|mkdir t; ln x t/x; mv t/x s; rmdir t
back|mkdir t; $HG_HELPER rename-exchange d t; rm t/k
back|mkdir t; mv d t/d; mv t/d/k z; mv t/d q; rmdir t
back|ln x f; $HG_HELPER rename-exchange f s; rm s
back|echo 24 > d/y @ $HG_HELPER rename-exchange d/y o2; rm o2
back|true @ ln s d/n; rm d/n
back|echo 1 > t; mkdir d/e; mv t d/e/s
back|mkdir t; mkdir d/e; mv t d/e/s
back|rm -r d; mkdir d
back|mv d z; echo 1 > t; mv t d
back|rm -r d; echo 1 > t; mv t d
back|rm x; mkdir t; mv -T t x
back|rm -r dd; echo a > n; ln n dd; rm dd
back|mkdir t; mv dd t/a; mv d t/b; rm t/b/k; mv t/a d; mv t/b dd; rmdir t
back|ln o2 d/t; mv d/t d/k @ rm d/k
back|ln o2 d/n @ rm d/n; ln o2 d/n
back|mkdir t; mv s t/h; echo new > n; $HG_HELPER rename-exchange x n; rm x; mv t/h x; rm -r t
back|mkdir t e; mv d/k t/k; mv d e/d; mv t/k x; rmdir t
back|mv o2 f @ ln -f f d/f; ln -f d/f o2; chmod 600 f; ln -f d/f o2
back|ln o2 d/n @ echo 69 > o2; mv d/k o
back|chmod 600 o; rm o @ mv o2 d/f
back|echo 17 > o2; rm o2 @ rm o
back|chmod 600 o @ rm o; echo 62 > o2
back|mv a q; touch q/s/new; chattr +i q/s
back|mv a q; mkdir q/s/m; echo z > q/s/m/z; chattr +i q/s/m
again|mv o c; rm o2
again|rm o2; rm o
again|rm o2; mv o c
again|mv o c; ln -f c o2
again|mkdir e; mv e d/e; mkdir d/e/s; mv d/e/s e
again|mv dd d/e; mkdir d/e/s; mv d/e/s dd
moved|ln x x3; rm x|x3
moved|mv x d/x; ln d/x x3; rm d/x|x3
every|mv d d2; ln -s d2 d
every|rm -r d; ln -s dd d
every|mv d/k dd/k; rm -r d; ln -s dd d
every|mkdir sv; mv d/k sv; rm -r d; mkdir d; mv sv/k d; rmdir sv
every|mkdir sv; mv d sv/d; mkdir d; echo n > d/new; mv sv/d/k d/k; rm -r sv
every|mkdir sv; mv x sv/x; echo n > x; rm -r sv
every|mkdir t; mv d/k t/k; mv d e/d; mv t/k x; rmdir t
every|mkdir d2; mv d d2/d; mv d2 d; mv d/d/sub d/sub
every|mv d d2; cp s d2/sub/h
every|mv d d2; mkdir -p d/sub; cp s d2/sub/h
every|mkdir e; $HG_HELPER rename-exchange o2 x; mv o e/f
name|echo 11 > o; rm o|o
EOC
# A rollback that moved a directory writes where its files are then: an edit there,
# after it, is kept by a rollback of that rollback.
c="mv d d2; rm d2/f"
for how in hand unattended; do
    TO=; echo a > "$S/a"; rm -rf "$W"; mkdir -p "$W/d"; echo "orig f" > "$W/d/f"
    (cd "$W"; hg --risk-zone none -- sh -c "$c") > "$S/session" 2>&1
    TX=$(hg_newtx); roll 2> /dev/null; [ $rc = 0 ] || bad "$how, $c: exit $rc"
    TX=$(ls "$STATE/tx" | sort | tail -n 1)
    echo somebody > "$W/d/f"; roll
    want=3; [ $how != unattended ] || want=4
    [ $rc = $want ] && [ "$(cat "$W/d/f" "$W/d2/f" 2> /dev/null)" = somebody ] || bad "$how, a rollback of the rollback of $c, d/f edited: exit $rc, want $want and the edit"
done
# One name of a file can go back, at the other one is somebody's file now: the step is
# not done because the file is at its first name.
c="mv o p; mv o2 p2"
for how in hand unattended sh; do
    new "$c"; rm "$W/p2"; echo somebody > "$W/p2"; roll
    want=3; [ $how != unattended ] || want=4
    [ $rc = $want ] && [ "$(cat "$W/p2")" = somebody ] && [ ! -e "$W/o2" ] || bad "$how, $c, p2 replaced: exit $rc, want $want"
done
how=hand
new "$HG_BIN checkpoint one; $c"; rm "$W/p2"; echo somebody > "$W/p2"
for x in "4 --to 1 --skip-conflicts" 3; do
    rc=0; rb "$TX" ${x#?} > "$S/out" 2>&1 || rc=$?
    [ $rc = ${x%% *} ] && [ "$(cat "$W/p2")" = somebody ] || { bad "$c, p2 replaced, rollback${x#?}: exit $rc, want ${x%% *}"; tail -n 3 "$S/out"; }
done
# A second name where nothing is ever restored stays (a log is evidence); where it was
# the file's before the session, the plan comes to an end too.
L=/var/log/hgt-rb-names K=/var/cache/hgt-rb-names
CLEANUP_HOOK='rm -f "$L".* "$K"'
for how in hand unattended sh; do
    TO=; c="echo a > n; ln n $L.1"; rm -f $L.*; new "$c"; roll; as before
    [ "$(cat $L.1)" = a ] || bad "$how, $c: the log is gone"
    c="echo 1 >> x; ln s $K; ln -f s $L.2; rm s"; rm -f $L.* $K; new ":"; ln "$W/x" $L.2
    (cd "$W"; hg --risk-zone none -- sh -c "$c") > "$S/session" 2>&1 || bad "$c: the session: $?"
    TX=$(hg_newtx); roll
    # (The log has both names of x: none that it never mentions.)
    [ $rc = 0 ] && all | diff "$S/before" - || bad "$how, $c: exit $rc, want 0 and all but the log as before"
done
no_bad
echo "rb-names ok"
