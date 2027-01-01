# Handoff

## Phase

Phase 3, part 3b, step 18 (docs and the release of v0.2.0). The code of 3b, the
repair of the faults found by reading all of `src/`, the cleanup, and the rollback
straight from the end to the start are done, and the whole matrix and the crash tests
are green with them. Next is the maintainer's reading, then the freeze. Part 3a (`try`,
`confirm`, health checks) is closed. v0.1.0-alpha.1 is published on GitHub; its tag
stays. This clone has no remote: never add one or push.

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
- **A rollback goes straight from where each object is to where it was at the
  session's start**, never through the places in between (`src/rollback/plan.zig`;
  `docs/rollback.md` -> The plan). What was exchanged is exchanged back in one step.
  A name it cannot give back is listed, exit 4 (`rb-names`, `rb-app-object`,
  `rb-last-name`). Also from an incomplete rollback (`rb-incomplete*`), and for
  random sessions (`rbrandom.py`, `rb-random`): of 2000, rolled back in every way,
  one found a gap (Known gaps), none lost anything.
- **A closed connection ends the session also through sudo**; nohup holds (`try-sudo`, `sighup`).
- **The network of a crashed session goes back**; what is not known is a conflict, and
  who else changed a chain is named (`docs/rollback.md` -> Network; `rb-net-*`).
- **Units** (`docs/rollback.md` -> Units): a service the session broke is up
  again, in any boot; files go only when their service is down (`rb-units-*`,
  `try-units-*`, `rb-external`).
- **Application data is a property of the object** (invariant 6;
  `docs/rollback.md` -> Conflicts): `Obj.data` in `src/rollback/model.zig`.
  `rb-app-*`; with real servers, at an earlier `src/`, `test/goal/databases.sh`,
  `moved-database.sh`, `moved-installed.sh`.
- **A failed step holds back what is related to it**; both are tried again while
  fewer fail (invariant 5; `docs/rollback.md` -> Batches; `rb-failed-step`).
- **A full disk stops neither a session's record nor its rollback**: room goes to
  records, small originals, what is put back, the rollback's copies, in this
  order (`docs/rollback.md` -> The reserve; `rb-full-disk*`, `rb-no-room`).
- **By hand, boots between a crashed session and its rollback are not the
  session's** (`journalctl -b -1`; `docs/rollback.md` -> The session's end;
  `rb-boots-between`).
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
- **Verified** with the present `src/` (`docs/notes.md` -> The matrix and the crash
  tests of the plan from the end to the start): the whole matrix, 214 scenarios on
  each of the four targets, leak checks clean; the one red was a fault of the
  scenario `rb-end-gen`, repaired and green on all four. Crash tests: the short one,
  `CRASH_TO=1` and `CRASH_MAXCOPY=1048576`, 401 crashes, none failed.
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
- A few rare orders of renames and links are not put back whole: exit 1, 3 or 4, with
  the name; for a hard link's name that the log does not know, exit 4 only in the first
  run, then 0 (`docs/notes.md` -> Known gaps, the first seven, each with its session).
- Kernel modules, mounts, tc qdiscs, containers are not rolled back.

## Half-done

No unfinished code. Not run with the present `src/`: the goal and lockout scripts, the
manual reboot tests, the release binary without test hooks.
Never run: the net healing a real lockout; a power cycle instead of `systemctl
reboot`; the net firing while a boot rollback runs; `try` through sudo over a
real SSH connection (only in the namespace).

## Next

1. The maintainer reads the faults' repairs, the cleanup and the new plan.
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
