# Handoff

## Phase

Phase 3: steps 1–4 are done. Step 5's first half (the boot split) is
implemented and was tested on the matrix and across real reboots on
hg-sandbox; it now waits for the maintainer's review. Step 5's second
half (`try`, `confirm`, the deadline, the watcher) has not started. Phase 2
is done. v0.1.0-alpha.1 is published on GitHub
(github.com/hostgraph/hostgraph) by the maintainer, and its tag stays
where it is.

## Works

- Phases 1 and 2 as documented: `trace`, `begin`/`end`/`checkpoint`,
  `list`, `show` (`docs/events.md`). Rollback covers files, packages,
  units, kernel parameters, the network, the risk zone and directories the
  session created, with the WAL and `rollback.sh` (`docs/rollback.md`,
  `docs/path-classes.md`).
- Step 2: `/var/lib/hostgraph/**` is class `hostgraph`. The boot units
  use their own copy of the binary (`recover-bin`).
- Step 3: rollback stops what a session left running (`rb-leftover`,
  `-resume`). Exit 3 with leftovers follows the two-check rule
  (provisional conflicts by object).
- Step 4: `rollback --unattended`. The access table (D17) is in
  `docs/path-classes.md`.
  - Pending runs that stop record `needs_person`.
  - Another rollback running: exit 5, retried.
  - dpkg busy: the package part is left.
  - Scenarios `rb-unattended`, `-dpkg`, `-access-pkg`, `-accounts`,
    `-busy`, `-hang`, `rb-pending-stops`.
- **Step 5, first half: the boot split** (`docs/rollback.md` -> The boot
  split; pure rules in `src/rollback/bootsplit.zig`). Every rollback
  resumed at boot runs in two parts of the same rollback transaction.
  - **Early part** (`hostgraph-recover.service`, before `sysinit.target`,
    `TimeoutStartSec=90`):
    - the file plan, which stops itself at 75 s;
    - calls to systemd that never wait;
    - marks `early` and `files_done`;
    - a retry rule: a timeout is never run early again, a kill is retried
      once.
  - **Late part** (`hostgraph-recover-late.service`, after
    `basic.target`, nothing waits for it):
    - units, packages and checks;
    - each waiting call has a 30 s limit ("not finished", not failed);
    - restarts only of units that ran with the session's files;
    - the late recheck of the early part's steps (same content: done;
      else left as "changed after the rollback put it back");
    - the `rollback.sh --pending` fallback when the binary is gone.
  - Invariant 5 in `CLAUDE.md` has the final text.
  - Hidden test options: `recover --test-early-steps=N`, `rollback
    --test-ssh-units`, `--test-sshd-config` (`CLAUDE.md` -> Testing).
  - Scenario `rb-bootsplit`. Phase 2's resume scenarios go through both
    parts.
  - `test/boot/split.sh` passed across real reboots on hg-sandbox (ssh
    socket moved, a firewall unit), and so did the ssh reload under socket
    activation (`docs/notes.md` -> The boot split across real reboots).
- **Verified:**
  - `test/remote.sh all` green with the boot split, leak checks clean:
    - hg-sandbox: 97 pass;
    - hg-deb13 and hg-u24: 95 pass, 2 skip;
    - hg-u24@5.15: 94 pass, 3 skip (kernel features).
  - `zig build test` passes.
  - Crash test on hg-deb13 (`test/crash/rollback-crash.sh hg-deb13`,
    defaults), all identical to the reference:
    - 13 failpoints (also `pkg-*`, units, net, sysctl);
    - 20 random crashes recovered (1 rerun);
    - 3 no-binary runs finished by `rollback.sh --pending` in the late
      unit;
    - no failures.
    The early unit took 0.1–6.5 s (`unit_s` measures the early unit
    only).
- A safety net for host firewall tests (`test/e2e/bootheal.sh`).
- The leak check covers both boot units, the boot unit's binary, armed
  nets and `/var/lib/hostgraph-testpkgd`.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.
Relevant now:

- **`rollback.sh --pending` restarts nothing.** It now runs in the late
  unit, after services have started, but it still skips restarts at
  boot. A unit that started with the session's files (e.g. a firewall
  loaded from them) is not restarted when the binary is gone. The spec
  requires that restart (step 5, "Without the binary"). The crash
  workload has no such unit, so the no-binary runs could not show it.
  Open.
- Without the binary, access comes back only in the late part: the
  early unit no longer falls back to `rollback.sh`.
- Not run at a real boot:
  - the 75 s / 90 s hang path with the real binary (covered by spike 1b
    and `--test-early-steps`; a hang boot needs its own go);
  - the late part's access-first restarts and forced recheck (the ssh
    boot case finished in the early part);
  - `test/crash/reboot-units.sh` since its changes for the two units and
    nobin.
- Step 7's gate for the resumes commit (crash tests on all four
  targets) is open: only hg-deb13 ran.
- `bootheal.sh` has not been tested at a real boot: it rewrites the host's
  ufw config at boot, so it needs a go.
- Not rolled back: kernel modules, mounts, tc qdiscs. `docker run`
  containers are dockerd's.
- Masking the test sshd across a reboot was not run. The early part's
  unmask is covered without a reboot (rb-units, case 4).

## Half-done

Nothing. The test machines are clean.

## Next

1. The maintainer's review of step 5's first half (report in the
   conversation; spec -> step 5, "Implemented" and "Run").
2. The `rollback.sh --pending` restarts (Does not work), with a
   no-binary crash iteration that shows them.
3. Step 5, second half: `try`, `confirm`, the deadline and the watcher
   (spec -> step 5). This includes the watcher's retry after exit 5 and
   its wall cadence.
4. Step 6, health checks (D16).

## Questions

- The `rollback.sh --pending` restarts: in the late unit, restart each
  active unit behind a file this run restored (the binary's rule
  without `files_done`: no monotonic mark in the script). Or leave it,
  since a missing binary is rare?
- When to test `bootheal.sh` at a real boot.
- The watcher's retry and wall cadence for deferred unattended rollbacks
  (exit 5), to be decided with the watcher.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes to GitHub from another clone):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix
test/crash/rollback-crash.sh hg-deb13     # crash test (crashes the machine)
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh reload          # no reboot
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh arm ssh|fw      # crashes the machine; then `check`, `cleanup`
```

Risky runs (reboots, SSH cut) need an agreed time and a "go", and must
be recoverable by a power cycle from the provider's panel (no console):
`docs/phases/phase-3.md` -> Risky work.
