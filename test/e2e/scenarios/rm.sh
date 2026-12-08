# rm of a file and rm -r of a tree with a subdirectory and a symlink.
source "$E2E/lib.sh"
setup rm
printf 'single\n' > "$E/f"
mkdir -p "$E/t/sub"
printf 'x\n' > "$E/t/x"
printf 'yy\n' > "$E/t/sub/y"
ln -s x "$E/t/link"
chmod 750 "$E/t/sub"
export HF=$(sha "$E/f") HX=$(sha "$E/t/x") HY=$(sha "$E/t/sub/y")
hg -- sh -c "rm $E/f && rm -r $E/t"
[ ! -e "$E/f" ] && [ ! -e "$E/t" ] || die "rm did not run"
pycheck <<'PY'
E = env('E')
tx.assert_saved(tx.one(op='unlink', path=f'{E}/f')['before'], env('HF'))
tx.assert_saved(tx.one(op='unlink', path=f'{E}/t/x')['before'], env('HX'))
tx.assert_saved(tx.one(op='unlink', path=f'{E}/t/sub/y')['before'], env('HY'))
l = tx.one(op='unlink', path=f'{E}/t/link')['before']
assert l['kind'] == 'symlink' and l['link'] == 'x', l
sub = tx.one(op='rmdir', path=f'{E}/t/sub')
assert sub['before']['kind'] == 'dir' and sub['before']['mode'] == 0o750
top = tx.one(op='rmdir', path=f'{E}/t')
assert top['seq'] > sub['seq'] > tx.one(op='unlink', path=f'{E}/t/sub/y')['seq']
PY
