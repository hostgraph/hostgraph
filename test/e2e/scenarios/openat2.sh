# openat2: flags live in struct open_how, so the filter always notifies and
# the supervisor decides. Includes RESOLVE_IN_ROOT relative to a dirfd.
source "$E2E/lib.sh"
setup openat2
printf 'old\n' > "$E/existing"
mkdir "$E/root"
export H0=$(sha "$E/existing")
hg -- sh -c "$H openat2-write $E/existing new && $H openat2-write $E/fresh new && $H openat2-inroot $E/root /inroot.txt hi"
[ -f "$E/root/inroot.txt" ] || die "openat2 RESOLVE_IN_ROOT did not create the file"
pycheck <<'PY'
E = env('E')
t = tx.one(op='truncate', path=f'{E}/existing', sys='openat2')
tx.assert_saved(t['before'], env('H0'))
assert tx.one(op='create', path=f'{E}/fresh', sys='openat2')['before'] is None
assert tx.one(op='create', path=f'{E}/root/inroot.txt', sys='openat2')
PY
