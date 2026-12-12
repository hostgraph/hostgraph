#!/usr/bin/env python3
"""Estimate what the proposed group-commit rule (phase 1, step 6, candidate 4)
would save in one transaction: of the events synced today because of their
op (unlink, rmdir, rename, setxattr), how many touch only objects created
during the session (`op_new`) and how many a pre-session object (`op_pre`).
Also prints meta.json's fsync counts and milliseconds per kind.

    test/bench/sync-reasons.py TXDIR

Path-based approximation: an object's pre-session property follows renames
of the path itself, but not of a parent directory (the real rule follows the
object and syncs when unsure). Prints one line of counts.

`record_only`: events (also counted in the other columns) whose paths are
all in record-only classes and that a sync rule applies to (an original, or
an unlink, rmdir, rename, setxattr, setattr), whether or not they are
already group-committed as session-created objects: an upper bound of what
D8 (phase 2) newly group-commits; meta.json `deferred_record_only` is the
exact count.
"""
import json
import sys

LIST = "--list-pre" in sys.argv  # print the events counted as op_pre

CREATES = {"create", "mkdir", "symlink", "link", "mknod"}
pre = {}  # path -> existed before the session (as far as this log tells)
counts = {"original": 0, "op_pre": 0, "op_new": 0, "uncaptured": 0, "checkpoint": 0, "record_only": 0}
for line in open(sys.argv[1] + "/events.jsonl", "rb"):
    if not line.endswith(b"\n"):
        break
    e = json.loads(line)
    op, p = e["op"], e.get("path")
    if op in ("exec", "step", "step_end", "denied"):
        continue
    if op in ("uncaptured", "checkpoint"):
        counts[op] += 1
        if p is not None and p not in pre:
            pre[p] = True
        continue
    if e.get("record_only") and (e.get("before") is not None or e.get("to_before") is not None
                                 or op in ("unlink", "rmdir", "rename", "setxattr", "setattr")):
        counts["record_only"] += 1
    if e.get("before") is not None or e.get("to_before") is not None:
        counts["original"] += 1
    if p is not None and p not in pre:
        pre[p] = e.get("before") is not None or op not in CREATES
    if op in CREATES:
        pre.setdefault(p, False)
        continue
    if op == "rename":
        to = e.get("to")
        src_pre = pre.get(p, True)
        # `pre` holds the paths that exist now (as far as the log says): a
        # destination touched before but removed or moved away since is absent.
        dst_pre = e.get("to_before") is not None or e.get("to_prior") is not None and pre.get(to, False)
        if e.get("before") is None and e.get("to_before") is None:
            counts["op_pre" if (src_pre or dst_pre) else "op_new"] += 1
            if LIST and (src_pre or dst_pre):
                print("op_pre", e["seq"], op, p, "->", to, "src_pre" if src_pre else "", "dst_pre" if dst_pre else "", "src_known" if p in pre else "src_unknown")
        if e.get("exchange"):
            pre[p], pre[to] = pre.get(to, True), src_pre
        else:
            pre[to] = src_pre
            pre.pop(p, None)
        continue
    if op in ("unlink", "rmdir", "setxattr"):
        if e.get("before") is None:
            counts["op_pre" if pre.get(p, True) else "op_new"] += 1
            if LIST and pre.get(p, True):
                print("op_pre", e["seq"], op, p, "known" if p in pre else "unknown")
        if op != "setxattr":
            pre.pop(p, None)
st = json.load(open(sys.argv[1] + "/meta.json"))["stats"]
kinds = ["undo_blob", "undo_blob_dir", "undo_dir", "event", "group_commit"]
fs = " ".join(f"{k}={st.get('fsync_' + k, 0)}/{st.get('fsync_' + k + '_ns', 0) / 1e6:.0f}ms" for k in kinds)
dfr = " ".join(f"{k[9:]}={st.get(k, 0)}" for k in ("deferred_unlink", "deferred_rename", "deferred_rmdir", "deferred_setxattr", "deferred_record_only"))
print(" ".join(f"{k}={v}" for k, v in counts.items()) + "  fsync " + fs + "  deferred " + dfr)
