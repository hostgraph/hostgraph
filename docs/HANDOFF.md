# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7's runs are accepted; it
closes with the four points of the maintainer's review of it (Half-done).
Step 8 is prepared, none of it has run.
v0.1.0-alpha.1 is published on GitHub by the maintainer; its tag stays
where it is. This clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and phase 3 steps 1–6 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **"Could not look" is not "is not there"** in capture: every look that
  fails returns its errno, one function (`Call.answer`) decides: the call
  goes on, goes on as `uncaptured`, or fails with EIO (`docs/events.md` ->
  When the supervisor cannot look; `look-fewfds`, `look-limits`,
  `look-fuse` with a real user's FUSE mount).
- **An object that cannot be read when it is judged** gets no line in
  `end_state` and is a conflict in that run only; unattended, the read is
  tried again for up to 30 s first (binary and `rollback.sh`;
  `rb-unread`). The same in the rollback's steps, all looks of
  `exec.zig`, `live.zig`, `endstate.zig` and `from.zig` gone through once
  (`docs/notes.md` -> Looks the rollback swallowed): a directory that
  cannot be listed is a conflict, not an empty one.
- **An unattended rollback goes on without an unreadable `end_state`**
  (`docs/rollback.md` -> The session's end; `rb-end-unread`): by the
  `final` events where these say all, else every object that is not its
  original is a conflict, access objects and the network forced, exit 4.
  By hand refused.
- **Hostgraph's own files that cannot be read**: only `ENOENT` is absent
  (`src/own.zig`, `src/pending.zig`). By hand refused by name; unattended
  tried again for 30 s, then per file as the table in `docs/notes.md`
  says. `confirm` promises only what is secured. `try-unread-*`,
  `rb-own-files`, `rb-external` 4b.
- **A large rollback starts fast and in little memory**: steps are found
  by path, files are read by several threads and judged by one
  (`src/rollback/hashpool.zig`), hashes of the judging pass are used again
  for the check of the plan. Numbers: `docs/notes.md` -> The pass that
  judges ... The early part's deadline counts while it judges.
- **The session's end is one file per session**, `end_state` in its
  transaction directory (`src/rollback/endstate.zig`, `script.sh`): E,
  what the session left or that a change is not its own per object,
  directory times. Added to only; the first line of an object stands,
  whoever writes it. L, the event `left`: when the session's command
  ended, what it left running (`docs/rollback.md` -> The session's end).
- **A run that changed nothing leaves no marker** (`settle`
  in `src/cmd/rollback.zig`); unattended, a machine's error is retried
  (exit 5). `rb-marker-unchanged`.
- After a reboot the session's runtime state is reported, and is no
  exception (`rb-reboot-state`). A crashed session that changed the
  network, in its own boot: binary and `rollback.sh` end with 4
  (`rb-net-iptables`).
- `rollback.sh` and the binary run whatever does not conflict
  (`rb-skip-only`). An object is the session's by proof
  (`identity-proof`). The generator: `test/e2e/gen-end.py`.
- A rollback goes on from an incomplete one straight to its target
  (`src/rollback/from.zig`, `from.jsonl`; `docs/rollback.md` -> Chains;
  `rb-incomplete`, `rb-incomplete-sh`).
- Verified on all four targets with the same `src/` and `test/`
  (`docs/phases/step-7-transcript.txt`, `docs/notes.md` -> The runs that
  close step 7): the whole matrix, green (skipped only what a kernel
  lacks); step 7 in full, 223 crashes, none failed; `end-record.sh` across
  real reboots. The unit tests at every commit.

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- `rollback --dry-run` names no restart ("decided after the files");
  `--no-units` lists them without doing them (3b, step 16a).
- Somebody else's edit, made while the session's command runs, to an
  object the session changed counts as the session's (`docs/rollback.md`
  -> Limits). `rollback.sh` saves nothing it overwrites, and a file over
  `--max-copy-size` is not saved by the binary either.
- An armed `try` at boot without a working binary is not rolled back
  (accepted for 3a, design review before v0.2.0).
- The ssh check's no-IPv6 path is verified only by a unit test (Q3,
  step 8).
- Derived files over the copy limit are not rewritten after a package
  file is put back from its `.deb`; a file name the log never mentions
  is not linked again; a rollback finished by `rollback.sh` cannot be
  rolled back; kernel modules, mounts, tc qdiscs are not rolled back.
- A supervisor that survives SIGKILL defers the deadline's rollback; no
  scenario covers it. A health-check run blocks the watcher's loop
  (bounded). The banner probe counts toward OpenSSH's
  `PerSourcePenalties`. A real outage during keystroke chaff is seen by
  unacked output (90 s), not keepalive.
- `rollback.sh` with its session's `end_state` unreadable stops (two
  faults: that file and no usable binary).
- `rollback.sh` is too slow for a very large session (a distribution
  upgrade, 55 000 to 100 000 steps): hours of checking before its first
  change (`docs/notes.md`). The binary takes minutes.
- On a filesystem whose statx does not report the immutable and append-only
  bits (not ext4, XFS, btrfs), a file whose content cannot be read is
  refused by the steps that need them, also with `--force`.

## Half-done

Step 7's closing points: 1 to 3 are in the code, reviewed, with unit tests
and the changed scenarios green (`rb-end-unread`, `rb-unread`, `rb-blob`,
`rb-marker-unchanged`). Every `rb-*` and `try-*` scenario ran on the four
targets: one red, `rb-unread` on 5.15, a fault of the test, fixed
(`docs/notes.md`) and green since; the crash test's variants `CRASH_TO=1`
and `CRASH_MAXCOPY=1048576` are green on all four. Not run at this state:
the full matrix (due at the end of 3a). Of step 8: the four rehearsals and
its safety net at a real boot (hg-deb13) are due before any run that cuts
SSH.

## Next

1. The maintainer's word on the closing points of step 7.
2. Step 8 (the 3a Goal, risky), only with the maintainer's own go, one per
   run and machine: `test/goal/try-lockout.sh`, its net
   `test/goal/healnet.sh`; first on hg-deb13. What each run cuts and what
   brings SSH back: `docs/phases/phase-3.md` -> step 8, The scripts. The
   no-IPv6 boot (`test/goal/noipv6.sh hg-u24 show` prints the diff of
   grub.cfg) has a go of its own.
3. Step 9 (docs for 3a), then part 3b.

A new finding is fixed only if it overwrites somebody's data, loses an
original without saying so, or stops the automatic rollback; anything else
is refused honestly or listed in Known gaps.

## Questions

- Step 8: when, and the go for the first run (expire, hg-deb13).
- Whether the hash of an unsaved original should be recorded at capture
  (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server:

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check (dev loop)
test/remote.sh all                        # whole matrix: from /home/dev/hg-matrix, detached at the commit
CRASH_STEP7="try-window" test/crash/rollback-crash.sh hg-u24 0 0 0   # crashes the machine
ssh hg-u24 bash /root/hostgraph/test/boot/end-record.sh prepare     # then reboot, booted, later, ready, check, cleanup
```

Standing rules: every risky run recoverable by a panel power cycle (no
console); the host's sshd and network are never the subject (use the
test sshd; the runner checks it); stop at the first surprise and report;
a result names its commit, and a run during which the tree changed is not
one; a second finding with the same cause stops for a design answer, not
a second patch, also when the finding itself is one that must be fixed; a
special case names the invariant it protects; a red
scenario is named in the report of its run, also when it is expected;
what was not run is reported as not run; before every `test/remote.sh
all`, `/code-review high` on the changes since the last green matrix
commit, each finding fixed or answered, then the commit, then the matrix,
the findings and their outcome in that run's report; times for the
maintainer in Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
