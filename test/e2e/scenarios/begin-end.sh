# `hostgraph end` from anywhere in the session (here a child process) ends
# it: the shell gets SIGHUP, a leftover process keeps the session open until
# it exits, end_reason is "end". In a trace session `hostgraph end` is an
# error (there is no interactive shell to end).
source "$E2E/lib.sh"
setup begin-end
shell_home
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f"nohup sh -c 'touch {S}/ready; sleep 2; echo late > {S}/late' >/dev/null 2>&1 &")
import time
while not os.path.exists(f"{S}/ready"):   # SIGHUP before nohup ignores it would kill it
    time.sleep(0.05)
p.line("bash -c 'hostgraph end'")
p.expect(r"hostgraph: ending session [0-9a-f]{6}")
p.expect(r"still supervising \d+ leftover")
p.expect(r"ended \(end\)", timeout=15)
st = p.wait()
t = txdirs()[-1]
m = meta(t)
assert m["end_reason"] == "end", m
assert open(f"{S}/late").read() == "late\n"
ev = events(t)
assert [e for e in ev if e["op"] == "create" and e["path"] == f"{S}/late"]
print("ok")
PY
"$HG_BIN" trace --state-dir "$STATE" -- "$HG_BIN" end > "$S/out" 2>&1 && die "end in a trace session succeeded"
grep -q "ends shell sessions" "$S/out" || die "unexpected message: $(cat "$S/out")"
