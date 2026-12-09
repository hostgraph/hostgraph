# The phase 0 goal command, on this scenario's own paths: create, sed -i,
# mv over + cp back, rm. Checks exec argv, chains, steps and undo hashes.
source "$E2E/lib.sh"
setup goal
printf 'original hosts\n' > "$E/hosts"
export H_HOSTS=$(sha "$E/hosts")
hg -- bash -c "
  echo hello > $E/demo.conf
  sed -i s/hello/world/ $E/demo.conf
  mv $E/hosts $E/hosts.bak && cp $E/hosts.bak $E/hosts
  rm $E/demo.conf
"
[ "$(cat "$E/hosts")" = "original hosts" ] || die "hosts content changed"
pycheck <<'PY'
E = env('E')
# Every exec with argv and chain.
root = tx.first(op='exec')
assert root['argv'][0] == 'bash' and root['step'] == 0
sed = [e for e in tx.find(op='exec') if e['argv'][0] == 'sed'][0]
assert sed['argv'] == ['sed', '-i', 's/hello/world/', f'{E}/demo.conf'], sed['argv']
assert sed['chain'] == ['bash', 'bash'], sed['chain']   # forked child of the root, before exec
assert sed['step'] == 1
mv = [e for e in tx.find(op='exec') if e['argv'][0] == 'mv'][0]
assert mv['step'] == 2
cp = [e for e in tx.find(op='exec') if e['argv'][0] == 'cp'][0]
assert cp['step'] == 3
# demo.conf: created in the session, so no original to save.
c = tx.first(op='create', path=f'{E}/demo.conf')
assert c['before'] is None
r = tx.one(op='rename', to=f'{E}/demo.conf')
assert r['chain'][-1] == 'sed' and r['to_prior'] == c['seq']
u = tx.one(op='unlink', path=f'{E}/demo.conf')
assert u['prior'] == c['seq']
# hosts: original saved at the mv, before it was renamed away.
mvr = tx.one(op='rename', path=f'{E}/hosts')
assert mvr['to'] == f'{E}/hosts.bak' and mvr['to_before'] is None
tx.assert_saved(mvr['before'], env('H_HOSTS'))
assert tx.one(op='create', path=f'{E}/hosts')['prior'] == mvr['seq']
# Events are in order.
seqs = [tx.first(op='create', path=f'{E}/demo.conf')['seq'], r['seq'], mvr['seq'], u['seq']]
assert seqs == sorted(seqs)
assert tx.meta['status'] == 'finished' and tx.meta['exit_code'] == 0
assert tx.meta['supervisor']['no_new_privs'] is False
PY
