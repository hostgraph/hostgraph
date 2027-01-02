# A mount that does not answer, where the rollback does not start from nothing
# (docs/rollback.md -> A mount that does not answer).
# 1. An interrupted rollback left a temp on it: the next run goes on without
#    it, puts the rest back, exit 1; when it answers, exit 0 and no temp.
# 2. The session's supervisor was killed, a process with a socket and a pipe
#    is left running: rollback.sh looks at what it holds open, and ends.
# timeout: 200
source "$E2E/lib.sh"
setup rb-silent-again
D=$S/w
M=$D/mnt
P=
up() {
    rm -rf "$D"
    mkdir -p "$M"
    echo old > "$D/conf"
    python3 "$E2E/fusefs.py" --root "$M" 2> "$S/fuse.err" &
    P=$!
    for _ in $(seq 50); do mountpoint -q "$M" && return 0; sleep 0.1; done
    die "no FUSE mount: $(cat "$S/fuse.err")"
}
down() {
    [ -z "$P" ] || { kill -CONT "$P"; kill -9 "$P"; wait "$P" || true; } 2> /dev/null
    P=
    umount -l "$M" 2> /dev/null || true
}
CLEANUP_HOOK=down
RUN=(timeout -k 1 40)
go() { # WANT WHAT CMD...
    local want=$1 what=$2 rc=0 t=$SECONDS
    shift 2
    "${RUN[@]}" "$@" > "$S/out" 2>&1 || rc=$?
    echo "-- $what: exit $rc after $((SECONDS - t)) s"
    [ $rc = "$want" ] || { bad "$what: exit $rc, want $want"; cat "$S/out"; }
}
rolled() { [ "$(cat "$D/conf")" = old ] || bad "$1: what does not depend on the mount is not back"; }

# 1
for n in 0 1; do
    up
    hg --risk-zone none -- sh -c "rm '$M/b'; echo new > '$D/conf'" > "$S/session.out" 2>&1 || die "session: $(cat "$S/session.out")"
    TX=$(hg_newtx)
    rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" --test-crash-at after-temp-write:$n > "$S/out" 2>&1 || rc=$?
    LOG=$(grep -l '"kind":"rollback"' "$STATE"/tx/*/meta.json | xargs -n1 dirname | sort | tail -n 1)/events.jsonl
    T=$(sed -n "s|.*\"op\":\"create\",\"path\":\"\($M/\.hostgraph-rb-[^\"]*\)\".*|\1|p" "$LOG" | tail -n 1)
    [ -z "$T" ] || break
    down
done
[ $rc = 137 ] && [ -n "$T" ] && [ -e "$T" ] || die "no temp on the mount (exit $rc, '$T')"
echo new > "$D/conf" # (whichever step came first)
kill -STOP "$P"
go 1 "resumed, silent" "$HG_BIN" rollback --state-dir "$STATE" "$TX" --force
rolled "resumed, silent"
qgrep -F "the filesystem at $M does not answer" "$S/out" || { bad "the mount is not named"; cat "$S/out"; }
kill -CONT "$P"
go 0 "resumed, answering" "$HG_BIN" rollback --state-dir "$STATE" "$TX"
[ "$(cat "$M/b")" = "original b" ] && [ ! -e "$T" ] || bad "the file is not back, or the temp is still there"
down

# 2
up
"$HG_BIN" trace --state-dir "$STATE" --risk-zone none -- sh -c "chmod 600 '$M/a'; echo new > '$D/conf'; python3 -c 'import os, socket, time; s = socket.socketpair(); p = os.pipe(); time.sleep(300)' & exec sleep 300" > "$S/session.out" 2>&1 &
SUP=$!
for _ in $(seq 50); do [ "$(cat "$D/conf")" = new ] && break; sleep 0.1; done
sleep 1
kill -9 $SUP
wait $SUP 2> /dev/null || true
TX=$(hg_newtx)
"$HG_BIN" rollback --state-dir "$STATE" "$TX" --script > /dev/null
kill -STOP "$P"
go 1 "rollback.sh, a socket held" sh "$STATE/tx/$TX/rollback.sh" --force
rolled "rollback.sh, a socket held"
kill -CONT "$P"
go 0 "rollback.sh, answering" sh "$STATE/tx/$TX/rollback.sh" --force
no_bad
