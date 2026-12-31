#!/usr/bin/env python3
"""rbrandom.py DIR SEED N [FIRST]: N random sessions (from number FIRST), rolled back.

The session's commands work on names that exist: each is run in a copy of the tree
first, one that fails there is not used, and the next is chosen from what is there.
Few names, so that they meet: x y d/f d/g/h o, o2 the same file as o, three directories.
A session is `A; checkpoint; B`. It is rolled back whole, or `--to 1` and then whole,
or whole and then that rollback is rolled back; by hand, unattended, by rollback.sh;
in a part of the runs the rollback is killed at a failpoint and run again. In half of
them somebody edits a file (mostly one the session changed) before the last rollback.

1. An edit by somebody else is found in the tree afterwards.
2. Exit 0 without an edit: every name, content and mode is as before. (Not which names
   are one file. Not judged after a run that ended with exit 4.)
3. Without an edit, another exit than 0 is printed. One reason is expected, and only
   counted: a file changed in place had a name that the log never mentions.
Session K of a SEED is the same on every machine: rbrandom.py DIR SEED 1 K repeats it.
Exit 1: rule 1 or 2 was broken, or a plain rollback refused without an edit (after an
earlier rollback that is a known gap, docs/notes.md, and only printed)."""
import os, random, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ROOT, SEED, N = sys.argv[1], sys.argv[2], int(sys.argv[3])
FIRST = int(sys.argv[4]) if len(sys.argv) > 4 else 0
HG, HELPER = os.environ["HG_BIN"], os.environ["HG_HELPER"]
PENDING = "/var/lib/hostgraph/pending"
STRAY = "had another name, which the log never mentions"
POINTS = ["after-wal", "after-temp-write", "after-rename", "before-rb-done"]
BASES = ["x", "y", "o", "o2", "f", "n", "s"]
DIRS = ["d", "e", "s", "x", "n"]


def tree(w):
    """name -> (content or None for a directory, mode)"""
    out = {}
    for d, _, fs in sorted(os.walk(w)): # (the choices go by this order)
        out[os.path.relpath(d, w) + "/"] = (None, os.lstat(d).st_mode)
        for f in sorted(fs):
            p = os.path.join(d, f)
            with open(p) as h:
                out[os.path.relpath(p, w)] = (h.read(), os.lstat(p).st_mode)
    return out


def make(w):
    os.makedirs(w + "/d/g")
    os.mkdir(w + "/e")
    for n in ("x", "y", "o", "d/f", "d/g/h"):
        with open(f"{w}/{n}", "w") as h:
            h.write("orig " + n + "\n")
    os.link(w + "/o", w + "/o2")
    for d, _, fs in os.walk(w, topdown=False):
        for f in fs + ["."]:
            os.utime(os.path.join(d, f), (1700000000, 1700000000))


def command(r, w):
    t = tree(w)
    files = [p for p in t if not p.endswith("/")]
    dirs = [p[:-1] for p in t if p.endswith("/") and p != "./"]
    new = lambda: os.path.normpath(os.path.join(r.choice(["."] + dirs), r.choice(BASES)))
    to = lambda: r.choice(files) if files and r.random() < .4 else new()
    k = r.random()
    if k < .06 or not files:
        return f"mkdir {os.path.normpath(os.path.join(r.choice(['.'] + dirs), r.choice(DIRS)))}"
    f = r.choice(files)
    if k < .20: return f"echo {r.randrange(10, 99)} > {f if r.random() < .7 else to()}"
    # (By a program: a step of its own.)
    if k < .26: return f"echo {r.randrange(10, 99)} | tee -a {f} > /dev/null"
    if k < .33: return f"chmod 600 {f}"
    if k < .48: return f"rm {f}"
    if k < .65: return f"mv -T {f} {to()}"
    if k < .82: return f"ln {'-f ' if r.random() < .4 else ''}-T {f} {to()}"
    if not dirs: return f"rm {f}"
    d = r.choice(dirs)
    if k < .93: return f"mv -T {d} {os.path.normpath(os.path.join(r.choice(['.'] + dirs), r.choice(DIRS)))}"
    if k < .97: return "$H rename-exchange " + " ".join(r.sample(files + dirs, 2))
    return f"rm -r {d}"


def sh(cmd, cwd, **env):
    return subprocess.run(["sh", "-c", cmd], cwd=cwd, env={**os.environ, "H": HELPER, **env}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")


def markers(st):
    """The pending markers of this session's state dir (others come and go meanwhile)."""
    out = []
    for m in os.listdir(PENDING) if os.path.isdir(PENDING) else []:
        try:
            with open(f"{PENDING}/{m}") as h: text = "\n" + h.read()
        except FileNotFoundError: continue
        if f"\nstate_dir={st}\n" in text: out.append(m)
    return out


def session(k):
    r = random.Random(f"{SEED}/{k}")
    top = f"{ROOT}/{k}"
    w, model, st = top + "/w", top + "/m", top + "/st"
    shutil.rmtree(top, ignore_errors=True)
    make(w)
    make(model)
    before = tree(w)
    parts, states = [], []
    for most in (4, 5):
        cs, want = [], r.randint(1, most)
        for _ in range(40):
            if len(cs) == want:
                break
            c = command(r, model)
            keep = top + "/keep"
            shutil.rmtree(keep, ignore_errors=True)
            subprocess.run(["cp", "-a", model, keep], check=True)
            # (A call that fails is in the log too.)
            if sh(c, model).returncode == 0 or tree(model) == tree(keep) and r.random() < .15:
                cs.append(c)
            else:
                shutil.rmtree(model)
                os.rename(keep, model)
        parts.append("; ".join(cs))
        states.append(tree(model))
    how = r.choice(["whole", "to", "to", "again"])
    by = r.choice(["hand", "unattended", "sh"] if how == "whole" else ["hand", "unattended"] if how == "to" else ["hand"])
    log = []
    name = lambda: f"{SEED} {k} | {how}, {by} | {parts[0]} @ {parts[1]} | " + "; ".join(log)
    s = sh(f"{HG} trace --state-dir {st} --risk-zone none -- sh -c '{parts[0]}\n{HG} checkpoint one\n{parts[1]}\ntrue'", w)
    txs = sorted(os.listdir(st + "/tx"))
    if s.returncode != 0 or len(txs) != 1:
        return "broken", f"BROKEN {name()}: the session: {s.stdout[-300:]}", {}
    tx, after, count, found = txs[0], tree(w), {how: 1}, []
    if after != states[1]:
        return "broken", f"BROKEN {name()}: the session is not what the copy says", {}

    def roll(what, *args, script=False):
        """One rollback, to its end: exit code, output, whether it was killed on the way."""
        if script:
            x = sh(" ".join(["sh", f"{st}/tx/{tx}/rollback.sh", *args]), "/")
        else:
            cmd = f"{HG} rollback {what} --state-dir {st} {' '.join(args)}"
            at = f"{r.choice(POINTS)}:{r.randint(1, 6)}" if r.random() < .55 else None
            x = sh(cmd + (f" --test-crash-at {at}" if at else ""), "/")
            if at and x.returncode in (137, -9):
                count["killed"] = count.get("killed", 0) + 1
                log.append(f"killed {at}")
                mk = markers(st)
                if mk and how != "again" and r.random() < .4:
                    log.append("goes on by rollback.sh")
                    x = sh(f"sh {st}/tx/{mk[0]}/rollback.sh --pending {PENDING}/{mk[0]}", "/")
                else:
                    x = sh(cmd, "/")
        log.append(f"{' '.join(['rollback', *args])}: exit {x.returncode}")
        return x

    edited = r.random() < .5
    tag = f"somebody {k}\n"

    def edit():
        now = tree(w)
        fs = [p for p in now if not p.endswith("/")]
        changed = [p for p in fs if now[p] != before.get(p)]
        if r.random() < .1 or not fs:
            p = os.path.join(r.choice([p for p in now if p.endswith("/")]), "adm")
        else:
            p = r.choice(changed if changed and r.random() < .8 else fs)
        p = os.path.normpath(p)
        log.append(f"edit {p}")
        if r.random() < .25: # as an editor that writes a new file
            with open(f"{w}/{p}.tmp", "w") as h: h.write(tag)
            os.rename(f"{w}/{p}.tmp", f"{w}/{p}")
        else:
            with open(f"{w}/{p}", "w") as h: h.write(tag)

    def judge(x, want, what):
        """Rules 2 and 3, for a run without an edit; False: nothing after it is judged."""
        rc = x.returncode
        if rc == 0:
            now = tree(w)
            if now != want:
                diff = [f"{p}: {now.get(p, 'missing')}, want {want.get(p, 'nothing')}" for p in sorted(set(now) | set(want)) if now.get(p) != want.get(p)]
                found.append(f"WRONG {name()}: {what}: " + "; ".join(diff[:4]))
            return True
        rest = [l for l in x.stdout.splitlines() if STRAY not in l]
        if rc == 4 and len(rest) < len(x.stdout.splitlines()) and " 0 skipped, 0 failed" in x.stdout and not any(l.startswith("verify: ") for l in rest):
            count["unknown name"] = count.get("unknown name", 0) + 1
        else:
            found.append(f"EXIT {name()}: {what}:\n    " + "\n    ".join([l for l in rest if re.search("CONFLICT|verify|FAILED|cannot|differ|rolled|missing", l)][-5:]))
        return False

    un = ["--unattended", "expired"] if by == "unattended" else []
    ok, want, what = True, before, tx
    if how == "to":
        x = roll(tx, "--to", "1")
        ok = judge(x, states[0], "--to 1")
    elif how == "again":
        x = roll(tx)
        ok = judge(x, before, "the rollback")
        rs = [t for t in sorted(os.listdir(st + "/tx")) if t != tx]
        if not rs or not ok:
            shutil.rmtree(top)
            return "done", "\n".join(found), count
        what, want = rs[0], after
    if edited:
        count["edited"] = 1
        edit()
    x = roll(what, *un, script=by == "sh")
    if not edited:
        if ok: judge(x, want, "the last rollback")
    else:
        gone = lambda: not any(c == tag for c, _ in tree(w).values())
        if gone():
            found.append(f"LOST {name()}")
        elif x.returncode == 3:
            x = roll(what, "--skip-conflicts", script=by == "sh")
            if gone(): found.append(f"LOST {name()}")
        if x.returncode not in (0, 3, 4):
            found.append(f"EXIT {name()}: with an edit: {x.stdout[-300:]}")
    for m in markers(st): os.unlink(f"{PENDING}/{m}")
    shutil.rmtree(top)
    return "done", "\n".join(found), count


os.makedirs(ROOT, exist_ok=True)
total, bad, refused = {}, {}, False
with ThreadPoolExecutor(min(4, os.cpu_count() or 1)) as pool:
    for how, text, count in pool.map(session, range(FIRST, FIRST + N)):
        for a, b in count.items(): total[a] = total.get(a, 0) + b
        if text:
            print(text, flush=True)
            for l in text.splitlines():
                if l.split(" ")[0] in ("LOST", "WRONG", "EXIT", "BROKEN"): bad[l.split(" ")[0]] = bad.get(l.split(" ")[0], 0) + 1
                refused |= l.startswith("EXIT") and " | whole, " in l
print(f"rbrandom: seed {SEED}, sessions {FIRST} to {FIRST + N - 1}: {total}; found: {bad or 'nothing'}")
sys.exit(1 if set(bad) - {"EXIT"} or refused else 0)
