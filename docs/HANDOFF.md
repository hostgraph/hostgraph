# Handoff

## Phase

Phase 3: step 1 is accepted, with the maintainer's answers written into
the spec (`docs/phases/phase-3.md`). Steps 2 (fixed paths, the boot
unit's copy of the binary) and 3 (rollback stops what a session left
running) and 4 (unattended rollback, `rollback --unattended`) are done.
Step 5's first half (the boot split) is next, followed by a review stop. Phase 2 is done.
v0.1.0-alpha.1 is published on GitHub (github.com/hostgraph/hostgraph)
by the maintainer; its tag stays where it is.

## Works

- Phases 1 and 2 as documented: `trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (`docs/events.md`); rollback of files, packages, units,
  kernel parameters, network, the risk zone and directories the session
  created, the WAL, `rollback.sh` and the boot unit (`docs/rollback.md`,
  `docs/path-classes.md`).
- **`recover` takes the rollback lock first.** Scenario
  `rb-recover-live`; fix in `docs/releases/v0.2.0.md`.
- **Step 2:**
  - `/var/lib/hostgraph/**` is class `hostgraph`: guarded at capture
    whatever `--state-dir` is, never restored, record-only
    (`pathutil.isOwn`).
  - `show` lists `run-config` in its flat list. The alpha.1 bug was
    reproduced on hg-sandbox with the alpha.1 build.
  - The boot unit tries its own copy `/var/lib/hostgraph/bin/hostgraph`
    first, then the installing binary, then `rollback.sh`. Each binary
    is checked with `--version` first.
  - Every rollback and `recover --install-unit` writes the copy. A newer
    trusted copy is kept, except under `--install-unit`.
  - Scenario `recover-bin`.
- **Step 3** (`src/rollback/leftovers.zig`, `stopThenResume` in
  `src/cmd/rollback.zig`, `docs/rollback.md` -> What the session left
  running):
  - The stop is logged first, then the processes are stopped by pidfd
    and `cgroup.kill`.
  - The session ends with `leftovers_stopped`, and the rollback plans
    from the finished log.
  - A crashed session's processes are stopped and its cgroup removed.
  - Scenarios `rb-leftover` and `rb-leftover-resume` (failpoint
    `after-stop`, then `recover`).
- **Step 4** (`docs/rollback.md` -> Unattended rollback, access table in
  `docs/path-classes.md`): scenarios `rb-unattended`, `-dpkg`,
  `-access-pkg`, `-accounts`. The ssh reload's decision is unit-tested
  only; no scenario reloads the host's sshd (step 5's scenario 1 does).
- **Verified:** `test/remote.sh all` green on all four targets with steps
  2-4: 86-89 pass, skips only for kernel features, leak checks
  clean. `zig build test` passes.
- **Persistent safety net for host firewall tests** (`test/e2e/bootheal.sh`,
  used by `rb-net-ufw` and `test/goal/lockout.sh`). Checks so far:
  - its unit, started by hand on hg-sandbox;
  - `rb-net-ufw`, passing;
  - a lockout rehearsal with nothing cut.
- The leak check now also covers the boot unit's binary, armed nets and
  `/var/lib/hostgraph-testpkgd`.
- Step 1's spikes and runs: numbers in `docs/notes.md` -> Phase 3 step
  1, report in the spec.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.
Relevant now:

- The boot unit has no start timeout yet (phase 2): a recovery that
  hangs, hangs every boot. Step 5 adds the timeout, the attempt mark
  and the split.
- The nobin modes of `test/crash/node.sh` and `test/crash/reboot-units.sh`
  now also delete the boot unit's copy. Neither change has been run;
  step 5's crash test on hg-deb13 will run the first.
- `bootheal.sh` has not been tested at a real boot (it rewrites the
  host's ufw config at boot: needs a go).
- Kernel modules, mounts and tc qdiscs are not rolled back. `docker run`
  containers are dockerd's.

## Half-done

Nothing of product code. The test machines are clean. Step 5's
dummy-unit boot check ran once on hg-sandbox (spec -> step 5, Late,
"Checked"; `docs/notes.md` -> The dummy-unit boot check): A and B hold,
C held with a deviation (the reload fails the boot's queued start job of
the removed unit, "Failed to start" in the journal, nothing ran; `stop
--no-block` then exits 5, not loaded). Reported to the maintainer before
any further reboot. The boot split itself is not started.

## Next

1. The maintainer's word on the dummy-unit check's deviation.
2. Step 5, first half:
   - the boot split (90 s timeout, attempt mark and retry rule as a pure
     function, the SIGTERM record, early/late parts, the late unit);
   - phase 2's resumes moved onto it, in their own commit;
   - the two boot scenarios (scenario 1 needs hidden test options for
     the ssh unit names and sshd config path, so `sshReload` runs on the
     test sshd, never the host's);
   - `test/remote.sh all`; the crash test on hg-deb13.

   Then stop and report, with the final invariant 5 text. Reboots on
   hg-sandbox are approved for that half under the spec's conditions
   (spec -> Risky work); any other reboot or SSH cut needs a go.

## Questions

- The dummy-unit check's deviation (above): continue with the split as
  specified, the early part counting "not loaded" as nothing to stop?
- Exit 3 of a rollback with leftovers now comes after they were stopped
  ("nothing else was changed"): conflicts can only be judged from the
  finished log.
- What an unattended rollback does when refused: another rollback
  running, dpkg/apt running outside the session, or **any** other open
  session in the state dir (exit 2). Step 5's watcher needs a rule
  (retry on the backstop's next run?).
- `rollback.sh --pending` does not force access objects, and stops
  (exit 3, marker kept, every boot) on a package database conflict that
  the binary's unattended run had gone past.
- Untested: the unattended 30 s unit-stop limit and its SIGKILL (no
  scenario has a unit whose stop hangs).
- When to test `bootheal.sh` at a real boot.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes to GitHub from another clone):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix
test/crash/rollback-crash.sh hg-deb13     # crash test (crashes the machine)
test/spike/boot-drive.sh ALIAS prepare plain|hang|split   # spike 1b; `reboot` only after a go
```

Risky runs (reboots, SSH cut) need an agreed time and a "go", and must
be recoverable by a power cycle from the provider's panel (no console):
`docs/phases/phase-3.md` -> Risky work.
