# The session root exits while a background process is still running: the
# supervisor keeps supervising (its writes are captured), prints the
# leftover pids, and exits with the root's status when the cgroup empties.
source "$E2E/lib.sh"
setup leftover
start=$(date +%s)
hg -- sh -c "(sleep 3; echo late > $E/late) & echo root-exits; exit 7" 2> "$S/err" && rc=0 || rc=$?
elapsed=$(( $(date +%s) - start ))
cat "$S/err"
[ "$rc" = 7 ] || die "exit code $rc, expected the root's 7"
[ "$elapsed" -ge 3 ] || die "supervisor exited after ${elapsed}s, before the leftover process"
grep -q 'leftover process' "$S/err" || die "no leftover message"
[ "$(cat "$E/late")" = late ] || die "leftover did not write"
pycheck <<'PY'
c = tx.one(op='create', path=env('E') + '/late')
# Either the subshell was seen while the root was alive (full ancestry), or
# it was reparented first and its ancestry is unknown ('?', anchored at the
# root). Which one happens is a race; both are correct.
assert c['chain'] in (['sh', 'sh'], ['sh', '?', 'sh']), c['chain']
assert tx.meta['leftover_pids'], tx.meta
assert tx.meta['exit_code'] == 7
PY

# L, the `left` event: one, when the command ended, with the processes
# left and what they hold open or mapped shared for writing, and nothing
# they hold open for reading only.
for f in w m r; do echo "$f" > "$E/$f"; done
echo 0123456789 > "$E/m"
hg -- sh -c "python3 -c 'import mmap, time
w = open(\"$E/w\", \"a\"); r = open(\"$E/r\")
f = open(\"$E/m\", \"r+b\"); m = mmap.mmap(f.fileno(), 0); f.close()
open(\"$E/ready\", \"w\").close(); time.sleep(2.5)' & while [ ! -e $E/ready ]; do sleep 0.05; done" 2> "$S/err2"
pycheck <<'PY'
l = tx.one(op='left')
dev = lambda f: "%d:%d %d" % (os.major(os.stat(f).st_dev), os.minor(os.stat(f).st_dev), os.stat(f).st_ino)
E = env('E')
assert dev(E + '/w') in l['held'] and dev(E + '/m') in l['held'], l
assert dev(E + '/r') not in l['held'], l
assert any(p['comm'].startswith('python3') for p in l['procs']), l
assert sorted(p['pid'] for p in l['procs']) == sorted(tx.meta['leftover_pids']), (l, tx.meta['leftover_pids'])
assert 0 < l['rt_ns'] and 0 < l['bt_ns'] and l['boot'] == open('/proc/sys/kernel/random/boot_id').read().strip(), l
assert not l.get('unstable'), l
last = [e for e in tx.events if e['op'] not in ('final', 'identity')][-1]
assert last['seq'] >= l['seq']
PY
echo "leftovers: recorded, supervised, their writes captured"
