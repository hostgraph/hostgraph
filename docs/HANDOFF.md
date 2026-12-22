# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is built
and waits for its full run; everything in front of it is committed: the
/run login paths, D15 as one rule, and the end record's decided rule.
v0.1.0-alpha.1 is published on GitHub by the maintainer; its tag stays
where it is. This clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and phase 3 steps 1–6 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **The end record belongs to one rollback** (`docs/rollback.md` -> The
  session's end, `docs/events.md` -> The end record,
  `src/rollback/endrec.zig`): stop the session's processes, judge, write
  the record, change; read only to continue that rollback, by the binary
  or its script. A rollback that changed something without one is
  refused. `rollback.sh` by hand works in the same order. Every rollback
  writes its own `rollback.sh` before its marker names it.
  `rb-end-record` (14 legs; leg 8: a session with `final` events resumes
  without a record), `rb-unkillable`.
- `confirm` names what stands behind the last change: a leftover process
  or the command still running (`docs/try.md`).
- The runner compares the host's ssh.service and ssh.socket around every
  scenario (`test/e2e/hostunits.sh`, `host-ssh-allowed`: empty).
- Step 7 harness: `test/crash/node.sh`, `rollback-crash.sh`
  (`CRASH_STEP7`, `CRASH_MAXCOPY`).
- Verified on the dev loop with this tree: `rb-end-record`,
  `rb-unkillable`, `rb-script`, `rb-pending-stops`, `rb-checkpoint`,
  `rb-leftover-resume`, `rb-recover-live`, `recover-bin`,
  `try-confirm-running`, `try-confirm-daemon`, each on at least one
  machine. The other `rb-*` and `try-*` scenarios passed just before the
  second review's fixes. The last green matrix is at e5c688e
  (`docs/notes.md`).

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- `rollback --dry-run` names no restart ("decided after the files");
  `--no-units` lists them without doing them (3b, step 16a).
- An interrupted v0.1.0-alpha.1 rollback of a crashed session is refused
  (exit 2) and finished with alpha.1's binary (release notes).
- `confirm --wait` compares the login with the last change before it
  waits, not after; an `external` change is dated by the file's ctime now
  (`docs/notes.md` -> Known gaps, `confirm`).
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

Nothing uncommitted. Not run at this state: the full matrix, hg-u24 on
5.15, `test/boot/end-record.sh`, step 7. `docs/releases/v0.2.0.md` lists
the skipped second step under Known problems; it moves to Fixes once the
matrix is green. The review transcript (`docs/phases/`) is due at step
7's final commit.

## Next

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

- `confirm --wait`: judge the login again after the wait (then a command
  that changes files to its end always needs a new connection), or keep
  it as it is (D15)?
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
