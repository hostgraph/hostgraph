# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is built.
It waits for the design answer on the skipped second step (Does not
work, first item): the fix comes first, then the full run on four
targets. v0.1.0-alpha.1 is published on GitHub by the maintainer; its
tag stays where it is.

## Works

- Phases 1 and 2 and steps 1–4 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`). Test hooks exist only in
  `-Dtest-hooks` builds: every `--test-*` option is listed in
  `src/testhooks.zig` (`options`, a unit test checks the list against
  the parsers), and a build without hooks refuses each one (exit 2).
- The boot split (R1–R5, R2'), D24, hard links of one file: see
  `docs/rollback.md` and `docs/notes.md` -> The boot split.
- **`try`** (`docs/try.md`):
  - arming: meta.json (`arming`) exists before try.jsonl and the armed
    marker. A session's tx dir appears with its meta.json (made as
    `tx/.<txid>`). `list` shows `arming`; `confirm` and `rollback`
    refuse while it lasts (`try-no-watcher` leg 2);
  - the watcher, the loss signals (D13) and the clocks;
  - `confirm`, the decision, a person's rollback (`requested`), B's 60 s
    bound, the session's end E, armed markers at boot, the deferral lines;
  - D15's three outcomes: older, within the margin, newer (unit-tested
    in `src/try/login.zig`). Record-only events do not move the last
    change, except class `runtime` (`/run/nologin`, `/run/sshd`):
    `docs/try.md`, unit test in `src/cmd/confirm.zig`;
  - a failing check at `confirm` refuses with "rolled back at TS unless
    confirmed, or sooner if CHECK keeps failing (K of N in a row)", also
    after `confirm --end` (`try-check-fail` legs 3 and 4; leg 4 then
    sees the watcher's `check_failed` before the deadline).
- **End snapshots**: whoever establishes E takes them at E. The
  watcher's snapshot stands only if the cgroup was already empty; the
  rollback that empties it takes them again and says so (`try-crash`
  leg 3).
- **Health checks** (step 6): `ssh`, `units`, `--check CMD`
  (`docs/try.md` -> Health checks). Scenarios: `try-check-pre`,
  `try-check-fail`, `try-check-ssh`.
- **Step 7 harness** (`test/crash/node.sh`, `rollback-crash.sh`,
  `CRASH_STEP7`, `CRASH_MAXCOPY`): modes try-window(-random),
  try-pre-change, try-rb-*, try-nobin-rb-*, try-dec-confirmed /
  -expired / -requested, boot-*; hooks in `docs/rollback.md` ->
  Failpoints. Shake-down on hg-sandbox, one iteration each, at a commit
  (`docs/notes.md` -> Step 7: shake-down): every try-rb-*,
  try-nobin-rb-after-rename, every boot-*, the pkg-* and nobin
  failpoints under `CRASH_MAXCOPY` ok. Under `CRASH_MAXCOPY`, 1.0 is
  installed before the session, so big.bin comes from the kept .deb.
- **Results:** `docs/notes.md` -> `try` (every matrix with its commit).

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits;
`docs/try.md` -> Limits.

- **A rollback of a session without `final` events skips the second step
  on an object.** The rollback's own first step (a move back) changes
  its ctime; the next step is judged again by ctime against E or the
  last event and skipped as changed after the session (exit 4). Covers a
  crashed `trace` or `try`, a dead supervisor, the boot. In
  v0.1.0-alpha.1 (its release binary and rollback.sh run:
  `docs/releases/v0.2.0.md` -> Known problems). With `final` events the
  steps are judged by state, not affected (`docs/notes.md` -> The
  skipped second step). Not fixed: design answer pending.
- A `/run/nologin` the session creates is never removed by a rollback
  (class `runtime`, record-only, not an access object). It blocks
  non-root logins until the next boot (Questions).
- An armed `try` at boot without a working binary is not rolled back.
  It is accepted for 3a (option (a)); the reason is in `docs/try.md` ->
  Limits. It is a design question for the review before v0.2.0.
- The ssh check's no-IPv6 path has only a unit test, unverified at a
  real boot (`docs/try.md` -> Limits -> A host without IPv6).
- Derived files over the copy limit are not rewritten after a package
  file is put back from its `.deb`.
- A file name the log never mentions is not linked again.
- A rollback finished by `rollback.sh` cannot be rolled back.
- Not rolled back: kernel modules, mounts, tc qdiscs.
- E: a boot in which no rollback ran counts as the session's.
- A supervisor that survives SIGKILL defers the deadline's rollback; no
  scenario covers it.
- A health-check run blocks the watcher's loop (bounded: `docs/try.md`
  -> How late a deadline rollback can be).
- The banner probe counts toward OpenSSH's `PerSourcePenalties`.
- A real outage during keystroke chaff is seen by unacked output (90 s),
  not keepalive.

## Half-done

- Step 7: try-window and try-window-random wait for the fix (try-window
  failed on it). The modes that ran before the commits that hold them
  (try-pre-change, try-dec-*) are owed again at a commit; the full run
  on four targets waits for the fix.
- The review transcript (`docs/phases/`: a `try` confirmed, one expired,
  one ended by a failed check, on hg-sandbox): at step 7's final commit.

## Next

1. The design answer for the skipped second step, then the fix in the
   binary and `rollback.sh`, an e2e scenario with the two-step object
   (with E and without, binary and rollback.sh, killed between the two
   steps and resumed, across a reboot), try-window ok.
2. The matrix, then step 7 in full on the four targets.
3. The transcript, at the final commit of step 7.
4. Step 8 (the 3a Goal, risky) onward, per `docs/phases/phase-3.md`.

## Questions

- The skipped second step: the design (the rollback takes the missing
  end record once, before its first change) and the points raised in
  the report: the record is not the session's `final` (it changes the
  plan), a resume without it, its write failing, its cost before the
  first change (hashing every object, inside the 60 s bound and the
  early part's 75 s), and a standalone `rollback.sh` that writes
  verdicts (invariant 5 says it keeps no log).
- `/run/nologin`: class `run-config` and an access object (restored in
  the session's boot, forced unattended)?
- Whether the hash of an unsaved original should be recorded at capture
  (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix (from /home/dev/hg-matrix, detached at the commit)
CRASH_STEP7="try-window" test/crash/rollback-crash.sh hg-sandbox 0 0 0   # crashes the machine
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh arm CASE   # CASE incl. try; then ready, check, cleanup
```

Risky runs must be recoverable by a power cycle (no console):
`docs/phases/phase-3.md` -> Risky work.
