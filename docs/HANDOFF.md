# Handoff

## Phase

Phase 3, step 1 (runs and spikes, test scripts only) is in progress. The
spec (`docs/phases/phase-3.md`) was accepted at the maintainer's second
review, with step 1 approved; D13, D14 and D17's remaining details wait
for step 1's numbers. Phase 2 is done; v0.1.0-alpha.1 is published on
GitHub (github.com/hostgraph/hostgraph) with its binary, by the
maintainer; its tag stays where it is. **v0.1.0-alpha.1 has the recover
bug fixed since** (Does not work); whether it gets an alpha.2 is the
maintainer's decision.

The one product change in step 1, by the maintainer's exception: the
recover fix. Everything else in phase 3 waits for the stop after step 1.

## Works

- Phases 1 and 2 as documented: `trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (`docs/events.md`); rollback of files, packages (with
  the supervised reinstall), units, kernel parameters, network, the risk
  zone and directories the session created, the WAL, `rollback.sh`, the
  boot unit (`docs/rollback.md`, `docs/path-classes.md`).
- **`recover` takes the rollback lock first** (`src/cmd/rollback.zig`,
  `tryLock`, `Opts.lock_fd`): a live rollback's marker stays ("is
  running (pid N); marker kept", exit 0); under the lock a recorded
  `running` with a reused pid is resumed. Scenario `rb-recover-live`
  (failed on the old code; passes); `rb-resume` passes.
- Step 1 runs, on the code before the fix: `test/remote.sh all` green
  on all four targets; the crash test, full and `CRASH_TO=1`, on
  hg-u24 6.8, hg-u24 5.15 and hg-deb13: 175 iterations, all `ok`; the
  lockout run with SSH cut on hg-sandbox: ok, no safety-net stage
  fired. Numbers: `docs/notes.md` -> Phase 3 step 1.
- Spikes (`test/spike/`, `docs/notes.md` -> Phase 3 step 1):
  - 1a (sshd and a silent peer): done on hg-sandbox and hg-deb13; on
    hg-u24 6.8 all cases but idle.
  - 1c (the watcher's unit): done on hg-sandbox, hg-deb13, hg-u24 6.8.
  - 1d (Hostgraph's own fixed paths): done on hg-sandbox.
  - 1b (a fresh rollback at boot): run 1 (plain) on hg-deb13. The
    180 s start timeout released a deadlocked boot (the `.deb`
    reinstall's postinst `systemctl restart` waits for `sysinit.target`);
    SSH back after 195 s. It found the recover bug.
- `zig build test` passes.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.
Relevant now:

- **In v0.1.0-alpha.1 (fixed on `main`):** `hostgraph recover` removes
  the pending marker of a rollback that is still running (recover run
  by hand or by a script during a rollback, `systemctl start
  hostgraph-recover.service`, `sysinit.target` started again), and of a
  crashed rollback whose recorded pid a hostgraph process has again
  (likely after a second crash during a boot-time resume: boot pids
  repeat). If that rollback is then interrupted, nothing resumes it
  (`docs/notes.md` -> "`recover` removed a live rollback's marker").
- The boot unit has no start timeout (phase 2): a recovery that hangs
  hangs every boot. The test machines have no console and no GRUB
  menu, so `hostgraph.norecover` cannot be used there; phase 3 step 5
  adds the timeout and a skip of a recovery that hung.
- A killed supervisor leaves its empty cgroup (`/sys/fs/cgroup/hostgraph/<txid>`);
  phase 3 step 3 makes the rollback remove it.
- `test/goal/lockout.sh`'s safety net is transient: a power cycle
  mid-run would boot with the session's ufw rules. It needs a
  persistent boot-time heal before its next run (spec -> Risky work).
- Kernel modules, mounts and tc qdiscs are not rolled back; leftover
  background processes keep a session open; `docker run` containers
  are dockerd's. Network, `rollback.sh` and `syncfs` limits as in
  `docs/rollback.md`.

## Half-done

- Step 1: spike 1a's idle case on hg-u24 (6.8) is running (systemd unit
  `hg-spike-1a-idle` on the machine; logs `/var/tmp/hg-spike/1a/`).
  1a on hg-u24 5.15 not run. 1b: run 2 (split) to prepare on hg-deb13
  after the fix's matrix and crash test, then a maintainer "go"; the
  hang run and the other targets after it. hg-deb13 keeps run 1's files
  in `/var/tmp/hg-spike/1b` (copy in `test/spike/logs/`, not in git).
- The fix's verification: `test/remote.sh all` and the crash test on
  hg-deb13 (state: `docs/notes.md`).

## Next

1. Finish the fix's verification; the 1b split run on hg-deb13 (go);
   1b's hang run; 1b on the other targets (each boot: a go).
2. Spike 1a on hg-u24 5.15; the notes' per-run times; the step 1 report:
   D13, D14 (boot split, the early part's start timeout, a skip of a
   recovery that hung on the previous boot), D17 details, the unit's
   re-trigger proposal. Then the stop.
3. Phase 3 from step 2 as approved.

## Questions

- An alpha.2 for the recover bug (maintainer, after the reachability
  answer).
- D13, D14 and D17's remaining details, after step 1's report.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes to GitHub from another clone):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix
test/crash/rollback-crash.sh hg-deb13     # crash test (crashes the machine)
test/spike/run.sh ALIAS sshd-silent CASE  # spike 1a; watcher-unit.sh ALIAS (1c)
test/spike/boot-drive.sh ALIAS prepare plain|hang|split   # 1b; `reboot` only after a go
```

Risky runs (reboots, SSH cut) need an agreed time and a "go", and must
be recoverable by a power cycle from the provider's panel (no console):
`docs/phases/phase-3.md` -> Risky work.
