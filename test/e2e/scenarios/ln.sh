# ln and ln -s create new names. A hard link of a pre-session file does not
# save it (cp -al would copy every file); the first change through the new
# name does: that event carries `before` (no `prior`), a later one `prior`.
# A change through the old name after that saves nothing again.
source "$E2E/lib.sh"
setup ln
printf 'target\n' > "$E/f"
printf 'g\n' > "$E/g"
hg -- sh -c "ln $E/f $E/hard && ln -s f $E/soft && printf more >> $E/hard && printf again >> $E/hard && printf x >> $E/f && ln $E/g $E/g2 && rm $E/g2"
pycheck <<'PY'
import hashlib
E = env('E')
h = tx.one(op='link', path=f'{E}/hard')
assert h['target'] == f'{E}/f' and h['before'] is None
w = tx.find(op='write', path=f'{E}/hard')
assert len(w) == 2, w
assert 'prior' not in w[0], w[0]
tx.assert_saved(w[0]['before'], hashlib.sha256(b'target\n').hexdigest())
assert w[1]['before'] is None and 'prior' in w[1], w[1]
wf = tx.one(op='write', path=f'{E}/f')
assert wf['before'].get('same_inode_as') == w[0]['seq'], wf
assert tx.one(op='unlink', path=f'{E}/g2')['before'] is None
s = tx.one(op='symlink', path=f'{E}/soft')
assert s['target'] == 'f' and s['before'] is None
assert tx.meta['stats']['captured_files'] == 1
PY
