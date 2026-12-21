# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is built
and stopped at its first surprise: a crashed `try` rolled back at boot
skips steps (Does not work, first item). It waits for a design answer.
v0.1.0-alpha.1 is published on GitHub by the maintainer; its tag stays
where it is.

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
    in `src/try/login.zig`). `confirm --end` refuses on a failing check
    and says the session has ended and when it is rolled back.
- **End snapshots** (Q1): whoever establishes E takes them at E. The
  watcher's snapshot stands only if the cgroup was already empty; the
  rollback that empties it takes them again and says so. `try-crash`
  leg 3 shows a leftover starting a unit through D-Bus after the
  supervisor died, and the rollback putting it back.
- **Health checks** (step 6): `ssh`, `units`, `--check CMD`
  (`docs/try.md` -> Health checks). Scenarios: `try-check-pre`,
  `try-check-fail`, `try-check-ssh`.
- **Step 7 harness** (`test/crash/node.sh`, `rollback-crash.sh`,
  `CRASH_STEP7`, `CRASH_MAXCOPY`):
  - modes try-window, try-pre-change, try-rb-*, try-nobin-rb-*,
    try-dec-confirmed / -expired / -requested, and boot-* (early-files,
    early-reboot, between, late, early-hang);
  - its hooks: `docs/rollback.md` -> Failpoints and CLAUDE.md.
  - First runs on hg-sandbox, on an uncommitted tree, so preliminary:
    try-pre-change and the three decision modes are ok; try-window fails
    (`docs/notes.md` -> Step 7: first runs).
- **Results:** `docs/notes.md` -> `try` (every matrix with its commit).

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits;
`docs/try.md` -> Limits.

- **A rollback of a session without `final` events skips steps.** This
  covers a crashed `trace` or `try`, a dead supervisor, and the boot.
  For an object with more than one plan step, the rollback's own first
  step moves the object's ctime past E (or past the last event). Its
  later steps are then skipped as changed after the session. Found by
  try-window; reproduced without a crash, both with E and without
  (`docs/notes.md` -> Step 7: first runs). It is in v0.1.0-alpha.1 by
  code reading. `rollback.sh` has the same rule.
- `confirm`'s refusal on a failing check says "rolled back at T". But a
  check that keeps failing rolls the `try` back at its third run, about
  20 s after the clock's start (`docs/notes.md` -> confirm's refusal).
- An armed `try` at boot without a working binary is not rolled back.
  It is accepted for 3a (option (a)); the reason is in `docs/try.md` ->
  Limits. It is a design question for the review before v0.2.0
  (`docs/notes.md`).
- `confirm`'s last change (D15) counts record-only events. The skip in
  `src/cmd/confirm.zig` tests `record_only` as a boolean, but it is a
  string, so it never skips. Not changed, waiting for the answer in
  Questions.
- The ssh check's no-IPv6 path has only a unit test. It is unverified at
  a real boot: on hg-u24 the boot is not safe as asked (Questions).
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

- Step 7: the modes are built and committed. Only five have run, once
  each, on hg-sandbox. try-rb-*, try-nobin-rb-*, try-window-random,
  boot-* and the `CRASH_MAXCOPY` run have not run at all. The full run
  on four targets waits for the fix above.
- The review transcript (`docs/phases/`: a `try` confirmed, one expired,
  one ended by a failed check, on hg-sandbox) is not written yet.

## Next

1. The design answer for the skipped steps, then the fix, in both the
   binary and `rollback.sh`. Add a scenario for an object with two steps
   in a crashed session, so it is not only the crash test that finds it.
2. Step 7: one iteration of each mode not yet run on hg-sandbox, then the
   full run on all four targets (`docs/notes.md` -> Step 7 proposal).
3. The transcript, at the final commit of step 7.
4. Step 8 (the 3a Goal, risky) onward, per `docs/phases/phase-3.md`.

## Questions

- How to judge "changed after the session" (E or the last event) for an
  object this rollback, in this run or an earlier one, has already
  changed.
- `confirm`'s refusal text when a check fails: should it name the
  earlier rollback by `check_failed`?
- D15 and record-only paths: should a never-restored path move the last
  change? Recommended: no (the reasoning is in the report). The fix is
  one line.
- The no-IPv6 boot on hg-u24. Ubuntu 24.04's `ssh.socket` listens on
  `[::]:22` explicitly, so a boot with `ipv6.disable=1` is expected to
  leave SSH down until a power cycle. Which way, if any?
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
