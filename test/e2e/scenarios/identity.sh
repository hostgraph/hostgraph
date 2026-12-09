# Object identity (phase 2): every event names the object it touches as
# (dev, ino, btime or generation); an object created in the session gets an
# `identity` event once it can be looked up (or is named by the rename that
# moves it); `final` records what is at each path at session end; meta.json
# maps each device to its filesystem and records the boot id.
source "$E2E/lib.sh"
setup identity
printf 'old\n' > "$E/old"
hg -- sh -c "echo a > '$E/new'; mkdir '$E/dir'; echo x > '$E/dir/in'; mv '$E/new' '$E/moved'; printf x > '$E/gone'; rm '$E/gone'; echo b > '$E/old'"
pycheck <<'PY'
E = env('E')
def key(i):
    return (i['dev'], i['ino'], i.get('btime'), i.get('gen'))
def ident(path):
    c = tx.first(path=path, op='create') if tx.find(path=path, op='create') else tx.first(path=path, op='mkdir')
    ids = [e for e in tx.events if e['op'] == 'identity' and e['of'] == c['seq']]
    if ids:
        return ids[0]['id']
    r = [e for e in tx.events if e['op'] == 'rename' and e['path'] == path]
    assert r and 'id' in r[0], f'no identity for {path}'
    return r[0]['id']
# Created, then renamed: the same object is at `moved` at the end.
assert key(ident(f'{E}/new')) == key(tx.one(op='final', path=f'{E}/moved')['id'])
assert tx.final(f'{E}/new') is None
d = ident(f'{E}/dir')
assert d['kind'] == 'dir' and key(d) == key(tx.one(op='final', path=f'{E}/dir')['id'])
assert key(ident(f'{E}/dir/in')) == key(tx.one(op='final', path=f'{E}/dir/in')['id'])
assert tx.final(f'{E}/gone') is None
# Existing file truncated in place: one object from first touch to the end.
w = tx.first(path=f'{E}/old')
assert w['id']['ino'] == w['before']['ino']
assert key(w['id']) == key(tx.one(op='final', path=f'{E}/old')['id'])
assert 'btime' in w['id'] or 'gen' in w['id'], w
assert tx.final(f'{E}/old')['sha256'] == sha256_file(f'{E}/old')
fs = tx.meta['filesystems'][w['id']['dev']]
assert fs['mount_point'] and fs['fstype'], fs
assert tx.meta['host']['boot_id'] == open('/proc/sys/kernel/random/boot_id').read().strip()
PY
