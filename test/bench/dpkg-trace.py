#!/usr/bin/env python3
# Classify what a traced `dpkg -i` of one package did (test/bench/dpkg-trace.sh):
#   dpkg-trace.py TXDIR SHOWJSON PACKAGE
# Every mutation event's paths as a package file (the package's
# info/*.list, /usr-merge aliases, dpkg's temp names), dpkg's database
# (/var/lib/dpkg/), or other; for each other path: its ops, the writers
# (the chain's last processes), its class and net change from `show
# --json`, whether its original was saved. Then the programs run (with the
# hand-offs to other tools flagged), the unit, sysctl and network
# snapshots before and after, and external events.
import collections, json, os, sys

txdir, showjson, pkg = sys.argv[1], sys.argv[2], sys.argv[3]
MUT = {"create", "write", "truncate", "unlink", "rename", "mkdir", "rmdir", "chmod", "chown",
       "link", "symlink", "setxattr", "setattr", "utimes"}
HANDOFF = ("systemctl", "deb-systemd-invoke", "deb-systemd-helper", "invoke-rc.d", "udevadm",
           "systemd-sysusers", "systemd-tmpfiles", "ldconfig", "setcap", "update-alternatives",
           "py3compile", "pycompile", "update-initramfs", "mandb", "dpkg-trigger", "update-mime-database",
           "update-desktop-database", "gtk-update-icon-cache", "glib-compile-schemas", "adduser",
           "useradd", "groupadd", "deluser", "chown", "chmod", "dpkg-statoverride", "dpkg-divert",
           "ucf", "ucfr", "update-rc.d", "systemd-hwdb", "update-ca-certificates", "fc-cache")
TEMP = (".dpkg-new", ".dpkg-tmp", ".dpkg-old", ".dpkg-dist", ".dpkg-bak", ".dpkg-remove")


def canon(p):
    d, b = os.path.split(p)
    try:
        return os.path.join(os.path.realpath(d), b)
    except OSError:
        return p


owned = set()
for lst in (f"/var/lib/dpkg/info/{pkg}.list", f"/var/lib/dpkg/info/{pkg}:amd64.list"):
    if os.path.exists(lst):
        for line in open(lst, encoding="utf-8", errors="surrogateescape"):
            p = line.rstrip("\n")
            if p:
                owned.add(p)
                owned.add(canon(p))


def kind(p):
    if p.startswith("/var/lib/dpkg/"):
        return "dpkg-db"
    q = p
    for t in TEMP:
        if q.endswith(t):
            q = q[: -len(t)]
            break
    if q in owned or canon(q) in owned:
        return "package"
    return "other"


events = [json.loads(l) for l in open(os.path.join(txdir, "events.jsonl"))]
counts = collections.Counter()
other = collections.OrderedDict()
execs = collections.Counter()
handoffs = collections.OrderedDict()
external = []
for e in events:
    op = e.get("op")
    if op == "exec":
        name = os.path.basename(e.get("path", ""))
        execs[name] += 1
        if name in HANDOFF or any(name.startswith(h) for h in ("update-", "dh_")):
            argv = e.get("argv") or []
            handoffs.setdefault(" ".join(argv[:4]), " < ".join(reversed((e.get("chain") or [])[-4:])))
        continue
    if op == "external":
        external.append((e.get("change"), e.get("path"), e.get("attributed"), e.get("reason", "")))
        continue
    if op not in MUT:
        continue
    for p in (e.get("path"), e.get("to")):
        if not p:
            continue
        k = kind(p)
        counts[k] += 1
        if k == "other":
            o = other.setdefault(p, {"ops": [], "by": set(), "record_only": e.get("record_only", False)})
            if op not in o["ops"]:
                o["ops"].append(op)
            o["by"].add(" < ".join(reversed((e.get("chain") or [])[-3:])))

# Net changes, classes and saved originals from `show --all --json`.
shown = {}


def walk(v):
    if isinstance(v, dict):
        if "path" in v and "class" in v and "change" in v:
            shown.setdefault(v["path"], v)
            if v.get("to"):
                shown.setdefault(v["to"], v)
        for x in v.values():
            walk(x)
    elif isinstance(v, list):
        for x in v:
            walk(x)


try:
    walk(json.load(open(showjson)))
except Exception as ex:  # noqa: BLE001
    print(f"  show --json unreadable: {ex}")

print(f"  mutation paths: package files {counts['package']}, dpkg-db {counts['dpkg-db']}, other {counts['other']}")
# Listed one by one: restorable paths with a net change. Grouped (count
# per class and directory): record-only paths (never restored) and names
# with no net change (temps created and renamed or removed in the run).
groups = collections.OrderedDict()
for p, o in other.items():
    s = shown.get(p)
    if s is None or o["record_only"]:
        why = ("record-only %s" % (s or {}).get("class", "")) if o["record_only"] else "no net change"
        g = groups.setdefault((why.strip(), "/".join(p.split("/")[:4])), {"n": 0, "by": set()})
        g["n"] += 1
        g["by"] |= o["by"]
        continue
    print("  other: %s  ops=%s  class=%s  change=%s  original_saved=%s  by=%s" % (
        p, ",".join(o["ops"]), s.get("class", "?"), s.get("change"),
        s.get("original_saved", "?"), " | ".join(sorted(o["by"]))))
for (why, d), g in groups.items():
    by = sorted(g["by"])
    print("  other (%s): %d under %s  by=%s" % (why, g["n"], d, " | ".join(by[:2]) + (" ..." if len(by) > 2 else "")))
print("  programs run: " + ", ".join(f"{n}x{c}" for n, c in sorted(execs.items())))
for a, c in handoffs.items():
    print(f"  hand-off: {a}  (by {c})")
for x in external:
    print("  external: %s %s attributed=%s %s" % x)


def snapdiff(a, b, label):
    pa, pb = os.path.join(txdir, a), os.path.join(txdir, b)
    if not (os.path.exists(pa) and os.path.exists(pb)):
        print(f"  {label}: snapshot missing ({a} or {b})")
        return
    la, lb = open(pa, errors="replace").read().splitlines(), open(pb, errors="replace").read().splitlines()
    sa, sb = set(la), set(lb)
    gone, new = [l for l in la if l not in sb], [l for l in lb if l not in sa]
    if not gone and not new:
        print(f"  {label}: equal before and after")
    for l in gone[:20]:
        print(f"  {label}: - {l}")
    for l in new[:20]:
        print(f"  {label}: + {l}")


snapdiff("systemd-before.txt", "systemd-after.txt", "units")
snapdiff("sysctl-before.txt", "sysctl-after.txt", "sysctl")
snapdiff("net/before.txt", "net/after.txt", "network")
