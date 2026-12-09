# Writing through a symlink saves the target, not the link; writing through a
# dangling symlink records creation of its target.
source "$E2E/lib.sh"
setup symlink-target
printf 'real\n' > "$E/real"
ln -s real "$E/link"
ln -s missing "$E/dangling"
export H0=$(sha "$E/real")
hg -- sh -c "echo new > $E/link; echo made > $E/dangling"
[ "$(cat "$E/missing")" = made ] || die "dangling symlink target not created"
pycheck <<'PY'
E = env('E')
tx.assert_saved(tx.one(op='truncate', path=f'{E}/real')['before'], env('H0'))
tx.none(path=f'{E}/link')
assert tx.one(op='create', path=f'{E}/missing')['before'] is None
PY
