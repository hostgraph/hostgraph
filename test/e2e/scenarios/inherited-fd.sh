# A writable regular file inherited from the caller is recorded as uncaptured
# at session start: writes through it are never seen.
source "$E2E/lib.sh"
setup inherited-fd
printf 'log\n' > "$S/out.log"
hg -- sh -c 'echo through-inherited-fd' >> "$S/out.log"
pycheck <<'PY'
u = [e for e in tx.find(op='uncaptured') if 'inherited writable fd 1' in e['reason']]
assert u and u[0]['path'] == env('S') + '/out.log' and u[0]['seq'] == 0, u
PY
