# A health check fails after the session (phase 3 step 6, D16): the
# nginx example of docs/phases/phase-3.md with hostgraph-testpkgd. The
# daemon runs before the session; the session adds a drop-in that makes
# it fail (Environment=FAIL=main), reloads and restarts it.
# 1. `--check 'systemctl is-active ...'` fails at the clock's start and
#    every 10 s: "1 of 3", "2 of 3", then "3 of 3: rolling back"; the
#    decision `check_failed`, the record, the rollback `check-failed`
#    before the deadline; the drop-in is gone and the daemon runs again.
# 2. The `units` built-in sees the same failure (a unit failed since the
#    start); `--check-failures 1`: the clock's start alone rolls back.
# 3. A check that fails at confirm: nothing confirmed, the clock runs; it
#    passes again, confirm keeps the change.
# 4. The same after `confirm --end` ended the root: the refusal says the
#    session has ended and when it is rolled back, or sooner (the check's
#    name, K of N in a row); the watcher's check then rolls it back.
# 5. The same refusal, then the check passes: confirm keeps the change.
# timeout: 600
source "$E2E/lib.sh"
setup try-check-fail
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
PKGS=$(dirname "$HG_TESTPKG_DEB")
DEB=$PKGS/hostgraph-testpkgd_1.0_all.deb
U=hostgraph-testpkgd.service
D=/var/lib/hostgraph-testpkgd
DD=/etc/systemd/system/$U.d
OVR=$DD/hgt-check.conf
dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkgd 2> /dev/null | grep -q . && die "hostgraph-testpkgd is known to dpkg; purge it first"
[ ! -e $D ] || die "$D exists"
d_cleanup() {
    tn_disarm
    systemctl stop $U > /dev/null 2>&1 || true
    rm -rf "$DD"
    dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || true
    rm -rf $D /run/hostgraph-testpkgd.env /run/hostgraph-testpkgd.ready
    systemctl daemon-reload || true
    systemctl reset-failed $U > /dev/null 2>&1 || true
    return 0
}
CLEANUP_HOOK=d_cleanup
dpkg -i "$DEB" > "$S/dpkg.out" 2>&1 || { cat "$S/dpkg.out"; die "dpkg -i"; }
tn_wait 20 "the daemon does not run" systemctl is-active --quiet $U
BREAK="mkdir -p $DD && printf '[Service]\\nEnvironment=FAIL=main\\n' > $OVR && systemctl daemon-reload && systemctl restart $U && sleep 3"
T=("$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 120000 --checks none)

ended() { python3 -c 'import json, sys; m = json.load(open(sys.argv[1])); sys.exit(0 if m.get("end") else 1)' "$STATE/tx/$TX/meta.json"; }
rolled() { grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"; }
verdict() { # LEG CHECK: the decision, the records, the rollback's reason
    python3 - "$STATE" "$TX" "$1" "$2" <<'EOF'
import glob, json, sys
state, tx, leg, check = sys.argv[1:]
d = state + "/tx/" + tx
dec = dict(l.split("=", 1) for l in open(d + "/decision").read().splitlines())
assert dec["kind"] == "check_failed" and dec["by"] == "watcher", (leg, dec)
recs = [json.loads(l) for l in open(d + "/try.jsonl")]
cf = [r for r in recs if r["type"] == "check_failed"]
assert len(cf) == 1 and cf[0]["check"] == check, (leg, cf)
assert not [r for r in recs if r["type"] == "expired"], (leg, "expired")
rb = [r for r in recs if r["type"] == "rolled_back"]
assert rb and rb[-1]["exit_code"] == 0, (leg, rb)
runs = [r for r in recs if r["type"] == "check" and r["name"] == check and r["phase"] != "before"]
assert runs and runs[0]["phase"] == "start" and not any(r["ok"] for r in runs), (leg, runs)
for m in glob.glob(state + "/tx/*/meta.json"):
    j = json.load(open(m))
    if j.get("rolls_back") == tx:
        assert j["unattended"]["reason"] == "check-failed", (leg, j.get("unattended"))
        break
else:
    raise AssertionError((leg, "no rollback"))
print(len(runs))
EOF
}
healthy() { # LEG: the drop-in gone, the daemon running again
    [ ! -e "$OVR" ] || die "$1: the drop-in is still there"
    tn_wait 20 "$1: the daemon does not run again" systemctl is-active --quiet $U
}

# 1. A --check fails three times.
"${T[@]}" --check "systemctl is-active --quiet $U" -- sh -c "$BREAK" > "$S/1.out" 2>&1 || { cat "$S/1.out"; die "1: try"; }
grep -q "^hostgraph: checks before the session: systemctl is-active --quiet $U: passed\.$" "$S/1.out" || { cat "$S/1.out"; die "1: before"; }
TX=$(hg_newtx)
systemctl is-failed --quiet $U || die "1: the session did not break the daemon"
tn_wait 90 "1: not rolled back" rolled
n=$(verdict 1 "systemctl is-active --quiet $U") || die "1: verdict"
[ "$n" = 3 ] || die "1: $n failing runs, wanted 3"
J=$(tn_journal "$TX")
echo "$J" | grep -q "hostgraph: check failed: systemctl is-active --quiet $U (exit 3), 1 of 3$" || { echo "$J"; die "1: no 1 of 3"; }
echo "$J" | grep -q "hostgraph: check failed: systemctl is-active --quiet $U (exit 3), 2 of 3$" || { echo "$J"; die "1: no 2 of 3"; }
echo "$J" | grep -q "hostgraph: check failed: systemctl is-active --quiet $U (exit 3), 3 of 3: rolling back ${TX: -6} (unattended)$" || { echo "$J"; die "1: no 3 of 3"; }
echo "$J" | grep -q "hostgraph: ${TX: -6} failed its health checks: rolling back (unattended)" || { echo "$J"; die "1: the rollback's first line"; }
healthy 1
"$HG_BIN" show --state-dir "$STATE" "$TX" | grep -q "try: a health check failed: rolled back before the deadline at .* by watcher" || die "1: show"
"$HG_BIN" list --state-dir "$STATE" | grep "${TX: -6}" | grep -q check_failed || { "$HG_BIN" list --state-dir "$STATE"; die "1: list"; }
echo "1: a --check failed 3 times in a row: rolled back before the deadline, the daemon runs again"

# 2. The units built-in, --check-failures 1.
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 120000 --checks units --check-failures 1 -- sh -c "$BREAK" > "$S/2.out" 2>&1 || { cat "$S/2.out"; die "2: try"; }
TX=$(hg_newtx)
tn_wait 60 "2: not rolled back" rolled
n=$(verdict 2 units) || die "2: verdict"
[ "$n" = 1 ] || die "2: $n failing runs, wanted 1 (the clock's start)"
grep '"type":"check".*"name":"units".*"phase":"start"' "$STATE/tx/$TX/try.jsonl" | grep -q "failed since the start: $U" || die "2: the units record: $(grep '"name":"units"' "$STATE/tx/$TX/try.jsonl")"
healthy 2
echo "2: the units built-in; --check-failures 1 rolls back at the clock's start"

# 3. Confirm refused while a check fails, kept once it passes.
touch "$S/ok"
"${T[@]}" --check "test -e $S/ok" -- sh -c "rm $S/ok; echo kept > $E/f" > "$S/3.out" 2>&1 || { cat "$S/3.out"; die "3: try"; }
TX=$(hg_newtx)
rc=0
"$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/3c.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/3c.out"; die "3: confirm exit $rc"; }
grep -q "a check fails (test -e $S/ok (exit 1)): nothing was confirmed; the clock keeps running: rolled back at [0-9:]* UTC (in [0-9]* s) unless confirmed, or sooner if test -e $S/ok keeps failing ([01] of 3 in a row)$" "$S/3c.out" || { cat "$S/3c.out"; die "3: confirm's message"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "3: a decision"
touch "$S/ok"
"$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/3d.out" 2>&1 || { cat "$S/3d.out"; die "3: confirm after"; }
grep -q "^kind=confirmed$" "$STATE/tx/$TX/decision" || die "3: not confirmed"
[ "$(cat "$E/f")" = kept ] || die "3: the change is gone"
echo "3: confirm refused while a check fails; confirmed once it passes"

# 4. `confirm --end` ends the root first, then a check fails: the refusal
#    says the session has ended and when it is rolled back (a `max`
#    clock, after its 1 min, gives the deadline while the command runs),
#    or sooner, with the check's name and the watcher's failures in a row
#    (0 or 1 of 3: confirm runs right after the clock starts; its own run
#    does not count). Then the watcher's runs of the failing check decide
#    `check_failed` before the deadline, as the refusal said.
touch "$S/ok"
"${T[@]}" --max-duration 1m --check "test -e $S/ok" -- sh -c "rm $S/ok; echo e4 > $E/f; sleep 100" > "$S/4.out" 2>&1 &
TP=$!
tn_wait 20 "4: no change" grep -qx e4 "$E/f"
TX=$(hg_newtx)
tn_wait 80 "4: no max clock" grep -q '"type":"clock".*"source":"max"' "$STATE/tx/$TX/try.jsonl"
rc=0
"$HG_BIN" confirm --state-dir "$STATE" --from-any --end "$TX" > "$S/4c.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/4c.out"; die "4: confirm exit $rc"; }
grep -q "a check fails (test -e $S/ok (exit 1)): nothing was confirmed. The session has ended (this confirm ended its root, pid [0-9]*); it is rolled back at [0-9:]* UTC (in [0-9]* s) unless confirmed, or sooner if test -e $S/ok keeps failing ([01] of 3 in a row): confirm again once the check passes$" "$S/4c.out" || { cat "$S/4c.out"; die "4: confirm's message"; }
tn_wait 60 "4: not rolled back" rolled
python3 - "$STATE/tx/$TX" "test -e $S/ok" <<'EOF2' || die "4: verdict"
import json, sys
d, check = sys.argv[1:]
dec = dict(l.split("=", 1) for l in open(d + "/decision").read().splitlines())
assert dec["kind"] == "check_failed" and dec["by"] == "watcher", dec
recs = [json.loads(l) for l in open(d + "/try.jsonl")]
cf = [r for r in recs if r["type"] == "check_failed"]
assert len(cf) == 1 and cf[0]["check"] == check and cf[0]["failures"] == 3, cf
assert not [r for r in recs if r["type"] == "expired"], "expired"
rb = [r for r in recs if r["type"] == "rolled_back"]
assert rb and rb[-1]["exit_code"] == 0, rb
EOF2
wait $TP || true
[ "$(cat "$E/f")" = kept ] || die "4: the change is still there"
echo "4: confirm --end, then a failing check: the session has ended, rolled back at its deadline unless confirmed, or sooner (K of 3); the watcher's check rolled it back before the deadline"
# 5. The refusal's promise after `confirm --end`: once the check passes,
#    a second confirm keeps the change. --check-failures 1000: the
#    watcher's runs must not decide `check_failed` in that window (leg 4
#    shows they do by default).
touch "$S/ok"
"${T[@]}" --max-duration 1m --check-failures 1000 --check "test -e $S/ok" -- sh -c "rm $S/ok; echo e5 > $E/f; sleep 100" > "$S/5.out" 2>&1 &
TP=$!
tn_wait 20 "5: no change" grep -qx e5 "$E/f"
TX=$(hg_newtx)
tn_wait 80 "5: no max clock" grep -q '"type":"clock".*"source":"max"' "$STATE/tx/$TX/try.jsonl"
rc=0
"$HG_BIN" confirm --state-dir "$STATE" --from-any --end "$TX" > "$S/5c.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/5c.out"; die "5: confirm exit $rc"; }
grep -q "The session has ended (this confirm ended its root, pid [0-9]*); it is rolled back at .* of 1000 in a row): confirm again once the check passes$" "$S/5c.out" || { cat "$S/5c.out"; die "5: confirm's message"; }
[ ! -e "$STATE/tx/$TX/decision" ] || die "5: a decision"
wait $TP || true
touch "$S/ok"
"$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/5d.out" 2>&1 || { cat "$S/5d.out"; die "5: confirm after"; }
grep -q "^kind=confirmed$" "$STATE/tx/$TX/decision" || die "5: not confirmed"
[ "$(cat "$E/f")" = e5 ] || die "5: the change is gone"
echo "5: after confirm --end and a failing check, confirmed once the check passes"
echo "try-check-fail: ok"
