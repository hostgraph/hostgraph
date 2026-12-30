# Handoff

## Phase

Phase 3, part 3b, step 18 (docs and the release of v0.2.0). The code of 3b, the
repair of the faults found by reading all of `src/`, and the cleanup are done; they
wait for the maintainer's reading. Open before the freeze: the whole matrix and the
crash test (Next). Part 3a (`try`, `confirm`, health checks) is closed.
v0.1.0-alpha.1 is published on GitHub; its tag stays. This clone has no remote:
never add one or push.

## Works

- Phases 1 and 2 and parts 3a and 3b as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`, `docs/guide.md`).
- **`show` is a summary** on one screen, `--files` lists every path, `hostgraph blame
  PATH` one path over every transaction (`docs/events.md` -> Derived views).
- **"Could not look" is not "is not there"**, in capture (`Call.answer`;
  `look-*`) and in what a rollback reads (`src/own.zig`; `rb-unread`,
  `rb-end-unread`, `try-unread-*`).
- **The session's end is one file per session**, `end_state`
  (`docs/rollback.md` -> The session's end). A record counts as on disk only
  after what it describes (`onDisk` in `src/tx/fsmap.zig`; `rb-reset`).
- A rollback goes on from an incomplete one straight to its target (`rb-incomplete*`).
- **A closed connection ends the session also through sudo**, and nohup holds
  for the session's command too (`try-sudo`, `sighup`, `try-expire`).
- **The network of a crashed session goes back**; what is not known is a
  conflict (`docs/rollback.md` -> Network; `rb-net-crashed`).
- **Units** (`docs/rollback.md` -> Units): a service the session broke is up
  again, in any boot; files go only when their service is down; units by every
  name the session used; what went down with one that is up again; every changed
  link has one line, in the unit part (`rb-units-*`, `try-units-*`,
  `rb-external`).
- **Application data is a property of the object** (invariant 6;
  `docs/rollback.md` -> Conflicts): `Obj.data` in `src/rollback/model.zig`, set
  in the replay; `failedMoves` finds the renames that moved nothing; `appData`
  and `lastCopies` in `src/rollback/plan.zig` ask it. `rb-app-*`; with real
  servers `test/goal/databases.sh`, `moved-database.sh`, `moved-installed.sh`.
- **A failed step holds back what is related to it**; both are tried again while
  fewer fail, but not when a sync failed. What is still missing: exit 1, and a
  rerun does it, nothing twice (invariant 5; `docs/rollback.md` -> Batches;
  `rb-failed-step`, `rb-order`).
- **A full disk stops neither a session's record nor its rollback**: room goes to
  records, small originals, what is put back, the rollback's copies, in this
  order (`docs/rollback.md` -> The reserve; `rb-full-disk*`, `rb-no-room`).
- **Exit 4 when a change of the session stays**, its original not saved
  (`rb-left-change`).
- **By hand, boots between a crashed session and its rollback are not the
  session's** (`journalctl -b -1`; `docs/rollback.md` -> The session's end;
  `rb-boots-between`).
- **A rollback names who else changed a chain that it puts back**
  (`docs/rollback.md` -> Network; `rb-net-foreign`).
- **A socket that listens elsewhere since the files of `/etc` are back is
  restarted**, whatever file its port came from (`docs/rollback.md` -> Units;
  `rb-socket-generator`): Ubuntu's `ssh.socket` gets its port from `sshd_config`.
- **A `try` survives the loss of its watcher or supervisor**: a restarted watcher
  starts the clock the records ask for, `confirm` works after a killed supervisor
  (`try-watcher-restart`, `try-confirm-crashed`).
- **A process in a cgroup beneath the session's belongs to the session**
  (`inSession` in `src/supervisor/control.zig`; `rb-cgroup-beneath`).
- **Rollbacks that v0.1.0-alpha.1 started are refused** before anything changes, with
  the command that finishes them with that version: exit 2; at boot `needs_person`,
  once. A session it recorded is rolled back (`rb-end-record`; tried with the real
  binary).
- **Verified.** The faults' repairs: 83 scenarios on all four targets, leak checks
  clean, none skipped (54 of them ran before the last fixes of the review and before
  alpha.1's rollbacks were refused). The cleanup: the scenarios nearest to each commit
  and 22 on its last commit, on hg-sandbox only; output compared with the binary
  before it on 255 transactions (`docs/phases/phase-3.md` -> The cleanup after 3b).
  Older: the whole matrix (184 scenarios) and the short crash test (153 crashes) at
  427edb2; 133 of 198 scenarios on all four targets at 3213a45.
- **The 3a Goal over a real SSH connection, on all four targets**, with an
  earlier `src/`: expire, confirm, reboot, silent, each OK without its safety
  net; also without IPv6 (`docs/notes.md` -> Step 8).

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits;
`docs/try.md` -> Limits. In plain words: `docs/releases/v0.2.0.md`. The main ones:

- Application data moved or copied over a file of `/etc`, `/usr` or `/boot`: the
  path decides, the older file goes back, exit 0. A rollback of the rollback
  brings the data back, `rollback.sh` keeps no copy. The same for a copy made
  while the original is still there.
- A package file kept with what was written to it (over `--max-copy-size`, its
  package removed): the report still advises `apt-get install --reinstall`,
  which would overwrite it.
- On btrfs, with a program that keeps filling the disk, a rollback may end with
  failed steps. A rerun of `rollback.sh` takes its own half-written file for
  somebody's change (`--force` puts it back).
- A rerun of `rollback.sh` with `--force` takes a change somebody made to a file
  its first run had put back: it keeps no log (the binary keeps the change).
- After a crash, a directory the session made that a daemon outside it put
  files into (`/var/lib/nginx`) stays, exit 3 or 4 (until after v0.2.0).
- The state of a program that is not in the `app-data` list is ordinary files
  (fail2ban's sqlite file: exit 4).
- Somebody else's edit, made while the session's command runs, to an object the
  session changed counts as the session's.
- `rollback.sh` saves nothing it overwrites, cannot itself be rolled back, and
  is too slow for a distribution upgrade.
- An armed `try` at boot without a working binary is not rolled back.
- `rollback.sh` cut off between the files and the units, then the binary: "nothing to
  do", a socket stays on the session's port; `rollback.sh` again restarts it.
- A debug build aborts a session that names an `O_TMPFILE` file through its
  descriptor; a release build does not, by luck (`docs/notes.md` -> Known gaps). So
  e2e runs use release builds, as `test/remote.sh` makes them.
- Kernel modules, mounts, tc qdiscs, containers are not rolled back.

## Half-done

Not run with the present `src/`: the whole matrix, the crash test (also
`CRASH_TO=1`, `CRASH_MAXCOPY`), the goal and lockout scripts, the manual reboot tests.
Never run: the net healing a real lockout; a power cycle instead of `systemctl
reboot`; the net firing while a boot rollback runs; `try` through sudo over a
real SSH connection (only in the namespace).

## Next

1. The maintainer reads the faults' repairs and the cleanup; then `test/remote.sh all`
   and the crash test, also with `CRASH_TO=1` and `CRASH_MAXCOPY`.
2. The freeze, and the full code and security review in a fresh session.
3. The final runs: the matrix and the short crash test, the release binary
   without test hooks, the lockout scripts (agreed time), the manual reboot
   tests, the goal scripts.
4. The tag and the release, by the maintainer.

A new finding is fixed only if it overwrites somebody's data, loses an original
without saying so, stops the automatic rollback, or silently leaves the host
worse than before 3b's last steps; anything else goes to Known gaps. What the
cleanup left for after v0.2.0: `docs/later.md`.

## Questions

- Whether the debug build's abort (Does not work) is repaired before the freeze.
- Whether an unsaved original's hash is recorded at capture (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for phase 5's eBPF work.

## Run

From `/home/dev/hostgraph` on the driver server:

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check (dev loop)
test/remote.sh all                        # whole matrix: from /home/dev/hg-matrix, detached at the commit
CRASH_STEP7="try-window" test/crash/rollback-crash.sh hg-u24 0 0 0   # crashes the machine
ssh hg-deb13 bash /root/hostgraph/test/goal/moved-installed.sh      # PostgreSQL installed, moved, rolled back
```

Standing rules: every risky run recoverable by a panel power cycle (no console);
the host's sshd and network are never the subject (use the test sshd; the runner
checks it); stop at the first surprise and report; a result names its commit,
and a run during which the tree changed is not one; a second finding with the
same cause stops for a design answer; red scenarios are named in the report,
also expected ones, and what was not run; before every `test/remote.sh all`,
`/code-review high` on the changes since the last green matrix commit; times for
the maintainer in Europe/Helsinki. Details: `docs/phases/phase-3.md` -> Risky
work.
