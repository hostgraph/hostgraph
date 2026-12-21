# Health checks before the session (phase 3 step 6, D16): a check that
# already fails refuses the start and nothing runs (no session, no
# marker, the file untouched): a failing command (its exit and output in
# the message), one over the 10 s limit (killed), a bad `--checks` and
# `--check-failures 0` (refused as options). A passing one: `try` says
# so, the session runs, try.jsonl has the `before` record and `checks`
# the configuration; with the default built-ins the line names them.
source "$E2E/lib.sh"
setup try-check-pre
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
F=$E/f
echo orig > "$F"
T=("$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 60000)
none() { [ -z "$(ls "$STATE/tx" 2> /dev/null)" ]; }

# 1. A failing command.
rc=0
"${T[@]}" --check 'echo the service is down; exit 3' -- sh -c "echo new > $F" > "$S/1.out" 2>&1 || rc=$?
[ $rc = 2 ] || { cat "$S/1.out"; die "1: exit $rc, wanted 2"; }
grep -q "hostgraph: try: a check fails before the session (echo the service is down; exit 3 (exit 3): the service is down); nothing was run" "$S/1.out" || { cat "$S/1.out"; die "1: message"; }
[ "$(cat "$F")" = orig ] || die "1: the command ran"
none || die "1: a session: $(ls "$STATE/tx")"
tn_armed_here && die "1: armed"
echo "1: a failing check refuses the start; nothing ran"

# 2. Over the time limit.
t0=$(date +%s)
rc=0
"${T[@]}" --checks none --check 'sleep 30' -- sh -c "echo new > $F" > "$S/2.out" 2>&1 || rc=$?
t=$(( $(date +%s) - t0 ))
[ $rc = 2 ] || { cat "$S/2.out"; die "2: exit $rc"; }
grep -q "(sleep 30: (killed after 10 s)); nothing was run" "$S/2.out" || { cat "$S/2.out"; die "2: message"; }
[ $t -ge 10 ] && [ $t -le 16 ] || die "2: took $t s"
[ "$(cat "$F")" = orig ] && none || die "2: ran"
echo "2: a check over 10 s is killed and refuses the start (${t} s)"

# 3. Options.
rc=0; "${T[@]}" --checks http -- true > "$S/3.out" 2>&1 || rc=$?
[ $rc = 2 ] && grep -q "checks http: the built-ins are ssh and units (or none)" "$S/3.out" || { cat "$S/3.out"; die "3: --checks http"; }
rc=0; "${T[@]}" --check-failures 0 -- true > "$S/3b.out" 2>&1 || rc=$?
[ $rc = 2 ] && grep -q "check-failures: a number from 1" "$S/3b.out" || { cat "$S/3b.out"; die "3: --check-failures 0"; }
none || die "3: a session"
echo "3: bad options refused"

# 4. Passing: the default built-ins and a command.
"${T[@]}" --check 'test -e /etc/hostname' -- sh -c "echo new > $F" > "$S/4.out" 2>&1 || { cat "$S/4.out"; die "4: try"; }
grep -Eq "^hostgraph: checks before the session: (ssh, )?units, test -e /etc/hostname: passed\.$" "$S/4.out" || { cat "$S/4.out"; die "4: line"; }
[ "$(cat "$F")" = new ] || die "4: the command did not run"
TX=$(hg_newtx)
python3 - "$STATE/tx/$TX" <<'EOF' || die "4: records"
import json, sys
d = sys.argv[1]
recs = [json.loads(l) for l in open(d + "/try.jsonl")]
before = [r for r in recs if r["type"] == "check" and r["phase"] == "before"]
names = [r["name"] for r in before]
assert names[-2:] == ["units", "test -e /etc/hostname"], names
assert all(r["ok"] and r["exit"] == 0 for r in before), before
cfg = dict(l.split("=", 1) for l in open(d + "/checks").read().splitlines())
assert cfg["units"] == "1" and cfg["failures"] == "3", cfg
EOF
"$HG_BIN" confirm --state-dir "$STATE" --from-any "$TX" > "$S/4c.out" 2>&1 || { cat "$S/4c.out"; die "4: confirm"; }
grep -Eq "^hostgraph: checks: (ssh, )?units, test -e /etc/hostname: passed\.$" "$S/4c.out" || { cat "$S/4c.out"; die "4: confirm's checks"; }
grep -q '"type":"check".*"phase":"confirm"' "$STATE/tx/$TX/try.jsonl" || die "4: no confirm record"
echo "4: passing checks: said, recorded, run again at confirm"
echo "try-check-pre: ok"
