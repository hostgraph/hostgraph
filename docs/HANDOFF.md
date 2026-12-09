# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Step 1 (event data for rollback) is done and
reviewed; step 2 (rollback model and plan, pure code) is done; step 3
(executing a rollback, `hostgraph rollback`) is next. No command runs a
rollback yet.

## Works

`test/remote.sh all` (50 scenarios) passes with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 50 pass; hg-u24 (Ubuntu 24.04) 6.8: 48 pass,
2 skip; 5.15 mainline: 47 pass, 3 skip; hg-deb13 (Debian 13, 6.12) 48 pass,
2 skip. Skips are kernel features missing there. `zig build test` passes on the Mac.

- Phase 1 as reviewed: `hostgraph trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (flat, `--tree`, `--json`), path classes for display,
  invariant 1 with group commit of session-created objects, fail closed,
  SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Phase 2 step 1 (`docs/events.md` → Object identity, Checkpoints and
  capture intervals, End state):
  - `id` (dev, ino, btime or inode generation, kind) on every event whose
    object existed; `to_id` on renames over an existing destination; the
    linked inode's `id` on `link`; exactly one `identity` event per
    created object, before any later event on its path (`id: null` with a
    reason if it never showed up; `src/capture/objset.zig` `Pending`).
  - Full metadata in every `before`: atime/mtime/ctime, every xattr
    (base64; `security.*`, `trusted.*`, ACLs), inode flags and
    xflags/project id (`src/capture/meta.zig`).
  - New notified syscalls: `utime`, `utimes`, `futimesat`, `utimensat`
    (`utimes` events); `ioctl` only for `FS_IOC_SETFLAGS` and
    `FS_IOC_FSSETXATTR`, matched in BPF on the low 32 bits of the request
    (`setattr` with old and new flags, synced for pre-session objects
    like `setxattr`). `file_setattr` records old flags; `setxattr` records
    the new value's size and sha256. Record-only ioctls (btrfs subvolume
    and snapshot ioctls, labels, fs-verity, fscrypt, ext4 swap-boot, ...)
    become `uncaptured` with `ioctl` and `fstype`, only on their own
    filesystem (scenarios `ioctl-record`, `btrfs-subvol`). Originals,
    `final` and directory reads use `O_NOATIME`.
  - `final` events at session end (one per touched path, also paths of
    inherited writable fds), group-committed and flushed before
    `meta.json` says `finished`. `show` marks files whose content differs
    from their `final` hash as "edited later"; per change `lines_against`
    is `"session end"` or `"current file"`.
  - Checkpoints start a new capture interval (first touch after it records
    `before` again) and write `held` events for files open for writing.
  - `meta.json`: `rollback_data: 1` (rollback refuses transactions
    without it), `host.boot_id`, `filesystems` (dev → mount point, fstype,
    source, UUID, btrfs `subvol_id` looked up when a device is first
    seen, so unmounted nested and deleted subvolumes keep it; matched by
    (uuid, subvol_id);
    `src/tx/fsmap.zig`), new `stats` counters.
  - Scenarios `utimes`, `chattr`, `xattr-full`, `identity`,
    `checkpoint-recapture`, `btrfs-subvol`; `test/e2e/hgcheck.py` checks
    ids, the filesystems map, the identity rule and `final` coverage for
    every scenario.
- Phase 2 step 2 (`src/rollback/`, unit tests only, no CLI yet):
  - `model.zig`: forward replay of a log by object identity (names move
    with directory renames; pre-session vs session-created objects;
    `final` and `identity` attached; anomalies and not-covered steps such
    as record-only ioctls and `modprobe`/`mount`/`tc` noted). Refuses logs
    without a known `rollback_data`.
  - `plan.zig`: reverse replay into conditional steps (`restore`,
    `recreate`, `replace`, `move`, `exchange`, `remove`, `unlink`), with
    the rules of phase-2.md step 2: created non-directories removed where
    they end, created directories moved back, remove + recreate merged
    into an atomic `replace`, restores last (dirs deepest first), path
    classes by original name, the state dir untouched, a session object
    kept where the original cannot be put back, unidentified created
    objects left and reported, dpkg-db sessions refused, steps on devices
    the filesystem map cannot identify refused. `render` gives the
    `--dry-run` text; golden tests cover the Goal session, directory
    renames, exchanges, uncaptured originals and refusals.
- Cost (`test/bench/apt-install.sh apache2 3`): `--fsync group` 11.0–11.5 s
  vs ~9 s plain (+23–28% on 7.0, 6.8, 5.15; 10.6–10.7 s before step 1). The `final` pass is
  320–360 ms of that. Details: `docs/notes.md` → Measurements.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- No `hostgraph rollback` command yet: the plan is not executed, not
  checked against the live host, and has no `--json` (step 3); no
  `rollback.sh`, WAL or boot unit (steps 3–7).
- Path classes only drive `show`; capture still copies and hashes caches
  and logs (`final` hashes `pkgcache.bin`); invariant 6 paths are not
  excluded (step 9).
- A crashed session has no `final` events; rollback will have only
  identities to compare.
- A created object moved or removed by something outside the session
  before its lookup gets `identity` with `id: null`.
- `held` copies race with a concurrent writer.
- State changed through the record-only ioctls (btrfs subvolume
  create/delete/read-only, fs-verity, labels, ...; list in notes.md) is
  recorded as `uncaptured` but will not be rolled back; other ioctls are
  not seen. A symlink's atime changes when its target is read.
- Packages, systemd, sysctl and network state are not recorded (2b).
- Only ext4 measured.

## Half-done

Nothing. Steps 1 and 2 are complete; step 3 has not started.

## Next

1. Step 3: checking the plan against the live host (an overlay of the
   steps before each one, so `--dry-run` sees what they leave), executing
   it, `hostgraph rollback TX [--dry-run]`; review
   stop 2 with real output of the Goal session, a conflict and `--dry-run`.
2. Steps 4–8 (recovery and boot unit, `rollback.sh`, crash tests,
   `--to` last), then 2b. Firewall scenarios run on hg-deb13 first, and
   only after telling the maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox identity checkpoint-recapture   # selected scenarios
test/remote.sh all            # whole matrix, summary table
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
grep '"op":"final"' /var/lib/hostgraph/tx/*abc123/events.jsonl | head
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
test/bench/apt-install.sh apache2 3   # overhead (changes apt state; test machines only)
```
