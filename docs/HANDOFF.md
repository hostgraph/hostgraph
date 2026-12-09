# Handoff

## Phase

Phase 1 (shell sessions, `show`/`list`, kernel matrix, fsync cost) is
complete as far as `docs/phases/phase-1.md` → "Done when" can be checked
here: every step is done, including the approved step 6 changes (group
commit for session-created objects, hash before copy). It waits for the
maintainer's review of the phase report before phase 2 starts. The
repository is committed locally on `main`; there is no remote yet, so the
Mac is the only copy.

## Works

The whole matrix, `test/remote.sh all` (43 scenarios), passes with clean
leak checks: hg-sandbox (Ubuntu 26.04, 7.0) 43 pass; hg-u24 (Ubuntu 24.04)
6.8: 41 pass, 2 skip, and 5.15 mainline: 40 pass, 3 skip; hg-deb13 (Debian
13, 6.12 cloud) 41 pass, 2 skip. Skips are kernel features missing there.
`zig build test`: 54 unit tests, on the Mac.

- `hostgraph trace -- CMD`: seccomp user-notification supervisor in its own
  cgroup; every exec and mutation logged, originals saved before they change;
  fail closed; survives SIGHUP; leftovers supervised. `ppid` on every event.
  `meta.json` records `user` (effective uid/name, login uid/name from
  `/proc/self/loginuid`, `SUDO_USER`). Formats: `docs/events.md`.
- Durability (invariant 1 as reworded in `CLAUDE.md`): originals and every
  unlink/rename/rmdir/setxattr touching a pre-session object are synced
  before the syscall continues; the rest is group-committed. Objects
  created in the session are tracked by (dev, ino, birth time), or inode
  generation where there is no birth time (`src/capture/objset.zig`).
  Originals up to 1 MiB are hashed first; a blob already durable in the
  transaction is not written again. Scenarios `group-new` (one session per
  case of the rule), `inode-reuse` (a reused inode number created outside
  the session is not taken for the session's object; verified to fail with
  a (dev, ino)-only identity), `group-commit`.
- Cost (`apt-get install apache2`, `test/bench/apt-install.sh apache2 3`):
  `--fsync group` +15–27% over plain on 7.0, 6.8 and 5.15 (was +57–59%),
  ~215 fsyncs per run (was ~1505). Numbers, per-capture costs, the
  microbenchmark and the proposal history: `docs/notes.md` → Measurements.
- `hostgraph begin` (`hgr` symlink installed by `zig build`): supervised
  `$SHELL` with prompt marker `[hgr <short id>]`, `HOSTGRAPH_TX` exported.
  bash gets a generated rcfile (`<tx>/shellrc`: sources `~/.bashrc`, marker,
  `PS0`/`PROMPT_COMMAND` hooks) so each typed line is a step with its text
  (`step`/`step_end` events; a line kept out of history is `line: null`; the
  hook's exec argv is redacted). Everything before the first typed line
  (rc files, the first prompt) is step 0, "session shell"; typed lines start
  at 1. sh/dash: marker via `PS1`, process rule. Other shells: notice only.
  `hostgraph checkpoint LABEL` (synced, numbered), `hostgraph end`, nested
  `begin`/`trace` refused by cgroup (exit 2). Control socket
  `@hostgraph/<txid>`, peers must be in the session cgroup (a safety check,
  not enforcement). End line: `session X ended: N steps with changes, M
  originals saved.` (reason shown when not a plain exit). Scenarios
  `begin-*`, `control-peer` (pty-driven via `test/e2e/hgpty.py`). The
  phase Goal session was run on hg-sandbox and behaves as specified.
- Path classes (`src/pathclass.zig`, `docs/path-classes.md`): system,
  dpkg-db, log, runtime, shell-history, cache, app-data, each with a show
  policy and a rollback policy for phase 2. Invariant 10 (rollback never
  destroys evidence) in `CLAUDE.md`.
- `hostgraph list [--json]`: short id, local start time with zone (TZ or
  `/etc/localtime`, parsed without libc in `src/view/tz.zig`), user, kind,
  status, counts, command. `hostgraph show TX [--tree] [--all] [--json]`:
  header with user and local time; flat view grouped by class; tree of
  steps, processes and changes with fates in later steps; hidden classes,
  unchanged files and empty steps counted in a footer; `--json` complete.
  Untrusted bytes escaped, width = tty or 80, ASCII outside UTF-8 locales.
  Pure code in `src/view/` with golden tests; scenario `show-list`.
- Fsync instrumentation in `meta.json` `stats` (per kind, per sync reason,
  deferred events, tracked objects); `test/bench/capture-fsync.sh`,
  `test/bench/sync-reasons.py`, `hg-testhelper fsync-pattern`.
- Matrix runner, `boot-kernel.sh`, `provision.sh`, e2e dirs on disk: as in
  `CLAUDE.md` → Testing.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- Step labels are hooks, not enforcement: removing both bash hooks in one
  line leaves that line open and every later command lands in its step.
- A created object's identity is learned at the next notification; on a
  filesystem without birth time, an object swapped into that path from
  outside in between could be taken for the session's (none in the matrix).
- `show` reads whole logs into memory; `list` loads every transaction (no
  index). Display width counts code points (wide CJK characters overflow).
- Line counts compare with files as they are now (no `after` until phase 2).
- Path classes only drive `show`; capture still copies everything
  (including caches and logs), invariant 6 paths are not excluded yet, and
  there is no rollback.
- Only ext4 measured; no XFS or btrfs numbers.
- Events lack the post-state expectations phase 2 needs; originals lack
  timestamps, all xattrs/ACLs and inode flags; writes by daemons for the
  session are invisible.

## Half-done

Nothing.

## Next

1. Maintainer reviews the phase 1 report.
2. Phase 2 task file (rollback). Inputs already written down:
   `CLAUDE.md` → Phase 2 direction, `docs/notes.md` → "For phase 2"
   (XFS/btrfs numbers on loop mounts, record-only capture for never-restored
   classes, concurrent syncs with their two rollback rules), path classes.
3. Push to the private GitHub remote when the maintainer provides it.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
- `docs/phases/phase-1.md` proposed `src/cmd/{begin,end,checkpoint,list,
  show}.zig` and `src/view/load.zig`; the code has `src/cmd/{supervise,
  client,view}.zig` and loading inside `src/view/model.zig`
  (`CLAUDE.md` → Code layout is current). Keep, or split as proposed?

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox group-new inode-reuse   # selected scenarios
test/remote.sh all            # whole matrix, summary table
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
hostgraph show abc123 --json | python3 -m json.tool | less
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
test/bench/apt-install.sh apache2 3   # overhead (changes apt state; test machines only)
```
