# Handoff

## Phase

Phase 1 (shell sessions, `show`/`list`, kernel matrix, fsync cost) is in
progress; its task file `docs/phases/phase-1.md` is approved. Steps 1-5 are
done. Step 6 (fsync cost measurement and the approved group-commit rule)
waits until the maintainer has reviewed real `begin`/`show` output. The
repository is committed locally on `main`; there is no remote yet, so the
Mac is the only copy.

## Works

The whole matrix, `test/remote.sh all` (41 scenarios), passes with clean
leak checks: hg-sandbox (Ubuntu 26.04, 7.0) 41 pass; hg-u24 (Ubuntu 24.04)
6.8: 39 pass, 2 skip, and 5.15 mainline: 38 pass, 3 skip; hg-deb13 (Debian
13, 6.12 cloud) 39 pass, 2 skip. Skips are kernel features missing there.
`zig build test`: 45 unit tests, on the Mac.

- `hostgraph trace -- CMD`: seccomp user-notification supervisor in its own
  cgroup; every exec and mutation logged, originals saved before they change;
  fail closed; survives SIGHUP; leftovers supervised. `ppid` on every event.
  Formats: `docs/events.md`.
- `hostgraph begin` (`hgr` symlink installed by `zig build`): supervised
  `$SHELL` with prompt marker `[hgr <short id>]`, `HOSTGRAPH_TX` exported.
  bash gets a generated rcfile (`<tx>/shellrc`: sources `~/.bashrc`, marker,
  `PS0`/`PROMPT_COMMAND` hooks) so each typed line is a step with its text
  (`step`/`step_end` events; a line kept out of history is `line: null`; the
  hook's exec argv is redacted). sh/dash: marker via `PS1`, process rule.
  Other shells: notice only. `hostgraph checkpoint LABEL` (synced event,
  numbered), `hostgraph end` (SIGHUP to the shell, leftovers still
  supervised), nested `begin`/`trace` refused by cgroup (exit 2). Control
  socket `@hostgraph/<txid>`, peers must be in the session cgroup (a safety
  check, not enforcement). `end_reason`: exit, end, hangup, signal N.
  Scenarios: `begin-*`, `control-peer` (pty-driven via `test/e2e/hgpty.py`).
- `hostgraph list [--json]` and `hostgraph show TX [--tree] [--all]
  [--json]` (TX: full txid, short id, or unique prefix; default state dir
  `/var/lib/hostgraph`). Net change per path (temp names hidden, renames
  followed), steps with typed lines or top-process argv, process level when
  more than one process changed something, more than 5 changes under one
  top-level directory collapsed, daemon clients marked "(executed by
  systemd)", checkpoints between steps, steps without changes and files
  unchanged now hidden unless `--all`, Myers line counts against the current
  files, `crashed` for a running tx whose supervisor is gone. Untrusted bytes
  escaped, width = tty or 80, ASCII outside UTF-8 locales. Pure code in
  `src/view/` with golden tests; scenario `show-list`. Demo run on
  hg-sandbox (a session with sed, mv, checkpoint, `dpkg -i`) matched the
  design.
- Matrix runner, `boot-kernel.sh`, `provision.sh`, e2e dirs on disk: as in
  `CLAUDE.md` → Testing.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- Step labels are hooks, not enforcement: removing both bash hooks in one
  line leaves that line open and every later command lands in its step.
- Commands from `~/.bashrc` at startup (`lesspipe`, `dircolors`) get
  process-rule steps before the first typed line, so typed steps start at 3
  on Ubuntu root (hidden in `show`, visible in `--all`/`--json`).
- `show` reads whole logs into memory; `list` loads every transaction (no
  index). Display width counts code points (wide CJK characters overflow).
- Line counts compare with files as they are now (no `after` until phase 2).
- No fsync counters by kind/reason, no `capture-fsync.sh` (step 6).
- Events lack the post-state expectations phase 2 needs; originals lack
  timestamps, all xattrs/ACLs and inode flags; regenerable apt caches are
  still copied; writes by daemons for the session are invisible.

## Half-done

Nothing.

## Next

1. Maintainer reviews the demo output (`begin`, `list`, `show`, `--tree`,
   `--json`). Open question below.
2. Step 6 from `docs/phases/phase-1.md`: fsync counters by kind and reason,
   `capture-fsync.sh`, the apache2 benchmark on 5.15 with `group`, the
   concurrency microbenchmark, then the proposal in `docs/notes.md`; after
   the maintainer's OK, implement the approved rule with the invariant 1
   rewording and one scenario per case.
3. Push to the private GitHub remote when the maintainer provides it.

## Questions

- Should commands run by `~/.bashrc` before the first prompt belong to step
  0 ("session shell") instead of getting process-rule steps? Recommended:
  yes (typed steps would start at 1).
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
