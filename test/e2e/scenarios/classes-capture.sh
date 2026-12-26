# Path classes drive capture (phase 2 step 9): log, cache, runtime,
# shell-history and app-data paths are record-only. Their events keep
# `before` metadata and identity but no content is copied (no blob, no
# sha256, `record_only` names the class), their `final` has stat fields
# only, and rollback leaves them as they are. Whatever may hold a
# restorable object is still copied: a hard-linked file, both ends of a
# rename between classes, a file beneath a directory moved there from
# /etc, a record-only path's original over --max-copy-size is not
# `uncaptured`. A file created beneath that directory goes with it.
# Then: an /etc file changed and left in the cache tree keeps the hash in
# its `final`, so a change after the session with the same size and mtime
# is a conflict (binary and rollback.sh), and one made immutable in the
# session is unflagged.
source "$E2E/lib.sh"
setup classes-capture
L=/var/log/hg-e2e-cc
C=/var/cache/hg-e2e-cc
R=/run/hg-e2e-cc
A=/var/mail/hg-e2e-cc
U=/home/hg-e2e-cc
CLEANUP_HOOK="chattr -i $C/im 2>/dev/null; rm -rf $L $C $R $A $U"
rm -rf "$L" "$C" "$R" "$A" "$U"
mkdir -p "$L" "$C/empty" "$R" "$U" "$E/dir"
printf 'l0\n' > "$L/app.log"
head -c 5000 /dev/zero | tr '\0' x > "$L/big.log"
printf 'old\n' > "$L/old.log"
printf 'c0\n' > "$C/old.bin"
printf 'a\n' > "$C/a"
printf 'r0\n' > "$R/pid"
printf 'mail0\n' > "$A"
printf 'ls\n' > "$U/.bash_history"
printf 'linked\n' > "$E/linked"
ln "$E/linked" "$L/linked.log"
printf 'conf\n' > "$E/conf"
printf 'x0\n' > "$E/dir/x"
export H_LINKED=$(sha "$E/linked") H_CONF=$(sha "$E/conf") H_X=$(sha "$E/dir/x")
hg --max-copy-size 1000 -- bash -c "
printf l1 >> $L/app.log; printf y >> $L/big.log; rm $L/old.log; printf c1 > $C/old.bin; mv $C/a $C/b
rmdir $C/empty; printf r1 > $R/pid; printf mail1 >> $A; printf pwd >> $U/.bash_history
printf more >> $L/linked.log
mv $E/conf $C/conf
mv $E/dir $C/dir; printf y >> $C/dir/x; printf n > $C/dir/new"
TX=$(basename "$(txdir)")
export L C R A U TX
pycheck <<'PY'
L, C, R, A, U, E = (env(k) for k in ("L", "C", "R", "A", "U", "E"))
def ro(op, path, cls, **kw):
    e = tx.one(op=op, path=path, **kw)
    assert e.get("record_only") == cls, e
    b = e["before"]
    assert b is not None and "sha256" not in b and b["kind"] and "mode" in b and "mtime" in b, e
    assert e.get("id"), e
    return e
ro("write", f"{L}/app.log", "log")
ro("write", f"{L}/big.log", "log")             # over --max-copy-size: not uncaptured
tx.none(op="uncaptured", path=f"{L}/big.log")
ro("unlink", f"{L}/old.log", "log")
ro("truncate", f"{C}/old.bin", "cache")
r = ro("rename", f"{C}/a", "cache")
assert r["to"] == f"{C}/b"
ro("rmdir", f"{C}/empty", "cache")
ro("truncate", f"{R}/pid", "runtime")
ro("write", A, "app-data")
ro("write", f"{U}/.bash_history", "shell-history")
# A hard-linked log file: its other name is in /etc, so it is copied.
w = tx.one(op="write", path=f"{L}/linked.log")
assert "record_only" not in w and w["before"]["nlink"] == 2, w
tx.assert_saved(w["before"], env("H_LINKED"))
# Rename between classes: captured at its restorable end.
mv = tx.one(op="rename", path=f"{E}/conf")
assert "record_only" not in mv, mv
tx.assert_saved(mv["before"], env("H_CONF"))
# A file beneath a directory moved from /etc into the cache tree.
d = tx.one(op="rename", path=f"{E}/dir")
assert "record_only" not in d, d
x = tx.one(op="write", path=f"{C}/dir/x")
assert "record_only" not in x, x
tx.assert_saved(x["before"], env("H_X"))
# Exactly the three restorable originals have blobs.
blobs = {e["before"]["sha256"] for e in tx.events if (e.get("before") or {}).get("sha256")}
assert blobs == {env("H_LINKED"), env("H_CONF"), env("H_X")}, blobs
st = tx.meta["stats"]
assert st["captured_files"] == 3, st
assert st["record_only"] == 9, st  # app.log big.log old.log old.bin a empty pid mail history
# D8: those nine events are group-committed; the restorable ones synced.
assert st["deferred_record_only"] == 9 and st["synced_original"] == 4, st  # linked.log, conf, dir, dir/x
# final: record-only by the path at session end, stat fields only...
for p in (f"{L}/app.log", f"{C}/b", A, f"{U}/.bash_history"):
    f = tx.one(op="final", path=p)
    assert f.get("record_only") and "sha256" not in f["state"] and "xattrs_sha256" not in f["state"], f
    assert f["state"]["size"] >= 0 and "mtime" in f["state"] and f.get("id"), f
# ...except what capture copies there: moved from /etc, or with another
# name. Their final has the hash, so rollback compares content.
for p in (f"{C}/conf", f"{C}/dir/x", f"{C}/dir/new", f"{L}/linked.log"):
    f = tx.one(op="final", path=p)
    assert "record_only" not in f and f["state"].get("sha256") and "xattrs_sha256" in f["state"], f
assert st["final_record_only"] >= 4, st
PY

# show: the record-only paths are listed as before (hidden classes in
# the footer, shown with --all), with sizes instead of line counts, never
# "edited later", and not counted as saved originals.
"$HG_BIN" show --files --state-dir "$STATE" "$TX" > "$S/show" || die "show"
cat "$S/show"
grep -q "^changes  15 paths in 6 steps, 4 originals saved, 1 not saved" "$S/show" || die "show: header"
grep -q "1 runtime, 1 shell-history, 7 cache" "$S/show" || die "show: footer"
"$HG_BIN" show --state-dir "$STATE" "$TX" --json > "$S/show.json" || die "show --json"
python3 - "$S/show.json" <<'PY'
import json, os, sys
j = json.load(open(sys.argv[1]))
paths = {(p.get("to") or p["path"]): p for p in j["paths"]}
L, C, A = os.environ["L"], os.environ["C"], os.environ["A"]
for p, cls, old, new in ((A, "app-data", "6B", "11B"), (f"{L}/app.log", "log", "3B", "5B"), (f"{C}/old.bin", "cache", "3B", "2B")):
    d = paths[p]
    assert d["class"] == cls and not d["original_saved"] and not d["changed_since_session"], d
    assert d["detail"].startswith(f"changed, {old} ") and d["detail"].endswith(f" {new} (content not copied)"), d
x = paths[f"{C}/dir/x"]
assert x["original_saved"] and x["lines"] == {"added": 0, "removed": 0, "approximate": False} or x["lines"], x
PY

rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX" -v > "$S/rb" 2>&1 || rc=$?
cat "$S/rb"
[ $rc = 0 ] || die "rollback exit $rc"
[ "$(cat "$L/app.log")" = "$(printf 'l0\nl1')" ] || die "log restored"
[ ! -e "$L/old.log" ] || die "removed log recreated"
[ "$(cat "$C/old.bin")" = c1 ] || die "cache restored"
[ -e "$C/b" ] && [ ! -e "$C/a" ] || die "cache rename undone"
[ ! -e "$C/empty" ] || die "cache dir recreated"
[ "$(cat "$R/pid")" = r1 ] || die "runtime restored"
[ "$(cat "$A")" = "$(printf 'mail0\nmail1')" ] || die "app-data restored"
[ "$(cat "$U/.bash_history")" = "$(printf 'ls\npwd')" ] || die "history restored"
# Known gap: the inode's /etc name is not in the log, so it is not
# restored either (docs/notes.md -> Known gaps, hard links).
[ "$(cat "$L/linked.log")" = "$(printf 'linked\nmore')" ] || die "the hard-linked log name was restored"
[ "$(cat "$E/conf")" = conf ] && [ ! -e "$C/conf" ] || die "/etc file not moved back"
[ "$(cat "$E/dir/x")" = x0 ] && [ ! -e "$C/dir" ] || die "/etc dir not moved back with its file restored"
[ ! -e "$E/dir/new" ] || die "a file created in the moved /etc dir was left in /etc"

# An /etc file changed and left in the cache tree: its final has the
# hash, so a change after the session is found when the restore step checks
# it, also with the same size and mtime put back (touch -r). (A file the
# session only moved is moved back by identity, post-session edits and
# all, as for any moved file: tested below.)
printf 'conf\n' > "$E/conf"
hg -- bash -c "printf y >> $E/conf; mv $E/conf $C/conf"
TX2=$(basename "$(txdir)")
touch -r "$C/conf" "$S/conf.ref"
printf 'CONF\ny' > "$C/conf"
touch -r "$S/conf.ref" "$C/conf"
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX2" > "$S/rb2" 2>&1 || rc=$?
cat "$S/rb2"
[ $rc = 3 ] || die "rollback of a changed record-only end path: exit $rc, want 3 (conflict)"
rc=0; env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin sh "$STATE/tx/$TX2/rollback.sh" > "$S/sh2" 2>&1 || rc=$?
cat "$S/sh2"
[ $rc = 3 ] || die "rollback.sh of a changed record-only end path: exit $rc, want 3 (conflict)"
[ "$(cat "$C/conf")" = "$(printf 'CONF\ny')" ] && [ ! -e "$E/conf" ] || die "conflict changed something"
rm -f "$C/conf"

# Immutable at session end beneath a record-only name: the flag comes from
# the session's setattr (final has no flags); cleared, moved back, original
# flags (none) kept.
printf 'im\n' > "$E/im"
hg -- bash -c "mv $E/im $C/im; chattr +i $C/im"
TX3=$(basename "$(txdir)")
lsattr "$C/im" | grep -q '^----i' || die "chattr +i in the session did not stick"
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$TX3" -v > "$S/rb3" 2>&1 || rc=$?
cat "$S/rb3"
[ $rc = 0 ] || die "rollback of an immutable moved file: exit $rc"
[ "$(cat "$E/im")" = im ] && [ ! -e "$C/im" ] || die "immutable file not moved back"
lsattr "$E/im" | grep -q '^----i' && die "immutable flag left on the moved-back file"
echo "classes-capture ok"
