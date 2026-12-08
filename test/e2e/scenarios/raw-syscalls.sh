# Every legacy and *at syscall number the filter notifies, issued raw by the
# helper (libc may pick other variants): creat, open, truncate, chmod, chown,
# lchown, setxattr family, link, symlink, mkdir, rmdir, rename, unlink,
# mkdirat, unlinkat, fchmodat, fchmodat2, fchownat, linkat, symlinkat,
# renameat; plus execveat.
source "$E2E/lib.sh"
setup raw-syscalls
printf 'existing content\n' > "$E/existing"
export H0=$(sha "$E/existing")
hg -- "$H" raw-syscalls "$E"
export FCHMODAT2=$("$HG_BIN" probe --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["fchmodat2"])')
pycheck <<'PY'
E = env('E')
want = {'creat', 'open', 'truncate', 'chmod', 'chown', 'lchown', 'setxattr', 'lsetxattr',
        'removexattr', 'lremovexattr', 'link', 'symlink', 'mkdir', 'rmdir', 'rename', 'unlink',
        'mkdirat', 'unlinkat', 'fchmodat', 'fchownat', 'linkat', 'symlinkat', 'renameat'}
if env('FCHMODAT2') == 'True':
    want.add('fchmodat2')
missing = want - tx.syscalls()
assert not missing, f'syscalls without events: {sorted(missing)}'
# The first touch of 'existing' (truncate) saved it.
t = tx.one(op='truncate', path=f'{E}/existing')
tx.assert_saved(t['before'], env('H0'))
assert tx.one(op='create', path=f'{E}/creat.txt', sys='creat')['before'] is None
assert tx.one(op='create', path=f'{E}/open.txt', sys='open')['before'] is None
assert tx.one(op='mkdir', path=f'{E}/d', sys='mkdir')
assert tx.one(op='rmdir', path=f'{E}/d2', sys='unlinkat')
assert tx.one(op='rename', path=f'{E}/renamed.txt', sys='renameat')['to'] == f'{E}/renamed2.txt'
for name in ('user.hg', 'user.hg2'):
    s = tx.first(op='setxattr', xattr=name)
    assert s['xattr_before'] is None and s['xattr_before_state'] == 'absent'
rm = [e for e in tx.find(op='setxattr', xattr='user.hg') if e.get('xattr_remove')]
assert rm and rm[0]['xattr_before'] == 'MQ==', rm  # base64("1")
PY
# execveat, in a second transaction. /usr/bin/true may be a symlink
# (gnutrue on Ubuntu 26.04): the event has the canonical path.
hg -- "$H" execveat /usr/bin/true
python3 - "$(txdir)" <<'PY'
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1] + '/events.jsonl')]
assert any(e['op'] == 'exec' and e.get('sys') == 'execveat' and 'true' in e['path'].rsplit('/', 1)[1] for e in evs), evs
print('execveat ok')
PY
