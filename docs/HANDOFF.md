# Handoff

## Phase

Phase 3, step 1 (runs and spikes, test scripts only) is done and its
report is written (`docs/phases/phase-3.md` -> Report (step 1)). This is
the review stop after step 1: nothing of phase 3's product code starts
before the maintainer's answers. Phase 2 is done; v0.1.0-alpha.1 is
published on GitHub (github.com/hostgraph/hostgraph) with its binary, by
the maintainer; its tag stays where it is.

The one product change in step 1, by the maintainer's exception: the
recover fix (no alpha.2; it ships in v0.2.0).

## Works

- Phases 1 and 2 as documented: `trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (`docs/events.md`); rollback of files, packages (with
  the supervised reinstall), units, kernel parameters, network, the risk
  zone and directories the session created, the WAL, `rollback.sh`, the
  boot unit (`docs/rollback.md`, `docs/path-classes.md`).
- **`recover` takes the rollback lock first** (`src/cmd/rollback.zig`,
  `tryLock`, `Opts.lock_fd`): a live rollback's marker stays ("is
  running (pid N); marker kept", exit 0); under the lock a recorded
  `running` with a reused pid is resumed. Scenario `rb-recover-live`.
  With the fix: `test/remote.sh all` green on all four targets, the full
  crash test on hg-deb13 all `ok`.
- Step 1's runs (before the fix): `test/remote.sh all` green; the crash
  test, full and `CRASH_TO=1`, on hg-u24 6.8, hg-u24 5.15 and hg-deb13,
  175 iterations, all `ok`; the lockout run with SSH cut on hg-sandbox:
  ok, the outside table survived.
- Spikes, all done (`test/spike/`, numbers in `docs/notes.md` -> Phase
  3 step 1, summary in the report):
  - 1a (sshd and a silent peer) on all four targets ((e) and (d)
    together covered every case; hg-u24 5.15's idle case recorded as
    expected, not measured);
  - 1b (a fresh rollback at boot) runs 1-5: plain and hang on hg-deb13,
    split on hg-deb13, hg-sandbox and hg-u24 6.8, with probes for D14
    option (b) in runs 3-5; every boot recovered by itself (SSH back in
    20-21 s, 104 s with the 90 s hang, 195 s in run 1's deadlock);
  - 1c (the watcher's unit) on systemd 255, 257, 259; 1d (fixed paths)
    on hg-sandbox.
- The boot split (D14) is accepted as the direction and written into
  step 5 (Reboot while armed), with step 7's crash cases.
- `zig build test` passes.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.
Relevant now:

- **In v0.1.0-alpha.1 (fixed on `main`, ships in v0.2.0,
  `docs/releases/v0.2.0.md`):** `hostgraph recover` can remove the
  pending marker of a rollback that is still running (a manual recover
  during a rollback, or a reused pid after a power loss during a
  boot-time resume); if that rollback is then interrupted, nothing
  resumes it.
- The boot unit has no start timeout yet (phase 2): a recovery that
  hangs hangs every boot. The test machines have no console and no GRUB
  menu, so `hostgraph.norecover` cannot be used there; step 5 adds the
  timeout, the attempt mark and the split.
- A killed supervisor leaves its empty cgroup
  (`/sys/fs/cgroup/hostgraph/<txid>`); step 3 makes the rollback remove
  it.
- `test/goal/lockout.sh`'s safety net is transient: a power cycle
  mid-run would boot with the session's ufw rules. It needs a
  persistent boot-time heal before its next run (spec -> Risky work).
- Kernel modules, mounts and tc qdiscs are not rolled back; leftover
  background processes keep a session open; `docker run` containers
  are dockerd's. Network, `rollback.sh` and `syncfs` limits as in
  `docs/rollback.md`.

## Half-done

Nothing. The test machines are clean (leak checks clean with the spike's
per-boot ignore list; no pending markers; hg-u24 on its default 6.8).
The 1b runs' files are kept on the machines in
`/var/tmp/hg-spike/1b-runs/` (not in git).

## Next

1. The maintainer's answers to the step 1 report (its Questions).
2. Phase 3 from step 2 as approved, with D13, D14 and D17 as decided
   then. Step 5's boot split lands with its scenarios; moving phase 2's
   resumed rollbacks to the split is its own commit, gated by step 7's
   crash tests on all four targets.

## Questions

In the report (`docs/phases/phase-3.md` -> Report (step 1) ->
Questions): invariant 5's new text; D13's choices; D14's proposals (the
attempt mark's retry rule, the per-call limits, the late unit's
position, the exception test for forcing in the late part, the link
fallback for systemd 255); the watcher's unit properties and the
fixed-path rule; D17's remaining details; whether the same-content rule
becomes global; when `lockout.sh` gets its persistent net. Also: a
Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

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
