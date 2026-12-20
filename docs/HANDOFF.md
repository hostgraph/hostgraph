# Handoff

## Phase

Phase 3: steps 1–4 are done. Step 5's first half (the boot split) and
D24 (package files from the kept `.deb`, no reinstall) are done and
accepted. The four items asked for before `try` are done: links of one
file, one clock for the session end and the rollback's end, the failed
half of the outcome rule, and the lock during the rollback's end
download. Step 5's second half (`try`) is partly written (see
Half-done). Phase 2 is done. v0.1.0-alpha.1 is published on GitHub by
the maintainer; its tag stays where it is.

## Works

- Phases 1 and 2 as documented (`docs/events.md`, `docs/rollback.md`,
  `docs/path-classes.md`). Steps 2–4: the class `hostgraph`, the boot
  unit's binary, leftovers stopped, `--unattended` (D17). Test hooks
  only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **The boot split** (`docs/rollback.md` -> The boot split, A pending
  run that stops): R1, R2' (at most two reboots, `stepped`,
  `rebooted`), R3, R4, R5. Both halves of the outcome rule are run:
  - a failed extraction step (failpoints `boot-ext-eio`,
    `boot-ext-enospc`; a real ENOSPC on a full `members/`) interrupts
    the rollback: exit 1, `needs_person` `exit_code=1`, the marker
    removed, no reboot (`rb-pkg-failed`, binary and `rollback.sh
    --pending`);
  - missing or wrong material is "cannot be done": exit 4, no reboot,
    no person (`rb-pkg-damaged`).
  - Results: `docs/notes.md` -> The boot split.
- **D24** (`docs/rollback.md` -> Packages): session end keeps the
  `.deb` of a package whose files were not all saved, with each unsaved
  path's member (`src/pkg/member.zig`). The rollback puts such a file
  back from its member when size and mtime match ("restored from the
  package archive", exit 0), else "not the package's version" (exit 4).
  rollback.sh does the same. Scenarios `rb-pkg-*`.
- **Hard links** (`docs/rollback.md` -> Plan): the names of one
  pre-session file come back as one inode. The first name is put back;
  the others are links to it, in any directory, package files included
  (binary and rollback.sh; `rb-hardlink`, `rb-pkg-hardlink`,
  `rb-script`). A file whose names are not all one inode afterwards is
  listed apart, exit 0, in the report, `--json`/`meta.json` `links` and
  `show`. This covers a name the log never mentions and a link that
  could not be made.
- **One clock** for everything at the session end and the rollback's end
  (`src/pkg/debs.zig` `Clock`): the `.deb` copy (a hard link from apt's
  cache where possible), its hash, the member passes and the downloads.
  A deadline rollback's maximum lateness and the 8 s grace are in
  `docs/try.md` -> How late a deadline rollback can be.
- **The rollback's end keep** runs after the summary and the marker's
  removal. dpkg's locks and the state dir's lock are released first
  (`keeping` holds the pid), so `list`, `show`, another rollback, apt
  and dpkg run during its download (`pkg-fetch-cancel` part 2). Only
  `--script` of that rollback refuses. A rollback of it cuts the download
  (part 3).
- **Writing the plan and `rollback.sh` is linear** in the steps (indexes
  in the model, the plan's merge and the script's render): 1.7 s for
  36003 steps, was 16 s (`docs/notes.md` -> Four items before `try`).
- Matrix results with commits: `docs/notes.md` (the last: 6a2308a, green
  on all four targets).

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.

- Derived files (`ld.so.cache`, ...) over the copy limit are not
  rewritten after a package file is put back from its `.deb` (no
  maintainer script runs).
- A name of a file that the log never mentions is not linked again
  (listed apart, exit 0).
- A rollback finished by `rollback.sh` cannot be rolled back (refused,
  exit 2: the script keeps no log). Going further back (`rollback
  SESSION` after a script-finished `--to`) works (`rb-checkpoint`).
- `rb-leftover` case 6 is flaky (1 in 4): a dry run's verdict on a file
  that a leftover process keeps writing depends on timing.
- No scenario makes rollback.sh's boot_end hit a failed link (`U_FAIL`).
- The boot reads paths before sshd that D17's forced table lacks (a list
  for the maintainer, no code yet).
- Not rolled back: kernel modules, mounts, tc qdiscs.
- A deadline rollback that had to kill the supervisor (B's bound) rolls
  the session back as a crashed one, and the crashed-session rule skips
  every file the session's last command wrote ("changed at or after the
  session's last event, which changed it too"): exit 4, the file stays.
  Waiting for the maintainer (Questions); `try-bound` fails on it.

## Half-done

- **`try`** (step 5, second half), committed as intermediate work (A
  and B not accepted; `try-bound` red):
  - committed before: `src/try/*`, `src/linux/sockdiag.zig`, `hostgraph
    try`, arming, `_watch`, `recover --armed`, `hostgraph confirm`;
  - **the decision** (`src/try/decision.zig`, `docs/try.md` -> The
    decision): one `<txdir>/decision` per try, a synced temp linked to
    its name, the directory synced, before anything acts; taken by
    `confirm`, the watcher, the backstop and `rollback --unattended`;
    the loser says "too late: rolled back at ..." (confirm, exit 2) or
    "was confirmed at ..." (watcher); a follower finishes what a killed
    decider left (`recovered`), and leaves it to a decider that still
    runs. A person's rollback of an undecided armed try is refused.
    Scenarios `try-decision-kill` (pass on hg-sandbox) and `try-race`
    (200 rounds, `# timeout: 1500`, a per-scenario timeout in run.sh);
  - **the bound** (B, `docs/try.md` -> How late a deadline rollback can
    be): 60 s; the supervisor killed after 30 s, the session then a
    crashed one (`supervisor_killed`; `final` events of a transaction
    still `running` ignored). `try-bound` (`--test-hang-end
    before-finals|after-finals`): the bound holds (30 s), the step is
    skipped (Does not work);
  - a rollback writes the session's `rollback.sh` when it is missing,
    before its marker names it; temp names per process;
  - `recover --install-unit` installs the backstop units too (so the
    leak check's baseline has them);
  - not written: the boot units for `armed/` (a crash after a decision
    is followed by `rollback --unattended boot`, tested, but nothing
    runs it at boot yet), the watcher's end snapshots, the scenarios in
    a network namespace, step 6 (health checks).

## Next

1. The maintainer's answer on B's crashed-session skip; then
   `try-bound` green, the matrix, a commit of A, B and the script fix.
2. `try` through step 6 (`docs/phases/phase-3.md` -> 5, 6): the boot
   units for `armed/`, end snapshots, scenarios in a network namespace.
3. Step 7: crash tests on all four targets. The gate includes a variant
   with `--max-copy-size` below big.bin's 2 MiB, so that the crash test
   has extraction steps (`test/crash/node.sh`).

## Questions

- B: how a deadline rollback that killed the supervisor judges the
  session's last writes (recommended: the stop's end as the session's
  end; see the report). Related: the same skip for a `try` whose
  supervisor crashed (power loss), rolled back at boot.
- Whether a person's `hostgraph rollback TX` of an armed, undecided
  `try` should take the decision (`expired`) instead of being refused.

- Whether the hash of an unsaved original should be recorded at
  capture (an exact test instead of size and mtime): an open schema
  question (D24 condition 4).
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
