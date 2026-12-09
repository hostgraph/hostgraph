# Lost terminal in the middle of a rollback (SSH drop, the core case): the
# rollback ignores SIGHUP, stops printing to the dead terminal, finishes,
# verifies, and the tree is as before the session. The hangup must land
# mid-run: at least one step done, not all.
source "$E2E/lib.sh"
setup rb-sighup
D=$E/t
mkdir -p "$D"
printf 'keep\n' > "$D/orig"
printf 'gone\n' > "$D/old"
touch -d '2021-01-02 03:04:05' "$D/orig" "$D/old"
treefp "$D" > "$S/before.fp"
hg -- bash -c "cd $D && for i in \$(seq 1500); do echo \$i > f\$i; done; echo x >> orig; rm old"
TX=$(basename "$(txdir)")
export TX
ptyrun <<'PY'
import time
p = Pty([HG, "rollback", "--state-dir", STATE, os.environ["TX"]], env=ENV, cwd=S, timeout=180)
p.expect(r"rolling back [0-9a-f]{6} ")
tx = os.environ["TX"]
deadline = time.time() + 60
while True:
    rb = [t for t in txdirs() if not t.endswith(tx)]
    n = open(os.path.join(rb[0], "events.jsonl")).read().count('"op":"rb_done"') if rb else 0
    if n >= 20:
        break
    assert time.time() < deadline, "rollback did not start"
    time.sleep(0.01)
p.close()
at_hangup = n
st = p.wait(timeout=180)
m = meta(rb[0])
print("hangup after", at_hangup, "of", m["summary"]["steps"], "steps; exit", st)
assert st == 0, st
assert m["status"] == "finished" and m["exit_code"] == 0, m
assert at_hangup < m["summary"]["steps"], "the rollback finished before the hangup: make it longer"
s = m["summary"]
assert s["ran"] == s["steps"] and s["skipped"] == 0 and s["failed"] == 0 and s["mismatches"] == 0, s
PY
treefp "$D" | diff "$S/before.fp" - || die "tree differs from before the session"
