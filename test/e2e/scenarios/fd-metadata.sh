# fchmod, fchown, fsetxattr, fremovexattr on an fd opened read-only: no
# write-open precedes them, so they are captured on their own.
source "$E2E/lib.sh"
setup fd-metadata
printf 'meta\n' > "$E/f"
chmod 644 "$E/f"
setfattr -n user.keep -v old "$E/f" 2>/dev/null || python3 -c "import os; os.setxattr('$E/f', 'user.keep', b'old')"
export H0=$(sha "$E/f")
hg -- sh -c "$H fchmod-ro $E/f 600 && $H fchown-ro $E/f 3 4 && $H fsetxattr-ro $E/f user.keep new && $H fremovexattr-ro $E/f user.keep"
pycheck <<'PY'
p = env('E') + '/f'
m = tx.one(op='chmod', path=p, sys='fchmod')
tx.assert_saved(m['before'], env('H0'), mode=0o644)
o = tx.one(op='chown', path=p, sys='fchown')
assert o['prior'] == m['seq'] and o['new_uid'] == 3 and o['new_gid'] == 4
s = tx.one(op='setxattr', path=p, sys='fsetxattr')
assert s['xattr'] == 'user.keep' and s['xattr_before'] == 'b2xk'  # base64("old")
r = tx.one(op='setxattr', path=p, sys='fremovexattr')
assert r['xattr_remove'] is True and r['xattr_before'] == 'bmV3'  # base64("new")
PY
