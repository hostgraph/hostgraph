# What the supervisor is not allowed to look at, though the program is: a
# normal user's FUSE mount (without allow_other root gets EACCES). The calls
# go on, each recorded as `uncaptured` with its path (docs/events.md -> When
# the supervisor cannot look); the rollback names them.
source "$E2E/lib.sh"
setup look-fuse
[ -e /dev/fuse ] || skip "no /dev/fuse"
M=$S/mnt; mkdir "$M"; chown nobody "$M"; chmod 755 "$S"
# /root is closed to that user.
cp "$E2E/fusefs.py" "$S/"; chmod 644 "$S/fusefs.py"
AS="setpriv --reuid=65534 --regid=65534 --clear-groups"
# `mountpoint` looks at the directory: root may not.
on_mount() { grep -qF " $M " /proc/self/mountinfo; }
CLEANUP_HOOK='while on_mount; do umount -l "$M" || break; done; [ -z "${FS:-}" ] || kill $FS 2>/dev/null'
how=fusermount3
if command -v fusermount3 > /dev/null; then
    $AS python3 "$S/fusefs.py" "$M" 2> "$S/fuse.err" & FS=$!
    for i in $(seq 50); do on_mount && break; kill -0 $FS 2>/dev/null || break; sleep 0.1; done
fi
if ! on_mount; then
    # No fusermount3 here, or it may not mount there (AppArmor): the same
    # mount, made for that user.
    how="mount(2) for uid 65534"
    python3 - "$M" "$S/fusefs.py" <<'PY' 2>> "$S/fuse.err" &
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
fd = os.open('/dev/fuse', os.O_RDWR)
o = f'fd={fd},rootmode=40000,user_id=65534,group_id=65534'.encode()
if libc.mount(b'hgt', sys.argv[1].encode(), b'fuse', 6, o) != 0: sys.exit(os.strerror(ctypes.get_errno()))
os.set_inheritable(fd, True)
os.setgroups([]); os.setgid(65534); os.setuid(65534)
os.execvp('python3', ['python3', sys.argv[2], '--fd', str(fd)])
PY
    FS=$!
    for i in $(seq 50); do on_mount && break; sleep 0.1; done
fi
on_mount || { cat "$S/fuse.err"; die "no FUSE mount"; }
echo "mounted by $how"
ls "$M" > /dev/null 2>&1 && die "root may look into the mount: nothing is tested"
[ "$($AS cat "$M/a")" = "original a" ] || die "the user cannot read their own mount"
rc=0
hg -- $AS sh -ec "echo new > $M/a; echo new > $M/made; rm $M/b; cd $M; chmod 600 c; ./run" > "$S/out" 2> "$S/err" || rc=$?
cat "$S/out" "$S/err"
[ $rc = 0 ] && grep -qx ran "$S/out" || die "the user's work on the mount failed (exit $rc)"
[ "$($AS cat "$M/a")" = new ] && [ "$($AS cat "$M/made")" = new ] || die "the writes are not there"
export M
pycheck <<'PY'
M = env('M')
for name, op in (('a', 'write'), ('made', 'write'), ('b', 'unlink'), ('c', 'chmod')):
    e = tx.one(op='uncaptured', path=f'{M}/{name}')
    assert e['for'] == op and 'not allowed to look' in e['reason'] and 'errno 13' in e['reason'], e
assert [e for e in tx.events if e['op'] == 'exec' and e.get('path') == M + '/./run' or e['op'] == 'exec' and e.get('path') is None and e.get('argv_truncated')], 'the exec on the mount'
assert not [e for e in tx.events if e['op'] == 'denied']
PY
"$HG_BIN" show --files --state-dir "$STATE" "$(basename "$(txdir)")" > "$S/show" || die "show"
grep -q "mnt/a" "$S/show" || { cat "$S/show"; die "show does not name the file"; }
rc=0; rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"
echo "rollback exit $rc"
grep -q "not allowed to look there.*($M/a)" "$S/rb.out" || die "the rollback does not name what it cannot put back"
[ "$($AS cat "$M/a")" = new ] || die "the rollback changed the mount"
