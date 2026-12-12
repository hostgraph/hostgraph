# Rollback refuses (exit 2, nothing changed): inside a session, a
# transaction that is still running, while another session runs, while
# another rollback holds the lock, a transaction that changed the package
# database (until 2b), a log without rollback data (before phase 2), --to
# a checkpoint the transaction does not have (rb-checkpoint has the rest).
source "$E2E/lib.sh"
setup rb-refuse
CLEANUP_HOOK='pkill -KILL -f "sleep 31.5" ; for c in /sys/fs/cgroup/hostgraph/*/; do [ -d "$c" ] && [ "$(sed -n "s/populated //p" $c/cgroup.events)" = 0 ] && rmdir "$c"; done'
printf 'f0\n' > "$E/f"
hg -- bash -c "printf f1 >> $E/f"
TX=$(basename "$(txdir)")
expect_refused() { # what pattern ARGS...
    local what=$1 pat=$2 rc=0
    shift 2
    "$@" > "$S/out" 2>&1 || rc=$?
    cat "$S/out"
    [ $rc = 2 ] || die "$what: expected exit 2, got $rc"
    grep -q "$pat" "$S/out" || die "$what: message"
    [ "$(cat "$E/f")" = "$(printf 'f0\nf1')" ] || die "$what: the file changed"
}
expect_refused "inside a session" "rollback must run outside any session" hg -- "$HG_BIN" rollback --state-dir "$STATE" "$TX"
expect_refused "--to" "has no checkpoints" rb "$TX" --to 1

"$HG_BIN" trace --state-dir "$STATE" -- sleep 31.5 > /dev/null 2>&1 &
bg=$!
# Wait for the session's meta.json, not only its directory.
for _ in $(seq 50); do
    [ "$(ls "$STATE/tx" | wc -l)" -ge 3 ] && [ -s "$(txdir)/meta.json" ] && break
    sleep 0.1
done
RUN=$(basename "$(txdir)")
expect_refused "running transaction" "is still running" rb "$RUN"
expect_refused "another session" "sessions are running" rb "$TX"
pkill -KILL -f "sleep 31.5" || true
wait $bg || true

flock "$STATE/rollback.lock" sleep 3 &
lk=$!
sleep 0.3
expect_refused "concurrent rollback" "another rollback is running" rb "$TX"
wait $lk

# Transactions made by hand from TX: ones that changed the package
# database (/var/lib/dpkg, and debconf and apt's extended_states, which are
# package state too: D5), one from before rollback data existed.
for pkgpath in /var/lib/dpkg/status /var/cache/debconf/config.dat /var/lib/apt/extended_states; do
    D1=$STATE/tx/${TX%-*}-d9b0b0
    cp -a "$STATE/tx/$TX" "$D1"
    python3 - "$D1" "$pkgpath" <<'PY'
import json, sys
p = sys.argv[1] + "/events.jsonl"
evs = [json.loads(l) for l in open(p)]
w = [e for e in evs if e["op"] == "write"][0]
w = dict(w, path=sys.argv[2], seq=len(evs))
open(p, "a").write(json.dumps(w) + "\n")
PY
    expect_refused "dpkg-db: $pkgpath" "package rollback comes in phase 2b" rb d9b0b0
    rm -rf "$D1"
done
D2=$STATE/tx/${TX%-*}-a9a9a9
cp -a "$STATE/tx/$TX" "$D2"
sed -i 's/"rollback_data":[0-9]*,//' "$D2/meta.json"
expect_refused "pre-phase-2 log" "without rollback data" rb a9a9a9
rm -rf "$D2"
