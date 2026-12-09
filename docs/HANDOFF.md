# Handoff

## Phase

Phase 1 (shell sessions, `show`/`list`, kernel matrix, fsync cost) is in
progress; its task file `docs/phases/phase-1.md` is approved. Steps 1-5 are
done, including the maintainer's review fixes to `show`/`list` (path
classes, fates, user and local time, step 0 for shell startup). Step 6
is measured: fsync counters, benchmarks and the proposal are done; the
proposal waits for the maintainer's OK before anything that affects
durability changes. The
repository is committed locally on `main`; there is no remote yet, so the
Mac is the only copy.

## Works

The whole matrix, `test/remote.sh all` (41 scenarios), passes with clean
leak checks: hg-sandbox (Ubuntu 26.04, 7.0) 41 pass; hg-u24 (Ubuntu 24.04)
6.8: 39 pass, 2 skip, and 5.15 mainline: 38 pass, 3 skip; hg-deb13 (Debian
13, 6.12 cloud) 39 pass, 2 skip. Skips are kernel features missing there.
`zig build test`: 52 unit tests, on the Mac.

- `hostgraph trace -- CMD`: seccomp user-notification supervisor in its own
  cgroup; every exec and mutation logged, originals saved before they change;
  fail closed; survives SIGHUP; leftovers supervised. `ppid` on every event.
  `meta.json` records `user` (effective uid/name, login uid/name from
  `/proc/self/loginuid`, `SUDO_USER`). Formats: `docs/events.md`.
- `hostgraph begin` (`hgr` symlink installed by `zig build`): supervised
  `$SHELL` with prompt marker `[hgr <short id>]`, `HOSTGRAPH_TX` exported.
  bash gets a generated rcfile (`<tx>/shellrc`: sources `~/.bashrc`, marker,
  `PS0`/`PROMPT_COMMAND` hooks) so each typed line is a step with its text
  (`step`/`step_end` events; a line kept out of history is `line: null`; the
  hook's exec argv is redacted). Everything before the first typed line
  (rc files, the first prompt) is step 0, "session shell"; typed lines start
  at 1. sh/dash: marker via `PS1`, process rule. Other shells: notice only.
  `hostgraph checkpoint LABEL` (synced event, numbered), `hostgraph end`
  (SIGHUP to the shell, leftovers still supervised), nested `begin`/`trace`
  refused by cgroup (exit 2). Control socket `@hostgraph/<txid>`, peers must
  be in the session cgroup (a safety check, not enforcement). `end_reason`:
  exit, end, hangup, signal N. Scenarios: `begin-*`, `control-peer`
  (pty-driven via `test/e2e/hgpty.py`).
- Path classes (`src/pathclass.zig`, `docs/path-classes.md`): system,
  dpkg-db, log, runtime, shell-history, cache, app-data, each with a show
  policy (shown, collapsed, hidden, marked) and a rollback policy for phase
  2. Invariant 10 (rollback never destroys evidence) in `CLAUDE.md`.
- `hostgraph list [--json]`: short id, local start time with zone (TZ or
  `/etc/localtime`, TZif and POSIX TZ parsed in `src/view/tz.zig`, no
  libc), user (login name first), kind, status, counts, command.
- `hostgraph show TX [--tree] [--all] [--json]` (TX: full txid, short id,
  or unique prefix; default state dir `/var/lib/hostgraph`). Header with
  user (login, sudo, effective) and local start time. Net change per path
  (temp names hidden, renames followed). Flat view grouped by class, sorted
  by path, a heading with the rollback note per non-system class. Tree:
  steps with typed lines or top-process argv, the step's own process not
  repeated when its argv is the typed line, process level otherwise,
  collapsed classes one line, more than 5 changes under one top directory
  one line, daemon clients "(executed by systemd)", checkpoints between
  steps, the fate of a path in later steps ("changed; renamed to b.conf in
  step 3", "removed in step 7"). Hidden classes, unchanged files and empty
  steps are counted in a footer and shown with `--all`. `--json` has
  everything, with `class`, `hidden_by_default`, `unchanged_now`, `fate`.
  Line counts by Myers diff against the current files; `crashed` for a
  running tx whose supervisor is gone. Untrusted bytes escaped, width = tty
  or 80, ASCII outside UTF-8 locales. Pure code in `src/view/` with golden
  tests; scenario `show-list`. Demo run on hg-sandbox (sed, mv, checkpoint,
  `dpkg -i`) matched the design.
- Fsync instrumentation: meta.json `stats` counts fsyncs per kind (undo
  blob, `undo/xx/`, `undo/`, synced event, group commit) and synced events
  per reason, each with total nanoseconds (`docs/events.md` → meta.json).
  `test/bench/capture-fsync.sh` (cost per capture by case, plus the
  `hg-testhelper fsync-pattern` microbenchmark, sequential vs concurrent
  syncs), `test/bench/sync-reasons.py` (which synced events touch only
  session-created objects), `test/bench/apt-install.sh` prints both. Numbers
  for hg-sandbox 7.0, hg-u24 6.8 and 5.15, and the proposal, are in
  `docs/notes.md` → Measurements.
- Matrix runner, `boot-kernel.sh`, `provision.sh`, e2e dirs on disk: as in
  `CLAUDE.md` → Testing.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- Step labels are hooks, not enforcement: removing both bash hooks in one
  line leaves that line open and every later command lands in its step.
- `show` reads whole logs into memory; `list` loads every transaction (no
  index). Display width counts code points (wide CJK characters overflow).
- Line counts compare with files as they are now (no `after` until phase 2).
- Path classes only drive `show` so far; capture still copies caches, and
  there is no rollback yet.
- Overhead of `apt-get install apache2` with `--fsync group` is +57–59%
  on all three kernels; 93% of its synced events are renames/unlinks of
  session-created objects (proposal item 1 removes them). Not measured on
  XFS.
- Events lack the post-state expectations phase 2 needs; originals lack
  timestamps, all xattrs/ACLs and inode flags; writes by daemons for the
  session are invisible.

## Half-done

Nothing.

## Next

1. After the maintainer's OK on the proposal (`docs/notes.md` → Proposal):
   group-commit events that touch no pre-session object (invariant 1
   rewording from `docs/phases/phase-1.md` step 6, one scenario per case,
   checked through `synced_*` counters), then hash before copy; re-run
   `apt-install.sh apache2 3` on the three kernels and record the result.
2. Phase 1 "Done when" review and report (`docs/phases/phase-1.md`).
3. Push to the private GitHub remote when the maintainer provides it.

## Questions

- The step 6 proposal in `docs/notes.md`: implement items 1 (group-commit
  for session-created objects) and 2 (hash before copy) now, defer item 3
  (concurrent syncs) to phase 2 with the rollback rules it relies on, drop
  item 4 (flat undo layout)?
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox begin-steps show-list   # selected scenarios
test/remote.sh all            # whole matrix, summary table
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
hostgraph show abc123 --json | python3 -m json.tool | less
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
