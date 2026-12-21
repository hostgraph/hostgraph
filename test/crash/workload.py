#!/usr/bin/env python3
"""Crash-test workload (phase 2, steps 6 and 7). Deterministic: the same
tree and the same changes on every run, so fingerprints compare across runs.

  workload.py setup ROOT...    build the tree under each ROOT (removed first)
  workload.py mutate ROOT...   the session's changes (run under hostgraph,
                               with CRASH_HG the hostgraph binary and
                               CRASH_HGCHECK test/e2e/hgcheck.py);
                               prints what it changed

mutate sets checkpoint 1 ("mid") after the writes and half the removals,
with a file open for appending across it (a `held` event), and prints the
trees' fingerprint at that moment (lines `cpfp ...`, as node.sh's fp).
After it, files written before are changed again (appended, unlinked,
renamed over, xattrs, flags), so a rollback --to 1 restores the state at
the checkpoint, not before the session.

The first ROOT gets the big tree, every other ROOT a small one (e.g.
/etc/hostgraph-test/crash). mutate writes about 2000 originals, removes
500 files, renames 300 (50 over existing names), renames directories
inside renamed directories, sets and removes xattrs, sets and clears inode
flags, changes modes and owners, and creates files and directories.
"""
import fcntl
import json
import os
import random
import shutil
import struct
import subprocess
import sys

FS_IOC_GETFLAGS = 0x80086601
FS_IOC_SETFLAGS = 0x40086602
FL_IMMUTABLE = 0x10
FL_APPEND = 0x20
FL_NODUMP = 0x40
FL_NOATIME = 0x80

T0 = 1609556645_123456789  # 2021-01-02 03:04:05.123456789 UTC


def big_layout():
    """(relative dirs, relative files) of the big tree: 40 top
    directories, 3 subdirectories each with 20 files, 10 files per top
    directory: 2800 files."""
    dirs, files = [], []
    for t in range(40):
        top = "d%02d" % t
        dirs.append(top)
        for f in range(10):
            files.append("%s/f%02d.conf" % (top, f))
        for s in range(3):
            sub = "%s/s%d" % (top, s)
            dirs.append(sub)
            for f in range(20):
                files.append("%s/g%02d.txt" % (sub, f))
    return dirs, files


def small_layout():
    dirs, files = [], []
    for t in range(10):
        top = "c%d" % t
        dirs.append(top)
        for f in range(20):
            files.append("%s/k%02d.conf" % (top, f))
    return dirs, files


def content(rel, n):
    r = random.Random(rel)
    words = ["listen", "server", "root", "include", "port", "user", "allow", "deny", "timeout", "log"]
    lines = ["# %s\n" % rel]
    while sum(len(x) for x in lines) < n:
        lines.append("%s %d;\n" % (r.choice(words), r.randrange(100000)))
    return "".join(lines).encode()


def set_flags(path, on, off=0):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        cur = struct.unpack("i", fcntl.ioctl(fd, FS_IOC_GETFLAGS, b"\0" * 4))[0]
        fcntl.ioctl(fd, FS_IOC_SETFLAGS, struct.pack("i", (cur | on) & ~off))
    finally:
        os.close(fd)


def clear_tree(root):
    if os.path.lexists(root):
        subprocess.run(["chattr", "-R", "-i", "-a", root], stderr=subprocess.DEVNULL)
        shutil.rmtree(root)


def setup(root, big):
    clear_tree(root)
    os.makedirs(root)
    dirs, files = big_layout() if big else small_layout()
    for d in dirs:
        os.mkdir(os.path.join(root, d))
    for i, f in enumerate(files):
        p = os.path.join(root, f)
        with open(p, "wb") as fh:
            fh.write(content(f, 60 + (i * 37) % 3000))
        if i % 23 == 0:
            os.setxattr(p, "user.a", ("a%d" % i).encode())
        if i % 41 == 0:
            set_flags(p, FL_NODUMP)
        if i % 59 == 0:
            os.chmod(p, 0o600)
    for i in range(20 if big else 4):
        os.symlink("f%02d.conf" % (i % 10) if big else "k00.conf",
                   os.path.join(root, dirs[(i * 4) % len(dirs)] if big else dirs[i], "link%d" % i))
    # The file a `try` session that stays open writes last (node.sh
    # try-window): it existed before the session.
    with open(os.path.join(root, "zz-last-write"), "wb") as fh:
        fh.write(b"before\n")
    # Fixed times, deepest first (setting a file's times changes nothing
    # in its directory).
    paths = [os.path.join(root, f) for f in files] + [os.path.join(root, "zz-last-write")]
    for d in dirs:
        for n in os.listdir(os.path.join(root, d)):
            if n.startswith("link"):
                paths.append(os.path.join(root, d, n))
    for i, p in enumerate(paths):
        t = T0 + i * 1_000_001
        os.utime(p, ns=(t, t), follow_symlinks=False)
    for d in sorted(dirs, key=lambda x: -x.count("/")) + [""]:
        os.utime(os.path.join(root, d), ns=(T0, T0))


class Dirs:
    """Pre-session directories, followed through renames, independently of
    Hostgraph: which ones the session's `final` events cannot describe.

    The session records a directory's state at session end (`final`) at
    the paths it touched it under: as the parent of an entry it changed,
    or as a rename's destination. A directory whose path at session end is
    none of those (an ancestor was renamed after the last touch) has no
    `final`: the rollback keeps its times ("its state at session end is not
    recorded"). docs/events.md -> End state."""

    def __init__(self, roots):
        self.cur = {}  # original path -> current path
        for root in roots:
            for d, _, _ in os.walk(root):
                self.cur[d] = d
        self.touched = {}  # original path -> paths touched under
        self.after = None  # touched after the checkpoint (original paths)

    def orig(self, path):
        for o, c in self.cur.items():
            if c == path:
                return o
        return None

    def entry(self, parent):
        o = self.orig(parent)
        if o is not None:
            self.touched.setdefault(o, set()).add(parent)
            if self.after is not None:
                self.after.add(o)

    def renamed(self, src, dst):
        self.entry(os.path.dirname(src))
        self.entry(os.path.dirname(dst))
        moved = self.orig(src)
        for o, c in self.cur.items():
            if c == src or c.startswith(src + "/"):
                self.cur[o] = dst + c[len(src):]
        if moved is not None:
            self.touched.setdefault(moved, set()).add(dst)
            if self.after is not None:
                self.after.add(moved)

    def checkpoint(self):
        self.after = set()

    def no_final(self):
        return sorted(o for o, ps in self.touched.items() if self.cur[o] not in ps)

    def no_final_to(self):
        """As no_final, among the directories a rollback --to the
        checkpoint touches: those touched after it. Their `final` comes
        from the whole session (the paths touched before count too)."""
        return sorted(o for o in self.after if self.cur[o] not in self.touched[o])


def checkpoint(roots):
    """Checkpoint 1 "mid", then the fingerprint of the trees (node.sh's fp
    format), printed with the prefix `cpfp `: the state a rollback --to 1
    restores. Reading changes nothing the fingerprint covers."""
    subprocess.run([os.environ["CRASH_HG"], "checkpoint", "mid"], check=True,
                   stdout=subprocess.DEVNULL)
    for i, root in enumerate(roots):
        if i:
            print("cpfp == %s" % root)
        out = subprocess.run([sys.executable, "-I", os.environ["CRASH_HGCHECK"], "treefp", root],
                             check=True, stdout=subprocess.PIPE).stdout
        for line in out.decode("utf-8", "surrogateescape").splitlines():
            print("cpfp " + line)


def mutate(roots):
    dirs = Dirs(roots)
    stats = dict(written=0, removed=0, renamed=0, renamed_over=0, dir_renames=0,
                 xattrs=0, flags=0, meta=0, created=0, after_cp_appended=0,
                 after_cp_removed=0)
    big = roots[0]
    _, files = big_layout()
    files = [os.path.join(big, f) for f in files]
    for root in roots[1:]:
        _, sf = small_layout()
        files += [os.path.join(root, f) for f in sf]
    r = random.Random(42)
    order = list(range(len(files)))
    r.shuffle(order)
    written = [files[i] for i in order[:2000]]
    removed = [files[i] for i in order[2000:2500]]
    renamed = [files[i] for i in order[2500:2800]]

    for i, p in enumerate(written):
        if i % 3 == 0:
            with open(p, "ab") as fh:
                fh.write(b"# appended %d\n" % i)
        elif i % 3 == 1:
            with open(p, "wb") as fh:
                fh.write(content(p + "new", 40 + i % 500))
        else:  # like sed -i: a new file renamed over the old one
            tmp = p + ".tmp%d" % i
            with open(tmp, "wb") as fh:
                fh.write(content(p + "sed", 80 + i % 700))
            os.chmod(tmp, os.stat(p).st_mode & 0o7777)
            os.rename(tmp, p)
            dirs.entry(os.path.dirname(p))
        stats["written"] += 1
    def unlink(p):
        os.unlink(p)
        dirs.entry(os.path.dirname(p))
        stats["removed"] += 1
    for p in removed[:250]:
        unlink(p)

    # Open for appending across the checkpoint: saved then (`held`).
    held = open(written[-1], "ab", buffering=0)
    held.write(b"# before the checkpoint\n")
    checkpoint(roots)
    dirs.checkpoint()
    held.write(b"# after the checkpoint\n")

    for p in removed[250:]:
        unlink(p)
    # Changed before the checkpoint and again after it.
    for p in written[1000:1100]:
        with open(p, "ab") as fh:
            fh.write(b"# after the checkpoint\n")
        stats["after_cp_appended"] += 1
    for p in written[1500:1550]:
        unlink(p)
        stats["after_cp_removed"] += 1
    for i, p in enumerate(renamed):
        if i < 50:  # over an existing (written) file
            q = written[i * 7]
            stats["renamed_over"] += 1
        elif i % 2 == 0:
            q = p + ".moved"
        else:  # into another directory
            q = os.path.join(os.path.dirname(written[i]), "from-%d-%s" % (i, os.path.basename(p)))
        os.rename(p, q)
        dirs.renamed(p, q)
        stats["renamed"] += 1

    # Directory renames, nested: d0N -> d0N.old, then a subdirectory of a
    # renamed directory into another renamed one, then files changed and
    # created under the new names.
    def rename(src, dst):
        os.rename(src, dst)
        dirs.renamed(src, dst)
        stats["dir_renames"] += 1
    for t in range(5):
        rename(os.path.join(big, "d%02d" % t), os.path.join(big, "d%02d.old" % t))
    for t in range(4):
        src = os.path.join(big, "d%02d.old" % t, "s1")
        if os.path.isdir(src):
            rename(src, os.path.join(big, "d%02d.old" % (t + 1), "s1-from-%d" % t))
    rename(os.path.join(big, "d05", "s0"), os.path.join(big, "d06", "s0-moved"))
    rename(os.path.join(big, "d06"), os.path.join(big, "d06.new"))
    for d, _, fs in os.walk(os.path.join(big, "d02.old")):
        for n in sorted(fs)[:5]:
            p = os.path.join(d, n)
            if os.path.isfile(p) and not os.path.islink(p):
                with open(p, "ab") as fh:
                    fh.write(b"# under a renamed dir\n")
    os.mkdir(os.path.join(big, "d00"))  # a new directory where one was
    dirs.entry(big)
    with open(os.path.join(big, "d00", "new.conf"), "wb") as fh:
        fh.write(b"new\n")

    # xattrs, flags, modes, owners on files that are still where they were.
    still = [p for p in written if os.path.isfile(p) and not os.path.islink(p)]
    for i, p in enumerate(still[:100]):
        os.setxattr(p, "user.b", b"session-%d" % i)
        stats["xattrs"] += 1
    for p in still[100:400]:
        try:
            os.removexattr(p, "user.a")
            stats["xattrs"] += 1
        except OSError:
            pass
    for i, p in enumerate(still[400:450]):
        os.chmod(p, 0o640 if i % 2 else 0o604)
        os.chown(p, 1000 + i % 3, 1000)
        stats["meta"] += 1
    for p in still[450:470]:
        set_flags(p, FL_NOATIME)
        stats["flags"] += 1
    for p in still[470:480]:
        set_flags(p, FL_IMMUTABLE)
        stats["flags"] += 1
    for p in still[480:485]:
        set_flags(p, FL_APPEND)
        stats["flags"] += 1

    # New files and directories.
    for i in range(20):
        d = os.path.join(big, "new%02d" % i)
        os.mkdir(d)
        dirs.entry(big)
        for j in range(15):
            with open(os.path.join(d, "n%02d" % j), "wb") as fh:
                fh.write(content("%s/%d" % (d, j), 100))
            stats["created"] += 1
    for root in roots[1:]:
        for i in range(10):
            with open(os.path.join(root, "c%d" % i, "added.conf"), "wb") as fh:
                fh.write(b"added\n")
            dirs.entry(os.path.join(root, "c%d" % i))
            stats["created"] += 1
    held.write(b"# at the end\n")
    held.close()
    return stats, dirs.no_final(), dirs.no_final_to()


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("setup", "mutate"):
        sys.exit(__doc__)
    roots = sys.argv[2:]
    if sys.argv[1] == "setup":
        for i, root in enumerate(roots):
            setup(root, i == 0)
    else:
        s, no_final, no_final_to = mutate(roots)
        # Printed, not written: a file written in the session is rolled back.
        print("no_final " + json.dumps(no_final))
        print("no_final_to " + json.dumps(no_final_to))
        print(" ".join("%s=%d" % kv for kv in s.items()))


if __name__ == "__main__":
    main()
