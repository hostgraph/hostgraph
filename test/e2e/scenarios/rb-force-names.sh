# --force where another file, with more than one name, is at the path the session wrote:
# that file keeps its content under its other name (nobody has a copy of it), the path
# gets the original as a file of its own. The binary and rollback.sh, the same.
# With the session's own file at the path, its other name gets the original too.
source "$E2E/lib.sh"
setup rb-force-names
bad() { echo "BAD: $*"; touch "$S/bad"; }
for how in binary script; do
    force() {
        rc=0
        if [ $how = binary ]; then rb "$TX" "$@"; else sh "$STATE/tx/$TX/rollback.sh" "$@"; fi > "$S/out" 2>&1 || rc=$?
    }
    D=$S/$how; mkdir -p "$D"
    echo orig > "$D/f"; echo other > "$D/g"; chmod 640 "$D/g"
    hg -- sh -c "echo new > $D/f"; TX=$(hg_newtx)
    ln -f "$D/g" "$D/f"
    force; [ $rc = 3 ] || bad "$how: exit $rc without --force, want 3"
    force --force; [ $rc = 0 ] || { bad "$how: --force: exit $rc"; cat "$S/out"; }
    [ "$(cat "$D/f")" = orig ] || bad "$how: f is '$(cat "$D/f")', want orig"
    [ "$(cat "$D/g")" = other ] || bad "$how: the other file is '$(cat "$D/g")', want other"
    [ "$(stat -c '%h %a' "$D/g")" = "1 640" ] || bad "$how: the other file: $(stat -c '%h names, mode %a' "$D/g")"

    # The session's own file, changed since: one file under both names, before and after.
    echo orig > "$D/a"; ln "$D/a" "$D/b"
    hg -- sh -c "echo new > $D/a"; TX=$(hg_newtx)
    echo later >> "$D/a"
    force --force; [ $rc = 0 ] || { bad "$how: own file, --force: exit $rc"; cat "$S/out"; }
    [ "$(cat "$D/a" "$D/b" | tr '\n' ' ')" = "orig orig " ] || bad "$how: own file: $(cat "$D/a" "$D/b" | tr '\n' ' ')"
done
[ ! -e "$S/bad" ] || die "see the BAD lines"
echo "--force writes into no file but the session's"
