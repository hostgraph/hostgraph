# meta.json filesystems on btrfs: every subvolume has its own st_dev but all
# share the filesystem's UUID, so each device records `subvol_id`. st_dev
# on btrfs never matches mountinfo (not even for the top-level subvolume):
# the mount point is found by path. Rollback matches devices by
# (uuid, subvol_id).
# Uses a loop-mounted image in the scenario's scratch dir. Skipped without
# mkfs.btrfs or btrfs support.
source "$E2E/lib.sh"
setup btrfs-subvol
command -v mkfs.btrfs > /dev/null || skip "mkfs.btrfs not installed"
grep -qw btrfs /proc/filesystems || modprobe btrfs 2> /dev/null || skip "btrfs not available"
CLEANUP_HOOK='umount "$S/mnt" 2> /dev/null'
truncate -s 128M "$S/img"
mkfs.btrfs -q "$S/img"
mkdir "$S/mnt"
mount -o loop "$S/img" "$S/mnt"   # the loop device is released on umount
command -v udevadm > /dev/null && udevadm settle || true
btrfs subvolume create "$S/mnt/sv" > /dev/null
btrfs subvolume create "$S/mnt/sv/inner" > /dev/null
btrfs subvolume create "$S/mnt/gone" > /dev/null
printf 'a\n' > "$S/mnt/top"
printf 'b\n' > "$S/mnt/sv/f"
printf 'c\n' > "$S/mnt/sv/inner/g"
printf 'd\n' > "$S/mnt/gone/h"
export UUID=$(blkid -s UUID -o value "$S/img")
M=$S/mnt
hg -- sh -c "echo x >> '$M/top'; echo y >> '$M/sv/f'; echo z >> '$M/sv/inner/g'; echo w >> '$M/gone/h';
  btrfs subvolume delete '$M/gone' > /dev/null; btrfs subvolume create '$M/new' > /dev/null;
  btrfs property set '$M/sv' ro true"
btrfs property set "$M/sv" ro false
pycheck <<'PY'
S = env('S')
top = tx.first(path=f'{S}/mnt/top')['id']['dev']
sv = tx.first(path=f'{S}/mnt/sv/f')['id']['dev']
assert top != sv, (top, sv)
fs = tx.meta['filesystems']
ft, fsv = fs[top], fs[sv]
assert ft['fstype'] == 'btrfs' and fsv['fstype'] == 'btrfs', fs
assert ft['mount_point'] == f'{S}/mnt' and fsv['mount_point'] == f'{S}/mnt', fs
assert ft['subvol_id'] == 5 and fsv['subvol_id'] >= 256, fs
assert ft['uuid'] == fsv['uuid'] == env('UUID'), (fs, env('UUID'))
# Unmounted nested subvolume inside a subvolume, and one deleted in the
# session: own devices, distinct subvol_ids, all known.
inner = tx.first(path=f'{S}/mnt/sv/inner/g')['id']['dev']
gone = tx.first(path=f'{S}/mnt/gone/h')['id']['dev']
ids = [fs[d]['subvol_id'] for d in (top, sv, inner, gone)]
assert len(set((top, sv, inner, gone))) == 4 and len(set(ids)) == 4, fs
assert all(isinstance(i, int) for i in ids), fs
assert fs[gone]['uuid'] == env('UUID') and fs[inner]['mount_point'] == f'{S}/mnt', fs
assert tx.final(f'{S}/mnt/gone/h') is None
# The subvolume ioctls, recorded by name (btrfs-progs picks v1 or v2).
names = {e['ioctl'] for e in tx.events if e['op'] == 'uncaptured' and 'ioctl' in e}
assert names & {'BTRFS_IOC_SNAP_DESTROY', 'BTRFS_IOC_SNAP_DESTROY_V2'}, names
assert names & {'BTRFS_IOC_SUBVOL_CREATE', 'BTRFS_IOC_SUBVOL_CREATE_V2'}, names
ro = tx.one(op='uncaptured', ioctl='BTRFS_IOC_SUBVOL_SETFLAGS')
assert ro['path'] == f'{S}/mnt/sv' and ro['fstype'] == 'btrfs', ro
PY
