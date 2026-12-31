# The 2a Goal session (full rollback, no --to): sed -i, a directory moved
# aside and a new one made, an ACL, chattr +i, rm. After `rollback` the tree
# is as before the session (content, type, mode, owner, link targets,
# xattrs, flags, mtimes); --dry-run changes nothing; a second rollback says
# there is nothing to do; the rollback transaction is a valid log.
source "$E2E/lib.sh"
setup rb-goal
D=$E/demo
mkdir -p "$D/conf.d"
printf 'listen 80\n' > "$D/site.conf"
printf 'a\n' > "$D/conf.d/a.conf"
printf 'b\n' > "$D/conf.d/b.conf"
printf 'secret\n' > "$D/key.pem"
chmod 600 "$D/key.pem"
printf 'legacy\n' > "$D/legacy.conf"
ln -s site.conf "$D/current"
"$H" setxattr-hex "$D/site.conf" user.hgtest 6869
touch -h -d '2021-03-04 05:06:07.123456789' "$D"/* "$D"/conf.d/*
# ACL: user::rw- user:1000:r-- group::--- mask::r-- other::---
ACL=02000000
ACL=${ACL}01000600ffffffff02000400e803000004000000ffffffff
ACL=${ACL}10000400ffffffff20000000ffffffff

fp() { python3 "$E2E/hgcheck.py" treefp "$D"; }
fp > "$S/before.fp"

hg -- bash -c "cd $D
sed -i s/80/8080/ site.conf
mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
$H setxattr-hex key.pem system.posix_acl_access $ACL
chattr +i site.conf
rm legacy.conf"
TX=$(basename "$(txdir)")
export TX
fp > "$S/session.fp"
cmp -s "$S/before.fp" "$S/session.fp" && die "the session changed nothing"
rb() { "$HG_BIN" rollback --state-dir "$STATE" "$@"; }

echo "--- rollback --dry-run"
rc=0; rb "$TX" --dry-run > "$S/dry.out" || rc=$?
cat "$S/dry.out"
[ $rc = 0 ] || die "dry run exit $rc"
fp | cmp -s - "$S/session.fp" || die "--dry-run changed the tree"
[ "$(ls "$STATE/tx" | wc -l)" = 1 ] || die "--dry-run created a transaction"
grep -q 'dry run: 8 to do, 0 already done, 0 conflicts; nothing changed' "$S/dry.out" || die "dry run summary"
grep -q "^rollback plan for ${TX##*-} (trace, root, started .*): 8 actions" "$S/dry.out" || die "dry run header"
# The session's site.conf is immutable: clearing it is a step of its own.
grep -q "^  clear +i  $D/site.conf  (so it can be changed)" "$S/dry.out" || die "no clear +i step"
# demo/'s entries changed: its times are a step of their own, last.
grep -q "^  times     $D  (changed in step 1)" "$S/dry.out" || die "no times step for $D"

echo "--- rollback"
rc=0; rb "$TX" > "$S/rb.out" || rc=$?
cat "$S/rb.out"
[ $rc = 0 ] || die "rollback exit $rc"
fp > "$S/after.fp"
diff "$S/before.fp" "$S/after.fp" || die "tree differs from before the session"
# (13: every name in the log is looked at, also one that no step names.)
grep -q "^rolled back ${TX##*-}: 8 steps done, 0 already done, 0 skipped, 0 failed; 13 paths verified" "$S/rb.out" || die "summary line"
# Default output: header, problems (none), summary; no step lines.
grep -q "^rolling back ${TX##*-} (" "$S/rb.out" || die "header"
grep -Eq '^  (recreate|remove|move back|replace|clear|restore|set|times) ' "$S/rb.out" && die "default output lists steps"

"$HG_BIN" list --state-dir "$STATE"
"$HG_BIN" list --state-dir "$STATE" --json | python3 -c '
import json, os, sys
rows = {r["txid"]: r for r in json.load(sys.stdin)}
tx = os.environ["TX"]
assert rows[tx]["status"] == "rolled back", rows[tx]
rb = [r for r in rows.values() if r["kind"] == "rollback"]
assert len(rb) == 1 and rb[0]["command"] == "rollback " + tx.rsplit("-", 1)[1], rb
' || die "list does not show the rollback"
"$HG_BIN" show --state-dir "$STATE" "$TX" | grep -q "^rolled back by " || die "show does not name the rollback"

echo "--- second rollback"
rc=0; rb "$TX" > "$S/rb2.out" || rc=$?
cat "$S/rb2.out"
[ $rc = 0 ] || die "second rollback exit $rc"
grep -q 'nothing to do: every step is already done' "$S/rb2.out" || die "second rollback did something"
rb "$TX" -v --dry-run | grep -c '\[already done\]' | grep -qx 8 || die "-v does not list every step as done"
[ "$(ls "$STATE/tx" | wc -l)" = 2 ] || die "expected the session and one rollback transaction"
fp | cmp -s - "$S/before.fp" || die "second rollback changed the tree"

export TX D
pycheck <<'PY'
# The newest transaction is the rollback.
m = tx.meta
assert m['kind'] == 'rollback' and m['rolls_back'] == env('TX'), m
assert m['status'] == 'finished' and m['exit_code'] == 0, m
s = m['summary']
assert s['ran'] == 8 and s['skipped'] == 0 and s['failed'] == 0 and s['mismatches'] == 0, s
done = tx.find(op='rb_done')
assert sorted(e['rb_step'] for e in done) == list(range(8)), done
# Every mutation is logged before its rb_done, with the plan step it serves.
for e in tx.events:
    if e['op'] in ('rename', 'unlink', 'rmdir', 'setattr', 'write', 'create', 'mkdir'):
        assert 'rb_step' in e and 'rb_of' in e, e
        d = [x for x in done if x['rb_step'] == e['rb_step']][0]
        assert e['seq'] < d['seq'], (e, d)
# The immutable flag of the session's site.conf is cleared by a step of
# its own (setattr, logged first), then the original replaces the file,
# whose content is saved.
D = env('D')
u = tx.one(op='setattr', path=f'{D}/site.conf')
assert u['flags_before'] & 0x10 and not u['flags_new'] & 0x10, u
r = tx.one(op='rename', to=f'{D}/site.conf')
assert u['seq'] < r['seq'] and u['rb_step'] < r['rb_step'], (u, r)
tb = r['to_before']
assert tb is not None and not tb.get('flags', 0) & 0x10, r
tx.check_blob(tb['sha256'])
# The rollback's own created objects have identities with rb_obj.
for e in tx.find(op='identity'):
    assert e['id'] is not None and 'rb_obj' in e, e
PY
