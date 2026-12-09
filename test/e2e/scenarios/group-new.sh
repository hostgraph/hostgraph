# Invariant 1, group policy: an unlink/rename/rmdir/setxattr event is synced
# before its syscall continues unless every object it touches was created in
# the session; then it is group-committed (meta.json stats `deferred_*`).
# One traced session per case, so each case's counters stand alone:
# write to an original; unlink of an original and of a new file; rename
# new -> absent, new -> original, original -> absent, an original moved
# again; a new directory holding an original, renamed (also two levels
# down), and one holding only new files; rmdir of an original and of a new
# directory; setxattr on an original and on a new file; a hard link to an
# original, then unlinked, and links of a new file.
source "$E2E/lib.sh"
setup group-new
W=$S/w
mkdir -p "$W"
for f in o1 o2 o3 o4 o6 o9 o10 o11 o12; do echo "orig $f" > "$W/$f"; done
mkdir "$W/od"
xattr=1
python3 -c 'import os,sys; os.setxattr(sys.argv[1], "user.hgtest", b"1"); os.removexattr(sys.argv[1], "user.hgtest")' "$W/o11" 2> /dev/null || xattr=0
: > "$S/cases"
case_() {  # case_ NAME 'shell commands run in $W'
    hg -- sh -c "cd $W && $2" > "$S/$1.out" 2>&1 || { cat "$S/$1.out"; die "case $1 failed"; }
    echo "$1 $(txdir)" >> "$S/cases"
}
setx='python3 -c "import os,sys; os.setxattr(sys.argv[1], \"user.hgtest\", b\"1\")"'
case_ write_original 'echo x >> o1'
case_ unlink_original 'rm o2'
case_ unlink_new ': > n; rm n'
case_ rename_new_absent ': > n1; mv n1 n2'
case_ rename_new_original ': > n3; mv n3 o3'
case_ rename_original_absent 'mv o4 o5'
case_ rename_original_twice 'mv o6 o7; mv o7 o8'
case_ newdir_holds_original 'mkdir d; mv o9 d/; mv d dd'
case_ newdir_holds_original_deep 'mkdir -p a/b; mv o10 a/b/; mv a aa'
case_ newdir_only_new 'mkdir e; : > e/f; mv e ee'
case_ rmdir_original 'rmdir od'
case_ rmdir_new 'mkdir nd; rmdir nd'
if [ $xattr = 1 ]; then
    case_ setxattr_original "$setx o11"
    case_ setxattr_new ": > n5; $setx n5"
fi
case_ link_original_unlink 'ln o12 l; rm l'
case_ link_new_unlink ': > n6; ln n6 l2; rm l2; rm n6'
W=$W xattr=$xattr python3 - "$S/cases" <<'PY'
import json, os, sys
W = os.environ["W"]
cases = dict(l.split() for l in open(sys.argv[1]))
keys = ["synced_original", "synced_unlink", "synced_rename", "synced_rmdir", "synced_setxattr",
        "deferred_unlink", "deferred_rename", "deferred_rmdir", "deferred_setxattr"]
# Expected counters (missing keys: 0). Originals are synced as `original`
# (the event carries `before`/`to_before`), whatever the op.
want = {
    "write_original": {"synced_original": 1},
    "unlink_original": {"synced_original": 1},
    "unlink_new": {"deferred_unlink": 1},
    "rename_new_absent": {"deferred_rename": 1},
    "rename_new_original": {"synced_original": 1},
    "rename_original_absent": {"synced_original": 1},
    "rename_original_twice": {"synced_original": 1, "synced_rename": 1},
    "newdir_holds_original": {"synced_original": 1, "synced_rename": 1},
    "newdir_holds_original_deep": {"synced_original": 1, "synced_rename": 1},
    "newdir_only_new": {"deferred_rename": 1},
    "rmdir_original": {"synced_original": 1},
    "rmdir_new": {"deferred_rmdir": 1},
    "setxattr_original": {"synced_original": 1},
    "setxattr_new": {"deferred_setxattr": 1},
    "link_original_unlink": {"synced_unlink": 1},
    "link_new_unlink": {"deferred_unlink": 2},
}
bad = []
for name, tx in cases.items():
    s = json.load(open(tx + "/meta.json"))["stats"]
    got = {k: s[k] for k in keys}
    exp = {k: want[name].get(k, 0) for k in keys}
    if got != exp:
        bad.append((name, {k: (got[k], exp[k]) for k in keys if got[k] != exp[k]}))
    ev = [json.loads(l) for l in open(tx + "/events.jsonl")]
    assert any(e["op"] in ("unlink", "rename", "rmdir", "setxattr", "write") for e in ev), (name, ev)
assert not bad, bad
n = len(cases)
assert n == (16 if os.environ["xattr"] == "1" else 14), cases.keys()
# The first case's session-created objects: tracked by identity.
s = json.load(open(cases["unlink_new"] + "/meta.json"))["stats"]
assert s["created_tracked"] >= 1 and s["created_untracked"] == 0, s
print("ok", n, "cases")
PY
[ $xattr = 1 ] || echo "note: user xattrs not supported here, setxattr cases skipped"
