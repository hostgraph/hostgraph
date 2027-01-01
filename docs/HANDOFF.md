# Handoff

## Phase

Phase 3, part 3b, step 18 (docs and the release of v0.2.0). The code of 3b, the
repair of the faults found by reading all of `src/`, the cleanup and the rollback
straight from the end to the start are done. `src/` is **not frozen yet**: one wrong
exit 0 is open, with hard links and two `--to` in a row (Half-done, Questions). Part 3a
(`try`, `confirm`, health checks) is closed. v0.1.0-alpha.1 is published on GitHub; its
tag stays. This clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and parts 3a and 3b as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`, `docs/guide.md`).
- **`show` is a summary** on one screen, `--files` lists every path, `hostgraph blame
  PATH` one path over every transaction (`docs/events.md` -> Derived views).
- **"Could not look" is not "is not there"**, in capture (`Call.answer`; `look-*`) and in
  what a rollback reads (`src/own.zig`; `rb-unread`, `rb-end-unread`, `try-unread-*`).
- **The session's end is one file**, `end_state` (`docs/rollback.md` -> The session's
  end); a record counts only after what it describes is on disk (`rb-reset`).
- **A rollback goes straight from where each object is to where it was at the
  session's start**, never through the places in between (`src/rollback/plan.zig`;
  `docs/rollback.md` -> The plan). What was exchanged is exchanged back in one step.
  A name it cannot give back is listed, exit 4 (`rb-names`, `rb-app-object`,
  `rb-last-name`). Also from an incomplete rollback (`rb-incomplete*`) and for random
  sessions (`rbrandom.py`, `rb-random`). `--to N` knows the names an object had at N
  from the whole log (`rb-to-link`); a flag is cleared in the directory a step runs in
  (`rb-names`); the time of a plan no longer grows with the square of the number of
  hard links (`docs/notes.md` -> The time of a plan with many hard links).
- **A package file put back from its kept `.deb` counts as back** in the next rollback
  too, and somebody's edit of it stays (`rb-pkg-again`).
- **A closed connection ends the session also through sudo**; nohup holds (`try-sudo`, `sighup`).
- **Network and units** (`docs/rollback.md` -> Network, Units): a crashed session's
  network goes back too; a service the session broke is up again, in any boot; files go
  only when their service is down (`rb-net-*`, `rb-units-*`, `try-units-*`).
- **Application data is a property of the object** (invariant 6; `Obj.data` in
  `src/rollback/model.zig`; `rb-app-*`); with real servers, at an earlier `src/`,
  `test/goal/databases.sh`, `moved-database.sh`, `moved-installed.sh`.
- **A failed step holds back what is related to it**; both are tried again while
  fewer fail (invariant 5; `docs/rollback.md` -> Batches; `rb-failed-step`).
- **A full disk stops neither a session's record nor its rollback**
  (`docs/rollback.md` -> The reserve; `rb-full-disk*`, `rb-no-room`).
- **A socket that listens elsewhere since the files of `/etc` are back is restarted**
  (`rb-socket-generator`): Ubuntu's `ssh.socket` gets its port from `sshd_config`.
- **A `try` survives the loss of its watcher or supervisor** (`try-watcher-restart`,
  `try-confirm-crashed`). Boots between a crash and a rollback by hand are not the
  session's (`rb-boots-between`), a process in a cgroup beneath its own is
  (`rb-cgroup-beneath`).
- **Rollbacks that v0.1.0-alpha.1 started are refused** before anything changes, with
  the way to finish them (exit 2; at boot `needs_person`); a session it recorded is
  rolled back (`rb-end-record`).
- **Verified with the present `src/`**: all unit tests; 17 scenarios on each of the four
  targets, leak checks clean (`rb-to-link`, `rb-names`, `rb-random`, `rb-script`,
  `rb-resume`, `rb-pkg-again` among them). **With the `src/` before the last changes of
  the plan**: the whole matrix and 401 crashes, none failed (`docs/notes.md` -> The
  matrix and the crash tests of the plan from the end to the start).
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
  somebody's change, and with `--force` somebody's change for its own: it has no log.
- After a crash, a directory the session made that a daemon outside it put
  files into (`/var/lib/nginx`) stays, exit 3 or 4 (until after v0.2.0).
- The state of a program not in the `app-data` list is ordinary files (fail2ban: exit 4).
- Somebody else's edit, made while the session's command runs, to an object the
  session changed counts as the session's.
- `rollback.sh` saves nothing it overwrites, cannot itself be rolled back, and
  is too slow for a distribution upgrade.
- An armed `try` at boot without a working binary is not rolled back.
- `rollback.sh` cut off between the files and the units, then the binary: "nothing to
  do", a socket stays on the session's port; `rollback.sh` again restarts it.
- **Exit 0 with a wrong tree** after `--to 2`, `--to 1` and then the full rollback, when
  the session made or removed hard links: a name is missing, left over, or has the
  session's content (`docs/notes.md` -> Known gaps, the second, with sessions).
- A few rare orders of renames and links are not put back whole: exit 1, 3 or 4, with
  the name; for a hard link's name that the log does not know, exit 4 only in the first
  run, then 0 (`docs/notes.md` -> Known gaps, near the top, each with its session).
- Kernel modules, mounts, tc qdiscs, containers are not rolled back.

## Half-done

- **The wrong exit 0 after two `--to`** is not repaired; no half-done code is in `src/`.
  Passing `copy` lines on from one `from.jsonl` to the next repairs some of these
  sessions and breaks another (`ln o e/s; mv o y @ mv x o2 @ rm e/s`): not enough.
- **A stricter `test/e2e/rbrandom.py` is in the working tree, not committed**: it judges
  every exit 0, also after an exit 4, and gives half of the `--to` sessions a second
  checkpoint. With it `rb-random` is red on all four targets, by session 98 of seed 1
  only, which is the open fault. It is committed with the repair.

Not run with the present `src/`: the 500 random sessions per target, the matrix, the
crash tests, the goal and lockout scripts, the manual reboot tests, the release binary
without test hooks.
Never run: the net healing a real lockout; a power cycle instead of `systemctl
reboot`; the net firing while a boot rollback runs; `try` through sudo over a
real SSH connection (only in the namespace).

## Next

1. The maintainer's answer to the first question; the repair, with its scenarios and the
   stricter random sessions; then 500 random sessions per target, once. `src/` is
   frozen then.
2. The full review of the code in a fresh session; after it the memory review, then
   security.
3. The final runs: the matrix and the short crash test, the release binary
   without test hooks, the lockout scripts (agreed time), the manual reboot
   tests, the goal scripts.
4. The tag and the release, by the maintainer.

A new finding is fixed only if it overwrites somebody's data, loses an original
without saying so, stops the automatic rollback, or silently leaves the host
worse than before 3b's last steps; anything else goes to Known gaps. What the
cleanup left for after v0.2.0: `docs/later.md`.

## Questions

- **The wrong exit 0 after two `--to`**: (1) one `copy` record per new file with all its
  names, passed on by every later rollback: `from.zig` and `model.zig`, no change of the
  plan, a guess of 30 to 40 lines (recommended); (2) such a rollback never ends with 0:
  exit 4 and the names, the tree stays wrong; (3) a known gap, and `rb-random` leaves
  these chains out.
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
