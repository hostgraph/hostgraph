# sed -i writes a temp file and renames it over the original.
source "$E2E/lib.sh"
setup sed-inplace
printf 'hello\nworld\n' > "$E/conf"
export H0=$(sha "$E/conf")
hg -- sed -i s/hello/bye/ "$E/conf"
grep -q bye "$E/conf" || die "sed did not run"
pycheck <<'PY'
p = env('E') + '/conf'
r = tx.one(op='rename', to=p)
tx.assert_saved(r['to_before'], env('H0'))
tmp = tx.one(op='create', path=r['path'])
assert r['prior'] == tmp['seq']
assert tmp['path'].startswith(env('E') + '/')
PY
