"""procleft.py take FILE | left FILE: processes a scenario left running.

take: note the processes and the cgroups there are. left: print what runs
since then and belongs to a test, one line each ("pid cgroup command"),
exit 1 if there is any; what is on its way out gets 3 s. Printed ones are
added to FILE, so that only the scenario that left them is named.

A process belongs to a test when it is new and
  - in another network namespace than PID 1 (a login through the test
    sshd, a test's namespace), or
  - in the runner's own cgroup (started by a scenario), or beneath
    /hostgraph (a session's), or
  - in a unit there was not before, but for those in procleft.ignore.
Not counted: kernel threads and what the kernel itself starts (children of
kthreadd: 5.15's bpfilter_umh, at the first legacy iptables call after a
boot; a process a test leaves never becomes one), zombies, the runner and its ancestors, the
host's own units (they were there), other logins (session-N.scope).
"""
import os, re, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
IGNORE = [l.split(None, 1)[0] for l in open(HERE + "/procleft.ignore") if l.strip() and l[0] != "#"]


def read(p):
    try:
        with open(p, "rb") as f:
            return f.read().decode("utf-8", "backslashreplace")
    except OSError:
        return ""


def procs():
    out = {}
    for d in os.listdir("/proc"):
        if not d.isdigit():
            continue
        st = read("/proc/%s/stat" % d)
        if not st:
            continue
        f = st[st.rindex(")") + 2:].split()
        if f[0] in "ZX" or int(f[6]) & 0x200000 or f[1] == "2":  # PF_KTHREAD, child of kthreadd
            continue
        cg = next((l[3:] for l in read("/proc/%s/cgroup" % d).splitlines() if l.startswith("0::")), "")
        try:
            ns = os.readlink("/proc/%s/ns/net" % d)
        except OSError:
            ns = ""
        cmd = read("/proc/%s/cmdline" % d).replace("\0", " ").strip() or "(%s)" % st[st.index("(") + 1:st.rindex(")")]
        out[int(d)] = {"key": d + ":" + f[19], "ppid": int(f[1]), "cg": cg, "ns": ns, "cmd": cmd}
    return out


def left(keys, cgs):
    ps = procs()
    host = ps[1]["ns"]
    own = set()
    p = os.getpid()
    mine = ps[p]["cg"]
    while p in ps:
        own.add(p)
        p = ps[p]["ppid"]
    for pid, x in sorted(ps.items()):
        if pid in own or x["key"] in keys or not x["ns"]:
            continue
        cg = x["cg"]
        if cg != mine and not cg.startswith("/hostgraph/") and x["ns"] == host:
            if cg in cgs or re.search(r"/session-[^/]*\.scope$|/user@\d+\.service/", cg) or any(re.search(i, cg) for i in IGNORE):
                continue
        elif cg in cgs and cg != mine:
            continue
        yield pid, x


mode, path = sys.argv[1:3]
if mode == "take":
    ps = procs()
    with open(path, "w") as f:
        f.writelines("p %s\n" % x["key"] for x in ps.values())
        f.writelines("c %s\n" % c for c in sorted({x["cg"] for x in ps.values()}))
    sys.exit(0)
lines = [l.rstrip("\n").split(" ", 1) for l in open(path)]
keys = {v for k, v in lines if k == "p"}
cgs = {v for k, v in lines if k == "c"}
for i in range(31):
    found = list(left(keys, cgs))
    if not found:
        sys.exit(0)
    time.sleep(0.1)
with open(path, "a") as f:
    for pid, x in found:
        f.write("p %s\n" % x["key"])
        print("%d %s %s" % (pid, x["cg"], x["cmd"][:200]))
sys.exit(1)
