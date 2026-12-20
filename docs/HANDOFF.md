# Handoff

## Phase

Phase 3: steps 1–4 are done. Step 5's first half, the boot split, is
done; D24 (package files from the kept `.deb`, no reinstall) is
implemented, documented and passed its scenarios and the matrix (see
Works). Step 5's second half (`try`) is partly written (see Half-done).
Phase 2 is done. v0.1.0-alpha.1 is published on GitHub by the
maintainer; its tag stays where it is.

## Works

- Phases 1 and 2 as documented (`docs/events.md`, `docs/rollback.md`,
  `docs/path-classes.md`). Steps 2–4: the class `hostgraph`, the boot
  unit's binary, leftovers stopped, `--unattended` (D17). Test hooks
  only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **The boot split** (`docs/rollback.md` -> The boot split, A pending
  run that stops): R1, R2' (at most two reboots, `stepped`,
  `rebooted`), R3, R4, R5 (a failed step or a passphrase prompt blocks
  the reboot; a package file that cannot be taken from its `.deb` does
  not). Results: `docs/notes.md` -> The boot split, and the crash test
  on 0943428.
- **D24** (`docs/rollback.md` -> Packages):
  - Session end keeps the `.deb` (version before) of a package whose
    files were not all saved and records each unsaved path's member
    (`packages.debs[].members`, `paths`), through one mapping between a
    live path and a member (`src/pkg/member.zig`: merged-/usr aliases,
    diversions, hard links), which `ownedPaths` uses too.
  - The rollback puts such a file back from its member when the
    original's size and mtime are the member's (content from the
    member, metadata from the record; a temp name and a rename), else
    "not the package's version" (left, exit 4). Listed apart as
    "restored from the package archive" (report, `--json`
    `from_package`, the rollback's `meta.json`, `show`); alone it is
    exit 0. The outcome rule: a failed read of the `.deb` or a write
    error is a failed step; missing or wrong material (no `.deb`, a
    damaged one, a missing member, failing `dpkg-deb`) is "cannot be
    done", left and reported.
  - At boot the early part leaves those steps (and their directories'
    times and flags) to the late part.
  - rollback.sh does the same (`dpkg-deb --fsys-tarfile | tar -x` of
    exactly the members, hashed, synced).
  - The rollback's end keeps the `.debs` of the versions it took away
    whose files it could not save (apt's cache, else a download: 60 s
    each, 120 s in all; at boot the cache only), so a rollback of it
    puts them back (`rb-pkg-rbrb`, binary and its own rollback.sh).
  - Scenarios: `rb-pkg-alias`, `-divert`, `-hardlink`, `-statoverride`,
    `-cap`, `-notpkg`, `-damaged` (also in the late part: exit 4, no
    reboot, no person), `-rbrb`, `-leftover`, `-upgrade`, `-admin`,
    `-remove`, `-nodeb`, `-install`, `-conflict`.
  - Findings and results with commits: `docs/notes.md` -> D24
    implemented.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.

- The names of a hard link put back from a `.deb` are separate copies
  (reported); derived files (`ld.so.cache`, ...) over the copy limit
  are not rewritten (no maintainer script runs).
- A rollback finished by `rollback.sh` cannot be rolled back (refused,
  exit 2: the script keeps no log).
- `rb-leftover` case 6 is flaky (1 in 4): a dry run's verdict on a file
  a leftover process keeps writing depends on timing.
- No scenario makes rollback.sh's boot_end hit a failed link (`U_FAIL`).
- The boot reads paths before sshd that D17's forced table lacks (a list
  for the maintainer, no code yet).
- Not rolled back: kernel modules, mounts, tc qdiscs.

## Half-done

- **`try`** (step 5, second half), committed but incomplete:
  - written: `src/try/*`, `src/linux/sockdiag.zig`; wired: `hostgraph
    try` (supervise.zig), arming in session.zig, `_watch`, `recover
    --armed`; session end's downloads bounded and cancelled by a
    rollback (`rollback-started`); `docs/try.md` (deadline, fetch
    limits);
  - not written: `hostgraph confirm`, the boot units for `armed/`, the
    watcher's end snapshots, e2e scenarios (including a `try` whose
    session end hangs in a download and rolls back at its deadline,
    with the measured lateness), step 6 (health checks).
- The crash test of D24's commit runs with step 7's crash tests
  (condition 9).

## Next

1. `try` through step 6 (`docs/phases/phase-3.md` -> 5, 6); stop with
   real output on hg-sandbox.
2. Step 7: crash tests on all four targets, D24's extraction steps
   included: the crash test's session (`test/crash/node.sh`) upgrades
   under the default copy limit, so it has no extraction step yet; it
   needs a variant with `--max-copy-size` below big.bin's 2 MiB.

## Questions

- Whether the hash of an unsaved original should be recorded at
  capture (an exact test instead of size and mtime): an open schema
  question (D24 condition 4).
- Hard links from a package archive: a file with several names before
  the session, put back from its kept `.deb`, comes back as separate
  copies, reported, exit 0. Whether that stays exit 0.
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
