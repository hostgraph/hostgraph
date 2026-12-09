# O_TMPFILE + linkat, both ways: linkat(fd, "", AT_EMPTY_PATH) and the glibc
# way, linkat("/proc/self/fd/N", AT_SYMLINK_FOLLOW). /proc/self must resolve
# to the tracee, not the supervisor.
source "$E2E/lib.sh"
setup tmpfile-linkat
hg -- sh -c "$H tmpfile-link $E $E/t-empty content empty && $H tmpfile-link $E $E/t-proc content proc"
[ "$(cat "$E/t-empty")" = content ] && [ "$(cat "$E/t-proc")" = content ] || die "files not linked"
pycheck <<'PY'
E = env('E')
for name in ('t-empty', 't-proc'):
    l = tx.one(op='link', path=f'{E}/{name}')
    assert l['before'] is None
    assert l['target'].startswith(E + '/') and l['target'].endswith('(deleted)'), l['target']
# The O_TMPFILE open itself is not an event (anonymous until linked).
assert not [e for e in tx.events if e['op'] in ('create', 'write') and e['path'] == E]
PY
