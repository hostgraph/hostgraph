# Who gets the room on a nearly full disk (docs/rollback.md -> The reserve):
# putting back comes before a rollback's own copies, and the steps that
# failed for want of room are tried again in the same run. The state
# directory and the files are on one ext4 of the scenario's own.
#   many     the session replaces 30 files of 3 MB and adds one of 12 MB; 20 MB
#            or 5 MB are free: one run, exit 0, all back, by hand and
#            unattended; rollback.sh in at most two runs. With enough room every
#            file overwritten or removed has its copy: none is named
#   far      the same with the state directory on another filesystem: every copy
#            is made, though the files need several tries; the rollback can be
#            rolled back
#   root     an ordinary user filled the disk, root still has its share of an
#            ext4: every copy is made
#   tiny     an ext4 of 160 MB (it keeps less than 4096 blocks) with 11 MB free: every copy is made
#   half     a file with two names is written in place, and the room ends in
#            the middle: one run
#   killed   the rollback is killed in the middle of that write: a resume, by
#            hand and unattended, takes the half file for its own
#   edit     ... unless somebody changed it since: a conflict, their file stays
source "$E2E/lib.sh"
setup rb-no-room
command -v mkfs.ext4 > /dev/null || skip "no mkfs.ext4"
command -v strace > /dev/null || skip "no strace"
source "$E2E/fulldisk.sh"
avail() { echo $(($(stat -f -c '%a * %S' "$M") >> 20)); }
leave() { # MIB: a file that leaves this much free
    local n; sync -f "$M"; n=$(($(avail) - $1)); [ $n -gt 0 ] || die "only $(avail) MiB free, want $1"
    fallocate -l ${n}M "$M/fill"; sync -f "$M"
}
marker() { grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2> /dev/null | head -n 1; }

many_() { # CASE [MIB]
    up ext4 ${2:-420}; [ -z "${FAR:-}" ] || STATE=$S/far
    mkdir "$M/d"
    for n in $(seq 30); do head -c 3000000 /dev/urandom > "$M/d/$n"; done
    session "$1" "for n in \$(seq 30); do head -c 3000000 /dev/urandom > $M/d/new; mv $M/d/new $M/d/\$n; done; head -c 12000000 /dev/zero > $M/d/big"
}
for how in hand unattended sh; do
    for free in 20 5; do
        many_ "many, $how, $free"
        leave $free; runs=1
        roll $how
        while [ $how = sh ] && [ $rc = 1 ] && [ $runs -lt 2 ]; do roll $how; runs=$((runs + 1)); done
        back "many, $how, $free"
        echo "many, $how, $free MiB free: exit $rc in $runs run(s), $(grep -c '^no copy of ' "$S/out") without a copy"
        [ -z "$(marker)" ] || bad "many, $how, $free: the marker is left"
        [ -z "$(grep '^no copy of ' "$S/out" | sort | uniq -d)" ] || bad "many, $how, $free: a file is named twice"
    done
done
for c in room far; do
    case $c in
    room) many_ "many, room" 560; [ "$(avail)" -ge 200 ] || bad "many, room: only $(avail) MiB free" ;;
    far) FAR=1; many_ far 160; leave 5 ;;
    esac
    state > "$S/after"
    roll hand; back "$c"
    ! grep "^no copy of " "$S/out" || bad "$c: a file has no copy"
    RB=$(grep -l "\"rolls_back\": *\"$TX\"" "$STATE"/tx/*/meta.json | head -n 1); RB=$(basename "$(dirname "$RB")")
    rc=0; rb "$RB" > "$S/out" 2>&1 || rc=$?
    [ $rc = 0 ] && state | diff "$S/after" - > "$S/d" || { bad "$c: the rollback rolled back: exit $rc"; tail -n 5 "$S/out"; head -n 5 "$S/d"; }
    echo "$c: exit $rc"
done
FAR=

ROOTS=5; up ext4 1000; ROOTS=
session root "$CH"
chmod 777 "$M"
setpriv --reuid 65534 --clear-groups fallocate -l $(($(avail) - 2))M "$M/fill"
setpriv --reuid 65534 --clear-groups dd if=/dev/zero of="$M/fill2" bs=64k 2> /dev/null || true
sync -f "$M"
[ "$(avail)" -le 1 ] || bad "root: $(avail) MiB are free for everybody"
roll hand; back root
! grep "^no copy of " "$S/out" || bad "root: a file has no copy"
echo "root: exit $rc"

up ext4 160
session tiny "$CH"
leave 11; roll hand; back tiny
! grep "^no copy of " "$S/out" || bad "tiny: a file has no copy"
echo "tiny: exit $rc"

two() { # CASE: a file with two names, made short by the session
    up ext4 160
    head -c 6000000 /dev/urandom > "$M/a"; ln "$M/a" "$M/b"; echo orig > "$M/c1"; echo orig > "$M/c2"
    # (One of c1 and c2 goes back after a, whichever way the plan goes.)
    session "$1" "head -c 4000000 /dev/zero > $M/c1; echo short > $M/a; head -c 4000000 /dev/zero > $M/c2"
}
for how in hand unattended; do
    two "half, $how"
    leave 1
    roll $how; back "half, $how"
    [ "$(stat -c %i "$M/a")" = "$(stat -c %i "$M/b")" ] || bad "half, $how: no longer one file"
    echo "half, $how: exit $rc"

    for then in killed edit; do
        two "$then, $how"
        case $how in hand) set -- ;; *) set -- --unattended expired ;; esac
        # The second write of up to 1 MiB to that file kills it.
        rc=0; strace -f -o "$S/strace" -P "$M/a" -e trace=write -e inject=write:signal=KILL:when=2 "$HG_BIN" rollback --state-dir "$STATE" "$TX" "$@" > "$S/out" 2>&1 || rc=$?
        size=$(stat -c %s "$M/a")
        [ $rc = 137 ] && [ "$size" -gt 6 ] && [ "$size" -lt 6000000 ] || bad "$then, $how: not killed in the middle (exit $rc, $size bytes)"
        [ $then = killed ] || echo "somebody's line" >> "$M/a"
        SUM=$(sha "$M/a")
        roll $how
        if [ $then = killed ]; then
            back "killed, $how"
        else
            case $how in hand) want=3 ;; *) want=4 ;; esac
            [ $rc = $want ] && [ "$(sha "$M/a")" = "$SUM" ] || bad "edit, $how: exit $rc, want $want and their file kept"
            for f in $(marker); do rm -f "$f"; done
        fi
        echo "$then, $how: exit $rc"
    done
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-no-room ok"
