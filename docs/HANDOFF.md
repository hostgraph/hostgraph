# Handoff

## Phase

Phase 3: steps 1–6 are done, and the e2e matrix is green on all four
targets. Step 5 is done as the maintainer accepted it, including Q1
(the session's end E) and Q2 (a person's rollback of an armed `try`).
Step 6 is the health checks. Step 7 (crash tests) has not started: it
waits for the maintainer's go on the proposal in `docs/notes.md` ->
Step 7 crash tests: proposal.
v0.1.0-alpha.1 is published on GitHub by the maintainer; its tag stays
where it is.

## Works

- Phases 1 and 2 and steps 1–4 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`). Test hooks exist only in
  `-Dtest-hooks` builds (`src/testhooks.zig`).
- The boot split (R1–R5, R2'), D24 (package files from the kept `.deb`),
  hard links of one file, and one clock for session end and the
  rollback's end: `docs/rollback.md`; `docs/notes.md` -> The boot split.
- **`try`** (`docs/try.md`):
  - arming, and the watcher (a systemd unit in the session's network
    namespace);
  - the loss signals (D13: idle, unacked output, keepalive), and the
    `loss`, `exit`, `crash` and `max` clocks;
  - `confirm` (login rules, `--wait`, `--end`) and the backstop units;
  - the decision (`<txdir>/decision`: confirmed, expired, requested,
    check_failed; one exclusive link);
  - Q2, a person's rollback (`requested`);
  - B's 60 s bound;
  - Q1, the session's end E (`docs/rollback.md` -> The session's end);
  - armed markers at boot (`try-boot`, and `test/boot/split.sh arm try`
    at a real boot, rerun after step 6);
  - deferral lines on wall and in the journal.
- **End snapshots of a dead supervisor**: taken by the watcher, or by
  the deadline's rollback that killed the supervisor (`end_snapshots`,
  `taken_by`; `try-crash`, `try-bound` leg 6).
- **Health checks** (step 6, D16, `src/try/checks.zig`; `docs/try.md`
  -> Health checks): `ssh`, `units` and `--check CMD`. They run:
  - before the session (a failure refuses the start);
  - at the start of an exit or crash clock and every 10 s after (N
    failures in a row decide `check_failed` and roll back);
  - at `confirm`.

  The listener check honours `IPV6_V6ONLY` and skips IPv6 on a kernel
  without it. The banner probe uses the listener's family. Scenarios:
  `try-check-pre`, `try-check-fail`, `try-check-ssh`.
- **The `try` harness** (`test/e2e/trynet.sh`):
  - the test sshd is a transient unit in a namespace (`$TN_TRY`);
  - a silent cut is tc netem;
  - an ERR trap names any `set -e` stop;
  - a `try` is visible before its meta.json (the rule is stated above
    `tn_newtx`);
  - host-run `try` scenarios pass `--checks none`.
- **Results:** `docs/notes.md` -> `try`: Q1, Q2, the boot, the
  scenarios. That section holds every matrix with its commit, `try-race`
  per kernel, and the reds and their causes.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits;
`docs/try.md` -> Limits.

- Derived files (`ld.so.cache`, ...) over the copy limit are not
  rewritten after a package file is put back from its `.deb`.
- A name of a file the log never mentions is not linked again (listed
  apart, exit 0).
- A rollback finished by `rollback.sh` cannot be rolled back (refused).
- `rb-leftover` case 6 is flaky (1 in 4, the timing of a dry run).
- Not rolled back: kernel modules, mounts, tc qdiscs.
- An armed `try` at boot without a working binary is not rolled back
  (the late unit's `rollback.sh --pending` handles `pending/` only).
- E: a boot in which no rollback ran counts as the session's.
- A supervisor that survives SIGKILL (a hung disk) defers the deadline's
  rollback; no scenario covers it.
- `confirm --end` ends the root before the checks; a check that then
  fails refuses with the root already ended (the clock keeps running).
- A health-check run blocks the watcher's loop. It is bounded:
  `docs/try.md` -> How late a deadline rollback can be.
- The banner probe counts toward OpenSSH's `PerSourcePenalties` (two
  per `try`).
- The ssh check's no-IPv6 path has only a unit test (no test machine
  boots with `ipv6.disable=1`).
- A real outage during the client's keystroke chaff is seen by unacked
  output (90 s), not keepalive (~50 s).

## Half-done

Nothing.

## Next

1. Step 7, after the maintainer's go on the proposal (`docs/notes.md`
   -> Step 7 crash tests: proposal). It needs:
   - `try` crash modes: in the window, during the deadline's rollback,
     and between the marker and the first change;
   - a crash in each part of the boot split, plus a timed-out early
     part;
   - the owed case 3 check (the last command's file put back);
   - the `--max-copy-size` < 2 MiB variant;
   - the no-binary decision.
2. Step 8 (the 3a Goal, risky) onward, per `docs/phases/phase-3.md`.

## Questions

- Whether the rollback that killed the supervisor should take the end
  snapshots (implemented as the baseline, `taken_by=rollback`).
- `try-check-ssh`'s "no probe lines between the end and the
  confirmation" is read as "none from the 10 s runs"; the probe at the
  clock's start is there.
- Whether `confirm`'s failed checks should count toward the watcher's
  failures (now they only refuse the confirm).
- Step 7: whether no-binary iterations include armed `try`s (a known
  gap today) or stay ordinary rollbacks only (the proposal recommends
  the latter).
- `confirm` within D15's window of a change, from a fresh connection (a
  script that confirms at once): refused as "older than the last change
  (...; multiplexed?)", which is false for it. Should the wording change,
  or the margin be printed? (`docs/notes.md`, the 3c05740 matrix.)
- The no-IPv6 skip of the ssh check was not asked for and has only a
  unit test: keep it, or revert it to a Limits line?
- The harness rule for a `try` visible before its meta.json (one cause
  that was patched twice), stated in trynet.sh: accept it, or design it
  differently?
- Whether the hash of an unsaved original should be recorded at
  capture (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix (from /home/dev/hg-matrix, detached at the commit)
test/crash/rollback-crash.sh hg-deb13 [RANDOM [NOBIN]]   # crashes the machine
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh arm CASE   # CASE incl. try; then ready, check, cleanup
```

Risky runs must be recoverable by a power cycle (no console):
`docs/phases/phase-3.md` -> Risky work.
