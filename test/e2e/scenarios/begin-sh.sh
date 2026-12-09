# SHELL=/bin/sh (dash on Debian and Ubuntu): marker in PS1, steps by the
# process rule. An unsupported shell (a copy of dash under another name)
# gets no marker, a one-line notice, and HOSTGRAPH_TX.
source "$E2E/lib.sh"
setup begin-sh
shell_home
cp "$(readlink -f /bin/sh)" "$S/myshell"
ptyrun <<'PY'
env = dict(ENV, SHELL="/bin/sh")
p = begin(env)
SHP = r"\[hgr [0-9a-f]{6}\] # "
p.expect(SHP)
run(p, f"echo a > {S}/f1", SHP)
run(p, f"touch {S}/f2; touch {S}/f3", SHP)
p.line("exit")
assert p.wait() == 0
t = txdirs()[-1]
m = meta(t)
assert m["kind"] == "shell" and m["command"][1:] == ["-i"], m["command"]
ev = events(t)
assert not [e for e in ev if e["op"] == "step"]
def step_of(path):
    return [e for e in ev if e["op"] == "create" and e["path"] == path][0]["step"]
st = [step_of(f"{S}/f{i}") for i in (1, 2, 3)]
assert st[0] == 0 and 0 < st[1] < st[2], st   # builtin redirect: the shell itself; one step per child
env = dict(ENV, SHELL=f"{S}/myshell", PS1="MY$ ")
p = begin(env)
p.expect("no prompt marker for " + S + "/myshell")
p.expect(r"MY\$ ")
p.line("echo tx=:$HOSTGRAPH_TX:")
m = p.expect(r"tx=:([0-9TZ.]+-[0-9a-f]{6}):")
p.expect(r"MY\$ ")
p.line("exit")
assert p.wait() == 0
assert txdirs()[-1].endswith(m.group(1).decode())
print("ok")
PY
