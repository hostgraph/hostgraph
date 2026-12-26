# Handoff

## Phase

Phase 3, part 3b. Its scope and order are decided (`docs/phases/phase-3.md`
-> Part 3b): 9a, 12, 12a, 16a, 11, 10, 17, 18. 9a, 12, 12a, 16a and 16b are accepted.
Five things that blocked v0.2.0 are fixed: a service the session broke (A), a
links directory `systemctl enable` made (B), a database the session moved to
another disk (C), files that went while their service still ran (D), all
accepted; a service that starts again before its files go (E) waits for the
maintainer's review. 11 is begun, not committed.
Part 3a (`try`, `confirm`, health checks) is closed, with its proofs there.
v0.1.0-alpha.1 is published on GitHub; its tag stays. This clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and part 3a (steps 1–9) as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **"Could not look" is not "is not there"** in capture: every look that
  fails returns its errno, one function (`Call.answer`) decides: the call
  goes on, goes on as `uncaptured`, or fails with EIO (`look-*`).
- **An object that cannot be read when it is judged** is a conflict in that
  run only; unattended, the read is tried again for up to 30 s first
  (`rb-unread`). An unattended rollback goes on without an unreadable
  `end_state`, by hand it is refused (`rb-end-unread`).
- **Hostgraph's own files that cannot be read**: only `ENOENT` is absent
  (`src/own.zig`). By hand refused by name; unattended tried again for 30 s,
  then per file as the table in `docs/notes.md` says (`try-unread-*`).
- **The session's end is one file per session**, `end_state` in its
  transaction directory (`src/rollback/endstate.zig`, `script.sh`): E,
  what the session left or that a change is not its own per object,
  directory times; L, the event `left`, what its command left running
  (`docs/rollback.md` -> The session's end).
- A rollback goes on from an incomplete one straight to its target
  (`src/rollback/from.zig`, `from.jsonl`; `docs/rollback.md` -> Chains;
  `rb-incomplete`, `rb-incomplete-sh`).
- **A closed connection ends the session also through sudo** (sudo-rs and sudo
  1.9): the supervisor passes a SIGHUP on to the session's root and finishes
  its record. The command has hostgraph's own signal dispositions and mask, so
  nohup holds for it too (`try-sudo`, `sighup`, `try-expire`).
- **The network of a crashed session goes back**: the live state stands for
  the end snapshot it lacks, the nf_tables generation says whether its log
  has every commit, the namespace is known by its cookie; what is not known
  is a conflict (`docs/rollback.md` -> Network; `rb-net-crashed`). One
  function (`leaves` in `src/cmd/rollback.zig`) decides exit 4.
- **The dry run names the restarts**, by the run's own function
  (`restartCandidates` in `src/units/rb.zig`); what it cannot know is in
  `docs/rollback.md` -> Units (`same_restarts` in `test/e2e/lib.sh`).
- **A service the session broke is up again after the rollback**, whenever it
  failed and in any boot; a failed one nothing is known to affect is named
  (`docs/rollback.md` -> Units, items 7 and 9; `rb-units-failed`; across a
  real reboot `test/crash/reboot-units.sh`, mode `hand`). The links a planned
  disable removes do not keep their directory (`rb-units-wants`).
- **A database the session installed keeps its data**: a name is mapped back
  only through a rename the rollback undoes, so a created directory that stays
  has the class of its place (`docs/path-classes.md`; `rb-app-data`; with
  PostgreSQL and MariaDB `test/goal/databases.sh`).
- **Files go only when their service is down**: an instance is stopped with
  its template (not a socket's connection), what starts others first, and
  "down" is inactive or failed without a start queued (`goes` in
  `src/units/systemd.zig`, `isDown` in `src/units/rb.zig`; `rb-units-down`;
  with PostgreSQL `test/goal/databases.sh`).
- **A rollback does not remove what may be the last copy of application
  data**: a file or directory named like what the session deleted is a
  conflict, a directory only as part of such a copy (`lastCopies` in
  `src/rollback/plan.zig`; `docs/rollback.md` -> Conflicts; `rb-app-move`;
  with PostgreSQL `test/goal/moved-database.sh`). The report counts what
  application data was left.
- **A reset right after a session rolls back**: a record of what was left
  (`finished`, `end_state`, a rollback's `final` events) is on disk only
  after what it describes (`onDisk` in `src/tx/fsmap.zig`; `rb-reset`; with
  real resets `test/crash/reset-session.sh`).
- **Verified on all four targets**, leak checks clean: with step 12a's `src/`
  94 scenarios (`docs/notes.md` -> The runs of step 12a) and the short crash
  test on hg-deb13; with step 12's last fix 44 (network, killed supervisors),
  with step 16a 36 (every dry run, `--no-units`, restarts), with 16b 52
  (packages, renamed directories), with A to E 65 (packages, units, boot
  split, checks, unattended). The others and the full crash test have not
  run with the present `src/` (step 17).
- Before step 9a: the whole matrix; before the shell-history change the crash
  test (156 crashes; with `CRASH_TO=1` and `CRASH_MAXCOPY` 256).
- **The 3a Goal over a real SSH connection, on all four targets** (before
  the shell-history change): expire, confirm, reboot, silent, each OK without
  its safety net; also without IPv6 (`docs/notes.md` -> Step 8).

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- `hostgraph end` does not end `nohup hostgraph begin` with dash; `exit` does.
- A full unit file the session wrote over a running service's
  (`systemctl edit --full`): the rollback stops the service and does not start
  it again (`docs/notes.md` -> Known gaps).
- After a crash, a directory the session made that a daemon outside it put
  files into (`/var/lib/nginx`) stays, exit 3 or 4 (until after v0.2.0).
- The state of a program that is not in the `app-data` list is ordinary files
  (fail2ban's sqlite file: exit 4). An AppArmor profile a package loaded stays
  in the kernel.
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
- `rollback.sh` stops if its session's `end_state` cannot be read, and is
  too slow for a distribution upgrade (55 000 to 100 000 steps: hours
  before its first change; the binary takes minutes).
- On a filesystem whose statx does not report the immutable and append-only
  bits (not ext4, XFS, btrfs), a file whose content cannot be read is
  refused by the steps that need them, also with `--force`.

## Half-done

Nothing. Never run: the net healing a real lockout; a power cycle instead of
`systemctl reboot`; the net firing while a boot rollback runs; `try` through
sudo over a real SSH connection (only in the namespace).

## Next

1. The maintainer's review of E, and a decision on `systemctl edit --full`
   (Does not work).
2. Then 11, 10, 17, 18.
   Before each step the lines expected in `src/` are said, afterwards the
   lines it took. Steps 13 to 16 are not in 3b; 16 is for the cleanup after
   it, which also gets the runs with `CRASH_TO=1` and `CRASH_MAXCOPY`.

A new finding is fixed only if it overwrites somebody's data, loses an
original without saying so, or stops the automatic rollback; anything else
is refused honestly or listed in Known gaps.

## Questions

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
one; a second finding with the same cause stops for a design answer; a
special case names the invariant it protects; red scenarios are named in the
report, also expected ones, and what was not run; before every
`test/remote.sh all`, `/code-review high` on the changes since the last green
matrix commit, each finding fixed or answered; times for the maintainer in
Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
