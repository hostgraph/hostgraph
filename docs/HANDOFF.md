# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1 (event data), 2 (model and plan)
and 3 (`hostgraph rollback`) are done and reviewed (review stop 2, with
the fixes it asked for). Step 4 (`recover`, boot unit) is next.

## Works

`test/remote.sh all` (63 scenarios) passes with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 63 pass; hg-u24 (Ubuntu 24.04) 6.8: 61 pass,
2 skip; 5.15 mainline: 60 pass, 3 skip; hg-deb13 (Debian 13, 6.12) 61
pass, 2 skip. Skips are kernel features missing there. `zig build test`
passes on the Mac.

- Phase 1 as reviewed: `hostgraph trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (flat, `--tree`, `--json`), path classes for display,
  invariant 1 with group commit of session-created objects, fail closed,
  SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Phase 2 step 1 (`docs/events.md` → Object identity, Checkpoints and
  capture intervals, End state): `id` on every event whose object
  existed, `to_id`, one `identity` per created object; full metadata in
  every `before` (times, all xattrs, inode flags, xflags); `utimes`
  events; `setattr` for `FS_IOC_SETFLAGS`/`FS_IOC_FSSETXATTR`;
  record-only ioctls as `uncaptured`; `final` events at session end;
  checkpoints start a capture interval and write `held`; `meta.json`
  `rollback_data: 1`, `host.boot_id`, `filesystems` (dev → mount point,
  fstype, UUID, btrfs `subvol_id`), rewritten whenever the session first
  sees a device so a crashed session has it too.
- Phase 2 step 2 (`src/rollback/model.zig`, `plan.zig`, pure, unit
  tests with golden output): replay by object identity, reverse replay
  into conditional steps (`restore`, `recreate`, `replace`, `move`,
  `exchange`, `remove`, `unlink`), path classes by original name, the
  state dir untouched, refusals (dpkg-db until 2b, unknown devices,
  logs without rollback data).
- Phase 2 step 3 (`src/rollback/live.zig`, `exec.zig`,
  `src/cmd/rollback.zig`; details in phase-2.md step 3 → "As built"):
  - `hostgraph rollback TX [--dry-run] [-v] [--skip-conflicts|--force]
    [--json]`. Each step is checked against the live host (no symlinks
    followed; identity by dev/ino/birth time across the filesystem map);
    the dry run uses an overlay of the steps before it. Output: a header
    line, only conflicting/forced/skipped/failed steps, the summary;
    `-v` and `--dry-run` print every step. Local times.
  - Conflicts stop everything before any change (exit 3) and name later
    transactions on the same path, or the earlier conflict a step
    depends on; `--skip-conflicts` runs the rest, `--force` also
    overwrites forceable conflicts; the others are marked "cannot be
    forced" and counted in the stop line.
  - Immutable/append-only are plan steps of their own (`clear +i`
    before a change, `set +i` at the end); a forced clear is reported.
  - The rollback is a transaction (`kind: rollback`, `rolls_back`): its
    log is the WAL (session ops plus `rb_step`/`rb_of`, outcomes
    `rb_done`/`rb_skipped`), what it overwrites is captured, it writes
    `final` events, so it can itself be rolled back and is resumable.
  - Atomic restores through a temp file with the blob hash checked; flags
    after the rename; metadata (owner, mode, xattrs, ACLs, caps, flags,
    mtime) restored; verify pass at the end (exit 4 on mismatch or a
    skipped step). Refused inside a session, for a running transaction,
    while sessions run, while another rollback holds
    `<state>/rollback.lock`, for dpkg-db sessions and pre-phase-2 logs.
  - Crashed sessions (supervisor `kill -9`) roll back using ctime against
    the last event minus a window of 3 coarse-clock ticks + 1 ms (file
    times lag the event clock: `docs/notes.md` → Kernel quirks); the
    session's own changes in that window conflict, saying so.
  - `list` shows "rolled back" (or with exceptions / interrupted) for the
    target; `show` names the rollback.
  - A second rollback with nothing to do exits 0 and creates no
    transaction. A lost terminal mid-rollback does not stop it.
  - Scenarios `rb-goal`, `rb-ops` (26 op variants), `rb-dirrename`,
    `rb-hardlink`, `rb-metadata`, `rb-conflict`, `rb-idempotent`,
    `rb-failed-syscall`, `rb-blob`, `rb-classes`, `rb-refuse`,
    `rb-crashed`, `rb-sighup`; each compares a tree fingerprint
    (`hgcheck.py treefp`, mtimes of non-directories only).
- Cost of capture (`test/bench/apt-install.sh apache2 3`): `--fsync
  group` 11.0–11.5 s vs ~9 s plain. Rollback speed is not measured yet.
  Details: `docs/notes.md` → Measurements.

## Does not work

Full list in `docs/notes.md` → Known gaps (→ Rollback). Relevant now:

- Write-ahead in a rollback is per step (about 4 fsyncs per step), not
  batched; accepted for now. Step 6 times it first and batches before the
  first crash run if it is clearly slower than the session.
- No `hostgraph recover`, no boot unit (step 4): an interrupted rollback
  resumes only when someone runs `hostgraph rollback TX` again. No
  `rollback.sh` (step 5), no `--to` (step 7, refused with exit 2).
- An atomic replace in the session (`sed -i`) breaks a hard link; rollback
  does not relink the other name (`link()` planned, step 8). Parent
  directories whose entries the session changed, but which it did not
  touch itself, keep the rollback's mtime: the log has no times for them
  (question below).
- `list`/`show` of rollback transactions count session steps, cut the
  command column and show a moved-back directory as "changed" (step 8).
- Path classes only drive `show` and rollback; capture still copies
  caches and logs; invariant 6 paths are not excluded (step 9).
- Record-only ioctls, kernel modules, mounts, tc: recorded or not seen,
  never rolled back. Packages, systemd, sysctl, network: 2b.
- Only ext4 measured.

## Half-done

Nothing. Step 3 and the review fixes are complete; step 4 has not
started.

## Next

1. Step 4: `hostgraph recover` and the boot unit (resume an
   interrupted rollback after reboot).
2. Steps 5–8 (`rollback.sh`, crash tests on the matrix incl. rollback
   speed, `--to` last, docs), then 2b. Firewall scenarios run on hg-deb13
   first, and only after telling the maintainer.

## Questions

- Parent directory times: record a directory's times on the first change
  of its entries per capture interval (an event field, `parent_before`),
  and restore them at the end of a rollback when the directory is
  unchanged since the session? Changes the event format.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-goal rb-conflict   # selected scenarios
test/remote.sh all            # whole matrix, summary table
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
hostgraph rollback abc123 --dry-run
hostgraph rollback abc123     # exit 0 done, 3 conflicts (nothing changed), 4 exceptions
hostgraph show <rollback id>  # its WAL and what it overwrote
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
