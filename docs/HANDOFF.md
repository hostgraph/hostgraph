# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Step 1 (event data for rollback) is
implemented and verified on the whole matrix; it is at review stop 1, waiting
for the maintainer's OK before step 2. Rollback itself does not exist yet.

## Works

`test/remote.sh all` (48 scenarios) passes with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 48 pass; hg-u24 (Ubuntu 24.04) 6.8: 46 pass,
2 skip; 5.15 mainline: 45 pass, 3 skip; hg-deb13 (Debian 13, 6.12) 46 pass,
2 skip. Skips are kernel features missing there. `zig build test` passes on
the Mac.

- Phase 1 as reviewed: `hostgraph trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (flat, `--tree`, `--json`), path classes for display,
  invariant 1 with group commit of session-created objects, fail closed,
  SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Phase 2 step 1 (`docs/events.md` → Object identity, Checkpoints and
  capture intervals, End state):
  - `id` (dev, ino, btime or inode generation, kind) on every event whose
    object existed; `to_id` on renames over an existing destination; the
    linked inode's `id` on `link`; `identity` events for created objects
    (`src/capture/objset.zig` `Pending`).
  - Full metadata in every `before`: atime/mtime/ctime, every xattr
    (base64; `security.*`, `trusted.*`, ACLs), inode flags and
    xflags/project id (`src/capture/meta.zig`).
  - New notified syscalls: `utime`, `utimes`, `futimesat`, `utimensat`
    (`utimes` events); `ioctl` only for `FS_IOC_SETFLAGS` and
    `FS_IOC_FSSETXATTR`, matched in BPF on the low 32 bits of the request
    (`setattr` with old and new flags). `file_setattr` records old flags;
    `setxattr` records the new value's size and sha256.
  - `final` events at session end (one per touched path, also paths of
    inherited writable fds), group-committed and flushed before
    `meta.json` says `finished`. `show` marks files whose content differs
    from their `final` hash as "edited later".
  - Checkpoints start a new capture interval (first touch after it records
    `before` again) and write `held` events for files open for writing.
  - `meta.json`: `host.boot_id`, `filesystems` (dev → mount point, fstype,
    source, UUID; `src/tx/fsmap.zig`), new `stats` counters.
  - Scenarios `utimes`, `chattr`, `xattr-full`, `identity`,
    `checkpoint-recapture`; `test/e2e/hgcheck.py` checks ids, the
    filesystems map and `final` coverage for every scenario.
- Cost (`test/bench/apt-install.sh apache2 3`): `--fsync group` 11.0–11.5 s
  vs ~9 s plain (+23–28% on 7.0, 6.8, 5.15; 10.6–10.7 s before step 1). The `final` pass is
  320–360 ms of that. Details: `docs/notes.md` → Measurements.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- No rollback, no `rollback.sh`, no WAL or boot unit (steps 2–7).
- Path classes only drive `show`; capture still copies and hashes caches
  and logs (`final` hashes `pkgcache.bin`); invariant 6 paths are not
  excluded (step 9).
- A crashed session has no `final` events; rollback will have only
  identities to compare.
- A created object renamed or removed before its next notification gets no
  `identity` event (the rename's `id` names it, an early removal leaves
  nothing to name).
- `held` copies race with a concurrent writer.
- Filesystem-specific flag ioctls (btrfs properties) are not notified.
- Packages, systemd, sysctl and network state are not recorded (2b).
- Only ext4 measured.

## Half-done

Nothing. Step 1 is complete; step 2 has not started.

## Next

1. Maintainer reviews step 1 (review stop 1).
2. Step 2: `src/rollback/model.zig` and `plan.zig`, pure code with fixture
   logs and golden plan tests (`docs/phases/phase-2.md` → step 2).
3. Step 3: executing the plan, `hostgraph rollback TX [--dry-run]`; review
   stop 2 with real output of the Goal session, a conflict and `--dry-run`.
4. Steps 4–8 (recovery and boot unit, `rollback.sh`, crash tests,
   `--to` last), then 2b. Firewall scenarios run on hg-deb13 first, and
   only after telling the maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
- Proposal from the step 1 measurement: skip hashing in `final` for paths
  whose class is never restored (cache), once step 9 makes them
  record-only. Saves most of the ~0.35 s `final` pass on apt runs.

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
