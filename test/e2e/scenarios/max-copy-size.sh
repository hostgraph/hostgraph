# A file over --max-copy-size is recorded as uncaptured, never silently lost;
# a small file in the same session is still captured.
source "$E2E/lib.sh"
setup max-copy-size
head -c 2097152 /dev/urandom > "$E/big"
printf 'small\n' > "$E/small"
export HS=$(sha "$E/small")
hg --max-copy-size 1M -- sh -c "echo x > $E/big; echo y > $E/small"
pycheck <<'PY'
E = env('E')
u = tx.one(op='uncaptured', path=f'{E}/big')
assert u['for'] == 'truncate' and 'max-copy-size' in u['reason'], u
assert u['before']['size'] == 2097152 and 'sha256' not in u['before']
tx.assert_saved(tx.one(op='truncate', path=f'{E}/small')['before'], env('HS'))
assert tx.meta['stats']['uncaptured'] >= 1
PY
