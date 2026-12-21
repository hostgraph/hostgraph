# Handoff

## Phase

Phase 3: steps 1–5 are done. Step 5's `try` is done as the maintainer
accepted it: A, B's bound, C, Q1 (the session's end E) and Q2 (a
person's rollback of an armed `try`). Step 6 (health checks) is
written, and every `try` scenario passes on hg-sandbox. The matrix
result for step 6 is in `docs/notes.md` (`try`: Q1, Q2, ...) when it
has run. Phase 2 is done. v0.1.0-alpha.1 is published on GitHub by the
maintainer; its tag stays where it is.

## Works

- Phases 1 and 2 and steps 1–4 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`). Test hooks only in
  `-Dtest-hooks` builds (`src/testhooks.zig`).
- The boot split (R1–R5, R2'), D24 (package files from the kept `.deb`),
  hard links of one file, one clock for session end and the rollback's
  end: `docs/rollback.md`, `docs/notes.md` -> The boot split.
- **`try`** (`docs/try.md`):
  - arming, and the watcher (a systemd unit in the session's network
    namespace);
  - the loss signals (D13: idle, unacked output, keepalive) and the
    `loss`, `exit`, `crash` and `max` clocks;
  - `confirm` (login rules, `--wait`, `--end`) and the backstop units;
  - the decision (`<txdir>/decision`: confirmed, expired, requested,
    check_failed; one exclusive link);
  - Q2, a person's `hostgraph rollback` of an armed `try` (`requested`);
  - B's 60 s bound (the supervisor killed after 30 s);
  - Q1, the session's end E (`docs/rollback.md` -> The session's end);
  - armed markers at boot (`recover --boot/--late`, tested by `try-boot`
    and at a real boot by `test/boot/split.sh arm try`);
  - deferral lines on wall and in the journal.
- **End snapshots of a dead supervisor**: taken by the watcher when the
  supervisor dies, or by the deadline's rollback that killed it
  (`end_snapshots`, `taken_by`; `docs/try.md` -> The supervisor
  killed; `try-crash`, `try-bound` leg 6).
- **Health checks** (step 6, D16, `src/try/checks.zig`, `docs/try.md`
  -> Health checks): `ssh`, `units` and `--check CMD`. They run:
  - before the session (a failure refuses the start);
  - by the watcher at the start of an exit or crash clock and every
    10 s after (N failures in a row decide `check_failed` and roll
    back);
  - at `confirm` (all must pass, in the session's network namespace).

  Scenarios: `try-check-pre`, `try-check-fail` (hostgraph-testpkgd),
  `try-check-ssh` (a test sshd in a namespace, banner probes counted).
- **The `try` harness** (`test/e2e/trynet.sh`):
  - the test sshd is a transient unit in the namespace (`$TN_TRY`
    passes `--test-ssh-units`/`--test-sshd-config`);
  - a silent cut is tc netem;
  - an ERR trap names any `set -e` stop (lib.sh);
  - host-run `try` scenarios pass `--checks none`.
- **Results with commits:** `docs/notes.md` -> `try`: Q1, Q2, ... (the
  last full matrix before step 6: bd26afb, green after two scenario
  fixes; the step 6 runs on hg-sandbox: ab9d282, 9ced9ff, 3d39b10).

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits;
`docs/try.md` -> Limits.

- Derived files (`ld.so.cache`, ...) over the copy limit are not
  rewritten after a package file is put back from its `.deb`.
- A name of a file the log never mentions is not linked again (listed
  apart, exit 0).
- A rollback finished by `rollback.sh` cannot be rolled back (refused).
- `rb-leftover` case 6 is flaky (1 in 4, timing of a dry run).
- Not rolled back: kernel modules, mounts, tc qdiscs.
- An armed `try` at boot without a working binary is not rolled back
  (the late unit's `rollback.sh --pending` handles `pending/` only).
- E: a boot in which no rollback ran counts as the session's (case 3
  is the first boot in which the rollback ran).
- A supervisor that survives SIGKILL (hung disk) defers the deadline's
  rollback; no scenario covers it.
- `confirm --end` ends the root before the checks run; a check that
  then fails refuses the confirm with the root already ended (the clock
  keeps running).
- A health-check run blocks the watcher's loop (bounded: `docs/try.md`
  -> How late a deadline rollback can be).
- The banner probe counts toward OpenSSH's `PerSourcePenalties` (two
  per `try`).
- A real outage during the client's keystroke chaff is seen by unacked
  output (90 s), not keepalive (~50 s) (`docs/notes.md`).

## Half-done

Nothing in the code. The matrix run of step 6 (3d39b10) has to be
read, and the result recorded, before step 6 counts as done.

## Next

1. The step 6 matrix: read it, fix a red scenario, rerun that target
   (each target and kernel has its own log name), commit per the matrix
   rule.
2. Step 7: crash tests on all four targets, including the owed `try`
   case (a `try` cut by sysrq b, rolled back at boot) and the variant
   with `--max-copy-size` below big.bin's 2 MiB.
3. Step 8 onward per `docs/phases/phase-3.md`.

## Questions

- Whether the rollback that killed the supervisor should take the end
  snapshots (implemented as the baseline, `taken_by=rollback`).
- `try-check-ssh`, "no probe lines between the end and the
  confirmation": read as "none from the 10 s runs". The probe at the
  clock's start is there (one line).
- Whether `confirm`'s failed checks should count toward the watcher's
  failures (now they only refuse the confirm).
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
