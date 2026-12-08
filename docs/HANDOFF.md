# Handoff

## Phase

Phase 1 (shell sessions, `show`/`list`, kernel matrix, fsync cost) is in
progress. Its task file, `docs/phases/phase-1.md`, is approved by the
maintainer, including the decisions taken there (typed-line steps through
bash `PS0`/`PROMPT_COMMAND` hooks, the `--tree` target look, the new
durability rule for invariant 1). Steps 1 and 5 are done; 2, 3, 4 and 6 have
not started. The repository is committed locally on `main`; there is no
remote yet, so the Mac is the only copy.

## Works

Verified by the e2e suite (31 scenarios, `--fsync group` default) via
`test/remote.sh <alias>`, leak check clean everywhere:

| Machine | Kernel | Result |
|---|---|---|
| hg-sandbox (Ubuntu 26.04) | 7.0 | 31 pass |
| hg-u24 (Ubuntu 24.04) | 6.8 | 29 pass, 2 skip |
| hg-u24 | 5.15 mainline (floor) | 28 pass, 3 skip |
| hg-deb13 (Debian 13) | 6.12 cloud | 29 pass, 2 skip |

Skips are kernel features that do not exist there (`setxattrat`,
`file_setattr`, Landlock ABI 1). Unit tests (`zig build test`) pass on the
Mac. Probe output per machine: `docs/notes.md`.

- `hostgraph trace -- CMD`: static no-libc x86_64 binary (Zig 0.17.1),
  seccomp user notification supervisor in its own cgroup; every exec and
  mutation logged, originals saved before they change; fail closed; survives
  SIGHUP; leftover processes supervised. Captured syscalls and formats:
  `docs/events.md`. Durability: invariant 1 as currently worded in
  `CLAUDE.md` (originals and unlink/rmdir/rename/setxattr synced before the
  syscall continues, the rest group-committed).
- `hostgraph probe [--json]`; `test/bench/apt-install.sh`.
- `test/machines/provision.sh <alias> <sandbox|floor|plain>`: disables
  auto-updates, holds snaps, installs rsync/python3, and for `floor` installs
  mainline 5.15.227 with checksum verification and `GRUB_DEFAULT=saved`.
  Run twice on hg-deb13 (`plain`): works and is idempotent. The `floor` and
  `sandbox` roles have **not been run** (existing machines need the
  maintainer's OK). hg-u24 was set up by hand earlier (`GRUB_DEFAULT=saved`
  is in `/etc/default/grub`, not in `grub.d`).

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- No `begin`/`end`/`checkpoint`, `list`, `show`, `hgr` symlink (phase 1
  steps 2 and 3).
- `test/remote.sh` takes one alias; no `boot-kernel.sh`, no matrix summary
  (step 4). Switching hg-u24 to 5.15 is manual: `grub-reboot` to the 5.15
  entry of the "Advanced options" submenu, reboot; a plain reboot returns to
  6.8.
- Events lack `ppid` and the post-state expectations phase 2 needs; originals
  lack timestamps, all xattrs/ACLs and inode flags; regenerable apt caches are
  still copied; writes by daemons for the session are invisible.
- The state-dir guard is not enforcement (phase 5 threat model).

## Half-done

Nothing in code. `test/machines/provision.sh` is new and untested for
`floor` and `sandbox` (see Works).

## Next

From `docs/phases/phase-1.md`:

1. Step 4: kernel matrix (`remote.sh` with several targets, `test/matrix/
   targets`, `boot-kernel.sh`, `HGSUMMARY` line, summary table), with
   hg-deb13 in `targets`.
2. Step 2: `begin`/`end`/`checkpoint`, control socket, bash hooks, nesting
   refusal, `hgr` symlink, pty-driven scenarios.
3. Step 3: `list`, `show`, `--tree`, `--json`, `ppid` and the new ops in
   `docs/events.md` and `CLAUDE.md`.
4. Step 6: fsync counters by kind and reason, `capture-fsync.sh`, the
   apache2 benchmark on 5.15 with `group`, the concurrency microbenchmark,
   then the proposal in `docs/notes.md`. Wait for the maintainer's OK, then
   implement the approved group-commit rule (candidate 4) with the invariant 1
   rewording and one scenario per case.
5. Push to the private GitHub remote when the maintainer provides it.

## Questions

- Running `provision.sh` on hg-u24 (`floor`) and hg-sandbox (`sandbox`) to
  test those roles: needs the maintainer's OK.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
  hg-deb13 has BPF LSM enabled but lockdown `none`.

## Run

```
zig build                     # zig-out/bin/hostgraph, zig-out/bin/hg-testhelper
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check on one machine
test/remote.sh hg-u24 goal    # selected scenarios
test/machines/provision.sh hg-deb13 plain   # (re)provision a recreated machine
```

On a test machine, as root:

```
echo old > /tmp/hgdemo
hostgraph trace --state-dir /tmp/hgtest -- sh -c 'echo new > /tmp/hgdemo'
cat /tmp/hgtest/tx/*/events.jsonl; ls -R /tmp/hgtest/tx/*/undo
hostgraph probe
```
