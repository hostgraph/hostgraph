# Landlock spike: the state dir is unwritable for the session even for root,
# enforced by the kernel (tested without the supervisor via the helper, then
# through `trace --landlock`). Also demonstrates the documented cost: nothing
# can be created directly in an ancestor of the protected dir.
source "$E2E/lib.sh"
setup landlock
abi=$("$HG_BIN" probe --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["landlock_abi"])')
[ "$abi" -ge 2 ] || skip "Landlock ABI $abi: $("$HG_BIN" probe --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["landlock_state_dir_protection"])')"
P=$S/protected
mkdir -p "$P" "$E/work"
printf 'keep\n' > "$P/f"
printf 'a\n' > "$E/work/a"
# 1. Kernel enforcement alone (no supervisor).
"$H" landlock-run "$P" /bin/sh -c "
  rm -f $P/f 2>/dev/null && echo 'rm in protected succeeded'
  echo x > $P/f 2>/dev/null && echo 'write in protected succeeded'
  echo x > $P/new 2>/dev/null && echo 'create in protected succeeded'
  echo ok > $E/work/b || echo 'write elsewhere FAILED'
  mv $E/work/a /etc/hostgraph-test/landlock/a-moved || echo 'cross-dir rename FAILED'
  mkdir $S/newdir 2>/dev/null && echo 'mkdir in ancestor succeeded (unexpected)'
  true" > "$S/out" 2>&1
cat "$S/out"
! grep -q -E 'succeeded|FAILED' "$S/out" || die "unexpected Landlock behaviour"
[ "$(cat "$P/f")" = keep ] || die "protected file changed"
# 2. Through the supervisor.
hg --landlock -- sh -c "echo through-trace > $E/work/c" > "$S/out2" 2>&1 || { cat "$S/out2"; die "trace --landlock failed"; }
pycheck <<'PY'
ll = tx.meta['supervisor']['landlock']
assert ll['enabled'] is True and ll['rules'] > 0, ll
print('landlock rules', ll['rules'], 'build_us', ll['build_us'])
tx.one(op='create', path=env('E') + '/work/c')
PY
