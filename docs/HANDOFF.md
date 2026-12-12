# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: step 9 (path classes drive capture) is done on
`main` except the D8 sync change, which waits for the maintainer's OK on
the invariant 1 wording; steps 10–15 not started.

## Works

`test/remote.sh all` passes with clean leak checks after step 9:
hg-sandbox (Ubuntu 26.04, 7.0) 67 pass; hg-u24 (Ubuntu 24.04) 65 pass on
6.8 and 64 on 5.15 mainline; hg-deb13 (Debian 13, 6.12) 65 pass. Skips are
kernel features missing there (`file_setattr`, `setxattrat`, Landlock ABI
1). `zig build test` passes.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show`, invariant 1 with group commit, fail closed, SIGHUP survival,
  leftovers. Formats: `docs/events.md`.
- Part 2a, file rollback: `docs/rollback.md` (model, plan, conflicts,
  WAL, boot recovery, `--to` and chains, `rollback.sh`, batches,
  failpoints, limits); as-built notes per step in
  `docs/phases/phase-2.md`; 2a report there (matrix, crash tests, times).
- Step 9, path classes drive capture:
  - D5: the debconf database (`/var/cache/debconf`) and apt's
    `extended_states` are `dpkg-db`. Sessions touching them are refused
    by rollback until step 10, like any `dpkg-db` change (`rb-refuse`).
  - Audit of `cache` and `runtime` with a verdict per path:
    `docs/path-classes.md`. Project lock files (`Cargo.lock`, ...) are
    `system`; tree rules come before name rules.
  - `log`, `runtime`, `shell-history`, `cache`, `app-data` are
    record-only: events with `before` metadata and `id`, no content
    copied, `record_only` names the class; `final` of such an end path
    has stat fields only. Copied as before: files with other names,
    directories whose subtree may hold restorable paths, both ends of a
    rename between classes, objects moved there from a restorable path
    (`docs/events.md` -> Record-only paths). Scenario `classes-capture`;
    `rb-script` has a cross-class case; `hgcheck.py` asserts no hash on
    any record-only event.
  - Rollback judges a pre-session object by its name before the
    session's renames, and a session-created name by its path with those
    renames undone (fixes two 2a gaps: an `/etc` file edited after its
    directory moved into a cache tree was left as "cache", a file created
    there was left in `/etc` after the directory came back).
  - An object left at a record-only path (no hash in its `final`) is
    still a conflict when changed after the session (size, mtime), in
    the binary and `rollback.sh`; i/a flags come from `setattr` events
    (`classes-capture`). The 2a Goal (`goal-2a.py`) runs unchanged except
    "4 originals saved" (`.bash_history` is record-only); transcript and
    Goal text updated.
  - `show`: a record-only file shows its size before and after, is not
    an original saved, never "edited later".
  - Measured (`docs/notes.md` -> Record-only classes): apache2 install
    +21–22% with `--fsync group` (was +23–24%), 6.4 MB copied (was ~65
    MB), `final` pass 79–108 ms (was 320–360 ms); state dir on
    loop-mounted XFS and btrfs (+20%, +27% with `group`).

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Record-only events are still synced (invariant 1 as written). D8's
  change is ready but not on `main` (see Half-done).
- An object left at a record-only path, changed after the session with
  its size and mtime put back, is not seen as changed (no hash).
- The rollback crash test has not run since step 9's planner change
  (original names through renames); the e2e matrix has.
- A file's other names that the session never named are neither
  recorded nor restored (e.g. an `/etc` name of a log file's inode); a
  hard link whose other name is in another directory comes back as a
  copy.
- Without the binary, `rollback.sh --to N` then a full `rollback.sh` is a
  dead end (conflicts). The rebuilt state after a `rollback.sh` finish
  trusts the clock.
- A directory moved by an ancestor's rename has no `final` and keeps the
  rollback's times; a directory created before a checkpoint and changed
  after it keeps the rollback's times after `--to`.
- `syncfs` barriers flush whole filesystems (D10); `rollback.sh` is slow
  on big plans (70–228 s for the crash workload).
- Packages, systemd, sysctl, network: steps 10–13. Sessions that change
  `dpkg-db` (now including debconf and `extended_states`) are refused.
- Runtime configuration in `/run` (`/run/systemd/system`, netplan's
  `/run/systemd/network`, ...) is runtime: recorded, never restored.
- The boot unit follows the binary that last ran a rollback; a marker
  whose state dir is gone for good fails the unit every boot.

## Half-done

- **D8 (record-only events group-committed)**: implemented and measured
  on the git branch `d8-record-only-sync` (one commit on top of step 9:
  `capture.zig` `mustSyncNow` and `heldOne`, stat
  `deferred_record_only`, a `classes-capture` check). Not merged:
  invariant 1 in `CLAUDE.md` still requires those events to be synced,
  and its new wording needs the maintainer's OK. Once approved: merge,
  reword invariants 1 and 3 as proposed in `docs/phases/phase-2.md` ->
  step 9 (end of "As built"), run `test/remote.sh all`.

## Next

1. Maintainer: the invariant 1 wording (D8), see Questions; the audit's proposals
   (ucf and `deb-systemd-helper-*` to `dpkg-db` with step 10/11; `/run`
   configuration restored while `boot_id` is unchanged).
2. Step 10, packages (`src/pkg/dpkg.zig`, `hostgraph-testpkg` 1.0/2.0,
   `.deb` cache), then 11 (units), 12 (sysctl), 13 (network: run on
   hg-deb13 first, only at a time agreed with the maintainer, who must be
   at the provider's console), 14 (risk zone: measure and propose only), 15.
   State-changing ioctls Hostgraph does not record are recorded as
   `uncaptured` (D9 extended; which ones: see Questions).
4. Crash test (`test/crash/rollback-crash.sh all`) after step 9's
   planner change, together with step 10's.
3. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; boot unit's own binary copy; "follows
   the conflict at …" (`docs/notes.md` → For phase 2).

## Questions

- The invariant 1 wording for D8 and the matching invariant 3 clause
  (`docs/phases/phase-2.md` -> step 9, As built).
- Which state-changing ioctls the D9 extension covers beyond step 1's
  record-only list, and in which step (e.g. socket ioctls `SIOCADDRT`,
  `SIOCSIFFLAGS` with step 13? `ioctlRecordOnly` matches the fd's
  filesystem type, sockets would need another match).
- Project lock files are `system` (restored) and tree rules come before
  name rules: implemented in step 9, beyond D5; veto possible.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox classes-capture rb-classes   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test (crashes the machines, ~3 h)
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree
hostgraph rollback abc123 [--to LABEL] [--dry-run]
hostgraph recover             # resume interrupted rollbacks
test/bench/apt-install.sh apache2 3                    # overhead (changes the host)
BENCH_DIR=$(test/bench/loopfs.sh up xfs) test/bench/capture-fsync.sh 200 3; test/bench/loopfs.sh down xfs
```
