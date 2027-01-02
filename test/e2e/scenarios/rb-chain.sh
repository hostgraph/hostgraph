# Rollbacks one after another, and files with several names (docs/rollback.md -> The
# plan, "A name whose file is still there is a link"; Chains). `o` and `o2` are one file
# before the session. An @ is a checkpoint: with two of them `--to 2`, `--to 1`, then the
# whole rollback; with none only that.
#   back  exit 0 after each; names, contents, modes, flags and which names are one file
#         are as at that checkpoint (a copy of the tree in which the same commands ran
#         says what that is), after the whole one every time and link count too. By hand,
#         unattended and by rollback.sh (after a `--to`: the whole rollback, killed at
#         its first step, finished by its own `rollback.sh --pending`).
# Then, one by one: sessions after which somebody writes or replaces a file.
# timeout: 600
source "$E2E/lib.sh"
setup rb-chain
W=$S/w C=$S/copy PENDING=/var/lib/hostgraph/pending
STRAY="had another name, which the log never mentions"
CLEANUP_HOOK=w_cleanup
w_cleanup() { chattr -R -iaA "$W" "$C" 2> /dev/null || true; }
tree() { # DIR: what every rollback is judged by
    (cd "$1"; find . -printf '%p %y %m %U %G %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2
    find . -type f -links +1 -printf '%i %p\n' | sort | awk '{ n[$1] = n[$1] " " $2 } END { for (i in n) print "one file:" n[i] }' | sort
    lsattr -R . 2> /dev/null | awk '{ gsub(/[^iaA]/, "", $1); if (NF == 2 && $1 != "") print }' | sort)
}
all() { tree "$W"; (cd "$W"; find . -printf '%p %n %T@\n' | sort); }
new() { # SESSION
    local rest=$1 part run= f
    w_cleanup; rm -rf "$W" "$C"; mkdir -p "$W/d/g" "$W/e"; N=0
    for f in x y o d/f d/g/h; do echo "orig $f" > "$W/$f"; done
    ln "$W/o" "$W/o2"; chattr +A "$W/o" "$W/x"
    find "$W" -depth -exec touch -h -d '2024-05-06 07:08:09.123456789' {} +
    cp -a "$W" "$C"; chattr +A "$C/o" "$C/x"
    all > "$S/before"
    while :; do
        part=${rest%%" @ "*}; run="$run
$part"
        (cd "$C"; sh -c "$part") > /dev/null 2>&1 || true
        [ "$part" != "$rest" ] || break
        rest=${rest#*" @ "}; N=$((N + 1)); run="$run
$HG_BIN checkpoint c$N"
        tree "$C" > "$S/at$N"
    done
    (cd "$W"; hg --risk-zone none -- sh -c "$run
true") > "$S/session" 2>&1 || { cat "$S/session"; die "$c: the session failed"; }
    tree "$C" > "$S/left"
    tree "$W" | diff "$S/left" - > "$S/d" || { cat "$S/d"; die "$c: the session did something else than the copy"; }
    TX=$(hg_newtx)
}
roll() { # [OPTION...]: a whole rollback in the way $how
    local m; rc=0
    case $how$N in
    hand*) rb "$TX" "$@" ;;
    unattended*) rb "$TX" --unattended expired ;;
    sh0) sh "$STATE/tx/$TX/rollback.sh" "$@" ;;
    sh*)
        rb "$TX" "$@" --test-crash-at after-wal:1 || rc=$?
        m=$(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null) || m=
        if [ $rc = 137 ] && [ -n "$m" ]; then rc=0; sh "$STATE/tx/${m##*/}/rollback.sh" --pending "$m"; fi
        ;;
    esac > "$S/out" 2>&1 || rc=$?
}
to() { rc=0; rb "$TX" --to "$@" > "$S/out" 2>&1 || rc=$?; }
ended() { # EXIT WHAT
    [ $rc = "$1" ] || { bad "$how, $c: $2: exit $rc, want $1"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
}
named() { # WHAT: exit 4, and o is said to have a name that may hold the change
    ended 4 "$1"
    grep -q "/o: .*$STRAY" "$S/out" || { bad "$how, $c: $1 does not name o"; tail -n 4 "$S/out" | cut -c1-200; }
}
as() { # FILE WHAT: the tree is as in FILE
    diff "$S/$1" "$S/now" > "$S/d" || { bad "$how, $c: $2: not as it should be (exit $rc)"; head -n 6 "$S/d" | cut -c1-140; }
}
holds() { # NAME CONTENT
    [ "$(cat "$W/$1" 2>&1)" = "$2" ] || bad "$how, $c: $1 holds '$(cat "$W/$1" 2>&1)', want '$2' (exit $rc)"
}
while IFS= read -r c; do
    for how in hand unattended sh; do
        new "$c"
        for n in 2 1; do
            [ $n -le $N ] || continue
            to $n; ended 0 "--to $n"; tree "$W" > "$S/now"; as at$n "--to $n"
        done
        roll; ended 0 "the whole rollback"; all > "$S/now"; as before "the whole rollback"
    done
done << 'EOC'
ln y e/z @ mv e s @ mv x y; mv d n
mv o2 e/y @ mv e/y n; ln -f o e/y @ rm o; echo 39 > n; rm n
rm x; echo 15 > o2; mv o2 d/f @ rm d/g/h @ ln -f o d/f; rm d/f; $HG_HELPER rename-exchange d/g o
ln -T o e/s; mv -T o y @ mv -T x o2 @ rm e/s
mv d e2; echo 13 > o @ chmod 600 o2; mv e2/f o
ln y d/s @ ln -f d/f y @ rm y
rm o @ mv d/g/h d/y; mv d/f x @ echo 95 > y
touch d/new @ echo 1 > y @ echo 3 > d/f
echo 1 > x @ rm o; mv d q @ echo 7 > o2; rm q/f
echo 5 > o; rm o o2
rm o; echo 7 > o2
EOC
for how in hand unattended sh; do
    for c in "chmod 600 o; rm o" "mv d/g/h d/g/s @ chmod 600 o; rm o"; do
        # The log never mentions o2. The binary reaches the file by its handle: all back
        # (also by --to 1, before rollback.sh has its turn).
        new "$c"
        [ $N = 0 ] || { to 1; ended 0 "--to 1"; tree "$W" > "$S/now"; as at1 "--to 1"; }
        if [ $how$N != sh0 ]; then roll; ended 0 "the whole rollback"; all > "$S/now"; as before "the whole rollback"
        else
            # rollback.sh cannot, and says so; so does the binary after it.
            roll; named "the first rollback"
            roll; named "the second"
            rc=0; rb "$TX" > "$S/out" 2>&1 || rc=$?; named "the binary after them"
        fi
        # Somebody writes to o2 after the session: that stays. o2 may hold the change, and
        # every rollback says so, also one that has nothing to do for o, or nothing at
        # all, and after rollback.sh the binary.
        new "$c"; echo somebody > "$W/o2"
        [ $N = 0 ] || { to 1; named "--to 1, o2 edited"; }
        roll; named "the first rollback, o2 edited"; holds o "orig o"; holds o2 somebody
        roll; named "the second, o2 edited"
        rc=0; rb "$TX" > "$S/out" 2>&1 || rc=$?; named "the binary after them, o2 edited"; holds o2 somebody
    done
    # Somebody's editor put another file at the name that still held the session's: a
    # conflict, never "done".
    for c in "rm o; echo 7 > o2" "rm o; chmod 600 o2"; do
        new "$c"; echo somebody > "$W/t"; mv "$W/t" "$W/o2"
        roll; want=3; [ $how != unattended ] || want=4
        ended $want "o2 replaced"; holds o2 somebody
    done
done
# A rollback that gave a file a name says nothing about what is in the file: an edit it
# left out is somebody's for the next one too.
for how in hand unattended; do
    c="rm d/f; ln -f x f; echo 73 > x @ rm x; rm o @ mv f n"
    new "$c"; to 2; ended 0 "--to 2"
    echo somebody > "$W/f"
    to 1 --skip-conflicts; grep -rqx somebody "$W" || bad "$how, $c: --to 1: the edit is gone (exit $rc)"
    roll --skip-conflicts; grep -rqx somebody "$W" || bad "$how, $c: the whole rollback: the edit is gone (exit $rc)"
    # Two names of one file, somebody's edit at one of them: the other goes back.
    c="echo 5 > o @ echo 7 > o; rm o o2"
    new "$c"; echo somebody > "$W/o2"
    to 1 --skip-conflicts; ended 4 "--to 1"; holds o 5; holds o2 somebody
    roll --skip-conflicts; ended 4 "the whole rollback"; holds o "orig o"; holds o2 somebody
done
no_bad
echo "rb-chain ok"
