# A name made by `ln` before a checkpoint, and what the session did there after
# it: `rollback --to 1`, then the full rollback (docs/rollback.md -> The plan, "A
# `ln` that failed is not a name", "The names at a checkpoint"; Chains). The session's
# end shows nothing at that name, or another object, or no event after the checkpoint
# mentions it. An @ is a checkpoint; with two of them `--to 2`, then `--to 1`. `upd N`
# is what dpkg does with its status file; $O is another filesystem. After each `--to`:
# exit 0, and every name, content and mode as at that checkpoint (a copy of the tree in
# which the same commands ran says what that is). After the full rollback, by hand and
# unattended: exit 0, and every name, content, mtime and link count is as before the
# session. For the lines with a +, also: the full rollback killed at its first step and
# finished by its own `rollback.sh --pending`.
source "$E2E/lib.sh"
setup rb-to-link
W=$S/w C=$S/copy PENDING=/var/lib/hostgraph/pending
O=/dev/shm/hgt-rb-to-link
CLEANUP_HOOK=o_cleanup
o_cleanup() { rm -rf $O $O-m; }
all() {
    (cd "$W"; find . -printf '%p %y %m %U %G %n %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2; stat -c '%i' o o2 | uniq | wc -l)
    find "$O" | sort
}
names() { # TREE OTHER-FILESYSTEM
    local d
    for d in "$1" "$2"; do (cd "$d"; find . -printf '%p %y %m %U %G %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2); done
}
UPD='upd() { rm -f b; ln s b; echo $1 > n; mv n s; }'
new() { # "A @ B" or "A @ B @ C": the session, then --to the checkpoints, the last first
    local rest=$1 part run="$UPD" n=0 f
    rm -rf "$W" "$C" "$O" "$O-m"; mkdir -p "$W/d" "$O" "$O-m"
    [ "$(stat -c %d "$W")" != "$(stat -c %d "$O")" ] || die "$O is no other filesystem"
    for f in s x o; do echo "orig $f" > "$W/$f"; done
    echo "orig k" > "$W/k1"; ln "$W/k1" "$W/d/k2"
    ln "$W/o" "$W/o2"
    touch -d '2024-05-06 07:08:09.123456789' "$W"/* "$W"
    all > "$S/before"; cp -a "$W" "$C"
    while :; do
        part=${rest%%" @ "*}; run="$run
$part"
        [ "$part" != "$rest" ] || break
        rest=${rest#*" @ "}; n=$((n + 1)); run="$run
$HG_BIN checkpoint c$n"
        (cd "$C"; O=$O-m sh -c "$UPD
$part") > /dev/null 2>&1 || true
        names "$C" "$O-m" > "$S/at$n"
    done
    (cd "$W"; O=$O hg --risk-zone none -- sh -c "$run") > "$S/session" 2>&1 || true
    TX=$(hg_newtx)
    [ $n -gt 0 ] && [ "$(grep -c '"op":"checkpoint"' "$STATE/tx/$TX/events.jsonl")" = $n ] || { cat "$S/session"; die "$c: not $n checkpoints"; }
    while [ $n -gt 0 ]; do
        rc=0; rb "$TX" --to $n > "$S/out" 2>&1 || rc=$?
        [ $rc = 0 ] || { bad "$how, $c: --to $n: exit $rc"; tail -n 4 "$S/out" | cut -c1-200; }
        names "$W" "$O" | diff "$S/at$n" - > "$S/d" || { bad "$how, $c: --to $n: not as at the checkpoint (exit $rc)"; head -n 6 "$S/d" | cut -c1-140; }
        n=$((n - 1))
    done
}
same() { # WHAT
    [ $rc = 0 ] || { bad "$how, $c: $1: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
    all | diff "$S/before" - > "$S/d" || { bad "$how, $c: $1: not as before"; head -n 6 "$S/d" | cut -c1-140; }
    rm -f $(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null)
}
for how in hand unattended; do
    how_args=; [ $how = hand ] || how_args="--unattended expired"
    while read -r plus c; do
        new "$c"
        rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
        same "the full rollback"
        [ "$plus" = + ] || continue
        new "$c"
        rc=0; rb "$TX" $how_args --test-crash-at after-wal:1 > "$S/out" 2>&1 || rc=$?
        M=$(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null) || true
        if [ $rc != 137 ] || [ ! -f "$M" ]; then
            bad "$how, $c: killed: exit $rc, want 137 and a pending marker"; tail -n 4 "$S/out" | cut -c1-200
            continue
        fi
        rc=0; sh "$STATE/tx/${M##*/}/rollback.sh" --pending "$M" > "$S/out" 2>&1 || rc=$?
        [ ! -e "$M" ] || bad "$how, $c: the marker is still there"
        same "killed, finished by rollback.sh --pending"
    done << 'EOC'
+ upd 1 @ upd 2
+ ln s c @ rm c
- ln s c @ rm c; echo y > c
- ln s c @ mv c c2
- ln s c @ mv x c
- ln s d/c @ mv d d2
- ln s c; mv s s2 @ rm c
- ln s c; ln c e @ rm c
- ln s c; rm s @ rm c
- ln s c @ ln -f x c
- ln -f s o @ rm o
- ln s $O/c; echo y > s @ echo z > s
- ln s d/c @ rm d/c
- ln s d/c; ln s e @ rm d/c
- ln s d/c; mv d d2 @ rm d2/c
- ln s d/c @ rm d/c; echo y > d/c
- ln s f @ echo 5 > s; rm s
- ln s f @ chmod 600 s; echo n > n; mv n s
- ln s f; ln s g @ echo 7 > s; rm s f
- ln s d/z; mv d q @ echo 3 > q/z; rm q/z
- mkdir n; ln s n/z @ mv n m; echo 3 > s; rm s
- ln s f @ echo 5 > s; rm s @ echo 6 > x
- ln s f @ echo 5 > s; rm s @ mv f d/w
- ln s d/z @ echo 3 > s; rm s @ mv d q
EOC
    # A name from before the session that --to 1 made anew stays (docs/rollback.md ->
    # Chains).
    c="true @ rm d/k2"
    new "$c"
    rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] && [ "$(cat "$W/k1" "$W/d/k2" | uniq -c | tr -s ' ')" = " 2 orig k" ] || bad "$how, $c: exit $rc, k1 and d/k2: $(cat "$W/k1" "$W/d/k2" 2>&1 | paste -sd' ')"
    # One that the session had made is a name of s again, as at the checkpoint: what
    # somebody writes to it between the rollbacks is in s, and stays there.
    c="ln s d/c @ rm d/c"
    new "$c"
    echo somebody > "$W/d/c"
    rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
    [ "$(cat "$W/s" 2>&1)" = somebody ] || bad "$how, $c: exit $rc, the edit is gone"
    echo "$how, $c, d/c edited: exit $rc"
    echo "$how: done"
done
no_bad
echo "rb-to-link ok"
