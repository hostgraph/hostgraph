#!/usr/bin/env python3
"""rbrandom.py DIR SEED N [FIRST]: N random sessions (from number FIRST), rolled back.

The session's commands work on names that exist: each is run in a copy of the tree
first, one that fails there is not used, and the next is chosen from what is there.
Few names, so that they meet: x y d/f d/g/h e/f o, o2 the same file as o, three directories.
d and e have a file of the same name: a directory swapped for another one brings another
object to a path whose original is saved. A part of the sessions does just that.
A session is `A; checkpoint; B`. It is rolled back whole, or `--to 1` and then whole,
or whole and then that rollback is rolled back; by hand, unattended, by rollback.sh;
a part of those with `--to` has a second checkpoint: `--to 2`, `--to 1`, then whole;
in a part of the runs the rollback is killed at a failpoint and run again. In half of
them somebody edits a file (mostly one the session changed) before the last rollback,
or, in half of those with `--to`, before any of them: the ones before the last then run
with `--skip-conflicts`.

1. An edit by somebody else is found in the tree after every rollback that follows it.
2. Exit 0: every name, content and mode is as before, and the names that the log has are
   one file where they were; after the whole rollback every directory's time too. Also
   after a run that ended with another exit. With an edit all that holds for the rest:
   not for the names of the edited file, nor the times of the directory it is in.
3. Without an edit, another exit than 0 is printed. One reason is expected, and only
   counted, where rollback.sh did some of the work: a file changed in place had a name
   that the log never mentions. (The binary reaches such a file by its handle.)
Session K of a SEED is the same on every machine: rbrandom.py DIR SEED 1 K repeats it.
Exit 1: rule 1 or 2 was broken, or a plain rollback refused without an edit (after an
earlier rollback that is a known gap, docs/notes.md, and only printed)."""
import json, os, random, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ROOT, SEED, N = sys.argv[1], sys.argv[2], int(sys.argv[3])
FIRST = int(sys.argv[4]) if len(sys.argv) > 4 else 0
HG, HELPER = os.environ["HG_BIN"], os.environ["HG_HELPER"]
PENDING = "/var/lib/hostgraph/pending"
STRAY = "had another name, which the log never mentions"
POINTS = ["after-wal", "after-temp-write", "after-rename", "before-rb-done"]
BASES = ["x", "y", "o", "o2", "f", "n", "s"]
DIRS = ["d", "e", "s", "x", "n"]
MADE = 1700000000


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


def state(w):
    """The tree, and which of its names are one file."""
    t, files = tree(w), {}
    for p in t:
        s = os.lstat(f"{w}/{p}")
        if not p.endswith("/"): files.setdefault((s.st_dev, s.st_ino), set()).add(p)
    return t, list(files.values())


def one_file(files, names):
    """Of `names`, those that are one file."""
    return sorted(sorted(f & names) for f in files if len(f & names) > 1)


def logged(st, tx, w):
    """The names in a transaction's log, as they are in the tree."""
    out = set()
    with open(f"{st}/tx/{tx}/events.jsonl") as h:
        for l in h:
            e = json.loads(l)
            out.update(os.path.relpath(e[f], w) for f in ("path", "to", "target") if isinstance(e.get(f), str) and e[f].startswith(w))
    return out


def make(w):
    os.makedirs(w + "/d/g")
    os.mkdir(w + "/e")
    for n in ("x", "y", "o", "d/f", "d/g/h", "e/f"):
        with open(f"{w}/{n}", "w") as h:
            h.write("orig " + n + "\n")
    os.link(w + "/o", w + "/o2")
    for d, _, fs in os.walk(w, topdown=False):
        for f in fs + ["."]:
            os.utime(os.path.join(d, f), (MADE, MADE))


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


def swap(r, w):
    """A file is written, its directory swapped for another one with a file of that name,
    and that one written or removed; None: no such directories now."""
    t = tree(w)
    has = {}
    for p in t:
        if not p.endswith("/") and "/" in p: has.setdefault(os.path.basename(p), []).append(os.path.dirname(p))
    two = [(f, a, b) for f, ds in sorted(has.items()) for a in ds for b in ds if a != b and not (a + "/").startswith(b + "/") and not (b + "/").startswith(a + "/")]
    if not two: return None
    f, a, b = r.choice(two)
    change = lambda: r.choice([f"echo {r.randrange(10, 99)} > {a}/{f}", f"chmod 600 {a}/{f}", f"rm {a}/{f}"])
    away = r.choice([f"rm -r {a} && mv -T {b} {a}", f"mv -T {a} n9 && mv -T {b} {a}", f"$H rename-exchange {a} {b}"])
    return f"{change()} && {away} && {change()}"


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
    before = state(w)
    parts, states = [], []
    # (Of a generator of its own: the other sessions of a seed stay what they were.)
    r2 = random.Random(f"{SEED}/{k}/two")
    r4 = random.Random(f"{SEED}/{k}/swap")
    def part(r, most):
        cs, want = [], r.randint(1, most)
        for _ in range(40):
            if len(cs) == want:
                break
            c = command(r, model)
            if not cs and r4.random() < .15:
                c = swap(r4, model) or c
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
        states.append(state(model))
    part(r, 4)
    part(r, 5)
    how = r.choice(["whole", "to", "to", "again"])
    if how == "to" and r2.random() < .5:
        part(r2, 4)
    by = r.choice(["hand", "unattended", "sh"] if how == "whole" else ["hand", "unattended"] if how == "to" else ["hand"])
    log = []
    name = lambda: f"{SEED} {k} | {how}, {by} | {' @ '.join(parts)} | " + "; ".join(log)
    script = "".join(p + (f"\n{HG} checkpoint c{i}\n" if i < len(parts) else "\ntrue") for i, p in enumerate(parts, 1))
    s = sh(f"{HG} trace --state-dir {st} --risk-zone none -- sh -c '{script}'", w)
    txs = sorted(os.listdir(st + "/tx"))
    if s.returncode != 0 or len(txs) != 1:
        return "broken", f"BROKEN {name()}: the session: {s.stdout[-300:]}", {}
    tx, after, count, found = txs[0], state(w), {how: 1}, []
    if len(parts) == 3: count["two checkpoints"] = 1
    if after[0] != states[-1][0]:
        return "broken", f"BROKEN {name()}: the session is not what the copy says", {}

    def roll(what, *args, script=False):
        """One rollback, to its end: exit code, output, whether it was killed on the way."""
        if script:
            count["by rollback.sh"] = 1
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
                    count["by rollback.sh"] = 1
                    x = sh(f"sh {st}/tx/{mk[0]}/rollback.sh --pending {PENDING}/{mk[0]}", "/")
                else:
                    x = sh(cmd, "/")
        log.append(f"{' '.join(['rollback', *args])}: exit {x.returncode}")
        return x

    edited = r.random() < .5
    r3 = random.Random(f"{SEED}/{k}/edit")
    # Before which rollback of a chain somebody edits (the others of a seed: the last).
    early = r3.randrange(len(parts)) if how == "to" and edited and r3.random() < .5 else len(parts) - 1
    tag = f"somebody {k}\n"

    def edit():
        now = tree(w)
        fs = [p for p in now if not p.endswith("/")]
        changed = [p for p in fs if now[p] != before[0].get(p)]
        if r.random() < .1 or not fs:
            p = os.path.join(r.choice([p for p in now if p.endswith("/")]), "adm")
        else:
            p = r.choice(changed if changed and r.random() < .8 else fs)
        p = os.path.normpath(p)
        log.append(f"edit {p}")
        away.add(os.path.dirname(p))
        if r.random() < .25: # as an editor that writes a new file
            with open(f"{w}/{p}.tmp", "w") as h: h.write(tag)
            os.rename(f"{w}/{p}.tmp", f"{w}/{p}")
        else:
            with open(f"{w}/{p}", "w") as h: h.write(tag)

    away = set() # the directories where somebody edited
    known = logged(st, tx, w)

    def judge(x, want, what, times=False):
        """The rules, for one rollback."""
        rc, (here, files), (there, was) = x.returncode, state(w), want
        mine = {p for p, (c, _) in here.items() if c == tag}
        if away and not mine:
            found.append(f"LOST {name()}: {what}")
        if rc == 0:
            names = {p for p in set(here) | set(there) if p not in mine}
            diff = [f"{p}: {here.get(p, 'missing')}, want {there.get(p, 'nothing')}" for p in sorted(names) if here.get(p) != there.get(p)]
            one = names & known
            if not diff and one_file(files, one) != one_file(was, one):
                diff = [f"one file: {one_file(files, one)}, want {one_file(was, one)}"]
            near = away | {os.path.dirname(p) for p in mine}
            diff += [f"{p} has another time" for p in sorted(here) if times and p.endswith("/") and p[:-1] not in {d or "." for d in near} and os.lstat(f"{w}/{p}").st_mtime != MADE]
            if diff:
                found.append(f"WRONG {name()}: {what}: " + "; ".join(diff[:4]))
            return
        if away:
            if rc not in (3, 4): found.append(f"EXIT {name()}: with an edit: {x.stdout[-300:]}")
            return
        rest = [l for l in x.stdout.splitlines() if STRAY not in l]
        if rc == 4 and "by rollback.sh" in count and len(rest) < len(x.stdout.splitlines()) and re.search(" 0 skipped, 0 failed|every step is already done", x.stdout) and not any(l.startswith("verify: ") for l in rest):
            count["unknown name"] = count.get("unknown name", 0) + 1
        else:
            found.append(f"EXIT {name()}: {what}:\n    " + "\n    ".join([l for l in x.stdout.splitlines() if re.search("CONFLICT|verify|FAILED|cannot|differ|rolled|missing", l)][-5:]))

    un = ["--unattended", "expired"] if by == "unattended" else []
    want, what = before, tx
    if how == "to":
        for i, n in enumerate(range(len(parts) - 1, 0, -1)):
            if edited and i == early: edit()
            judge(roll(tx, "--to", str(n), *(["--skip-conflicts"] if early < len(parts) - 1 else [])), states[n - 1], f"--to {n}")
    elif how == "again":
        x = roll(tx)
        judge(x, before, "the rollback", times=True)
        rs = [t for t in sorted(os.listdir(st + "/tx")) if t != tx]
        if not rs:
            shutil.rmtree(top)
            return "done", "\n".join(found), count
        what, want = rs[0], after
        known = logged(st, what, w) # (its log may have one name of a file only)
    if edited:
        count["edited"] = 1
        if early < len(parts) - 1: count["edited early"] = 1
        else: edit()
    x = roll(what, *un, script=by == "sh")
    judge(x, want, "the last rollback", times=how != "again")
    if x.returncode == 3 and edited:
        judge(roll(what, "--skip-conflicts", script=by == "sh"), want, "the last rollback, again", times=how != "again")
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
