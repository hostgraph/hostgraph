# Handoff

## Phase

Phase 3, part 3b. Its scope and order are decided (`docs/phases/phase-3.md`
-> Part 3b): 9a, 12, 12a, 16a, 11, 10, 17, 18. All before 10 and the fixes A
to H of what blocked v0.2.0 are accepted, and `blame`. 17 is done and waits for
the maintainer's review: the findings of its reviews are fixed by cause (J and
N, units; K and P, the last copy; M, a directory's time) or listed as gaps; the
matrix, the short crash test and the goal scripts are green. 18 is next.
Part 3a (`try`, `confirm`, health checks) is closed, with its proofs there.
v0.1.0-alpha.1 is published on GitHub; its tag stays. This clone has no
remote: never add one or push.

## Works

- Phases 1 and 2 and part 3a (steps 1–9) as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **`show` is a summary** on one 24-row screen; `--files` lists every path.
  `last` is the newest session (`docs/events.md` -> Derived views; `show-*`).
- **`hostgraph blame PATH`**: `show`'s net change per step for one path, over
  every transaction (`docs/events.md` -> Derived views; `blame`). "No recorded
  change" only when every transaction was read. 1.3 s for 178 MB of logs.
- **"Could not look" is not "is not there"** in capture: one function
  (`Call.answer`) decides: the call goes on, goes on as `uncaptured`, or fails
  with EIO (`look-*`).
- **What cannot be read** is a conflict in that run only, unattended after 30 s
  of trying (`rb-unread`, `rb-end-unread`); of Hostgraph's own files only
  `ENOENT` is absent (`src/own.zig`; table in `docs/notes.md`; `try-unread-*`).
- **The session's end is one file per session**, `end_state`
  (`src/rollback/endstate.zig`; `docs/rollback.md` -> The session's end).
- A rollback goes on from an incomplete one straight to its target (`rb-incomplete*`).
- **A closed connection ends the session also through sudo**, and nohup holds
  for the session's command too (`try-sudo`, `sighup`, `try-expire`).
- **The network of a crashed session goes back**; what is not known is a
  conflict (`docs/rollback.md` -> Network; `rb-net-crashed`). One function
  (`leaves` in `src/cmd/rollback.zig`) decides exit 4.
- **A service the session broke is up again after the rollback**, in any boot
  (`docs/rollback.md` -> Units, items 7 and 9; `rb-units-failed`; a real
  reboot: `test/crash/reboot-units.sh`, mode `hand`).
- **A database the session installed keeps its data** (`docs/path-classes.md`;
  `rb-app-data`; with PostgreSQL and MariaDB `test/goal/databases.sh`).
- **Files go only when their service is down** (inactive or failed, no start
  queued): `isDown` in `src/units/rb.zig`; `rb-units-down`.
- **A unit with a file from before runs again from it**, also one a generator
  made from an init script (`docs/rollback.md` -> Units, "Three questions";
  `rb-units-file`, `rb-accept-instance`, `try-units-file`).
- **Units by every name the session used** (alias, pattern, path, a name an
  alias took from another unit: `meant` in `src/units/systemd.zig`), and what
  went down with one that is up again, but not a job that ended by itself nor
  what a person stopped (`takenAlong`; `docs/rollback.md` -> Units;
  `rb-units-names`, `try-units-names`).
- **A rollback does not remove what may be the last copy of application data,
  nor put older content over it**, by the step's name and the one the session
  left: a conflict, unless the path itself says what the file is (`lastCopies` in `src/rollback/plan.zig`, `pathclass.isKnown`;
  `docs/rollback.md` -> Conflicts; `rb-app-move`, `rb-app-names`; PostgreSQL
  `test/goal/moved-database.sh`). The report counts what was left.
- **A reset right after a session rolls back**: a record is on disk only after
  what it describes (`onDisk` in `src/tx/fsmap.zig`; `rb-reset`; with real
  resets `test/crash/reset-session.sh`).
- **Verified on all four targets with the present `src/`** (`docs/notes.md`,
  step 17): the matrix, 184 scenarios, none failed, leak checks clean; the short
  crash test with `try` and boot modes, 153 crashes, none failed; the goal
  scripts (`apache2.sh`; databases on hg-deb13 and hg-u24).
- **The 3a Goal over a real SSH connection, on all four targets** (before
  the shell-history change): expire, confirm, reboot, silent, each OK without
  its safety net; also without IPv6 (`docs/notes.md` -> Step 8).

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- `hostgraph end` does not end `nohup hostgraph begin` with dash; `exit` does.
- Rare orders of events around units that need each other, and a configuration
  file moved out of `/etc` under the name of a deleted data file (a conflict):
  `docs/notes.md` -> Known gaps, the third review.
- A socket whose service runs without requiring it is not restarted, exit 4
  (`docs/notes.md` -> Known gaps).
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
- A rollback finished by `rollback.sh` cannot be rolled back; kernel
  modules, mounts, tc qdiscs are not rolled back.
- `rollback.sh` stops if its session's `end_state` cannot be read, and is
  too slow for a distribution upgrade (55 000 to 100 000 steps: hours
  before its first change; the binary takes minutes).
- On a filesystem whose statx does not report the immutable and append-only
  bits (not ext4, XFS, btrfs), a file whose content cannot be read is
  refused by the steps that need them, also with `--force`.

## Half-done

Nothing. Not run with the present `src/`: `CRASH_TO=1`, `CRASH_MAXCOPY`, the
lockout scripts, the manual reboot tests (`test/boot/`, `test/crash/re*.sh`).
Never run: the net healing a real lockout; a power cycle instead of
`systemctl reboot`; the net firing while a boot rollback runs; `try` through
sudo over a real SSH connection (only in the namespace).

## Next

1. The maintainer's review of 17.
2. Then 18: docs and the release v0.2.0 (`docs/phases/phase-3.md`).
   Before each step the lines expected in `src/` are said, afterwards the
   lines it took. Steps 13 to 16 are not in 3b; 16 is for the cleanup after
   it, which also gets the runs with `CRASH_TO=1` and `CRASH_MAXCOPY`.

A new finding is fixed only if it overwrites somebody's data, loses an
original without saying so, or stops the automatic rollback; anything else
is refused honestly or listed in Known gaps.

## Questions

- Whether the gaps of the third review stay as they are for v0.2.0
  (`docs/notes.md` -> The review of part 3b, its last table).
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
one; a second finding with the same cause stops for a design answer; red scenarios are named in the
report, also expected ones, and what was not run; before every
`test/remote.sh all`, `/code-review high` on the changes since the last green
matrix commit, each finding fixed or answered; times for the maintainer in
Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
