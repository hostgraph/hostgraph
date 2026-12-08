# Two pre-existing names of one inode: after a write through the first name,
# a touch through the second must not save the (already modified) content as
# its original; it points at the first capture instead.
source "$E2E/lib.sh"
setup hardlink
printf 'shared original\n' > "$E/a"
ln "$E/a" "$E/b"
export H0=$(sha "$E/a")
hg -- sh -c "echo changed > $E/a; chmod 600 $E/b"
pycheck <<'PY'
E = env('E')
t = tx.one(op='truncate', path=f'{E}/a')
tx.assert_saved(t['before'], env('H0'))
assert t['before']['nlink'] == 2
m = tx.one(op='chmod', path=f'{E}/b')
assert 'sha256' not in m['before'] and m['before']['same_inode_as'] == t['seq'], m
assert tx.meta['stats']['captured_files'] == 1
PY
