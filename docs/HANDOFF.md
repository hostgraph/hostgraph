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

Nothing. The test machines are clean. The spike 1b leftover
`/var/lib/hostgraph-testpkgd` was removed from hg-sandbox, hg-u24 and
hg-deb13. The spike's put-back now removes it.

## Next

1. Step 5, first half (`test/spike/late-unit.sh drive hg-sandbox` is the
   dummy-unit boot check, written, not run yet):
   - the dummy-unit boot check on hg-sandbox (D14 late unit, link
     fallback);
   - the boot split;
   - phase 2's resumes moved onto it, in their own commit;
   - the two boot scenarios;
   - `test/remote.sh all`;
   - the crash test on hg-deb13.

   Then stop and report, with the final invariant 5 text. Reboots on
   hg-sandbox are approved for that half under the spec's conditions
   (spec -> Risky work); any other reboot or SSH cut needs a go.

## Questions

- When to test `bootheal.sh` at a real boot.
- What an unattended rollback does when refused (another rollback
  running, dpkg/apt running, another session in the state dir running:
  exit 2); `rollback.sh --pending` does not force access objects.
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
