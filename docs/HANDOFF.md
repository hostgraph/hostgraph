# Handoff

## Phase

Phase 3, part 3b, step 18 (docs and the release of v0.2.0). The code of 3b is
written and its docs are done; the cleanup, the freeze with the full review, the
final runs and the release are left (Next). Part 3a (`try`, `confirm`, health
checks) is closed. v0.1.0-alpha.1 is published on GitHub; its tag stays. This
clone has no remote: never add one or push.

## Works

- Phases 1 and 2 and parts 3a and 3b as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`, `docs/guide.md`).
  Test hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **`show` is a summary** on one 24-row screen; `--files` lists every path.
  `last` is the newest session. **`hostgraph blame PATH`**: `show`'s net change
  per step for one path, over every transaction (`docs/events.md` -> Derived
  views; `show-*`, `blame`).
- **"Could not look" is not "is not there"**, in capture (`Call.answer`;
  `look-*`) and in what a rollback reads (`src/own.zig`; `rb-unread`,
  `rb-end-unread`, `try-unread-*`).
- **The session's end is one file per session**, `end_state`
  (`docs/rollback.md` -> The session's end). A record counts as on disk only
  after what it describes (`onDisk` in `src/tx/fsmap.zig`; `rb-reset`).
- A rollback goes on from an incomplete one straight to its target
  (`rb-incomplete*`).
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
- **A failed step is left out like a skipped one**, the rest goes back, exit 1,
  a rerun does what is missing and nothing twice (invariant 5;
  `docs/rollback.md` -> Batches; `rb-failed-step`).
- **A change directly in `/` rolls back** (`openParent` in
  `src/rollback/exec.zig`; `rb-root`).
- **Verified.** The matrix (184 scenarios on all four targets) and the short crash
  test (153 crashes) ran at 427edb2, none failed, leak checks clean
  (`docs/notes.md`, step 17). `src/` has changed since. At 3629779:
  51 scenarios on all four targets, none failed or skipped, leak checks clean
  (list: `docs/phases/phase-3.md` -> Done when (3b)); every command of the guide
  on hg-deb13; `moved-installed.sh` one commit earlier. The one change of `src/`
  after it (containers in "not covered", `makesContainer` in
  `src/rollback/model.zig`): five scenarios on all four, green. The failed step:
  21 scenarios around it on all four, green, leak checks clean.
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
- On a full disk a rollback does not start; one whose undo store is full
  overwrites without a copy and its report does not say so (decided, not
  committed: Half-done).
- A rule somebody else added to a chain the session changed goes with the
  rollback, without a word (decided, not built).
- A crashed session rolled back after more than one boot overwrites what was
  changed in the boots between (decided, not built).
- A rerun of `rollback.sh` with `--force` takes a change somebody made to a file
  its first run had put back: it keeps no log (the binary keeps the change).
- Rare orders of events around units that need each other.
- After a crash, a directory the session made that a daemon outside it put
  files into (`/var/lib/nginx`) stays, exit 3 or 4 (until after v0.2.0).
- The state of a program that is not in the `app-data` list is ordinary files
  (fail2ban's sqlite file: exit 4).
- Somebody else's edit, made while the session's command runs, to an object the
  session changed counts as the session's.
- `rollback.sh` saves nothing it overwrites, cannot itself be rolled back, and
  is too slow for a distribution upgrade.
- An armed `try` at boot without a working binary is not rolled back.
- Kernel modules, mounts, tc qdiscs, containers are not rolled back.

## Half-done

The full disk: a draft of its `src/` part, not committed,
`/var/tmp/hostgraph-item4-draft.patch` (applies to the present `src/`), over its
line limit (Questions), without scenarios. Not run with the present `src/`: the matrix, the crash test (also
`CRASH_TO=1`, `CRASH_MAXCOPY`), the goal scripts, the
lockout scripts, the manual reboot tests (`test/boot/`, `test/crash/re*.sh`).
Never run: the net healing a real lockout; a power cycle instead of `systemctl
reboot`; the net firing while a boot rollback runs; `try` through sudo over a
real SSH connection (only in the namespace).

## Next

1. The four designs, decided by the maintainer: the failed step is built. Then
   the full disk (Questions), a crashed session rolled back several boots later
   (`journalctl -b -1` gives the previous boot on systemd 255, 257 and 259), the
   note about a chain somebody else changed too; two real boots on hg-sandbox;
   `/code-review high` on them; their scenarios on all four targets; the docs.
2. The cleanup (`docs/phases/phase-3.md` -> The cleanup after 3b), then the
   crash test with `CRASH_TO=1` and with `CRASH_MAXCOPY`.
3. The freeze, and the full code and security review in a fresh session.
4. The final runs: the matrix and the short crash test, the release binary
   without test hooks, the lockout scripts (agreed time), the manual reboot
   tests, the goal scripts.
5. The tag and the release, by the maintainer.

A new finding is fixed only if it overwrites somebody's data, loses an original
without saying so, stops the automatic rollback, or silently leaves the host
worse than before 3b's last steps; anything else goes to Known gaps.

## Questions

- The full disk: its draft is +168 net lines in `src/`, the limit is +90.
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
