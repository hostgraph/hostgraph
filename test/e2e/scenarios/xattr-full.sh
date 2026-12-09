# Full xattr capture: POSIX ACLs, file capabilities, trusted.* and user.*
# xattrs of an original are in `before.xattrs` (base64), also when the write
# makes the kernel drop security.capability. An xattr change records the
# size and sha256 of the new value; `final` carries the hash of the whole set.
source "$E2E/lib.sh"
setup xattr-full
printf 'bin\n' > "$E/f"
# ACL: user::rw- user:1000:r-- group::r-- mask::r-- other::r--
ACL=02000000
ACL=${ACL}01000600ffffffff02000400e803000004000400ffffffff
ACL=${ACL}10000400ffffffff20000400ffffffff
# Capability v2, effective, cap_net_bind_service permitted.
CAP=0100000200040000000000000000000000000000
"$H" setxattr-hex "$E/f" system.posix_acl_access "$ACL"
"$H" setxattr-hex "$E/f" security.capability "$CAP"
"$H" setxattr-hex "$E/f" trusted.hgtest 01ff
"$H" setxattr-hex "$E/f" user.hgtest 6869
export ACL CAP H0=$(sha "$E/f")
hg -- sh -c "printf 'more\n' >> '$E/f'"
pycheck <<'PY'
import base64, os, hashlib, struct
p = env('E') + '/f'
e, b = tx.original(p)
tx.assert_saved(b, env('H0'))
xs = {k: base64.b64decode(v) for k, v in b['xattrs'].items()}
assert xs.get('system.posix_acl_access') == bytes.fromhex(env('ACL')), xs
assert xs.get('security.capability') == bytes.fromhex(env('CAP')), xs
assert xs.get('trusted.hgtest') == b'\x01\xff', xs
assert xs.get('user.hgtest') == b'hi', xs
assert not b.get('xattrs_unreadable'), b
def xhash(path):
    h = hashlib.sha256()
    for n in sorted(os.listxattr(path, follow_symlinks=False)):
        v = os.getxattr(path, n, follow_symlinks=False)
        h.update(n.encode() + b'\0' + struct.pack('<I', len(v)) + v)
    return h.hexdigest()
assert tx.final(p)['xattrs_sha256'] == xhash(p)
if 'security.capability' not in os.listxattr(p):
    print('kernel dropped security.capability on write (the original has it)')
PY
hg -- "$H" setxattr-hex "$E/f" user.hgtest 6e6577
pycheck <<'PY'
import hashlib
e = tx.one(op='setxattr', path=env('E') + '/f')
assert e['xattr'] == 'user.hgtest' and e['xattr_before'] == 'aGk=', e
assert e['xattr_new_size'] == 3 and e['xattr_new_sha256'] == hashlib.sha256(b'new').hexdigest(), e
PY
