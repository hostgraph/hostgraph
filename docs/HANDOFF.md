# Handoff

## Phase

Phase 3, part 3a (`try`, `confirm`): built, tested and documented, steps 1–9.
"Done when (3a)" has one open point: a green matrix with the extended leak
check and the history fix (Next).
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
  By hand refused. By the file or without it is chosen until the rollback's
  first change, then kept by every later run.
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
- Verified on all four targets, before the history fix (`docs/notes.md`):
  the whole matrix, no red scenario; the crash test, short, with all of
  step 7's modes, 156 crashes, none failed. `CRASH_TO=1` and
  `CRASH_MAXCOPY=1048576` (256 crashes, none failed) are from before the
  last changes to `src/`. The unit tests at every commit.
- A shell's own history write at its exit makes no login too old, also a
  full history's, written through readline's temp name (`src/pathclass.zig`,
  `try-confirm-history`; green on all four targets with every
  `try-confirm-*`, `try-keepalive` and `try-crash`).
- `try` costs 0.2 to 0.3 s more than `trace`, once, at the start
  (`docs/notes.md`; not measured on 5.15).
- The docs of 3a: `docs/try.md` (its disarming by hand run as written),
  `docs/events.md` -> The record of a `try`, README and guide with real
  output; what v0.1.0-alpha.1 lacks is marked "(next release)" in the guide.
- **The 3a Goal over a real SSH connection, on all four targets** (hg-deb13
  before the last changes to `src/`): expire,
  confirm, reboot, silent, each OK without its safety net; the `ssh` check
  and a confirm on a kernel without IPv6; the net alone at a real boot, also
  with both its stages at once (`docs/notes.md` -> Step 8;
  `docs/phases/step-8-transcript.txt`).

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

Nothing. Never run: the net healing a real lockout; a power cycle instead of
`systemctl reboot`; the net firing while a boot rollback runs.

## Next

1. `test/remote.sh all` with the history fix and the leak check that covers
   what a `try` leaves (`test/e2e/fingerprint.sh`; each of its new lines
   shown to fail, `docs/notes.md`). Green closes 3a. A leak: the test's is fixed and that
   scenario run on all four targets; the product's stops the work.
2. Part 3b (`docs/phases/phase-3.md`): `blame` and the deferred work. Not
   to be started before the maintainer has decided its scope.

A new finding is fixed only if it overwrites somebody's data, loses an
original without saying so, or stops the automatic rollback; anything else
is refused honestly or listed in Known gaps.

## Questions

- The scope of part 3b.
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
