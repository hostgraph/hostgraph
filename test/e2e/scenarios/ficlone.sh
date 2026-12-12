# Reflink ioctls need no capture of their own (docs/events.md -> ioctl):
# FICLONE and FICLONERANGE fail with EBADF unless the destination fd is
# open for writing and not O_APPEND, so the open that precedes them is
# captured like any write; FIDEDUPERANGE (allowed to root on a read-only
# destination) changes no content. On a loop-mounted btrfs: the read-only
# and append attempts change nothing, a clone through a writable fd has
# its original saved at the open, and rollback puts it back.
source "$E2E/lib.sh"
setup ficlone
command -v mkfs.btrfs > /dev/null || skip "mkfs.btrfs missing"
M=$S/mnt
CLEANUP_HOOK="umount $M 2>/dev/null"
truncate -s 512M "$S/img"
mkfs.btrfs -q -f "$S/img" > /dev/null
mkdir -p "$M"
mount -o loop "$S/img" "$M" || skip "cannot loop-mount btrfs"
head -c 65536 /dev/zero | tr '\0' A > "$M/src"
head -c 65536 /dev/zero | tr '\0' B > "$M/dst"
head -c 65536 /dev/zero | tr '\0' C > "$M/dst2"
export H_DST=$(sha "$M/dst") H_DST2=$(sha "$M/dst2") M
cat > "$S/clone.py" <<'EOF'
import errno, fcntl, os, struct, sys
m = sys.argv[1]
FICLONE, FICLONERANGE, FIDEDUPERANGE = 0x40049409, 0x4020940d, 0xc0189436
def clone(dst, flags, req):
    s = os.open(os.path.join(m, "src"), os.O_RDONLY)
    t = os.open(os.path.join(m, dst), flags)
    try:
        fcntl.ioctl(t, req, s if req == FICLONE else struct.pack("qQQQ", s, 0, 65536, 0))
        return "ok"
    except OSError as e:
        return errno.errorcode[e.errno]
    finally:
        os.close(s)
        os.close(t)
out = []
for req, name in ((FICLONE, "FICLONE"), (FICLONERANGE, "FICLONERANGE")):
    out.append((name, "rdonly", clone("dst", os.O_RDONLY, req)))
    out.append((name, "append", clone("dst", os.O_WRONLY | os.O_APPEND, req)))
# Same content: deduplicated through a read-only fd, content unchanged.
s = os.open(os.path.join(m, "src"), os.O_RDONLY)
with open(os.path.join(m, "same"), "wb") as f:
    f.write(b"A" * 65536)
t = os.open(os.path.join(m, "same"), os.O_RDONLY)
buf = bytearray(struct.pack("QQHHI", 0, 65536, 1, 0, 0) + struct.pack("qQQiI", t, 0, 0, 0, 0))
fcntl.ioctl(s, FIDEDUPERANGE, buf)
out.append(("FIDEDUPERANGE", "rdonly", "status=%d" % struct.unpack_from("qQQiI", buf, 24)[3]))
os.close(s)
os.close(t)
# Through a writable fd: the open is captured, then the clone.
out.append(("FICLONE", "wronly", clone("dst", os.O_WRONLY, FICLONE)))
out.append(("FICLONERANGE", "rdwr", clone("dst2", os.O_RDWR, FICLONERANGE)))
for o in out:
    print(*o)
EOF
hg -- python3 "$S/clone.py" "$M" > "$S/out" || die "session failed"
cat "$S/out"
for l in "FICLONE rdonly EBADF" "FICLONE append EBADF" "FICLONERANGE rdonly EBADF" "FICLONERANGE append EBADF" \
         "FIDEDUPERANGE rdonly status=0" "FICLONE wronly ok" "FICLONERANGE rdwr ok"; do
    grep -qx "$l" "$S/out" || die "expected '$l'"
done
[ "$(head -c 4 "$M/dst")" = AAAA ] && [ "$(head -c 4 "$M/dst2")" = AAAA ] || die "clone did not change the destinations"
pycheck <<'PY'
M = env("M")
# One capture per destination, at its first writable open, with the original.
w = [e for e in tx.events if e.get("path") == f"{M}/dst" and e.get("before")]
assert len(w) == 1, w
tx.assert_saved(w[0]["before"], env("H_DST"))
w2 = tx.one(path=f"{M}/dst2", op="write")
tx.assert_saved(w2["before"], env("H_DST2"))
tx.none(op="uncaptured", path=f"{M}/dst")
PY
rc=0; "$HG_BIN" rollback --state-dir "$STATE" "$(basename "$(txdir)")" > "$S/rb" 2>&1 || rc=$?
cat "$S/rb"
[ $rc = 0 ] || die "rollback exit $rc"
[ "$(sha "$M/dst")" = "$H_DST" ] && [ "$(sha "$M/dst2")" = "$H_DST2" ] || die "clone destinations not restored"
echo "ficlone ok"
