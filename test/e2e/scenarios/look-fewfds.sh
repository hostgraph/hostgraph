# "Could not look" is not "is not there" (docs/events.md -> When the
# supervisor cannot look): the supervisor has 0, 1, 2, ... free file
# descriptors while the session changes files. With none, the first thing it
# cannot read is /proc/TID/status. Every call either fails with EIO and
# changes nothing, or is recorded so that the rollback puts it back;
# linkat(fd, "", AT_EMPTY_PATH) included. A checkpoint that cannot look at a
# file held open for writing says so.
source "$E2E/lib.sh"
setup look-fewfds
KS="0 1 2 3 4 5 6 7 8 9"
for k in $KS; do
    mkdir -p "$E/$k/d"
    for x in w t r1 r2 u c x l; do echo "original $k $x" > "$E/$k/$x"; done
done
echo held > "$E/held"
treefp "$E" > "$S/before"
mkfifo "$S/go" "$S/said"
cat > "$S/prog.py" <<'PY'
import ctypes, os, subprocess, sys
E, HG, go, said = sys.argv[1:]
libc = ctypes.CDLL(None, use_errno=True)
def link_empty(d):
    fd = os.open(d, os.O_TMPFILE | os.O_WRONLY, 0o644)
    try:
        os.write(fd, b'linked\n')
        if libc.linkat(fd, b'', -100, (d + '/tmpfile').encode(), 0x1000) != 0:
            raise OSError(ctypes.get_errno(), 'linkat')
    finally:
        os.close(fd)
def write(p, fl):
    fd = os.open(p, os.O_WRONLY | fl); os.write(fd, b'new\n'); os.close(fd)
ops = [
    ('write', lambda d: write(d + '/w', os.O_TRUNC)),
    ('truncate', lambda d: os.truncate(d + '/t', 3)),
    ('rename', lambda d: os.rename(d + '/r1', d + '/r2')),
    ('unlink', lambda d: os.unlink(d + '/u')),
    ('chmod', lambda d: os.chmod(d + '/c', 0o600)),
    ('setxattr', lambda d: os.setxattr(d + '/x', 'user.hgt', b'v')),
    ('link', lambda d: os.link(d + '/l', d + '/l2')),
    ('symlink', lambda d: os.symlink('l', d + '/sym')),
    ('create', lambda d: write(d + '/new', os.O_CREAT | os.O_EXCL)),
    ('mkdir', lambda d: os.mkdir(d + '/dir')),
    ('rmdir', lambda d: os.rmdir(d + '/d')),
    ('linkat-empty', link_empty),
]
held = open(E + '/held', 'r+')
r, w = open(go), open(said, 'w')
print('ready', file=w, flush=True)
for line in r:
    k = line.strip()
    for name, f in ops:
        try: f(f'{E}/{k}'); res = 'ok'
        except OSError as e: res = str(e.errno)
        print('OP', k, name, res, flush=True)
    try: res = subprocess.run([HG, 'checkpoint', 'cp' + k], capture_output=True, timeout=3).returncode
    except OSError as e: res = f'errno={e.errno}'
    # The supervisor cannot accept the connection: the client waits.
    except subprocess.TimeoutExpired: res = 'waits'
    print('CP', k, res, flush=True)
    print('done', file=w, flush=True)
PY
"$HG_BIN" trace --state-dir "$STATE" -- python3 "$S/prog.py" "$E" "$HG_BIN" "$S/go" "$S/said" > "$S/out" 2> "$S/err" &
SUP=$!
CLEANUP_HOOK="kill $SUP 2>/dev/null"
exec 8> "$S/go" 9< "$S/said"
read -r x <&9
for k in $KS; do
    # The soft limit that leaves exactly K free descriptors.
    n=$(python3 -c 'import os,sys
used={int(x) for x in os.listdir(f"/proc/{sys.argv[1]}/fd")}
print([i for i in range(4096) if i not in used][int(sys.argv[2])])' $SUP $k)
    prlimit --pid $SUP --nofile=$n:4096
    echo $k >&8
    read -r x <&9 || { cat "$S/out" "$S/err"; die "the session's program ended at k=$k"; }
done
prlimit --pid $SUP --nofile=1024:4096
exec 8>&- 9<&-
rc=0; wait $SUP || rc=$?
cat "$S/out" "$S/err"
[ $rc = 0 ] || die "the session ended with $rc"
export OUT=$S/out
pycheck <<'PY'
E = env('E')
res = [l.split() for l in open(env('OUT'))]
ops = {(k, n): r for t, k, n, r in (x for x in res if x[0] == 'OP')}
assert ops and set(ops.values()) <= {'ok', '5'}, ops
assert all(r == '5' for (k, _), r in ops.items() if k == '0'), 'a call went on although nothing could be looked at'
assert all(r == 'ok' for (k, _), r in ops.items() if k == '9'), 'not every call works with 9 free descriptors'
# What went on is recorded with its original; nothing is "uncaptured".
unc = [e for e in tx.events if e['op'] == 'uncaptured' and (e.get('path') or '').startswith(E + '/')]
assert not unc, unc
den = [e for e in tx.events if e['op'] == 'denied']
assert den and all('errno 24' in e['reason'] for e in den), den
first = {'write': ('truncate', 'w'), 'truncate': ('truncate', 't'), 'rename': ('rename', 'r1'), 'unlink': ('unlink', 'u'),
         'chmod': ('chmod', 'c'), 'setxattr': ('setxattr', 'x'), 'link': ('link', 'l2'), 'symlink': ('symlink', 'sym'),
         'create': ('create', 'new'), 'mkdir': ('mkdir', 'dir'), 'rmdir': ('rmdir', 'd'), 'linkat-empty': ('link', 'tmpfile')}
for (k, n), r in ops.items():
    op, name = first[n]
    ev = [e for e in tx.events if e['op'] == op and e.get('path') == f'{E}/{k}/{name}']
    assert bool(ev) == (r == 'ok'), (k, n, r, ev)
# A checkpoint that was made has (after its event) the held file's state,
# or says it has not.
made = [x[1] for x in res if x[0] == 'CP' and x[2] == '0']
assert '9' in made, res
cps = [i for i, e in enumerate(tx.events) if e['op'] == 'checkpoint']
for i, j in zip(cps, cps[1:] + [len(tx.events)]):
    assert [e for e in tx.events[i:j] if e['op'] == 'held' and e['path'] == E + '/held' or e['op'] == 'uncaptured' and e.get('for') == 'held'], ('nothing about the held file', tx.events[i])
# A file its rescan cannot open is not "removed outside the session".
ext = [e for e in tx.events if e['op'] == 'external']
assert not ext, (len(ext), ext[0])
PY
[ "$(grep -c 'could not look at what a call changes (errno 24' "$S/err")" = 1 ] || die "stderr does not name errno 24 exactly once"
rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || { cat "$S/rb.out"; die "the rollback failed"; }
treefp "$E" > "$S/after"
diff "$S/before" "$S/after" || { cat "$S/rb.out"; die "not as before the session"; }
