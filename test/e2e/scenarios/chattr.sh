# Inode flags through ioctl: FS_IOC_SETFLAGS (also with garbage in the upper
# 32 bits of the request, which the kernel ignores) and FS_IOC_FSSETXATTR are
# `setattr` events with the flags before and after; the GET requests are not
# notified. chattr(1) goes the same way: +i/-i and +a/-a on an original and
# on a file the session created, and +i on a directory.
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
hg -- sh -c "chattr +i '$E/o'; echo new > '$E/n'; chattr +a '$E/n'; chattr -i '$E/o'; chattr -a '$E/n'"
pycheck <<'PY'
E = env('E')
def flags(e):
    if 'flags_new' in e:
        return e['flags_before'], e['flags_new']
    return None
o = tx.find(op='setattr', path=f'{E}/o')
assert len(o) == 2, o
tx.assert_saved(o[0]['before'], env('HO'))
assert o[0]['before']['flags'] & 0x10 == 0
assert o[1]['prior'] == o[0]['seq']
n = tx.find(op='setattr', path=f'{E}/n')
assert len(n) == 2 and n[0]['prior'] == tx.one(op='create', path=f'{E}/n')['seq'], n
# chattr uses FS_IOC_SETFLAGS: +x sets the bit, -x clears it again.
if flags(o[0]):
    assert flags(o[0])[1] & 0x10 and not flags(o[1])[1] & 0x10, o
    assert flags(n[0])[1] & 0x20 and not flags(n[1])[1] & 0x20, n
assert tx.final(f'{E}/o')['flags'] & 0x30 == 0
assert tx.final(f'{E}/n')['flags'] & 0x30 == 0
PY
