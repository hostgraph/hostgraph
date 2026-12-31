# `rollback --to 1`, then the full rollback, of a session that renamed a directory
# after the checkpoint (docs/events.md -> End state, docs/rollback.md -> Chains):
# what is in it is known by its own `final` event, not by that of a later file at
# its old name. Left of the @: before the checkpoint, right of it: after.
#   back   exit 0, everything as before the session, the times of the directories
#          too; also by one full rollback alone, and --to 1 gives the checkpoint
#   edit   somebody writes s between the two rollbacks: the edit stays, exit 3
#          (unattended too: nothing else is left to do)
source "$E2E/lib.sh"
setup rb-to-moved
W=$S/w
all() { (cd "$W"; find . -printf '%p %y %m %U %G %n %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort -k 2); }
new() { # CASE
    local f
    rm -rf "$W"; mkdir -p "$W/d/sub" "$W/e"
    for f in s d/k d/sub/g; do echo "orig $f" > "$W/$f"; done
    find "$W" -depth -exec touch -h -d '2024-05-06 07:08:09.123456789' {} +
    all > "$S/before"
    rm -f "$S/go" "$S/at"; mkfifo "$S/go" "$S/at"
    (cd "$W"; hg --risk-zone none -- sh -c "${1%% @ *}
$HG_BIN checkpoint one; read x < $S/at; read x < $S/go
${1#* @ }") > "$S/session" 2>&1 &
    local pid=$!
    timeout 20 sh -c ': > "$1"' - "$S/at" || die "$1: no checkpoint"
    all > "$S/cp"
    timeout 20 sh -c ': > "$1"' - "$S/go"
    wait $pid || { cat "$S/session"; die "$1: the session failed"; }
    TX=$(hg_newtx)
}
roll() { rc=0; rb "$TX" "$@" > "$S/out" 2>&1 || rc=$?; }
as() { # FILE WHAT
    [ $rc = 0 ] || { bad "$how, $c: $2: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 4 | cut -c1-200; }
    all | diff "$1" - > "$S/d" || { bad "$how, $c: $2: not as before"; head -n 6 "$S/d" | cut -c1-140; }
}
for how in hand unattended; do
    how_args=; [ $how = hand ] || how_args="--unattended expired"
    while read -r c; do
        new "$c"; roll $how_args; as "$S/before" "one full rollback"
        new "$c"; roll --to 1; as "$S/cp" "--to 1"
        roll $how_args; as "$S/before" "the full rollback after --to 1"
    done << 'EOC'
echo a > s @ mv s d/s; mv d d2; echo yy > s
echo a > s; echo 1 > d/k @ mv s d/s; mv d d2; echo yy > s; mkdir d; echo zz > d/k
true @ echo a > d/sub/n; mv d d2
echo a > d/sub/n @ mv d d2
EOC
    c="echo a > s @ mv s d/s; mv d d2"
    new "$c"; roll --to 1; as "$S/cp" "--to 1"
    echo somebody > "$W/s"; roll $how_args
    [ $rc = 3 ] || bad "$how, $c, s edited: exit $rc, want 3"
    [ "$(cat "$W/s")" = somebody ] || bad "$how, $c, s edited: the edit is gone (exit $rc)"
done
no_bad
echo "rb-to-moved ok"
