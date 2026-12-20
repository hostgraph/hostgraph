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
- Matrix results with commits: `docs/notes.md` (the last: 4da4bae, green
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
- Writing `rollback.sh` is superlinear in plan steps (12000 pairs of
  linked files: 16 s; `docs/notes.md` -> Four items before `try`).

## Half-done

- **`try`** (step 5, second half), committed but incomplete:
  - written: `src/try/*`, `src/linux/sockdiag.zig`; wired: `hostgraph
    try` (supervise.zig), arming in session.zig, `_watch`, `recover
    --armed`; session end's downloads are bounded and cancelled by a
    rollback (`rollback-started`); `docs/try.md` (deadline, lateness);
  - written: `hostgraph confirm` (`src/cmd/confirm.zig`: the login
    rules, the running root, `--from-any`), the arbiter
    (`record.appendUnless`: `confirmed` only without `expired`, and the
    reverse; `rollback --unattended` changes nothing for a confirmed
    `try`). Smoke-tested by hand on hg-sandbox (`docs/notes.md` -> Four
    items before `try`): a confirm from a new SSH login, and an expiry.
    No scenario yet; `confirm TX` after the rollback says "not waiting"
    instead of "too late" (it reads only the armed markers);
  - not written: the boot units for `armed/`, the
    watcher's end snapshots, e2e scenarios, step 6 (health checks).
    One of the scenarios is a `try` whose session end hangs in a
    download and rolls back at its deadline, with the lateness measured.

## Next

1. `try` through step 6 (`docs/phases/phase-3.md` -> 5, 6), including
   the hung-download deadline scenario; stop with real output on
   hg-sandbox.
2. Step 7: crash tests on all four targets. The gate includes a variant
   with `--max-copy-size` below big.bin's 2 MiB, so that the crash test
   has extraction steps (`test/crash/node.sh`).

## Questions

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
