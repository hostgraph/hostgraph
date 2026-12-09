# ln and ln -s create new names; the original file is untouched.
source "$E2E/lib.sh"
setup ln
printf 'target\n' > "$E/f"
hg -- sh -c "ln $E/f $E/hard && ln -s f $E/soft"
pycheck <<'PY'
E = env('E')
h = tx.one(op='link', path=f'{E}/hard')
assert h['target'] == f'{E}/f' and h['before'] is None
s = tx.one(op='symlink', path=f'{E}/soft')
assert s['target'] == 'f' and s['before'] is None
assert tx.meta['stats']['captured_files'] == 0
PY
