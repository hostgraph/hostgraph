# Default fsync policy `group`: events that record an existing original are
# synced before their syscall continues; new files, changes to
# already-captured paths and the removal of a file created in the session
# are group-committed (one fdatasync for many events; the cases of the rule
# are in group-new). `--fsync all` syncs every mutating event. Durability across
# power loss cannot be tested here; this checks the policy's bookkeeping.
source "$E2E/lib.sh"
setup group-commit
printf 'orig\n' > "$E/existing"
export H0=$(sha "$E/existing")
# The pause lets the 50 ms group-commit timer fire while the session is idle;
# without it the next synced event would flush the creates.
script='for i in $(seq 200); do : > '"$E"'/new$i; done; sleep 0.2
echo one > '"$E"'/existing; echo two >> '"$E"'/existing; rm '"$E"'/new1'
hg -- sh -c "$script"
pycheck <<'PY'
m = tx.meta
assert m['supervisor']['fsync_policy'] == 'group' and m['supervisor']['fsync_interval_ms'] == 50, m['supervisor']
s = m['stats']
creates = tx.find(op='create')
assert len(creates) == 200, len(creates)
e, b = tx.original(env('E') + '/existing')
tx.assert_saved(b, env('H0'))
tx.one(op='unlink', path=env('E') + '/new1')
assert s['group_commits'] >= 1, s
# 200 creates, 1 prior write, the unlink of a new file and the execs are not
# synced one by one: far fewer fsyncs than events. Synced: the first touch
# of `existing` (blob, blob dir, event).
assert s['fsyncs'] < 60, s
assert s['deferred_unlink'] == 1 and s['synced_unlink'] == 0, s
assert s['synced_original'] == 1, s
assert s['group_commit_errors'] == 0, s
PY
rm -f "$E"/new*
printf 'orig\n' > "$E/existing"
hg --fsync all -- sh -c "$script"
pycheck <<'PY'
s = tx.meta['stats']
assert tx.meta['supervisor']['fsync_policy'] == 'all'
assert s['group_commits'] <= 2, s  # only flushes of exec events
assert s['fsyncs'] >= 203, s       # every create, write and unlink
PY
