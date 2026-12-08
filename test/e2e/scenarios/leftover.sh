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
