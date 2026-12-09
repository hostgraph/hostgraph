# Inode flags through ioctl: FS_IOC_SETFLAGS (also with garbage in the upper
# 32 bits of the request, which the kernel ignores) and FS_IOC_FSSETXATTR are
# `setattr` events with the flags before and after; the GET requests are not
# notified. chattr(1) goes the same way: +a, +i, -i, -a on an original and
# on a file the session created (synced for the original, group-committed
# for the new file), and +i on a directory.
source "$E2E/lib.sh"
setup chattr
printf 'x\n' > "$E/f"
mkdir "$E/d"
export H0=$(sha "$E/f")
hg -- "$H" chattr-ioctl "$E/f"
lsattr -d "$E/f" | cut -d' ' -f1 | grep -q d || die "nodump flag not set"
pycheck <<'PY'
p = env('E') + '/f'
s = tx.find(op='setattr', path=p)
assert len(s) == 2, s
a, b = s
assert a['sys'] == 'ioctl' and b['sys'] == 'ioctl', s
assert a['flags_before'] & 0x40 == 0 and a['flags_new'] & 0x40, a
tx.assert_saved(a['before'], env('H0'))
assert a['before']['flags'] == a['flags_before'], a
assert 'fsx' in a['before'], a
assert b['prior'] == a['seq'], b
assert b['fsx_before']['xflags'] & 0x40 == 0 and b['fsx_new']['xflags'] & 0x40, b
assert [e['op'] for e in tx.events if e.get('path') == p] == ['setattr', 'setattr', 'final']
fin = tx.final(p)
assert fin['flags'] & 0x40 and fin['flags'] & 0x80, fin   # NODUMP, NOATIME
PY
hg -- chattr +i "$E/d"
chattr -i "$E/d"
pycheck <<'PY'
d = env('E') + '/d'
s = tx.one(op='setattr', path=d)
assert s['before']['kind'] == 'dir', s
if 'flags_new' in s:
    assert s['flags_before'] & 0x10 == 0 and s['flags_new'] & 0x10, s   # FS_IMMUTABLE_FL
else:
    assert s['fsx_new']['xflags'] & 0x8, s                              # FS_XFLAG_IMMUTABLE
assert tx.final(d)['flags'] & 0x10
PY
printf 'orig\n' > "$E/o"
export HO=$(sha "$E/o")
hg -- sh -c "chattr +a '$E/o'; chattr +i '$E/o'; chattr -i '$E/o'; chattr -a '$E/o'; echo new > '$E/n'; chattr +a '$E/n'; chattr +i '$E/n'; chattr -i '$E/n'; chattr -a '$E/n'"
pycheck <<'PY'
E = env('E')
I, A = 0x10, 0x20            # FS_IMMUTABLE_FL, FS_APPEND_FL
XI, XA = 0x8, 0x10           # FS_XFLAG_IMMUTABLE, FS_XFLAG_APPEND
def bits(e):
    """(before, new) as FS_*_FL bits of i and a, whichever ioctl chattr used."""
    if 'flags_new' in e:
        return e['flags_before'] & (I | A), e['flags_new'] & (I | A)
    x = lambda v: (I if v & XI else 0) | (A if v & XA else 0)
    return x(e['fsx_before']['xflags']), x(e['fsx_new']['xflags'])
# +a, +i, -i, -a (an immutable file's other flags cannot change: EPERM)
want = [(0, A), (A, A | I), (A | I, A), (A, 0)]
o = tx.find(op='setattr', path=f'{E}/o')
assert [bits(e) for e in o] == want, [bits(e) for e in o]
tx.assert_saved(o[0]['before'], env('HO'))
assert o[0]['before']['flags'] & (I | A) == 0
assert all(e['prior'] == o[0]['seq'] for e in o[1:])
n = tx.find(op='setattr', path=f'{E}/n')
assert [bits(e) for e in n] == want, [bits(e) for e in n]
assert all(e['prior'] == tx.one(op='create', path=f'{E}/n')['seq'] for e in n)
assert tx.final(f'{E}/o')['flags'] & (I | A) == 0
assert tx.final(f'{E}/n')['flags'] & (I | A) == 0
# Flag changes of a pre-session object are synced, of a session-created
# one group-committed (invariant 1). All four on `o` are synced: the first
# carries its original (`before`), so it counts as `original`, the other
# three as `setattr`. No other event of this session has an original.
st = tx.meta['stats']
assert st['synced_original'] == 1 and st['synced_setattr'] == 3, st
assert st['deferred_setattr'] == 4, st
PY
