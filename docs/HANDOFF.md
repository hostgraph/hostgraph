# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is built
and waits for its full run. In front of it: what a session left when it
ended is in one file per session; units, kernel parameters and network
are judged by a snapshot at L (`docs/notes.md` -> The session's end in
one file).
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
- `confirm`: a shell is idle by the kernel's session id;
  refusals state facts; `--end` ends what it names; the login is judged
  last, right before the decision (`docs/try.md`). `try-confirm-idle`,
  `try-confirm-late`. It refuses when the session's log is not complete
  after 5 s; a deferral's reason goes to the journal once, then every 5
  minutes.
- The runner compares the host's ssh.service and ssh.socket around every
  scenario (`test/e2e/hostunits.sh`, `host-ssh-allowed`: empty).
- Step 7 harness: `test/crash/node.sh`, `rollback-crash.sh`
  (`CRASH_STEP7`, `CRASH_MAXCOPY`).
- Verified with this tree: every scenario of the suite once, each on one
  machine (hg-sandbox, hg-u24 with 6.8, hg-deb13), leak checks clean; the
  unit tests. Not the matrix: its last green run is at e5c688e.

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- `rollback --dry-run` names no restart ("decided after the files");
  `--no-units` lists them without doing them (3b, step 16a).
- An interrupted v0.1.0-alpha.1 rollback of a crashed session is refused
  (exit 2) and finished with alpha.1's binary (release notes).
- The fourth review's findings 6 to 8 (`docs/notes.md`).
- Somebody else's edit, made while the session's command runs, to an
  object the session changed counts as the session's (`docs/rollback.md`
  -> Limits). `rollback.sh` saves nothing it overwrites, and a file over
  `--max-copy-size` is not saved by the binary either.
- An `external` change is dated by the file's ctime now (`docs/notes.md`
  -> Known gaps, `confirm`).
- An armed `try` at boot without a working binary is not rolled back
  (accepted for 3a, design review before v0.2.0).
- The ssh check's no-IPv6 path is verified only by a unit test (Q3,
  step 8).
- Derived files over the copy limit are not rewritten after a package
  file is put back from its `.deb`; a file name the log never mentions
  is not linked again; a rollback finished by `rollback.sh` cannot be
  rolled back; kernel modules, mounts, tc qdiscs are not rolled back.
- E: a boot in which no rollback ran counts as the session's.
- A supervisor that survives SIGKILL defers the deadline's rollback; no
  scenario covers it. A health-check run blocks the watcher's loop
  (bounded). The banner probe counts toward OpenSSH's
  `PerSourcePenalties`. A real outage during keystroke chaff is seen by
  unacked output (90 s), not keepalive.

## Half-done

In the working tree, uncommitted, built and passed once on one machine:

- `rollback.sh`: the newline variable (`rb-net-units`);
- findings 6 to 8 of the fourth review: `rollback.sh`'s dry run with E on
  record (`rb-dry-end`), dpkg's lock on btrfs (`rb-stop-dpkg`), failed
  syncs (`rb-sync-fail`);
- `--skip-conflicts` and `--force` run whatever they can, of any kind
  (`rb-skip-only`);
- created objects' identities at the command's end and at L (`rb-left`,
  legs c and ck);
- the generator (`test/e2e/gen-end.py`, `rb-end-gen`), `rollback.sh` in a
  boot under a second old (`rb-session-end`).

Each scenario failed on a tree without its fix and passes with it, on
one machine. Not run at this state: the full suite, the matrix, anything
on 5.15, `test/boot/end-record.sh`, step 7, the hash pass's time.
`docs/releases/v0.2.0.md`: the skipped second step moves from Known
problems to Fixes once the matrix is green. The scenario
`try-confirm-running` once left its test connection's `sleep` behind
(hg-deb13); why is not found.

## Next

0. The answers to Questions 1 and 2, each built from a scenario that
   fails first; the generator, 300 sequences per target without a
   violation; the full suite; the pass's time cold after a real apt
   full-upgrade (above 15 s: stop and ask). Then `/code-review high` since
   e5c688e and the commit.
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

1. **A `--to N` that cannot be finished blocks every rollback further
   back.** After an incomplete one (exit 4) a full rollback is refused
   until it is finished. Some never can be: a session that changed the
   network, after a reboot (network objects are not put back then); a
   conflict that cannot be forced (a file moved away). Also in
   v0.1.0-alpha.1. Proposed: no refusal; a rollback further back starts
   from what the incomplete one left (its `final` events), and what it
   skipped is judged as if it had not run.
2. **The identity of a created object is learned at the next event.** A
   file somebody puts at that name before then is logged as the
   session's, and a rollback removes it without `--force`. Also in
   v0.1.0-alpha.1. Proposed: look within the group-commit interval
   (50 ms) after the create until it is found, and never take an object
   born clearly after the create for the session's.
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
