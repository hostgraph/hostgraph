# hostgraph checkpoint LABEL inside a session: numbered checkpoint events,
# synced, counted in meta.json; a non-ASCII label survives. Outside a session
# the command fails with a clear message.
source "$E2E/lib.sh"
setup begin-checkpoint
shell_home
out=$("$HG_BIN" checkpoint x 2>&1) && die "checkpoint outside a session succeeded"
case $out in *"not in a Hostgraph session"*) ;; *) die "unexpected message: $out" ;; esac
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f"echo a > {S}/f1")
p.line("hostgraph checkpoint after f1")
p.expect(r'hostgraph: checkpoint 1 "after f1" \(seq \d+\)')
p.expect(PROMPT)
p.line("hostgraph checkpoint 'väterchen frost'")
p.expect('checkpoint 2 "väterchen frost"')
p.expect(PROMPT)
p.line("hostgraph checkpoint")
p.expect("usage")
p.expect(PROMPT)
p.line("exit 0")
assert p.wait() == 0
t = txdirs()[-1]
ev = events(t)
cps = [e for e in ev if e["op"] == "checkpoint"]
assert [(e["n"], e["label"]) for e in cps] == [(1, "after f1"), (2, "väterchen frost")], cps
f1 = [e for e in ev if e["op"] == "create" and e["path"] == f"{S}/f1"][0]
assert f1["seq"] < cps[0]["seq"]
assert meta(t)["checkpoints"] == 2
print("ok")
PY
