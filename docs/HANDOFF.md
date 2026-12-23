# Handoff

## Phase

Phase 3: steps 1–7 are done and accepted. Step 8 (the 3a Goal) is done on
hg-deb13; the other targets wait for the maintainer's go.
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
- **A large rollback starts fast and in little memory**
  (`src/rollback/hashpool.zig`; numbers: `docs/notes.md` -> The pass that
  judges ...). The early part's deadline counts while it judges.
- **The session's end is one file per session**, `end_state` in its
  transaction directory (`src/rollback/endstate.zig`, `script.sh`): E,
  what the session left or that a change is not its own per object,
  directory times. Added to only; the first line of an object stands,
  whoever writes it. L, the event `left`: when the session's command
  ended, what it left running (`docs/rollback.md` -> The session's end).
- **A run that changed nothing leaves no marker** (`settle`); unattended,
  a machine's error is retried (exit 5). `rb-marker-unchanged`.
- After a reboot the session's runtime state is reported, no exception
  (`rb-reboot-state`).
- `rollback.sh` and the binary run whatever does not conflict
  (`rb-skip-only`). An object is the session's by proof (`identity-proof`).
- A rollback goes on from an incomplete one straight to its target
  (`src/rollback/from.zig`, `from.jsonl`; `docs/rollback.md` -> Chains;
  `rb-incomplete`, `rb-incomplete-sh`).
- Verified on all four targets (`docs/notes.md`): the whole matrix and
  step 7 in full, 223 crashes, before the review's last changes to `src/`;
  with them every `rb-*` and `try-*` scenario and the crash test's variants
  `CRASH_TO=1` and `CRASH_MAXCOPY=1048576`, 256 crashes, none failed. The
  unit tests at every commit.
- **The 3a Goal over a real SSH connection, on hg-deb13**: expire, confirm,
  reboot, silent, each OK without its safety net; the net alone at a real
  boot (`docs/notes.md` -> Step 8; `docs/phases/step-8-transcript.txt`).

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
- `rollback.sh` stops if its session's `end_state` cannot be read, and is
  too slow for a distribution upgrade (55 000 to 100 000 steps: hours
  before its first change; the binary takes minutes).
- On a filesystem whose statx does not report the immutable and append-only
  bits (not ext4, XFS, btrfs), a file whose content cannot be read is
  refused by the steps that need them, also with `--force`.

## Half-done

The review before the full matrix (changes since 09fdb80) has four
findings, none fixed: two on a rollback that goes on without `end_state`,
two in `test/goal/healnet.sh` (`docs/notes.md` -> Known gaps). Each pair has
one cause and waits for a design answer; the matrix waits for it too. Never
run: step 8 on hg-sandbox and hg-u24 (6.8, 5.15), the no-IPv6 boot, the net
healing a real lockout.

## Next

1. The design answer, failing tests first, the fixes, the scenarios on all
   four targets, then the full matrix.
2. Step 8 on hg-sandbox and hg-u24 (both kernels), only with the
   maintainer's own go, one per run and machine, at a time they name:
   `test/goal/try-lockout.sh`, its net `test/goal/healnet.sh`. What each run
   cuts and what brings SSH back: `docs/phases/phase-3.md` -> step 8, The
   scripts. The no-IPv6 boot (`test/goal/noipv6.sh hg-u24 show` prints the
   diff of grub.cfg) has a go of its own.
3. Step 9 (docs for 3a), then part 3b.

A new finding is fixed only if it overwrites somebody's data, loses an
original without saying so, or stops the automatic rollback; anything else
is refused honestly or listed in Known gaps.

## Questions

- By what a rollback goes that found `end_state` unreadable in one of its
  runs, and the fix of the safety net's second stage (Half-done).
- Step 8 on hg-sandbox and hg-u24, and the no-IPv6 boot: when, and the go.
- Whether the hash of an unsaved original should be recorded at capture
  (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for phase 5's eBPF work.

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
a second patch, also when it must be fixed; a special case names the
invariant it protects; a red scenario is named in its run's report, also
when it is expected; what was not run is reported as not run; before every `test/remote.sh
all`, `/code-review high` on the changes since the last green matrix
commit, each finding fixed or answered, then the commit, then the matrix,
the findings and their outcome in that run's report; times for the
maintainer in Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
