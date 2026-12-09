# chmod and chown on an existing file: metadata and content saved on first touch.
source "$E2E/lib.sh"
setup chmod-chown
printf 'data\n' > "$E/f"
chmod 644 "$E/f"
export H0=$(sha "$E/f")
hg -- sh -c "chmod 600 $E/f && chown 1:2 $E/f"
[ "$(stat -c %a:%u:%g "$E/f")" = 600:1:2 ] || die "chmod/chown did not run"
pycheck <<'PY'
p = env('E') + '/f'
m = tx.one(op='chmod', path=p)
assert m['new_mode'] == 0o600
tx.assert_saved(m['before'], env('H0'), mode=0o644, uid=0, gid=0)
o = tx.one(op='chown', path=p)
assert o['new_uid'] == 1 and o['new_gid'] == 2 and o['prior'] == m['seq']
PY
