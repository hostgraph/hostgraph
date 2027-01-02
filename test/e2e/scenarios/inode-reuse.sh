# Inode numbers are reused: the identity of a session-created object
# includes its birth time (or generation), and an object leaves the set when
# its last name is removed. A file created and removed in the session, then
# re-created at the same path with the same inode number by a process
# outside the session, is not session-created: renaming it in the session
# saves its original and is synced, not group-committed.
source "$E2E/lib.sh"
setup inode-reuse
W=$S/w
mkdir -p "$W"
[ "$(findmnt -n -o FSTYPE -T "$W")" = ext4 ] || skip "inode reuse is forced only on ext4 here"
# The session signals "ready" by removing a file it created: creating one
# after the rm, or saving an original (an undo blob), would take the freed
# inode number itself.
script=": > $W/a; : > $W/waiting; stat -c %i $W/a > $W/ino; rm $W/a; rm $W/waiting
while [ ! -e $W/go ]; do sleep 0.1; done
mv $W/a $W/b"
mkdir -p "$S/junk"  # now: nothing may allocate an inode between rm and the loop
hg -- sh -c "$script" > "$S/session.out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -s "$W/ino" ] && [ ! -e "$W/waiting" ] && break; sleep 0.1; done
[ -s "$W/ino" ] && [ ! -e "$W/waiting" ] || die "session did not get ready"
target=$(cat "$W/ino")
# Outside the session: fill lower free inodes until `a` gets the target
# number (ext4 allocates the lowest free inode of the directory's group).
found=0
deadline=$((SECONDS + 90))
i=0
while [ $SECONDS -lt $deadline ] && [ $i -lt 50000 ]; do
    i=$((i + 1))
    : > "$W/a"
    ino=$(stat -c %i "$W/a")
    if [ "$ino" = "$target" ]; then found=1; break; fi
    if [ "$ino" -lt "$target" ]; then mv "$W/a" "$S/junk/$i"; else rm "$W/a"; sleep 0.2; fi
done
rm -rf "$S/junk"
if [ $found = 0 ]; then touch "$W/go"; wait $pid || true; die "could not get inode $target again ($i tries)"; fi
touch "$W/go"
wait $pid || die "session failed: $(cat "$S/session.out")"
[ -e "$W/b" ] || die "rename did not happen"
export W
pycheck <<'PY'
s = tx.meta["stats"]
# The session's own `a`: tracked, its removal group-committed.
assert s["created_tracked"] >= 1, s
assert s["deferred_unlink"] == 2, s  # a and waiting
# The foreign `a` with the reused inode number: another object at a path the
# session knows, so its original is saved now, and the event is synced for it.
assert s["synced_original"] == 1 and s["deferred_rename"] == 0, s
r = tx.one(op="rename", path=env("W") + "/a")
assert r.get("prior") is None and r["before"]["sha256"], r
PY
