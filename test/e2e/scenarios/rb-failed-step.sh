# A step that fails (an error of the machine) is left out with what depends
# on it; everything else goes back, the run ends with exit 1, and a rerun does
# what is missing (invariant 5; docs/rollback.md -> Batches). One filesystem
# is read-only when the rollback runs: a file on it and a directory with a
# file cannot be put back. The session also changed files before and after
# them, stopped a service and set a kernel parameter.
#   again   run twice (the same end), writable again: exit 0, all as before
#   edit    after the first run somebody edits a file it had put back; the
#           filesystem is writable: a rerun with --force (unattended: as it
#           is) keeps the edit and does what is missing; a rollback of that
#           rollback meets the edit as a conflict. The binary only:
#           rollback.sh keeps no log of its steps
#   boot    the same at boot: the early part puts the other files back and
#           does not write files_done; the late part ends with exit 1: no
#           reboot, the marker removed, needs_person
#   sync    the filesystem of the files cannot be synced (EIO, by strace), always or
#           once (for the temp files, for the finished changes): the
#           steps of that batch failed, a rerun finishes
source "$E2E/lib.sh"
setup rb-failed-step
[ "$(cat /proc/1/comm)" = systemd ] || skip "needs systemd as PID 1"
U=hgt-fstep K=/proc/sys/vm/dirty_expire_centisecs
[ ! -e /etc/systemd/system/$U.service ] || die "$U.service exists"
VAL=$(cat $K) NEW=2719 D=$E/t M=$E/ro
f_cleanup() {
    mountpoint -q "$M" && umount "$M"
    printf '%s' "$VAL" > $K
    systemctl stop $U.service > /dev/null 2>&1 || true
    rm -f /etc/systemd/system/$U.service
    systemctl daemon-reload
}
CLEANUP_HOOK=f_cleanup
printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/$U.service
systemctl daemon-reload
truncate -s 20M "$S/img"
command -v mkfs.ext4 > /dev/null || skip "no mkfs.ext4"
mkfs.ext4 -q -F "$S/img"
mkdir -p "$D" "$M"
mount -o loop "$S/img" "$M"
bad() { echo "BAD: $*"; touch "$S/bad"; }
state() { (cd "$E" && find t ro -type f ! -path '*/lost+found*' -exec sha256sum {} + | LC_ALL=C sort -k 2); systemctl is-active $U.service || true; cat $K; }
prepare() {
    mount -o remount,rw "$M"
    rm -rf "$M/d" "$D"; mkdir -p "$M/d" "$D"
    for f in first last "../ro/a" "../ro/d/in"; do echo "orig $f" > "$D/$f"; done
    printf '%s' "$VAL" > $K; systemctl start $U.service
    state > "$S/before"
    hg -- sh -c "echo new > $D/last; systemctl stop $U.service; echo $NEW > $K; echo new > $M/a; rm -r $M/d; echo new > $D/first" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "the session failed"; }
    TX=$(hg_newtx)
    mount -o remount,ro "$M"
}
run() { # HOW [ARGS]
    rc=0
    case $1 in
    hand) rb "$TX" ${2:-} ;;
    unattended) rb "$TX" --unattended expired ;;
    sh) sh "$STATE/tx/$TX/rollback.sh" ;;
    esac > "$S/out" 2>&1 || rc=$?
}
rest_back() { # CASE: everything but the read-only filesystem
    [ "$(cat "$D/first")" = "orig first" ] || bad "$1: the file before the failed step"
    [ "$(cat "$D/last")" = "orig last" ] || bad "$1: the file after the failed step"
    [ "$(systemctl is-active $U.service)" = active ] || bad "$1: the service is not up"
    [ "$(cat $K)" = "$VAL" ] || bad "$1: the kernel parameter"
}
said() { # CASE: exit 1, both named
    [ $rc = 1 ] || bad "$1: exit $rc, want 1"
    grep -q "$M/a .*\[FAILED: " "$S/out" || bad "$1: the failed step is not named"
    grep -q "$M/d/in .*\[FAILED: waits for a step that failed\]" "$S/out" || bad "$1: the step that depends on a failed one"
}
all_back() { [ $rc = 0 ] || { bad "$1: exit $rc, want 0"; tail -n 8 "$S/out"; }; state | diff "$S/before" - || bad "$1: not as before"; }
marker() { grep -lx "rolls_back=$TX" /var/lib/hostgraph/pending/* 2>/dev/null | head -n 1; }

for how in hand unattended sh; do
    prepare
    for n in 1 2; do
        run $how; [ $n = 2 ] || sed "s/^/$how: /" "$S/out"
        said "$how, run $n"; rest_back "$how, run $n"
        [ $how = sh ] || [ -n "$(marker)" ] || bad "$how, run $n: no marker"
    done
    mount -o remount,rw "$M"
    run $how; all_back "$how, writable again"
    [ -z "$(marker)" ] || bad "$how, writable again: the marker is left"
done

for how in hand unattended; do
    prepare
    run $how; rest_back "$how, edit"
    echo "somebody's work" > "$D/first"
    mount -o remount,rw "$M"
    run $how --force; sed "s/^/$how, edit: /" "$S/out"
    [ $rc = 4 ] || bad "$how, edit: exit $rc, want 4"
    [ "$(cat "$D/first")" = "somebody's work" ] || bad "$how, edit: a step already done was done again over it"
    [ "$(cat "$M/a")" = "orig ../ro/a" ] && [ -e "$M/d/in" ] || bad "$how, edit: what was missing is not back"
    # The edit is not what this rollback left: undoing it is a conflict there.
    R=$(grep -l "\"rolls_back\": *\"$TX\"" "$STATE"/tx/*/meta.json | head -n 1); R=$(basename "$(dirname "$R")")
    rc=0; rb "$R" > "$S/out" 2>&1 || rc=$?
    [ $rc = 3 ] && [ "$(cat "$D/first")" = "somebody's work" ] && grep -q "$D/first .*CONFLICT" "$S/out" || { bad "$how, edit: the rollback rolled back: exit $rc, want 3 for the edit"; grep "$D/first\|CONFLICT" "$S/out" || true; }
done

for how in bin sh; do
    prepare
    # Another boot, and a rollback killed before its first action.
    sed -i 's/"boot_id":"[^"]*"/"boot_id":"00000000-0000-0000-0000-0000000000aa"/' "$STATE/tx/$TX/meta.json"
    rc=0; rb "$TX" --unattended expired --test-crash-at before-units > "$S/out" 2>&1 || rc=$?
    [ $rc = 137 ] || { cat "$S/out"; die "boot: not killed (exit $rc)"; }
    MK=$(marker) RID=$(basename "$(marker)")
    if [ $how = bin ]; then
        "$HG_BIN" recover --boot --test-crash-at no-reboot > "$S/out" 2>&1 || true
        sed "s/^/early: /" "$S/out"
        [ "$(cat "$D/last")" = "orig last" ] && [ "$(cat "$D/first")" = "orig first" ] || bad "boot, early: the other files are not back"
        [ ! -e "$STATE/tx/$RID/files_done" ] || bad "boot, early: files_done, though a step failed"
        [ -e "$MK" ] || bad "boot, early: the marker is gone"
        rc=0; "$HG_BIN" recover --late --test-crash-at no-reboot > "$S/out" 2>&1 || rc=$?
    else
        rc=0; sh "$STATE/tx/$RID/rollback.sh" --pending "$MK" --at-boot > "$S/out" 2>&1 || rc=$?
    fi
    sed "s/^/boot, $how: /" "$S/out"
    said "boot, $how"
    [ "$(cat "$D/last")" = "orig last" ] && [ "$(cat "$D/first")" = "orig first" ] || bad "boot, $how: the other files are not back"
    ! grep -q "reboot is not requested\|the machine reboots" "$S/out" || bad "boot, $how: a reboot was wanted after a failed step"
    [ ! -e "$MK" ] || bad "boot, $how: the marker is left"
    grep -qx 'exit_code=1' "$STATE/tx/$RID/needs_person" || bad "boot, $how: needs_person"
    mount -o remount,rw "$M"
    run hand
    [ $rc = 0 ] || { bad "boot, $how: a person's run: exit $rc"; tail -n 8 "$S/out"; }
    [ "$(cat "$M/a")" = "orig ../ro/a" ] && [ -e "$M/d/in" ] || bad "boot, $how: a person's run: not all back"
done

if command -v strace > /dev/null; then
    prepare
    mount -o remount,rw "$M"
    # A file on $M is a filesystem of its own: only its syncfs fails.
    rc=0; strace -f -o "$S/strace" -P "$M" -e trace=syncfs -e inject=syncfs:error=EIO "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/out" 2>&1 || rc=$?
    sed 's/^/sync: /' "$S/out"
    if grep -q INJECTED "$S/strace"; then
        [ $rc = 1 ] && grep -q "\[FAILED: syncfs for " "$S/out" || bad "sync: exit $rc, or not named"
        rest_back "sync"
        run hand; all_back "sync, again"
    else
        cat "$S/strace"; bad "sync: no syncfs failed"
    fi
fi
# One sync of the files' filesystem fails, once: the one of the temp files, the
# one of the finished changes. The step stays failed, though the file can be read
# back as wanted: exit 1 and the marker; the rerun leaves no temp file.
command -v strace > /dev/null || die "no strace"
mount -o remount,rw "$M"
for w in 1 2; do
    echo orig > "$M/a"
    hg -- sh -c "echo new > $M/a" > "$S/session.out" 2>&1; TX=$(hg_newtx)
    rc=0; strace -f -o "$S/strace" -P "$M/a" -e trace=syncfs -e inject=syncfs:error=EIO:when=$w "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/out" 2>&1 || rc=$?
    case $w in 1) have=new ;; 2) have=orig ;; esac
    [ "$(cat "$M/a")" = $have ] && [ "$(grep -c INJECTED "$S/strace")" = 1 ] || { bad "sync $w: not the sync meant"; cat "$S/strace"; }
    [ $rc = 1 ] && [ -e "$(marker)" ] && grep -q "\[FAILED: syncfs for " "$S/out" || { bad "sync $w: exit $rc, want 1, the marker and the step named"; tail -n 5 "$S/out"; }
    echo "sync $w: exit $rc, temp files left: $(find "$M" -name '.hostgraph-rb-*' | wc -l)"
    run hand
    [ $rc = 0 ] && [ "$(cat "$M/a")" = orig ] && [ -z "$(find "$M" -name '.hostgraph-rb-*')" ] || { bad "sync $w, again: exit $rc, or a temp file left"; tail -n 5 "$S/out"; }
done
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-failed-step ok"
