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
       "checkpoint", "step", "step_end"}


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
            self.events.append(ev)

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
