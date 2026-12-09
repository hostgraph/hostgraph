# renameat2(RENAME_EXCHANGE): both sides are saved.
source "$E2E/lib.sh"
setup rename-exchange
printf 'one\n' > "$E/x"
printf 'two\n' > "$E/y"
export HX=$(sha "$E/x") HY=$(sha "$E/y")
hg -- "$H" rename-exchange "$E/x" "$E/y"
[ "$(cat "$E/x")" = two ] || die "exchange did not happen"
pycheck <<'PY'
E = env('E')
r = tx.one(op='rename', path=f'{E}/x')
assert r['exchange'] is True and r['to'] == f'{E}/y'
tx.assert_saved(r['before'], env('HX'))
tx.assert_saved(r['to_before'], env('HY'))
PY
