"""Assertions over a Hostgraph transaction directory, for e2e scenarios.

Loading a Tx already validates the log: every line is a complete JSON object
ending in a newline, schema v1, seq contiguous from 0, required fields
present, and every sha256 in `before`/`to_before` points to an undo blob whose
content hashes to it.
"""
import hashlib
import json
import os
import stat

REQUIRED = ("v", "seq", "ts", "step", "pid", "chain", "op", "path", "before", "after")
OPS = {"exec", "create", "write", "truncate", "unlink", "rename", "mkdir", "rmdir",
       "chmod", "chown", "link", "symlink", "setxattr", "setattr", "denied", "uncaptured",
       "checkpoint", "step", "step_end", "utimes", "identity", "held", "final",
       "rb_done", "rb_skipped", "sysctl", "net", "netstate", "external", "left"}
# Ops that are not changes made by the session.
MARKERS = {"exec", "denied", "checkpoint", "step", "step_end", "identity", "held", "final",
           "rb_done", "rb_skipped", "net", "netstate", "left"}


def env(name):
    return os.environ[name]


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


class Tx:
    def __init__(self, d, allow_partial_last_line=False):
        self.dir = d
        with open(os.path.join(d, "meta.json")) as f:
            self.meta = json.load(f)
        raw = open(os.path.join(d, "events.jsonl"), "rb").read()
        lines = raw.split(b"\n")
        if lines and lines[-1] != b"":
            assert allow_partial_last_line, "events.jsonl does not end with a newline"
        self.events = []
        for i, line in enumerate(lines[:-1]):
            ev = json.loads(line.decode("utf-8", "surrogateescape"))
            for k in REQUIRED:
                assert k in ev, f"line {i}: missing {k}: {ev}"
            assert ev["v"] == 1, ev
            assert ev["seq"] == i, f"seq {ev['seq']} at line {i}"
            assert ev["op"] in OPS, ev
            assert ev["after"] is None
            for k in ("before", "to_before"):
                b = ev.get(k)
                if b and b.get("sha256"):
                    self.check_blob(b["sha256"], b.get("size"))
            if ev.get("record_only"):
                # Record-only classes (phase 2 step 9): nothing copied.
                for k in ("before", "to_before", "state"):
                    assert not (ev.get(k) or {}).get("sha256"), f"record-only event with a content hash: {ev}"
            self.events.append(ev)
        self.check_phase2()

    def check_phase2(self):
        """Rollback data (phase 2 step 1), checked for every scenario:
        identities are well formed and their devices are in meta.json's
        filesystems; `identity` points back at the create it completes; a
        cleanly finished session has a `final` event for every path it
        touched, after all other events."""
        import re
        fs = self.meta.get("filesystems")
        finished = self.meta.get("status") == "finished"
        for e in self.events:
            for k in ("id", "to_id"):
                i = e.get(k)
                if i is None:
                    continue
                assert re.fullmatch(r"\d+:\d+", i["dev"]), e
                assert isinstance(i["ino"], int) and i["kind"], e
                assert not ("btime" in i and "gen" in i), e
                if "btime" in i:
                    assert re.fullmatch(r"-?\d+\.\d{9}", i["btime"]), e
                if finished:
                    assert fs is not None and i["dev"] in fs, f"{i['dev']} not in meta filesystems {fs}"
            if e["op"] == "identity":
                c = self.events[e["of"]]
                assert self.is_new_object(c), (e, c)
                assert c["path"] == e["path"], (e, c)
                assert "id" in e, e
                assert e["id"] is not None or e.get("reason"), e
        if not finished:
            return
        # One rule for rollback: every event that creates an object has
        # exactly one `identity` event, written before any later event on
        # that path (id null with a reason when the object never showed up).
        ident = {}
        for e in self.events:
            if e["op"] == "identity":
                assert e["of"] not in ident, f"two identity events for seq {e['of']}"
                ident[e["of"]] = e
        for c in self.events:
            if not self.is_new_object(c):
                continue
            i = ident.get(c["seq"])
            assert i is not None, f"no identity event for {c['op']} seq {c['seq']} {c['path']}"
            if i.get("id") is None:
                # The create never produced an object (failed, e.g. denied
                # by AppArmor, or gone before it was seen): its identity is
                # settled only at the end, and later events at the path
                # (a retry) are about other objects.
                continue
            for e in self.events[c["seq"] + 1:i["seq"]]:
                # A rollback logs the rename of its temp file (write-ahead,
                # synced) before the temp exists, so before its identity.
                wal = (self.meta.get("kind") == "rollback" and e["op"] == "rename"
                       and e["path"] == c["path"] and e.get("rb_step") == c.get("rb_step"))
                assert wal or c["path"] not in (e.get("path"), e.get("to")) or e["op"] == "identity", \
                    f"seq {e['seq']} touches {c['path']} before its identity (seq {i['seq']})"
        assert len(ident) == sum(1 for c in self.events if self.is_new_object(c))
        finals = {}
        first_final = None
        for e in self.events:
            if e["op"] == "final":
                if first_final is None:
                    first_final = e["seq"]
                assert e["path"] not in finals, f"two final events for {e['path']}"
                finals[e["path"]] = e
                assert "state" in e, e
                st = e["state"]
                if st and st["kind"] == "file" and "sha256" in st:
                    assert re.fullmatch(r"[0-9a-f]{64}", st["sha256"]), e
            elif first_final is not None and not (
                    # A rollback's unit commands and kernel parameters come
                    # after its file finals (docs/events.md -> Rollback
                    # transactions); a key's final follows its write.
                    self.meta.get("kind") == "rollback" and e["op"] in ("exec", "sysctl")):
                raise AssertionError(f"event after the first final event: {e}")
        for e in self.events:
            if e["op"] in MARKERS or e["op"] == "uncaptured" and e.get("for") is None:
                continue
            # Not looked at (not permitted), or refused because of that:
            # nothing is known of the object, at the end either.
            if e["op"] in ("uncaptured", "denied") and "id" not in e and not e.get("before"):
                continue
            for p in (e.get("path"), e.get("to")):
                sd = self.meta.get("supervisor", {}).get("state_dir_canonical") or "\0"
                if p is not None and not p.startswith(sd):
                    assert p in finals, f"no final event for {p} ({e['op']} seq {e['seq']})"

    @staticmethod
    def is_new_object(e):
        """An event that creates an object (its identity comes later); also
        a new entry made outside the session (`external`, `created`)."""
        return e["op"] in ("create", "mkdir", "symlink") or (e["op"] == "link" and "id" not in e) or \
            (e["op"] == "external" and e.get("change") == "created")

    def final(self, path):
        """The state the session left at path (None: nothing there)."""
        return self.one(op="final", path=path)["state"]

    # ---------------------------------------------------------------- queries
    def find(self, **kw):
        out = []
        for e in self.events:
            if all(e.get(k) == v for k, v in kw.items()):
                out.append(e)
        return out

    def one(self, **kw):
        r = self.find(**kw)
        assert len(r) == 1, f"expected exactly one event matching {kw}, found {len(r)}"
        return r[0]

    def first(self, **kw):
        r = self.find(**kw)
        assert r, f"no event matching {kw}"
        return r[0]

    def none(self, **kw):
        r = self.find(**kw)
        assert not r, f"expected no event matching {kw}, found {r}"

    def ops_for(self, path):
        return [e["op"] for e in self.events if e.get("path") == path or e.get("to") == path]

    def syscalls(self):
        return {e.get("sys") for e in self.events}

    def original(self, path):
        """The recorded original state of path: (event, before-dict or None)."""
        for e in self.events:
            if e.get("path") == path and "prior" not in e:
                return e, e["before"]
            if e.get("to") == path and "to_prior" not in e:
                return e, e.get("to_before")
        raise AssertionError(f"no first-touch event for {path}")

    # ---------------------------------------------------------------- blobs
    def blob_path(self, sha):
        return os.path.join(self.dir, "undo", sha[:2], sha)

    def check_blob(self, sha, size=None):
        p = self.blob_path(sha)
        assert os.path.isfile(p), f"undo blob missing: {p}"
        st = os.lstat(p)
        assert stat.S_IMODE(st.st_mode) == 0o600, f"blob mode {oct(st.st_mode)}"
        assert st.st_nlink == 1, "undo blob must be a real copy, not a hardlink"
        assert sha256_file(p) == sha, f"blob content does not hash to its name: {p}"
        if size is not None:
            assert st.st_size == size, f"blob size {st.st_size} != {size}"

    def assert_saved(self, before, sha, mode=None, uid=None, gid=None):
        assert before is not None, "before is null"
        assert before.get("sha256") == sha, f"before.sha256 {before.get('sha256')} != expected {sha}"
        self.check_blob(sha)
        if mode is not None:
            assert before["mode"] == mode, f"mode {oct(before['mode'])} != {oct(mode)}"
        if uid is not None:
            assert before["uid"] == uid
        if gid is not None:
            assert before["gid"] == gid

    def dump(self, out):
        for e in self.events:
            out.write(json.dumps(e) + "\n")


FS_IOC_GETFLAGS = 0x80086601
FLAGS_MODIFIABLE = 0x000380FF


def inode_flags(path):
    """Modifiable inode flags (chattr) of a regular file or directory."""
    import fcntl
    import struct as st
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except OSError:
        return None
    try:
        buf = fcntl.ioctl(fd, FS_IOC_GETFLAGS, b"\0" * 8)
        return st.unpack("<I", buf[:4])[0] & FLAGS_MODIFIABLE
    except OSError:
        return None
    finally:
        os.close(fd)


def treefp(root, no_mtime=()):
    """Fingerprint of a tree for rollback scenarios: per path (relative)
    type, mode, owner, size, sha256, link target, every xattr, inode flags,
    and the mtime (directories included: rollback puts back the times of
    directories whose entries the session changed). Never inode numbers,
    atime or ctime. `no_mtime`: relative paths whose mtime rollback does
    not promise to restore (e.g. a directory changed after the session)."""
    out = {}
    paths = [root]
    for d, dirs, files in os.walk(root):
        dirs.sort()
        paths += [os.path.join(d, n) for n in sorted(dirs + files)]
    for p in paths:
        st = os.lstat(p)
        rel = os.path.relpath(p, root)
        fp = {"type": stat.S_IFMT(st.st_mode), "mode": stat.S_IMODE(st.st_mode),
              "uid": st.st_uid, "gid": st.st_gid}
        if stat.S_ISREG(st.st_mode):
            fp["size"] = st.st_size
            fp["sha256"] = sha256_file(p)
        if stat.S_ISLNK(st.st_mode):
            fp["link"] = os.readlink(p)
        if rel not in no_mtime:
            fp["mtime_ns"] = st.st_mtime_ns
        fp["xattrs"] = {x: os.getxattr(p, x, follow_symlinks=False).hex()
                        for x in sorted(os.listxattr(p, follow_symlinks=False))}
        if stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode):
            fp["flags"] = inode_flags(p)
        out[rel] = fp
    return out


if __name__ == "__main__":
    import sys
    a = sys.argv[1:]
    if len(a) >= 2 and a[0] == "treefp" and all(x == "--no-mtime" for x in a[2::2]) and len(a) % 2 == 0:
        # Names that are not UTF-8 are printed as their bytes.
        sys.stdout.reconfigure(errors="surrogateescape")
        for k, v in sorted(treefp(a[1], set(a[3::2])).items()):
            print(k, json.dumps(v, sort_keys=True))
    elif len(a) == 2 and a[0] == "stray-externals":
        # Records of changes outside the session (`external`, or
        # `uncaptured` with `found`) of a scenario's own files, in /etc or
        # its scratch dir: they change only through its sessions, so one
        # there is the session's own change taken for an outside one.
        bad = []
        for root, dirs, files in os.walk(a[1]):
            if "events.jsonl" not in files:
                continue
            log = os.path.join(root, "events.jsonl")
            if os.path.islink(log):  # made unreadable by its scenario
                continue
            for line in open(log, "rb"):
                try:
                    ev = json.loads(line.decode("utf-8", "surrogateescape"))
                except ValueError:
                    continue
                path = ev.get("path") or ""
                if (ev.get("op") == "external" or ev.get("found")) and \
                        (path.startswith("/etc/hostgraph-test/") or path.startswith(a[1].rstrip("/") + "/")):
                    bad.append(f"{root}: {json.dumps(ev)[:400]}")
        for b in bad:
            print("stray external event:", b)
        sys.exit(1 if bad else 0)
    else:
        sys.exit("usage: hgcheck.py treefp DIR [--no-mtime RELPATH]... | stray-externals DIR")
