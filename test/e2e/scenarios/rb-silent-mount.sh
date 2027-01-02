# A mount that does not answer (a FUSE daemon stopped, as an NFS server
# behind a cut network) when a rollback starts. The session changed a file
# on it, made one in a directory beside it and a configuration file.
# 1. Nothing waits for it: its step FAILED, named, what depends on it waits,
#    everything else goes back, exit 1, within seconds. By the binary by hand,
#    unattended, and by rollback.sh.
# 2. It answers again: the same command finishes, exit 0.
# 3. A dry run says what fails, and changes nothing.
# 4. rollback.sh syncs filesystems by name only: a `sync` of everything would
#    wait for a silent one too.
# timeout: 300
source "$E2E/lib.sh"
setup rb-silent-mount
D=$S/w
mkdir -p "$D"
M="$D/m nt" # (mountinfo escapes the space; not for rollback.sh: docs/notes.md -> Known gaps)
P=
up() {
    mkdir -p "$M"
    python3 "$E2E/fusefs.py" --root "$M" 2> "$S/fuse.err" &
    P=$!
    for _ in $(seq 50); do mountpoint -q "$M" && return 0; sleep 0.1; done
    cat "$S/fuse.err"
    die "no FUSE mount"
}
down() {
    [ -z "$P" ] || { kill -CONT "$P"; kill -9 "$P"; wait "$P" || true; } 2> /dev/null
    P=
    umount -l "$M" 2> /dev/null || true
}
CLEANUP_HOOK=down
RUN=(timeout -k 1 40)
session() {
    down
    rm -rf "$D"
    mkdir -p "$D"
    echo old > "$D/conf"
    up
    hg --risk-zone none -- sh -c "chmod 600 '$M/a'; echo new > '$D/conf'; mkdir '$D/side'; echo x > '$D/side/f'" > "$S/session.out" 2>&1 || die "session: $(cat "$S/session.out")"
    TX=$(basename "$(txdir)")
    kill -STOP "$P"
}
run() { # WAY ARGS...
    local w=$1
    shift
    case $w in
    hand) "${RUN[@]}" "$HG_BIN" rollback --state-dir "$STATE" "$TX" "$@" ;;
    unattended) "${RUN[@]}" "$HG_BIN" rollback --state-dir "$STATE" "$TX" --unattended expired "$@" ;;
    sh) "${RUN[@]}" sh "$STATE/tx/$TX/rollback.sh" "$@" ;;
    esac
}
for w in hand unattended sh; do
    [ $w != sh ] || { down; M=$D/mnt; }
    session
    WHY="the filesystem at $M does not answer"
    if [ $w != unattended ]; then
        run $w --dry-run > "$S/out" 2>&1 && rc=0 || rc=$?
        [ $rc = 0 ] && grep -qF "$WHY" "$S/out" && [ "$(cat "$D/conf")" = new ] || { bad "$w: dry run: exit $rc"; cat "$S/out"; }
    fi
    t=$SECONDS
    run $w > "$S/out" 2>&1 && rc=0 || rc=$?
    t=$((SECONDS - t))
    echo "-- $w: exit $rc after $t s"
    [ $rc = 1 ] || { bad "$w: exit $rc, want 1"; cat "$S/out"; }
    [ $t -lt 30 ] || bad "$w: took $t s"
    grep -F "$M/a" "$S/out" | grep -F FAILED | qgrep -F "$WHY" || { bad "$w: the step is not named as failed"; cat "$S/out"; }
    [ "$(cat "$D/conf")" = old ] && [ ! -e "$D/side" ] || bad "$w: what does not depend on the mount is not back"
    kill -CONT "$P"
    [ "$(stat -c %a "$M/a")" = 600 ] || bad "$w: the file on the silent mount was touched"
    run $w > "$S/out" 2>&1 && rc=0 || rc=$?
    [ $rc = 0 ] && [ "$(stat -c %a "$M/a")" = 644 ] || { bad "$w: again, answering: exit $rc, want 0"; cat "$S/out"; }
done
# 4
mkdir -p "$S/bin"
printf '#!/bin/sh\n[ $# -gt 0 ] || echo bare >> %s\nexec %s "$@"\n' "$S/bare" "$(command -v sync)" > "$S/bin/sync"
chmod +x "$S/bin/sync"
session
kill -CONT "$P"
PATH=$S/bin:$PATH run sh > "$S/out" 2>&1 || { bad "sh: exit $?"; cat "$S/out"; }
[ ! -e "$S/bare" ] || bad "rollback.sh ran a sync of every filesystem"
no_bad
