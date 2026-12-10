# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1 (event data), 2 (model and plan),
3 (`hostgraph rollback`), 4 (resume: `hostgraph recover`, boot unit) and
4b (directory times, after review stop 3) are done. Step 5
(`rollback.sh`) is next.

## Works

`test/remote.sh all` (64 scenarios) passes with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 64 pass; hg-u24 (Ubuntu 24.04) 6.8: 62 pass,
2 skip; 5.15 mainline: 61 pass, 3 skip; hg-deb13 (Debian 13, 6.12) 62
pass, 2 skip. Skips are kernel features missing there. `zig build test`
passes on the Mac.

- Phase 1 as reviewed: `hostgraph trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (flat, `--tree`, `--json`), path classes for display,
  invariant 1 with group commit of session-created objects, fail closed,
  SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Step 1 (`docs/events.md` → Object identity, Checkpoints and capture
  intervals, End state): `id`/`to_id`/`identity` events, full metadata
  in every `before`, `utimes`, flag `setattr`, record-only ioctls as
  `uncaptured`, `final` events, capture intervals and `held`,
  `meta.json` `rollback_data: 1`, `boot_id`, `filesystems`.
- Step 2 (`src/rollback/model.zig`, `plan.zig`, pure, golden tests):
  replay by object identity into conditional steps (`restore`,
  `recreate`, `replace`, `move`, `exchange`, `remove`, `unlink`,
  `clear`/`set` of immutable/append-only), path classes, refusals.
- Step 3 (`src/rollback/live.zig`, `exec.zig`, `src/cmd/rollback.zig`;
  phase-2.md step 3 → "As built"): `hostgraph rollback TX [--dry-run]
  [-v] [--skip-conflicts|--force] [--json]`. Every step checked against
  the live host; conflicts stop everything first (exit 3) and say
  whether they can be forced; the rollback is a transaction whose log is
  the WAL (per-step write-ahead) and which can itself be rolled back;
  atomic restores via temp files with blob hashes checked; verify pass
  (exit 4 on exceptions); crashed sessions judged by ctime with a
  coarse-clock window; nothing to do creates no transaction; survives a
  lost terminal.
- Step 4 (phase-2.md step 4 → "As built"):
  - `/var/lib/hostgraph/pending/<rollback txid>` marker (`key=value`),
    fsynced before the first action, removed after verification.
  - Resume continues the same rollback transaction (log reopened, `seq`
    continued, `resumes` in `meta.json`), removes leftover temps, logs a
    lost `rb_done`. Triggered by `hostgraph recover`, by
    `hostgraph-recover.service` at boot, or by running `rollback TX`
    again.
  - `hostgraph recover [--boot] [--install-unit]`; markers of finished
    or deleted rollbacks are removed, a missing state dir is reported.
  - Boot unit installed by every rollback (idempotent) and by the e2e
    runner before its fingerprint; before `sysinit.target`, falls back
    to `rollback.sh` when the binary is gone. `systemd-analyze verify`
    clean on all three machines.
  - Hidden failpoints `--test-crash-at POINT[:N] --test-crash-mode
    kill|sysrq` (`after-wal`, `after-temp-write`, `after-rename`,
    `before-rb-done`, `before-pending-removal`).
  - All objects a rollback creates, directories included, go through a
    temp name; temp identities count for later runs only if the rename
    happened.
- Step 4b (phase-2.md step 4b): `rollback_data: 2`. Sessions record a
  directory's times on its first entry change per capture interval
  (`parent_before`, `to_parent_before`) and give it a `final`; meta.json
  records `clock.coarse_res_ns` (crashed-session window from the
  recording kernel). Rollback plans a `times` step per such directory,
  run only if it is unchanged since the session ended (decided once
  before any action, kept in the rollback's `dir_times` for resume;
  otherwise reported as kept). Directories the rollback itself changes
  get their times from before its first change. Resume keeps the
  `--skip-conflicts`/`--force` choice. Version 1 transactions roll back
  with a note.
- Scenarios `rb-goal`, `rb-ops`, `rb-dirrename`, `rb-hardlink`,
  `rb-metadata`, `rb-conflict`, `rb-idempotent`, `rb-failed-syscall`,
  `rb-blob`, `rb-classes`, `rb-refuse`, `rb-crashed`, `rb-sighup`,
  `rb-resume` (crash points × kill on a 9-step plan, resumed by
  `recover`, by a rerun and through the unit; kept conflict choice; unit
  installation reported). Every rollback fingerprint (`hgcheck.py
  treefp`) includes directory mtimes. The leak check lists the pending
  dir.
- Cost of capture (`test/bench/apt-install.sh apache2 3`): `--fsync
  group` 11.0–11.5 s vs ~9 s plain (`docs/notes.md` → Measurements).
  Rollback speed is not measured yet.

## Does not work

Full list in `docs/notes.md` → Known gaps and → Rollback, Rollback
resume. Relevant now:

- No `rollback.sh` yet (step 5): the boot unit's fallback finds none and
  reports it. No `--to` (step 7, refused with exit 2).
- Crash tests with real power loss (`sysrq`) and after a reboot have not
  run (step 6); resume is tested with `kill` only.
- Write-ahead is per step (about 4 fsyncs per step); step 6 times it
  first and batches before the first sysrq run if it is clearly slower
  than the session.
- No late unit for steps that need a running system (2b).
- A marker whose state dir is gone for good makes the boot unit fail
  every boot until someone removes it.
- Hard links broken by an atomic replace come back as copies (`link()`
  planned, step 8).
- Directory times: a session crash can lose the times of the directories
  changed last (group-committed, like the new names that crash leaves
  behind; a rollback's own records are synced with its step's WAL); a
  directory moved by an ancestor's rename has no `final` and keeps its
  times.
- `list`/`show` of rollback transactions count session steps, cut the
  command column, show a moved-back directory as "changed" (step 8).
- Path classes do not drive capture yet; invariant 6 paths not excluded
  (step 9). Packages, systemd, sysctl, network: 2b. Only ext4 measured.

## Half-done

Nothing.

## Next

1. Step 5: `rollback.sh` generated at session end and by `rollback TX
   --script`, scenario `rb-script`.
2. Step 6: first time an uninterrupted rollback of the crash workload on
   every target (5.15 especially) and batch the write-ahead if needed;
   then sysrq crash tests (risky work, approved).
3. Step 7 (`--to`), step 8 (docs, `list`/`show` for rollbacks, hardlink
   `link()`), then 2b. Firewall scenarios run on hg-deb13 first, and only
   after telling the maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-resume rb-goal   # selected scenarios
test/remote.sh all            # whole matrix, summary table
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
hostgraph rollback abc123 --dry-run
hostgraph rollback abc123     # exit 0 done, 1 error (resumable), 3 conflicts, 4 exceptions
hostgraph recover             # resume interrupted rollbacks (the boot unit does this)
hostgraph show <rollback id>  # its WAL and what it overwrote
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
