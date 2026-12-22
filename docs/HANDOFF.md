# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is built
and waits for its full run. **Stopped for two answers of the maintainer**
(Questions 1 and 2) before the matrix.
v0.1.0-alpha.1 is published on GitHub by the maintainer; its tag stays
where it is. This clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and phase 3 steps 1–6 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **The session's end is one file per session**, `end_state` in its
  transaction directory (`src/rollback/endstate.zig`, `script.sh`): E,
  what the session left or that a change is not its own per object,
  directory times. Added to only; the first line of an object stands,
  whoever writes it (supervisor, rollback, `rollback.sh`). L, the event
  `left`: when the session's command ended, what it left running and what
  that holds open for writing; a change after L to anything else is not
  the session's (`docs/rollback.md` -> The session's end, the table).
  `rb-left`, `rb-left-state`, `rb-end-record`, `rb-session-end`,
  `leftover`.
- **A run that changed nothing leaves no marker** (`settle`
  in `src/cmd/rollback.zig`, decided by the rollback's log); unattended,
  a machine's error is retried (exit 5). `rb-marker-unchanged`.
- `confirm` judges the login last and refuses on a log not complete after
  5 s (`docs/try.md`; `try-confirm-idle`, `try-confirm-late`).
- The runner fails a scenario by name when it leaves a process running
  (`procleft.py`) or touches the host's ssh units (`hostunits.sh`).
- Step 7 harness: `test/crash/node.sh`, `rollback-crash.sh`
  (`CRASH_STEP7`, `CRASH_MAXCOPY`).
- Every file a later run decides by is durable or counts as not written,
  in the binary and `rollback.sh`; the mark of a change (`stepped`) comes
  before the first one, else the run stops (`rb-sync-fail`,
  `rb-bootsplit` 13b).
- After a reboot the session's runtime state (network, kernel parameters,
  `/run` configuration, active states) is reported, and is no exception
  (`rb-reboot-state`).
- `rollback.sh` and the binary run whatever does not conflict, of any kind
  (`rb-skip-only`). The generator `test/e2e/gen-end.py` (`rb-end-gen`):
  random sequences around a session's end, after a fixed set of every
  sequence that once broke a rule (`docs/notes.md`).
- An object is the session's by proof: born between the reply to its
  create and the call's return (`identity-proof`; `docs/events.md` ->
  Object identity; numbers in `docs/notes.md`).
- A rollback goes on from an incomplete one straight to its target: each
  step of the earlier one is done or not, by the host
  (`src/rollback/from.zig`, `from.jsonl`; `docs/rollback.md` -> Chains;
  `rb-incomplete`, `rb-incomplete-sh`).
- Verified: the unit tests; the scenarios each change names in its commit,
  each on one machine. Not the suite as a whole and not the matrix: its
  last green run is at e5c688e.

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- **When the supervisor cannot look at a path (out of file descriptors),
  the change goes through with no event and the original is lost.** Same
  cause: a failed read of an object or of Hostgraph's own files counts as
  "not there" (`docs/notes.md` -> Known gaps, first entry).
- **A rollback of a large session is slow to start**: judging it took
  32.7 s cold on hg-sandbox (limit 15 s), its first change came after
  about 2 minutes; the early boot part has 75 s (`docs/notes.md` -> The
  pass that judges ...).
- `rollback --dry-run` names no restart ("decided after the files");
  `--no-units` lists them without doing them (3b, step 16a).
- An interrupted v0.1.0-alpha.1 rollback of a crashed session is refused
  (exit 2) and finished with alpha.1's binary (release notes).
- A crashed session that changed the network, in its own boot: nothing of
  it is put back, and both say so, but the binary ends with exit 0 and
  `rollback.sh` with 4 (`docs/notes.md` -> Known gaps, Rollback).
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

## Half-done

Nothing half-written. The review before the matrix: findings 1, 2, 3, 4, 6
fixed; 5, 7, 8 wait for Question 2. Not run at this state: the full
suite, the matrix, the generator (330 sequences per target were clean
before these fixes), any scenario on hg-u24, `test/boot/end-record.sh`,
step 7. hg-u24 keeps the upgrade session for measuring again
(`/var/lib/hgt-up`, `/root/hg-up`; remove with `full-upgrade.sh 0`).
`docs/releases/v0.2.0.md`: the skipped second step moves from Known
problems to Fixes once the matrix is green.

## Next

0. The maintainer's answers to Questions 1 and 2; build them (a failing
   test first), measure the pass again; the generator again;
   `/code-review high` on what is new since the last review; commit.
1. `test/remote.sh all` from `/home/dev/hg-matrix` detached at the
   commit (do not move that worktree while a run uses it); then the
   release note entry to Fixes.
2. `test/boot/end-record.sh` (reboots a machine).
3. Step 7 in full on the four targets (`test/crash/rollback-crash.sh
   all`, defaults); the pass time per target into the notes.
4. The transcript at step 7's final commit; HANDOFF and notes. Stop for
   the maintainer's review.
5. Step 8 (the 3a Goal, risky; Q3's no-IPv6 boot is written there): needs
   its own go.

## Questions

1. The judging pass is over its 15 s limit. Recommended: find earlier steps
   by path (prototype: same plan, half the time) and read several files at
   once; every object is still hashed.
2. "Could not look" counted as "is not there". Recommended: in capture, a
   call whose path the supervisor failed to look at fails with EIO; one
   reader for Hostgraph's own files, where only ENOENT means absent and
   any other error stops the run (unattended: retried); no line in
   `end_state` for an object that could not be read, a conflict in that
   run only.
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
a second patch; a special case names the invariant it protects; a red
scenario is named in the report of its run, also when it is expected;
what was not run is reported as not run; before every `test/remote.sh
all`, `/code-review high` on the changes since the last green matrix
commit, each finding fixed or answered, then the commit, then the matrix,
the findings and their outcome in that run's report; times for the
maintainer in Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
