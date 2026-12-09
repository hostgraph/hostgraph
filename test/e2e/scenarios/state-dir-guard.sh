# The session cannot modify the transaction's own files: the supervisor
# refuses mutations beneath the state dir with EACCES and records `denied`.
# Covers truncate(2), which Landlock ABI < 3 does not control.
source "$E2E/lib.sh"
setup state-dir-guard
hg -- sh -c '
  ev=$(ls '"$STATE"'/tx/*/events.jsonl)
  rm -f "$ev" && echo "rm succeeded"
  truncate -s 0 "$ev" && echo "truncate succeeded"
  echo x > "$(dirname "$ev")/meta.json" && echo "overwrite succeeded"
  echo x > '"$STATE"'/planted && echo "create succeeded"
  mv "$ev" '"$S"'/stolen && echo "mv succeeded"
  python3 -c "import os,sys; os.truncate(sys.argv[1], 0)" "$ev" 2>/dev/null && echo "truncate(2) succeeded"
  true' > "$S/out" 2>&1
cat "$S/out"
! grep -q succeeded "$S/out" || die "a mutation of the state dir went through"
pycheck <<'PY'
d = [e for e in tx.events if e['op'] == 'denied']
fors = sorted((e['for'], e['sys']) for e in d)
assert fors == [('create', 'openat'), ('rename', 'renameat2'), ('truncate', 'openat'),
                ('truncate', 'truncate'), ('unlink', 'unlinkat'), ('write', 'openat')], fors
assert all(e['path'].startswith(env('STATE')) for e in d)
assert tx.meta['status'] == 'finished'
assert os.path.getsize(tx.dir + '/events.jsonl') > 0
PY
