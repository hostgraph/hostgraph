# ioctls that change state Hostgraph does not capture are recorded as
# `uncaptured` with the ioctl's name and filesystem, never denied. The same
# request number on an fd of another filesystem is another driver's ioctl:
# no event. Here on the root filesystem (ext4 on every matrix machine).
source "$E2E/lib.sh"
setup ioctl-record
[ "$(stat -f -c %T "$E")" = ext2/ext3 ] || skip "$E is not on ext4"
printf 'x\n' > "$E/f"
# FS_IOC_SETVERSION (ext4: sets the inode generation; the kernel may refuse
# it with metadata checksums, the event is written first either way), then
# BTRFS_IOC_SUBVOL_SETFLAGS on the same ext4 file (ENOTTY, not btrfs's).
hg -- sh -c "'$H' ioctl-raw '$E/f' 40087602; '$H' ioctl-raw '$E/f' 4008941a"
pycheck <<'PY'
p = env('E') + '/f'
u = tx.find(op='uncaptured', path=p)
assert len(u) == 1, u
e = u[0]
assert e['ioctl'] == 'FS_IOC_SETVERSION' and e['fstype'] == 'ext4' and e['sys'] == 'ioctl', e
assert 'FS_IOC_SETVERSION' in e['reason'] and e['id']['ino'] > 0, e
assert e.get('for') is None, e
PY
