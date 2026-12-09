# hostgraph begin: a supervised interactive bash with the prompt marker. The
# user's ~/.bashrc still applies, including its own PROMPT_COMMAND, which
# still sees the exit status of the last command. HOSTGRAPH_TX is set, the
# shell's exit status is passed through, meta.json describes the session.
source "$E2E/lib.sh"
setup begin-basic
shell_home
echo 'PROMPT_COMMAND='"'"'LASTST=$?'"'" >> "$S/home/.bashrc"
ptyrun <<'PY'
p = begin()
m = p.expect(r"session (\S+) started \(short id ([0-9a-f]{6})\)")
txid, short = m.group(1).decode(), m.group(2).decode()
assert txid.endswith("-" + short), (txid, short)
p.expect(r"\[hgr " + short + r"\] TP# ")
run(p, "false")
p.line("echo st=$LASTST tx=$HOSTGRAPH_TX")
p.expect("st=1 tx=" + re.escape(txid))
p.expect(PROMPT)
run(p, "echo x > " + S + "/f")
p.line("exit 3")
p.expect(r"session " + short + r" ended: \d+ steps? with changes, \d+ originals? saved\.")
st = p.wait()
assert st == 3, st
t = txdirs()[-1]
assert t.endswith(txid), t
m = meta(t)
assert m["kind"] == "shell" and m["status"] == "finished", m
assert m["end_reason"] == "exit" and m["exit_code"] == 3, m
assert m["shell"].endswith("/bash"), m["shell"]
assert m["command"][1] == "--rcfile" and m["command"][-1] == "-i", m["command"]
rc = open(os.path.join(t, "shellrc")).read()
assert "__hgr_step_start" in rc and ". /etc/bash.bashrc" not in rc
ev = events(t)
f = [e for e in ev if e["op"] == "create" and e["path"] == S + "/f"]
assert len(f) == 1 and f[0]["pid"] == m["supervisor"]["root_pid"], f
print("ok")
PY
