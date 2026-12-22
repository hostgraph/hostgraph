# An object is the session's only if it was born between the supervisor's
# reply to its create and the moment that call is known to have returned
# (docs/events.md -> Object identity). Somebody outside puts their own file
# at a path the session created or tried to create:
#   a  the session creates a file and sleeps; somebody replaces it
#   b  the create fails (immutable directory); somebody creates the path
#      while the session sleeps
#   c  somebody's file, born before the create, is renamed over the new
#      file at once (a spinning loop: before the first look at 1 ms)
#   d  a create that blocks for 2 s (a frozen loop mount) while the session
#      makes 150 other files: it is the session's all the same
#   e  O_TMPFILE + linkat: the identity is the fd's, known before the call;
#      also with somebody's file renamed over the name at once
#   f  a filesystem without birth times (ext4 with 128-byte inodes): no
#      proof, `id` null, the file is left and named
#   g  tmpfs (no birth times on 5.15: its inode counter proves it): the
#      session's file, and somebody's renamed over it at once
# After the rollback somebody's files are all there with their content,
# and of the session's own only f's is left.
source "$E2E/lib.sh"
EXPECT_EXTERNAL=1 # somebody else at work beneath /etc is the subject
setup identity-proof
L=$S/loop; M=$E/m; O=$E/o; T=$E/t
CLEANUP_HOOK='fsfreeze -u "$M" 2>/dev/null; umount "$M" 2>/dev/null; umount "$O" "$T" 2>/dev/null; chattr -i "$E/b" 2>/dev/null; pkill -f "[s]pin.py $E" 2>/dev/null'
mkdir -p "$L" "$M" "$O" "$T" "$E"/{a,b,c,e} "$S/theirs"
truncate -s 32M "$L/d" "$L/f"
mke2fs -q -t ext4 -I 256 "$L/d"; mke2fs -q -t ext4 -I 128 "$L/f" 2> /dev/null
mount -o loop "$L/d" "$M"; mount -o loop "$L/f" "$O"
mount -t tmpfs -o size=4m hgt "$T"
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }

cat > "$S/create.py" <<'PY'
# create.py PATH SECONDS: create PATH, then make no other call but a sleep.
import os, sys, time
p, s = sys.argv[1], float(sys.argv[2])
try:
    fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    os.write(fd, b"session\n")
except OSError as e:
    os.write(2, b"create failed: %s\n" % e.strerror.encode())
time.sleep(s)
PY
cat > "$S/spin.py" <<'PY'
# spin.py DIR NAME: the file DIR/.old, made now, over DIR/NAME as it appears.
import os, sys, time
d, n = sys.argv[1:]
o, p = d + "/.old", d + "/" + n
with open(o, "w") as f: f.write("theirs\n")
print("ready", flush=True)
end = time.monotonic() + 60
while time.monotonic() < end:
    try: os.lstat(p)
    except FileNotFoundError: continue
    os.rename(o, p); break
else: sys.exit("nothing appeared")
PY
spin() { python3 "$S/spin.py" "$1" "$2" > "$S/spin.out" & SPIN=$!; until [ -s "$S/spin.out" ]; do sleep 0.05; done; sleep 0.1; }
theirs() { # LEG PATH: the rollback left somebody's file
    [ "$(cat "$2" 2> /dev/null)" = theirs ] || bad "$1: somebody's file is gone or changed ($(cat "$2" 2>&1))"
}
ident() { # LEG PATH WANT: the identity event of PATH: `other`: it does not name what is there now; `same`; `null`
    WANT=$3 P=$2 LEG=$1 pycheck <<'PY' || bad "$1: identity"
p, want = env('P'), env('WANT')
c = [e for e in tx.events if e['path'] == p and e['op'] in ('create', 'link')]
ids = [e for e in tx.events if e['op'] == 'identity' and e['of'] == c[0]['seq']]
print(env('LEG'), 'identity:', ids[0]['id'], ids[0].get('reason'))
assert len(ids) == 1, ids
st = os.lstat(p); here = ids[0]['id'] is not None and ids[0]['id']['ino'] == st.st_ino
assert {'other': ids[0]['id'] is not None and not here, 'same': here, 'null': ids[0]['id'] is None}[want], (want, st.st_ino)
PY
}
back() { rb -v --skip-conflicts "$(basename "$(txdir)")" > "$S/rb.$1" 2>&1 || true; sed "s/^/$1: /" "$S/rb.$1"; }

# a
hg -- python3 "$S/create.py" "$E/a/f" 3 & pid=$!
until [ -s "$E/a/f" ]; do sleep 0.05; done; sleep 1
echo theirs > "$E/a/t"; mv "$E/a/t" "$E/a/f"
wait $pid; ident a "$E/a/f" other; back a; theirs a "$E/a/f"

# b
chattr +i "$E/b"
hg -- python3 "$S/create.py" "$E/b/f" 3 2> "$S/b.err" & pid=$!
until grep -q "create failed" "$S/b.err" 2> /dev/null; do sleep 0.05; done; sleep 1
chattr -i "$E/b"; echo theirs > "$E/b/f"
wait $pid; ident b "$E/b/f" null; back b; theirs b "$E/b/f"

# c
spin "$E/c" f
hg -- python3 "$S/create.py" "$E/c/f" 1
wait $SPIN || bad "c: the spinner"; ident c "$E/c/f" null; back c; theirs c "$E/c/f"

# d
cat > "$S/d.sh" <<EOT
python3 $S/create.py $M/f 0 &
sleep 0.3
for i in \$(seq 150); do : > $E/a/n\$i; done
touch $S/thaw
wait
EOT
fsfreeze -f "$M"
(until [ -e "$S/thaw" ]; do sleep 0.1; done; sleep 1.5; fsfreeze -u "$M") & thaw=$!
hg -- sh "$S/d.sh"; wait $thaw
[ "$(cat "$M/f")" = session ] || die "d: the blocked create did not go through"
ident d "$M/f" same; back d
[ ! -e "$M/f" ] || bad "d: the session's file is left"
[ ! -e "$E/a/n1" ] || bad "d: n1 is left"

# e
hg -- "$H" tmpfile-link "$E/e" "$E/e/f" session empty
ident e "$E/e/f" same; back e
[ ! -e "$E/e/f" ] || bad "e: the session's file is left"
hg -- "$H" tmpfile-link "$E/e" "$E/e/p" session proc
back ep; [ ! -e "$E/e/p" ] || bad "e: the session's file (linked by /proc/self/fd) is left"
spin "$E/e" g
hg -- "$H" tmpfile-link "$E/e" "$E/e/g" session empty
wait $SPIN || bad "e: the spinner"; ident e "$E/e/g" other; back e2; theirs e "$E/e/g"

# f
hg -- python3 "$S/create.py" "$O/f" 0
ident f "$O/f" null; back f
[ "$(cat "$O/f")" = session ] || bad "f: removed without a proof"
grep -q "$O/f .*identity unknown.*birth" "$S/rb.f" || bad "f: the file left is not named with the reason"

# g
hg -- python3 "$S/create.py" "$T/f" 0
ident g "$T/f" same; back g
[ ! -e "$T/f" ] || bad "g: the session's file is left"
spin "$T" h
hg -- python3 "$S/create.py" "$T/h" 1
wait $SPIN || bad "g: the spinner"; ident g "$T/h" null; back g2; theirs g "$T/h"

[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "identity-proof: ok"
