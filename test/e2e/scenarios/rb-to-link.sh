# A name made by `ln` before a checkpoint, and what the session did there after
# it: `rollback --to 1`, then the full rollback (docs/rollback.md -> The plan, "A
# `ln` that failed is not a name"; Chains). The session's end shows nothing at that
# name, or another object; after `--to 1` that no longer says that the `ln` failed.
# Left of the @: before the checkpoint, right of it: after. `upd N` is what dpkg
# does with its status file; $O is another filesystem. After the full rollback, by
# hand and unattended: exit 0, and every name, content, mtime and link count is as
# before the session. For the lines with a +, also: the full rollback killed at its
# first step and finished by its own `rollback.sh --pending`.
source "$E2E/lib.sh"
setup rb-to-link
W=$S/w O=/dev/shm/hgt-rb-to-link PENDING=/var/lib/hostgraph/pending
export O
CLEANUP_HOOK=o_cleanup
o_cleanup() { rm -rf /dev/shm/hgt-rb-to-link; }
all() {
    (cd "$W"; find . -printf '%p %y %m %U %G %n %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2; stat -c '%i' o o2 | uniq | wc -l)
    find "$O" | sort
}
new() { # BEFORE AFTER: the session, then --to 1
    rm -rf "$W" "$O"; mkdir -p "$W/d" "$O"
    [ "$(stat -c %d "$W")" != "$(stat -c %d "$O")" ] || die "$O is no other filesystem"
    for f in s x o; do echo "orig $f" > "$W/$f"; done
    echo "orig k" > "$W/k1"; ln "$W/k1" "$W/d/k2"
    ln "$W/o" "$W/o2"
    touch -d '2024-05-06 07:08:09.123456789' "$W"/* "$W"
    all > "$S/before"
    (cd "$W"; hg --risk-zone none -- sh -c "upd() { rm -f b; ln s b; echo \$1 > n; mv n s; }
$1
$HG_BIN checkpoint one
$2") > "$S/session" 2>&1 || true
    TX=$(hg_newtx)
    grep -q '"op":"checkpoint"' "$STATE/tx/$TX/events.jsonl" || { cat "$S/session"; die "$c: no checkpoint"; }
    rc=0; rb "$TX" --to 1 > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] || { bad "$how, $c: --to 1: exit $rc"; tail -n 4 "$S/out" | cut -c1-200; }
}
same() { # WHAT
    [ $rc = 0 ] || { bad "$how, $c: $1: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
    all | diff "$S/before" - > "$S/d" || { bad "$how, $c: $1: not as before"; head -n 6 "$S/d" | cut -c1-140; }
    rm -f $(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null)
}
for how in hand unattended; do
    how_args=; [ $how = hand ] || how_args="--unattended expired"
    while read -r plus c; do
        before=${c%% @ *} after=${c#* @ }
        new "$before" "$after"
        rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
        same "the full rollback"
        [ "$plus" = + ] || continue
        new "$before" "$after"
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
EOC
    # A name from before the session that --to 1 made anew stays, a file of its own
    # (docs/rollback.md -> Chains); so does an edit of a copy between the rollbacks.
    c="rm d/k2"
    new true "$c"
    rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] && [ "$(cat "$W/k1" "$W/d/k2" | uniq -c | tr -s ' ')" = " 2 orig k" ] || bad "$how, $c: exit $rc, k1 and d/k2: $(cat "$W/k1" "$W/d/k2" 2>&1 | paste -sd' ')"
    c="ln s d/c @ rm d/c, d/c edited"
    new "ln s d/c" "rm d/c"
    echo somebody > "$W/d/c"
    rc=0; rb "$TX" $how_args > "$S/out" 2>&1 || rc=$?
    [ "$(cat "$W/d/c" 2>&1)" = somebody ] || bad "$how, $c: exit $rc, the edit is gone"
    echo "$how, $c: exit $rc"
    echo "$how: done"
done
no_bad
echo "rb-to-link ok"
