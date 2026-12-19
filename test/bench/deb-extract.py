#!/usr/bin/env python3
"""State of a path for test/bench/deb-extract.sh: one JSON object.

    deb-extract.py PATH

Content hash, size, mode, owner, mtime, link count, inode, every xattr
(security.capability included) as hex, and the chattr flags. Never follows
a final symlink.
"""
import fcntl
import hashlib
import json
import os
import stat
import struct
import sys

FS_IOC_GETFLAGS = 0x80086601


def state(p):
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        return {"absent": True}
    d = {
        "kind": "file" if stat.S_ISREG(st.st_mode) else "symlink" if stat.S_ISLNK(st.st_mode) else "other",
        "size": st.st_size,
        "mode": "%o" % stat.S_IMODE(st.st_mode),
        "uid": st.st_uid,
        "gid": st.st_gid,
        "mtime": st.st_mtime_ns,
        "nlink": st.st_nlink,
        "ino": st.st_ino,
    }
    if stat.S_ISREG(st.st_mode):
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for b in iter(lambda: f.read(1 << 20), b""):
                h.update(b)
        d["sha256"] = h.hexdigest()
        try:
            fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW)
            try:
                buf = fcntl.ioctl(fd, FS_IOC_GETFLAGS, b"\0" * 8)
                d["flags"] = "%x" % struct.unpack("l", buf)[0]
            finally:
                os.close(fd)
        except OSError:
            d["flags"] = None
    elif stat.S_ISLNK(st.st_mode):
        d["link"] = os.readlink(p)
    xs = {}
    try:
        for n in sorted(os.listxattr(p, follow_symlinks=False)):
            xs[n] = os.getxattr(p, n, follow_symlinks=False).hex()
    except OSError as e:
        xs = {"error": str(e)}
    d["xattrs"] = xs
    return d


if __name__ == "__main__":
    json.dump(state(sys.argv[1]), sys.stdout, sort_keys=True)
    sys.stdout.write("\n")
