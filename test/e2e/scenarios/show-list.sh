# hostgraph list / show on real transactions: a trace (sed -i, mv), file
# names with an escape sequence and a non-UTF-8 byte, a shell session with a
# checkpoint, and a transaction whose supervisor is gone (crashed). Checks:
# no line over 80 columns, nothing from the session reaches the terminal
# unescaped, --json agrees with the log, short ids and prefixes resolve,
# ppid is on every event.
source "$E2E/lib.sh"
setup show-list
shell_home
printf 'orig\n' > "$E/hosts"
hg -- bash -c "echo hello > $E/demo.conf; sed -i s/hello/world/ $E/demo.conf; sed -i s/orig/changed/ $E/hosts; mv $E/demo.conf $E/x.conf; true" > /dev/null 2>&1
hg -- bash -c "touch $'$S/\e[31mred' $'$S/bad\xff'" > /dev/null 2>&1
ptyrun <<'PY'
p = begin()
p.expect(PROMPT)
run(p, f"echo a > {E}/s1")
p.line("hostgraph checkpoint mid")
p.expect(PROMPT)
run(p, f"echo b > {E}/s2")
p.line("exit 0")
assert p.wait() == 0
PY
# A copy of the first transaction whose supervisor is gone.
true & dead=$!; wait $dead
first=$(ls "$STATE/tx" | LC_ALL=C sort | head -n 1)
crash=${first%-*}-dead00
cp -a "$STATE/tx/$first" "$STATE/tx/$crash"
python3 - "$STATE/tx/$crash/meta.json" "$dead" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
m["status"], m["end"], m["exit_code"], m["end_reason"] = "running", None, None, None
m["supervisor"]["pid"] = int(sys.argv[2])
m["txid"] = sys.argv[1].split("/")[-2]
json.dump(m, open(sys.argv[1], "w"))
PY
python3 - <<'PY'
import json, os, subprocess, sys
S, E, STATE, HG = (os.environ[k] for k in ("S", "E", "STATE", "HG_BIN"))
def hg(*args, lang="C.UTF-8", code=0):
    env = dict(os.environ, LANG=lang, LC_ALL="")
    r = subprocess.run([HG, *args, "--state-dir", STATE], capture_output=True, env=env)
    assert r.returncode == code, (args, r.returncode, r.stdout, r.stderr)
    return r.stdout
def check_text(out, what):
    for l in out.decode().split("\n"):
        assert len(l) <= 80, (what, len(l), l)
    assert b"\x1b" not in out and b"\xff" not in out, (what, out)
ids = sorted(os.listdir(STATE + "/tx"))
assert len(ids) == 4, ids
crash = [i for i in ids if i.endswith("-dead00")][0]
tr1, tr2, sh = [i for i in ids if i != crash]
def events(t):
    return [json.loads(l) for l in open(f"{STATE}/tx/{t}/events.jsonl")]
def meta(t):
    return json.load(open(f"{STATE}/tx/{t}/meta.json"))

# list: newest first, statuses, 80 columns.
out = hg("list"); check_text(out, "list")
rows = out.decode().splitlines()
assert rows[0].split() == ["TXID", "KIND", "STATUS", "STEPS", "CHANGES", "COMMAND"], rows[0]
assert [r.split()[0] for r in rows[1:]] == sorted(ids, reverse=True), rows
st = {r.split()[0]: r.split()[2] for r in rows[1:]}
assert st[crash] == "crashed" and st[tr1] == st[tr2] == st[sh] == "finished", st
lj = json.loads(hg("list", "--json"))
assert [x["txid"] for x in lj] == sorted(ids, reverse=True)
assert {x["txid"]: x["kind"] for x in lj}[sh] == "shell"

# Every view of every transaction fits and escapes, in UTF-8 and in ASCII.
for t in ids:
    for args in (["show", t], ["show", t, "--tree"], ["show", t, "--tree", "--all"]):
        check_text(hg(*args), args)
        a = hg(*args, lang="C"); check_text(a, args)
        assert all(c < 0x80 for c in a), (args, a)

# Trace 1: sed over an original, a rename of a file created in the session.
j = json.loads(hg("show", tr1[-6:], "--json"))
assert j["txid"] == tr1 and j["status"] == "finished"
paths = {p["path"]: p for p in j["paths"]}
# demo.conf was created in the session: for the session it is x.conf, new.
assert set(paths) == {f"{E}/hosts", f"{E}/x.conf"}, paths.keys()
h = paths[f"{E}/hosts"]
assert h["change"] == "changed" and h["original_saved"] and h["lines"] == {"added": 1, "removed": 1, "approximate": False}, h
x = paths[f"{E}/x.conf"]
assert x["change"] == "created" and not x["original_saved"] and x["detail"] == "new, 1 line", x
# Steps agree with the log.
ev = events(tr1)
assert sorted(s["step"] for s in j["steps"]) == sorted({e["step"] for e in ev if e["op"] != "checkpoint"})
tree = hg("show", tr1, "--tree").decode()
assert f"{E}/hosts  ~1 line" in tree, tree
assert "demo.conf → x.conf  renamed" in tree, tree

# ppid: the root's parent is the supervisor, sed's parent is the root.
m = meta(tr1)
root, sup = m["supervisor"]["root_pid"], m["supervisor"]["pid"]
assert all("ppid" in e for e in ev)
assert all(e["ppid"] == sup for e in ev if e["pid"] == root)
seds = [e for e in ev if e["op"] == "exec" and e["argv"][0] == "sed"]
assert seds and all(e["ppid"] == root for e in seds), seds

# Trace 2: hostile names are escaped in text and exact in JSON.
txt = hg("show", tr2).decode()
assert "\\x1b[31mred" in txt and "bad\\xff" in txt, txt
j = json.loads(hg("show", tr2, "--json"))
names = {os.fsencode(p["path"]) for p in j["paths"]}
assert os.fsencode(S) + b"/\x1b[31mred" in names and os.fsencode(S) + b"/bad\xff" in names, names

# Shell session: typed lines, the checkpoint between them.
tree = hg("show", sh, "--tree").decode()
lines = tree.splitlines()
i1 = next(i for i, l in enumerate(lines) if l.startswith("step ") and f"echo a > {E}/s1" in l)
ic = lines.index("── checkpoint 1: mid ──")
i2 = next(i for i, l in enumerate(lines) if l.startswith("step ") and f"echo b > {E}/s2" in l)
assert i1 < ic < i2, tree
assert "-- checkpoint 1: mid --" in hg("show", sh, "--tree", lang="C").decode()
j = json.loads(hg("show", sh, "--json"))
assert [(c["n"], c["label"]) for c in j["checkpoints"]] == [(1, "mid")]
typed = [s["line"] for s in j["steps"] if s["typed"]]
assert f"echo a > {E}/s1" in typed and "exit 0" in typed, typed

# Resolution: unknown and ambiguous.
hg("show", "zzzzzz", code=1)
hg("show", "2", code=2)
hg("show", code=2)
print("ok")
PY
