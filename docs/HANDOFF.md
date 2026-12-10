# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1 (event data), 2 (model and plan),
3 (`hostgraph rollback`), 4 (resume: `hostgraph recover`, boot unit), 4b
(directory times) and 5 (`rollback.sh`) are done. Step 6 (crash tests on
the matrix) is next.

## Works

`test/remote.sh all` (65 scenarios) passes with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 65 pass; hg-u24 (Ubuntu 24.04) 6.8: 63
pass, 2 skip; 5.15 mainline: 62 pass, 3 skip; hg-deb13 (Debian 13, 6.12)
63 pass, 2 skip. Skips are kernel features missing there. `zig build
test` passes on the Mac.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show` (flat, `--tree`, `--json`), path classes for display, invariant
  1 with group commit of session-created objects, fail closed, SIGHUP
  survival, leftovers. Formats: `docs/events.md`.
- Step 1: `id`/`to_id`/`identity` events, full metadata in every
  `before`, `utimes`, flag `setattr`, record-only ioctls as `uncaptured`,
  `final` events, capture intervals and `held`, `meta.json`
  `rollback_data`, `boot_id`, `filesystems`.
- Step 2 (`src/rollback/model.zig`, `plan.zig`, pure, golden tests):
  replay by object identity into conditional steps (`restore`,
  `recreate`, `replace`, `move`, `exchange`, `remove`, `unlink`,
  `times`, `clear`/`set` of immutable/append-only), path classes,
  refusals.
- Step 3 (`live.zig`, `exec.zig`, `src/cmd/rollback.zig`): `hostgraph
  rollback TX [--dry-run] [-v] [--skip-conflicts|--force] [--json]`.
  Conflicts stop everything first (exit 3) and say whether they can be
  forced; the rollback is a transaction whose log is the WAL (per-step
  write-ahead) and can itself be rolled back; atomic restores through
  temps with blob hashes checked; verify pass (exit 4 on exceptions);
  crashed sessions judged by ctime with a coarse-clock window.
- Step 4: pending marker `/var/lib/hostgraph/pending/<rollback txid>`;
  resume continues the same rollback transaction (`hostgraph recover`,
  `hostgraph-recover.service` before `sysinit.target`, or `rollback TX`
  again) and keeps the conflict choice; leftover temps removed; hidden
  failpoints `--test-crash-at POINT[:N] --test-crash-mode kill|sysrq`.
- Step 4b: `rollback_data: 2`, `parent_before`/`to_parent_before`,
  `clock.coarse_res_ns`. A `times` step per changed directory, run only
  if it is unchanged since the session (decided once, kept for resume);
  directories the rollback changes get their earlier times back, recorded
  with the step's WAL event (no extra fsync).
- Step 5 (phase-2.md step 5 → "As built"): every session leaves
  `rollback.sh` (0700) in its tx dir; `hostgraph rollback TX --script`
  rewrites it. `src/rollback/script.zig` writes the data (per step and
  object); `src/rollback/script.sh`, embedded verbatim, is exec.zig's
  evaluate/act/verify in POSIX sh, without a WAL (a rerun is the resume).
  Same conflicts, exit codes and summary as the binary. Times compared to
  the nanosecond via `stat -c %y` under `TZ=UTC0`, or left alone and said
  so. Missing getfattr/setfattr or lsattr/chattr: listed as not restored.
  Without `exch`, an exchange interrupted between its renames is finished
  by the rerun (fixed temp name). Refuses while a pending marker names the
  transaction, except with `--pending MARKER` (the boot unit's fallback):
  then it uses the marker's conflict choice, removes the binary's temps
  and writes a `completed` record into the rollback's transaction, which
  `list`, `show`, `recover` and `rollback TX` read. Binary and script
  both treat an object back at its start as done on a rerun, and a
  remove whose name holds a copy of what the session left (put back by
  another rollback) as a forceable conflict.
- Scenarios `rb-goal`, `rb-ops`, `rb-dirrename`, `rb-hardlink`,
  `rb-metadata`, `rb-conflict`, `rb-idempotent`, `rb-failed-syscall`,
  `rb-blob`, `rb-classes`, `rb-refuse`, `rb-crashed`, `rb-sighup`,
  `rb-resume` (crash points × kill, resumed three ways), `rb-script`
  (every rb-ops case under dash and rb-dirrename case under bash through
  `rollback.sh` without the binary, each run twice; odd names, exchange
  without `exch` and interrupted between renames, conflicts, finishing a
  killed binary rollback with `--pending`, copies from another rollback,
  another time zone, missing tools, a coarse `stat`, a crashed session). Fingerprints include directory mtimes; the
  leak check lists the pending dir.
- Cost of capture (`test/bench/apt-install.sh apache2 3`): `--fsync
  group` 11.0–11.5 s vs ~9 s plain (`docs/notes.md` → Measurements).
  Rollback speed is not measured yet.

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- No `--to` (step 7; refused with exit 2, also in `rollback.sh`).
- Crash tests with real power loss (`sysrq`) and after a reboot have not
  run (step 6); resume is tested with `kill` only.
- Write-ahead is per step (about 4 fsyncs per step); step 6 times it
  first and batches it if it is clearly slower than the session.
- `rollback.sh` on its own leaves no record in the state dir (nothing to
  show, resume or roll back; `--pending` writes `completed` only),
  exchanges non-atomically without `exch` (util-linux 2.40+; hg-u24 has
  none), replays a d -> e -> d chain on a rerun (no effect), and with
  `--pending` decides directory times afresh (a directory the binary's
  interrupted run changed keeps its current times).
- Copies that a rollback of another transaction recreated (its session
  had removed the name) are not followed, by the binary or the script:
  conflicts (`docs/notes.md` → Successors). Following them is possible
  from the later session's `unlink` `id` and its rollback's `rb_obj`.
- Directory times: a session crash can lose the times of the directories
  changed last (group-committed, like the new names that crash leaves
  behind); a directory moved by an ancestor's rename has no `final` and
  keeps its times; directories `rollback.sh` changes get their earlier
  times back only if it is not interrupted.
- No late unit for steps that need a running system (2b). A marker whose
  state dir is gone for good makes the boot unit fail every boot until
  someone removes it.
- Hard links broken by an atomic replace come back as copies (`link()`
  planned, step 8).
- `list`/`show` of rollback transactions count session steps, cut the
  command column, show a moved-back directory as "changed" (step 8).
- Path classes do not drive capture yet; invariant 6 paths not excluded
  (step 9). Packages, systemd, sysctl, network: 2b. Only ext4 measured.

## Half-done

Nothing.

## Next

1. Step 6: first time an uninterrupted rollback of the crash workload on
   every target (5.15 especially) and batch the write-ahead if needed;
   then sysrq crash tests (risky work, approved).
2. Step 7 (`--to`, in the binary and `rollback.sh`), step 8 (docs,
   `list`/`show` for rollbacks, hardlink `link()`), then 2b. Firewall
   scenarios run on hg-deb13 first, and only after telling the
   maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-script rb-goal   # selected scenarios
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
sh /var/lib/hostgraph/tx/<txid>/rollback.sh --dry-run   # the same without the binary
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
