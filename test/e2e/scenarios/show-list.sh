# hostgraph list / show on real transactions: a trace (sed -i, mv), file
# names with an escape sequence and a non-UTF-8 byte, a shell session with a
# checkpoint, and a transaction whose supervisor is gone (crashed). Checks:
# no line over 80 columns, nothing from the session reaches the terminal
# unescaped, --json agrees with the log, short ids and prefixes resolve,
# ppid is on every event, list has local start time and user, a lock file
# (class runtime) and a file unchanged now are hidden unless --all.
source "$E2E/lib.sh"
setup show-list
shell_home
printf 'orig\n' > "$E/hosts"
printf 'same\n' > "$E/same"
hg -- bash -c "echo hello > $E/demo.conf; sed -i s/hello/world/ $E/demo.conf; sed -i s/orig/changed/ $E/hosts; mv $E/demo.conf $E/x.conf; touch $E/app.lock $E/same; true" > /dev/null 2>&1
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
import json, os, re, subprocess, sys
S, E, STATE, HG = (os.environ[k] for k in ("S", "E", "STATE", "HG_BIN"))
def hg(*args, lang="C.UTF-8", code=0, env=None):
    env = dict(os.environ, LANG=lang, LC_ALL="", **(env or {}))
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

# list: newest first, short ids, local start time, user, statuses, 80 columns.
out = hg("list"); check_text(out, "list")
rows = out.decode().splitlines()
assert rows[0].split() == ["ID", "STARTED", "USER", "KIND", "STATUS", "STEPS", "CHANGES", "COMMAND"], rows[0]
assert [r.split()[0] for r in rows[1:]] == [i[-6:] for i in sorted(ids, reverse=True)], rows
row_re = re.compile(r"^(\w{6})  (\d{4}-\d\d-\d\d \d\d:\d\d \S+) +(\S+) +(\w+) +(\w+) +\d+ +\d+  ")
parsed = {}
for r in rows[1:]:
    mt = row_re.match(r); assert mt, r
    parsed[mt.group(1)] = mt.groups()
st = {i: parsed[i[-6:]][4] for i in ids}
assert st[crash] == "crashed" and st[tr1] == st[tr2] == st[sh] == "finished", st
# Run as root (ssh login or sudo): the login user or root, the same for all.
users = {parsed[i[-6:]][2] for i in ids}
assert len(users) == 1, users
# STARTED in the zone hostgraph found; with TZ=UTC it is meta's start.
out = hg("list", env={"TZ": "UTC"}).decode().splitlines()
start = {r.split()[0]: " ".join(r.split()[1:4]) for r in out[1:]}
for i in ids:
    m0 = json.load(open(f"{STATE}/tx/{i}/meta.json"))
    assert start[i[-6:]] == m0["start"][:10] + " " + m0["start"][11:16] + " UTC", (start, m0["start"])
lj = json.loads(hg("list", "--json"))
assert [x["txid"] for x in lj] == sorted(ids, reverse=True)
assert {x["txid"]: x["kind"] for x in lj}[sh] == "shell"
assert {x["user"] for x in lj} == users, lj
m0 = json.load(open(f"{STATE}/tx/{tr1}/meta.json"))
assert m0["user"]["uid"] == 0 and m0["user"]["name"] == "root", m0["user"]
assert "user" in hg("show", tr1).decode().splitlines()[1]

# Every view of every transaction fits and escapes, in UTF-8 and in ASCII.
for t in ids:
    for args in (["show", t], ["show", t, "--files"], ["show", t, "--all"], ["show", t, "--tree"], ["show", t, "--tree", "--all"]):
        check_text(hg(*args), args)
        a = hg(*args, lang="C"); check_text(a, args)
        assert all(c < 0x80 for c in a), (args, a)

# Trace 1: sed over an original, a rename of a file created in the session.
j = json.loads(hg("show", tr1[-6:], "--json"))
assert j["txid"] == tr1 and j["status"] == "finished"
paths = {p["path"]: p for p in j["paths"]}
# demo.conf was created in the session: for the session it is x.conf, new.
assert set(paths) == {f"{E}/hosts", f"{E}/x.conf", f"{E}/app.lock", f"{E}/same"}, paths.keys()
lock, same = paths[f"{E}/app.lock"], paths[f"{E}/same"]
assert lock["class"] == "runtime" and lock["hidden_by_default"], lock
assert same["class"] == "system" and same["unchanged_now"] and same["hidden_by_default"], same
assert paths[f"{E}/hosts"]["class"] == "system" and not paths[f"{E}/hosts"]["hidden_by_default"]
# Hidden in flat show and the tree, counted in the footer; --all shows them.
for args in (["show", tr1, "--files"], ["show", tr1, "--tree"]):
    txt = hg(*args).decode()
    assert f"{E}/app.lock" not in txt and f"{E}/same" not in txt, (args, txt)
    assert "1 runtime" in txt and "1 unchanged now" in txt, (args, txt)
    txt = hg(*args, "--all").decode()
    assert f"{E}/app.lock" in txt and f"{E}/same" in txt, (args, txt)
assert "runtime (never restored)" in hg("show", tr1, "--all").decode()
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
txt = hg("show", tr2, "--files").decode()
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
# --version and version: one line, "hostgraph V (x86_64-linux, zig Z)"; V is
# what meta.json records as the supervisor's version.
vline=$("$HG_BIN" --version) || die "--version failed"
[ "$("$HG_BIN" version)" = "$vline" ] || die "version and --version differ"
case $vline in "hostgraph "*" (x86_64-linux, zig "*")") ;; *) die "--version: $vline" ;; esac
v=${vline#hostgraph }; v=${v%% *}
python3 -I - "$STATE/tx/$first/meta.json" "$v" <<'PY' || die "meta.json supervisor.version is not the --version one"
import json, sys
assert json.load(open(sys.argv[1]))["supervisor"]["version"] == sys.argv[2]
PY
