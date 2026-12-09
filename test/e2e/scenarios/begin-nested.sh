# Inside a session (detected by cgroup), `hostgraph begin` and
# `hostgraph trace` are refused with exit 2 and create no transaction; the
# session goes on.
source "$E2E/lib.sh"
setup begin-nested
shell_home
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
p.line(f"hostgraph begin --state-dir {STATE}; echo rc=$?")
p.expect(r"already inside session [0-9a-f]{6}; nested sessions are not supported")
p.expect("rc=2")
p.expect(PROMPT)
p.line(f"hostgraph trace --state-dir {STATE} -- true; echo rc=$?")
p.expect("nested sessions are not supported")
p.expect("rc=2")
p.expect(PROMPT)
# Through a child process too (cgroup membership is inherited).
p.line(f"bash -c 'hostgraph trace --state-dir {STATE} -- true'; echo rc=$?")
p.expect("rc=2")
p.expect(PROMPT)
run(p, f"echo still > {S}/f")
p.line("exit")
assert p.wait() == 0
assert len(txdirs()) == 1, txdirs()
assert open(f"{S}/f").read() == "still\n"
print("ok")
PY
