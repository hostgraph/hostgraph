# The step hooks are a labeling aid: once the user removes them, steps fall
# back to the process rule (one per direct child of the shell).
source "$E2E/lib.sh"
setup begin-nohook
shell_home
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f"echo a > {S}/f1")
run(p, "PS0=")
run(p, "PROMPT_COMMAND=")
run(p, f"touch {S}/f2")
run(p, f"cp {S}/f1 {S}/f3; touch {S}/f4")
p.line("exit")
assert p.wait() == 0
ev = events(txdirs()[-1])
lines = [e["line"] for e in ev if e["op"] == "step"]
assert lines == [f"echo a > {S}/f1", "PS0="], lines
def step_of(path):
    return [e for e in ev if e["op"] == "create" and e["path"] == path][0]["step"]
s2, s3, s4 = (step_of(f"{S}/f{i}") for i in (2, 3, 4))
assert len({s2, s3, s4}) == 3 and min(s2, s3, s4) > 2, (s2, s3, s4)
print("ok")
PY
