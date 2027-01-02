"""A small FUSE filesystem in memory, no libfuse: fusefs.py DIR, started as
a normal user. Mounted by fusermount3 (as a user does), by root with --root DIR,
or with --fd N on a /dev/fuse descriptor somebody mounted already. Only its owner may look into
it (no allow_other): root gets EACCES. Files a, b, c (0644) and run (0755)."""
import array, errno, os, socket, struct, subprocess, sys

def by_fusermount(d):
    a, b = socket.socketpair()
    os.set_inheritable(b.fileno(), True)
    r = subprocess.run(['fusermount3', '-o', 'rw,nosuid,nodev,fsname=hgt', '--', d],
                       env=dict(os.environ, _FUSE_COMMFD=str(b.fileno())), pass_fds=[b.fileno()])
    if r.returncode != 0: sys.exit('fusermount3 failed')
    b.close()
    _, anc, _, _ = a.recvmsg(16, socket.CMSG_SPACE(4))
    return array.array('i', anc[0][2])[0]

uid, gid = os.getuid(), os.getgid()
if sys.argv[1] == '--fd': fd = int(sys.argv[2])
elif sys.argv[1] == '--root':
    import ctypes
    fd = os.open('/dev/fuse', os.O_RDWR)
    if ctypes.CDLL(None, use_errno=True).mount(b'hgt', sys.argv[2].encode(), b'fuse', 0, b'fd=%d,rootmode=40000,user_id=0,group_id=0' % fd):
        sys.exit('mount: errno %d' % ctypes.get_errno())
else: fd = by_fusermount(sys.argv[1])
nodes = {1: [0o40755, b'']}
names = {}
def new(name, mode, data=b''):
    i = max(nodes) + 1
    nodes[i] = [mode, data]; names[name] = i
    return i
for n in (b'a', b'b', b'c'): new(n, 0o100644, b'original ' + n + b'\n')
new(b'run', 0o100755, b'#!/bin/sh\necho ran\n')
def attr(i):
    m, d = nodes[i]
    return struct.pack('<6Q10I', i, len(d), 1, 0, 0, 0, 0, 0, 0, m, 1, uid, gid, 0, 4096, 0)
def entry(i): return struct.pack('<4Q2I', i, 0, 0, 0, 0, 0) + attr(i)
def handle(op, node, b):
    if op == 26: return struct.pack('<4I2H2I2H8I', 7, 31, 65536, 0, 12, 9, 65536, 1, 16, 0, *[0] * 8)
    if op == 1:
        i = names.get(b.rstrip(b'\0'))
        return entry(i) if i else -errno.ENOENT
    if op == 3: return struct.pack('<Q2I', 0, 0, 0) + attr(node)
    if op == 4:
        valid, = struct.unpack_from('<I', b); size, = struct.unpack_from('<Q', b, 16); mode, = struct.unpack_from('<I', b, 68)
        if valid & 1: nodes[node][0] = nodes[node][0] & 0o170000 | mode & 0o7777
        if valid & 8: nodes[node][1] = nodes[node][1][:size].ljust(size, b'\0')
        return struct.pack('<Q2I', 0, 0, 0) + attr(node)
    if op in (14, 27): return struct.pack('<Q2I', 0, 0, 0)
    if op == 15:
        _, off, size = struct.unpack_from('<2QI', b)
        return nodes[node][1][off:off + size]
    if op == 16:
        _, off, size = struct.unpack_from('<2QI', b)
        d = nodes[node][1].ljust(off, b'\0')
        nodes[node][1] = d[:off] + b[40:40 + size] + d[off + size:]
        return struct.pack('<2I', size, 0)
    if op == 35:
        mode, = struct.unpack_from('<I', b, 4)
        return entry(new(b[16:].rstrip(b'\0'), mode)) + struct.pack('<Q2I', 0, 0, 0)
    if op == 10:
        names.pop(b.rstrip(b'\0'))
        return b''
    if op in (12, 45): # rename, rename2 (no exchange)
        o, n = b[8 if op == 12 else 16:].split(b'\0')[:2]
        names[n] = names.pop(o)
        return b''
    if op == 28: return b''
    if op == 17: return struct.pack('<5Q4I24x', 0, 0, 0, 0, 0, 4096, 255, 4096, 0)
    if op in (18, 20, 25, 29, 38): return b''
    return -errno.ENOSYS
while True:
    try: m = os.read(fd, 1 << 18)
    except OSError as e:
        if e.errno in (errno.EINTR, errno.ENOENT): continue
        break  # ENODEV: unmounted
    _, op, uniq, node = struct.unpack_from('<2I2Q', m)
    if op in (2, 36, 42): continue
    r = handle(op, node, m[40:])
    e, body = (r, b'') if isinstance(r, int) else (0, r)
    try: os.write(fd, struct.pack('<IiQ', 16 + len(body), e, uniq) + body)
    except OSError as x:
        if x.errno != errno.ENOENT: raise
