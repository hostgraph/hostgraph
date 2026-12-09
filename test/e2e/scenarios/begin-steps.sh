# Steps in bash are command lines as typed (PS0/PROMPT_COMMAND hooks). A
# builtin redirection and a whole pipeline belong to their line; so does a
# background subshell that acts only after the next line started. A
# multi-line loop is one step. A line kept out of history (leading space with
# HISTCONTROL=ignorespace) gets a step without its text. A command
# substitution in PS1 runs between lines and is not part of either line. The
# first line kept out of history is not labeled with HISTFILE's last entry.
# What .bashrc and the first prompt start is step 0; typed lines start at
# step 1.
source "$E2E/lib.sh"
setup begin-steps
shell_home
echo 'HISTCONTROL=ignorespace' >> "$S/home/.bashrc"
echo 'echo old-history-line' > "$S/home/.bash_history"
echo 'PS1='"'"'$(/bin/true)'"'"'"$PS1"' >> "$S/home/.bashrc"
echo "/bin/sh -c 'echo x > $S/startup'" >> "$S/home/.bashrc"
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f" echo first > {S}/f0")
lines = [
    f"echo a > {S}/f1",
    f"printf 'b\\n' | cat > {S}/f2",
    f"(sleep 1; echo y > {S}/g) &",
    f"echo z > {S}/f3",
    "wait",
]
for l in lines:
    run(p, l)
p.line(f"for i in 1 2; do")
p.line(f"echo $i > {S}/h$i")
p.line("done")
p.expect(PROMPT)
run(p, f" echo secret > {S}/sec")
p.line("exit")
assert p.wait() == 0
ev = events(txdirs()[-1])
steps = [e for e in ev if e["op"] == "step"]
got = [e["line"] for e in steps]
want = [None] + lines + [f"for i in 1 2; do echo $i > {S}/h$i; done", None, "exit"]
assert got == want, got
nums = [e["step"] for e in steps]
assert nums == sorted(set(nums)) and nums[0] == 1, nums
trues = {e["step"] for e in ev if e["op"] == "exec" and (e.get("argv") or [""])[0] == "/bin/true"}
assert trues and not trues & set(nums), (trues, nums)   # PS1 children: process rule
by_line = {l: e["step"] for l, e in zip(want, steps)}
def step_of(path):
    c = [e for e in ev if e["op"] == "create" and e["path"] == path]
    assert len(c) == 1, (path, c)
    return c[0]["step"]
assert step_of(f"{S}/startup") == 0
assert step_of(f"{S}/f1") == by_line[lines[0]]
assert step_of(f"{S}/f2") == by_line[lines[1]]
assert step_of(f"{S}/g") == by_line[lines[2]]            # acted during line 4
g = [e for e in ev if e["op"] == "create" and e["path"] == f"{S}/g"][0]
assert g["seq"] > [e for e in steps if e["line"] == lines[3]][0]["seq"]
assert step_of(f"{S}/f3") == by_line[lines[3]]
assert step_of(f"{S}/h1") == step_of(f"{S}/h2") == by_line[want[6]]
assert step_of(f"{S}/f0") == steps[0]["step"]
assert step_of(f"{S}/sec") == steps[7]["step"]
for word in ("secret", "old-history-line", "echo first"):
    bad = [e for e in ev if word in json.dumps(e)]
    assert not bad, f"{word}: a line kept out of history reached the log: {bad}"
hooks = [e for e in ev if e["op"] == "exec" and e["argv"][1:2] == ["_step"]]
assert hooks and all(len(e["argv"]) == 3 and e.get("argv_redacted") for e in hooks if e["argv"][2] == "start"), hooks
# Every typed line was closed by the PROMPT_COMMAND hook.
ends = [e["step"] for e in ev if e["op"] == "step_end"]
assert ends == nums[:-1], (ends, nums)                # `exit` never returns to a prompt
print("ok")
PY
