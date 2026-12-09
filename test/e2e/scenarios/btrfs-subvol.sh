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
grep -qw btrfs /proc/filesystems || skip "btrfs not available (module not loaded)"
CLEANUP_HOOK='umount "$S/mnt" 2> /dev/null'
truncate -s 128M "$S/img"
mkfs.btrfs -q "$S/img"
mkdir "$S/mnt"
mount -o loop "$S/img" "$S/mnt"   # the loop device is released on umount
command -v udevadm > /dev/null && udevadm settle || true
btrfs subvolume create "$S/mnt/sv" > /dev/null
printf 'a\n' > "$S/mnt/top"
printf 'b\n' > "$S/mnt/sv/f"
export UUID=$(blkid -s UUID -o value "$S/img")
hg -- sh -c "echo x >> '$S/mnt/top'; echo y >> '$S/mnt/sv/f'"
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
PY
