# setxattrat / removexattrat (6.13+). Skipped on older kernels.
source "$E2E/lib.sh"
setup xattrat
printf 'x\n' > "$E/f"
hg -- "$H" setxattrat "$E/f" user.a 1 || { rc=$?; [ $rc = 77 ] && skip "setxattrat not in this kernel"; exit $rc; }
hg -- "$H" removexattrat "$E/f" user.a
pycheck <<'PY'
p = env('E') + '/f'
r = tx.one(op='setxattr', path=p, sys='removexattrat')
assert r['xattr_remove'] is True and r['xattr_before'] == 'MQ=='
PY
python3 - "$(ls -d $STATE/tx/* | head -n 1)" "$E/f" <<'PY'
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1] + '/events.jsonl')]
s = [e for e in evs if e.get('sys') == 'setxattrat']
assert s and s[0]['path'] == sys.argv[2] and s[0]['before']['sha256'], s
print('setxattrat ok')
PY
