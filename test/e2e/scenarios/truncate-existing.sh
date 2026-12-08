# echo x > existing: open(O_TRUNC) of an existing file saves its content first.
source "$E2E/lib.sh"
setup truncate-existing
printf 'original\ncontent\n' > "$E/file"
chmod 640 "$E/file"
chown 1:2 "$E/file"
export H0=$(sha "$E/file")
hg -- sh -c "echo x > $E/file; echo y >> $E/file"
[ "$(cat "$E/file")" = "$(printf 'x\ny')" ] || die "unexpected content"
pycheck <<'PY'
p = env('E') + '/file'
t = tx.one(op='truncate', path=p)
tx.assert_saved(t['before'], env('H0'), mode=0o640, uid=1, gid=2)
assert t['before']['kind'] == 'file' and t['before']['size'] == 17
# The append later is a write on an already captured path: no second copy.
w = tx.one(op='write', path=p)
assert w['prior'] == t['seq'] and w['before'] is None
assert tx.meta['stats']['captured_files'] == 1
PY
