# Handoff

## Phase

Phase 3: steps 1–4 are done. Step 5's first half, the boot split, is
implemented in its redesigned form (R1, R2', R3–R5,
`docs/rollback.md` -> The boot split) and documented; its real boots on
hg-sandbox, `test/remote.sh all` and the crash test are the next runs.
Step 5's second half (`try`) is partly written (see Half-done). Phase 2
is done. v0.1.0-alpha.1 is published on GitHub by the maintainer; its
tag stays where it is.

## Works

- Phases 1 and 2 as documented (`docs/events.md`, `docs/rollback.md`,
  `docs/path-classes.md`). Steps 2–4: the class `hostgraph`, the boot
  unit's binary, leftovers stopped, `--unattended` (D17).
- **The boot split** (`docs/rollback.md` -> The boot split, A pending
  run that stops):
  - The early part (`recover --boot`) runs the file plan with the
    enablement links as files (before the plan's one directory-times
    step); its only systemd call is the reboot request.
  - R2': a boot in which the rollback changed a file, link or package
    (`stepped`) reboots, at most twice (`rebooted` holds the boots); the
    rollback ends in the first clean boot. After two reboots a boot that
    changed something again ends it: exit 4, `needs_person`
    `reason=limit`, the marker removed.
  - R5: only a failed step, a failed reinstall or a passphrase prompt
    (`bootsplit.needsPassphrase`, 26 shared cases) blocks the reboot.
  - Reinstalls: done after the reboot only where the path equals the
    reinstall part's `final` record; rollback.sh makes no file pass after
    its reinstall's reboot and says so.
  - Same content with other times is "already as the rollback wants it"
    in every pass, binary and script; not a change for R2'.
  - `/etc/fstab` and `/etc/crypttab` are D17 access objects.
  - Test hooks: the failpoints `early-slow:MS`, `early-hang:N`,
    `boot-passphrase` (no separate options).
- Verified: `zig build test`; e2e on hg-deb13 (11 scenarios incl.
  rb-bootsplit cases 1–11, rb-pkg-upgrade, rb-script with the
  same-content cases, rb-units, rb-crypttab, rb-pending-stops; a full
  run of 96 passed on the tree just before the script's same-content
  rule). None of this is a release result: the real boots and the
  matrix have not run on the committed tree yet.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.

- The test hooks (`--test-*`, the failpoints) are compiled into every
  build, release builds included (v0.1.0-alpha.1's binary too). Proposal
  waiting: a build option `-Dtest-hooks`, on for `remote.sh`, off for
  `scripts/release.sh`.
- No scenario makes rollback.sh's boot_end hit a failed reinstall or a
  failed link (`PK_FAIL`, `U_FAIL`); the binary's equivalent is covered.
- The boot reads paths before sshd that D17's forced table lacks (a list
  for the maintainer, no code yet).
- Not rolled back: kernel modules, mounts, tc qdiscs.

## Half-done

- **Boot split runs owed**, in this order, on the committed tree:
  - real boots on hg-sandbox with `test/boot/split.sh`: `guard-test`
    first and alone (the boot-loop guard: a test unit that holds both
    boot units from the fifth boot since `arm`), then ssh, fw, mask,
    netplan, netplan-slow, hang-slow, hang-kill, hang-held,
    recheck-session (a), stopwrite (b), recheck-other (c), `reload`;
    `test/crash/reboot-units.sh` nobin early;
  - `test/remote.sh all`, the crash test on the four targets.
  `split.sh` (cases a–c, the guard), `node.sh` and `reboot-units.sh`
  (`ready` on the rollback's end state, the reboots from `boots=`) are
  written and not yet run at a real boot.
- **`try`** (step 5, second half), not committed:
  - written: `src/try/*`, `src/linux/sockdiag.zig`;
  - wired: `hostgraph try` (supervise.zig), arming in session.zig,
    `_watch`, `recover --armed`; `try` prints one line when a disk may
    wait for a passphrase;
  - not written: `hostgraph confirm`, the boot units for `armed/`, the
    watcher's end snapshots, e2e scenarios, `docs/try.md` (with the boot
    limits), step 6.

## Next

1. The boot split's runs (Half-done), stopping at the first surprise.
2. Commit after a green `test/remote.sh all`.
3. `try` through step 6; stop with real output on hg-sandbox.

## Questions

- `-Dtest-hooks` (Does not work).
- `recover --test-early-steps=N` and `recover --test-no-reboot` are
  still options of their own (on `recover`, which has no failpoints):
  fold them into the failpoints too?
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix
test/crash/rollback-crash.sh hg-deb13 [RANDOM [NOBIN]]   # crashes the machine
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh arm CASE   # then: ready (poll), check, cleanup
ssh hg-sandbox bash /root/hostgraph/test/crash/reboot-units.sh arm bin|nobin early|late   # then: ready, check, cleanup
```

Risky runs must be recoverable by a power cycle (no console):
`docs/phases/phase-3.md` -> Risky work.
