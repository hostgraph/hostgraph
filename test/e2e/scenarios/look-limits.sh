# Our own limits are not the kernel's, and our fds not the program's: a
# dangling chain of 20 symbolic links, a path of 4095 bytes, /dev/fd/N,
# RESOLVE_IN_ROOT with a dangling absolute link, a descriptor whose name is
# gone while the file has another one, and /dev/stdout in a chroot without
# /proc, where it is a file like any other, or a link to fd/1.
source "$E2E/lib.sh"
setup look-limits
CLEANUP_HOOK='umount "$E/jail2/proc" 2> /dev/null'
mkdir "$E/root" "$E/root/sub" "$E/other" "$E/jail" "$E/jail/dev"
echo "original jail" > "$E/jail/dev/stdout"
mkdir "$E/jail2" "$E/jail2/dev" "$E/jail2/proc"; echo "original out" > "$E/out"
ln -s fd/1 "$E/jail2/dev/stdout"; ln -s /proc/self/fd "$E/jail2/dev/fd"
for x in long devfd kept; do echo "original $x" > "$E/$x"; done
ln "$E/kept" "$E/other/name"
ln -s target "$E/l0"
for i in $(seq 1 19); do ln -s l$((i - 1)) "$E/l$i"; done
ln -s /sub/new "$E/root/abs"
ln -s ../sub/rel "$E/root/sub/dots"
treefp "$E" > "$S/before"
cat > "$S/prog.py" <<'PY'
import ctypes, os, struct, sys
E = sys.argv[1]
libc = ctypes.CDLL(None, use_errno=True)
def put(p, fl=0):
    fd = os.open(p, os.O_WRONLY | fl, 0o644); os.write(fd, b'new\n'); os.close(fd)
put(E + '/l19', os.O_CREAT)
p = E + '/' + './' * ((4095 - len(E) - 5) // 2) + 'long'
if len(p) < 4095: p = '/' + p
assert len(p) == 4095, len(p)
put(p, os.O_TRUNC)
fd = os.open(E + '/devfd', os.O_RDONLY)
put(f'/dev/fd/{fd}', os.O_TRUNC)
os.close(fd)
root = os.open(E + '/root', os.O_PATH)
for name in (b'abs', b'sub/dots'):
    how = struct.pack('QQQ', os.O_WRONLY | os.O_CREAT, 0o644, 0x10)
    r = libc.syscall(437, root, name, how, 24)
    assert r >= 0, (name, os.strerror(ctypes.get_errno()))
    os.write(r, b'new\n'); os.close(r)
fd = os.open(E + '/kept', os.O_RDONLY)
os.unlink(E + '/kept')
os.fchmod(fd, 0o600)
os.close(fd)
if os.fork() == 0:
    os.dup2(os.open(E + '/out', os.O_RDONLY), 1)
    os.chroot(E + '/jail2')
    put('/dev/stdout', os.O_TRUNC)
    os._exit(0)
assert os.wait()[1] == 0
os.chroot(E + '/jail')
put('/dev/stdout', os.O_TRUNC)
PY
mount -t proc proc "$E/jail2/proc"
hg -- python3 "$S/prog.py" "$E"
umount "$E/jail2/proc"
[ "$(cat "$E/target" "$E/long" "$E/devfd" "$E/root/sub/new" "$E/root/sub/rel" "$E/jail/dev/stdout" "$E/out" | sort -u)" = new ] || die "the session's writes"
pycheck <<'PY'
E = env('E')
for p in ('/target', '/root/sub/new', '/root/sub/rel'):
    assert [e for e in tx.events if e['op'] == 'create' and e['path'] == E + p], p
for p in ('/long', '/devfd', '/jail/dev/stdout', '/out'):
    tx.one(op='truncate', path=E + p)
u = [e for e in tx.events if e['op'] == 'uncaptured' and e.get('for') == 'chmod']
assert len(u) == 1 and u[0].get('path') is None and 'not known which' in u[0]['reason'], u
PY
rc=0; rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
grep -q "not known which" "$S/rb.out" || die "the rollback does not say what it does not know (exit $rc)"
chmod 644 "$E/other/name"
treefp "$E" > "$S/after"
diff "$S/before" "$S/after" || die "not as before the session (exit $rc)"
