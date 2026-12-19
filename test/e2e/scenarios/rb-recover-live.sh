# `hostgraph recover` while a rollback is alive (phase 2 bug, found by
# phase 3 spike 1b): recover must take the rollback lock before it
# decides anything, keep a live rollback's pending marker, say so and exit
# 0; once that rollback is killed, recover resumes it. Also through
# `recover --boot`, the early boot unit's command (then `recover --late`,
# the late unit's: two resumes). And a stale pid: a killed
# rollback whose meta.json still says "running" with the pid of another
# live hostgraph process (pid reuse, e.g. after a reboot) is resumed, not
# taken for alive.
source "$E2E/lib.sh"
setup rb-recover-live
PENDING=/var/lib/hostgraph/pending
CLEANUP_HOOK='touch "$S/go" 2>/dev/null; [ -n "${HOLD:-}" ] && wait "$HOLD" 2>/dev/null
grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f'
D=$E/demo
mkdir -p "$D"
for i in 1 2 3 4 5; do printf 'v%s\n' "$i" > "$D/f$i.conf"; done
treefp "$D" > "$S/before.fp"
WORK="cd $D; for i in 1 2 3 4 5; do sed -i s/v/w/ f\$i.conf; done; echo new > g.conf"

session() { # NAME: a fresh state dir, the session, TX
    STATE=$S/$1; export STATE
    hg -- bash -c "$WORK" > /dev/null || die "$1: session failed"
    TX=$(basename "$(txdir)"); export TX
}
newest_rb() { ls "$STATE/tx" | LC_ALL=C sort | grep -v "^$TX\$" | tail -n 1; }
wait_marker() { # wait until the rollback in $STATE has its pending marker
    local i rid
    for i in $(seq 200); do
        rid=$(newest_rb)
        [ -n "$rid" ] && [ -f "$PENDING/$rid" ] && { echo "$rid"; return 0; }
        sleep 0.05
    done
    return 1
}
finished_ok() { # NAME [RESUMES]: tree as before, one rollback transaction, finished, no marker
    treefp "$D" | diff "$S/before.fp" - >&2 || die "$1: tree differs from an uninterrupted rollback"
    local rid; rid=$(newest_rb)
    [ ! -e "$PENDING/$rid" ] || die "$1: marker left"
    python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); n=int(sys.argv[2]); assert m["status"]=="finished" and m.get("resumes",0)==n, (m["status"], m.get("resumes"))' \
        "$STATE/tx/$rid/meta.json" "${2:-1}" || die "$1: rollback not finished with ${2:-1} resume(s)"
}

# 1. A live rollback, stopped at a failpoint (it waits for $S/go, then
#    dies): its marker exists and it holds the lock.
for how in plain boot; do
    session live-$how
    rm -f "$S/go"
    rb "$TX" --test-crash-at after-wal:1 --test-crash-wait "$S/go" > "$S/live-$how.out" 2>&1 &
    RB=$!
    RID=$(wait_marker) || { touch "$S/go"; die "$how: no marker while the rollback runs"; }
    kill -0 $RB 2>/dev/null || die "$how: the rollback is not alive"
    args=(); [ $how = boot ] && args=(--boot)
    rc=0; "$HG_BIN" recover "${args[@]}" > "$S/live-$how.recover" 2>&1 || rc=$?
    cat "$S/live-$how.recover"
    [ $rc = 0 ] || { touch "$S/go"; die "$how: recover exit $rc while a rollback is alive, expected 0"; }
    [ -f "$PENDING/$RID" ] || { touch "$S/go"; die "$how: recover removed the marker of a live rollback"; }
    grep -q "is running.*marker kept" "$S/live-$how.recover" || { touch "$S/go"; die "$how: recover does not say the rollback is running"; }
    # Let it die at the failpoint; then recover resumes it.
    touch "$S/go"
    rc=0; wait $RB || rc=$?
    [ $rc = 137 ] || { cat "$S/live-$how.out"; die "$how: rollback exit $rc, expected the kill (137)"; }
    [ -f "$PENDING/$RID" ] || die "$how: no marker after the kill"
    rc=0; "$HG_BIN" recover "${args[@]}" > "$S/live-$how.resume" 2>&1 || rc=$?
    [ $rc = 0 ] || { cat "$S/live-$how.resume"; die "$how: resume exit $rc"; }
    grep -q "resuming rollback" "$S/live-$how.resume" || { cat "$S/live-$how.resume"; die "$how: recover did not resume"; }
    n=1
    if [ $how = boot ]; then
        rc=0; "$HG_BIN" recover --late > "$S/live-$how.late" 2>&1 || rc=$?
        [ $rc = 0 ] || { cat "$S/live-$how.late"; die "$how: the late part exit $rc"; }
        n=2
    fi
    finished_ok "live-$how" $n
    echo "$how: marker kept while alive, resumed after the kill"
done

# 2. A stale pid: the killed rollback's meta.json says "running" with the
#    pid of another live hostgraph process (a session in another state
#    dir, as a reused pid after a reboot would be).
session stale
rc=0; rb "$TX" --test-crash-at after-wal:1 > "$S/stale.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/stale.out"; die "stale: rollback exit $rc, expected the kill (137)"; }
RID=$(newest_rb)
[ -f "$PENDING/$RID" ] || die "stale: no marker after the kill"
# (It ends by itself: a killed supervisor leaves its cgroup, a known gap.)
"$HG_BIN" trace --state-dir "$S/holder" --risk-zone none -- sleep 4 > /dev/null 2>&1 &
HOLD=$!
for i in $(seq 100); do [ "$(readlink /proc/$HOLD/exe 2>/dev/null)" ] && break; sleep 0.05; done
python3 - "$STATE/tx/$RID/meta.json" "$HOLD" <<'PY' || die "stale: meta.json"
import json, sys
p, pid = sys.argv[1], int(sys.argv[2])
m = json.load(open(p))
assert m["status"] == "running", m["status"]
m["supervisor"]["pid"] = pid
open(p, "w").write(json.dumps(m) + "\n")
PY
rc=0; "$HG_BIN" recover > "$S/stale.recover" 2>&1 || rc=$?
wait $HOLD 2>/dev/null || true; HOLD=
[ $rc = 0 ] || { cat "$S/stale.recover"; die "stale: recover exit $rc"; }
[ -f "$PENDING/$RID" ] && { cat "$S/stale.recover"; die "stale: marker kept, not resumed"; }
grep -q "resuming rollback" "$S/stale.recover" || { cat "$S/stale.recover"; die "stale: recover did not resume (a reused pid taken for a live rollback)"; }
finished_ok stale
echo "stale pid: resumed"
