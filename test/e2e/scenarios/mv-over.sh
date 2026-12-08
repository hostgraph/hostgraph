# mv a b where b exists: both originals are saved.
source "$E2E/lib.sh"
setup mv-over
printf 'aaa\n' > "$E/a"
printf 'bbbb\n' > "$E/b"
chmod 600 "$E/b"
export HA=$(sha "$E/a") HB=$(sha "$E/b")
hg -- mv "$E/a" "$E/b"
[ ! -e "$E/a" ] && [ "$(cat "$E/b")" = aaa ] || die "mv did not run"
pycheck <<'PY'
E = env('E')
r = tx.one(op='rename', path=f'{E}/a', to=f'{E}/b')
tx.assert_saved(r['before'], env('HA'))
tx.assert_saved(r['to_before'], env('HB'), mode=0o600)
assert r['sys'] in ('rename', 'renameat', 'renameat2')
PY
