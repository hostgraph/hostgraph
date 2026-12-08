# Handoff

## Phase

Phase 1 (shell sessions, `show`/`list`, kernel matrix, fsync cost) is in
progress. Its task file, `docs/phases/phase-1.md`, is approved by the
maintainer, including the decisions taken there (typed-line steps through
bash `PS0`/`PROMPT_COMMAND` hooks, the `--tree` target look, the new
durability rule for invariant 1). Steps 1, 4 and 5 are done; next are 2, 3,
6 in that order. The repository is committed locally on `main`; there is no
remote yet, so the Mac is the only copy.

## Works

The whole matrix, `test/remote.sh all` (31 scenarios, `--fsync group`
default), passes with clean leak checks:

| Target | Kernel | Result |
|---|---|---|
| hg-sandbox (Ubuntu 26.04) | 7.0 | 31 pass |
| hg-u24@default (Ubuntu 24.04) | 6.8 | 29 pass, 2 skip |
| hg-u24@5.15 | 5.15 mainline (floor) | 28 pass, 3 skip |
| hg-deb13 (Debian 13) | 6.12 cloud | 29 pass, 2 skip |

Skips are kernel features that do not exist there (`setxattrat`,
`file_setattr`, Landlock ABI 1). Unit tests (`zig build test`) pass on the
Mac. Probe output per machine and machine facts: `docs/notes.md`.

- `hostgraph trace -- CMD`: static no-libc x86_64 binary (Zig 0.17.1),
  seccomp user notification supervisor in its own cgroup; every exec and
  mutation logged, originals saved before they change; fail closed; survives
  SIGHUP; leftover processes supervised. Captured syscalls and formats:
  `docs/events.md`. Durability: invariant 1 as currently worded in
  `CLAUDE.md`.
- `hostgraph probe [--json]`; `test/bench/apt-install.sh`.
- **Matrix runner**: `test/remote.sh <target>[,<target>...]|all
  [scenario...]`; a target is `alias` or `alias@kernel`. One target streams
  live; several run machines in parallel (targets on one machine in
  sequence), write `test/matrix/logs/<target>.log` (gitignored), and print a
  summary table built from the runner's `HGSUMMARY` line plus FAIL/LEAK
  excerpts. A machine booted into a kernel ends on its default.
  `test/matrix/targets` is the full matrix. Verified: full run, an
  unreachable alias, a malformed target.
- `test/matrix/boot-kernel.sh <alias> <default|VERSION-PREFIX>`: one-shot
  `grub-reboot`, waits for a new `boot_id`, verifies `uname -r`; refuses
  ambiguous or missing kernels. Verified 6.8 → 5.15 → 6.8 on hg-u24 and the
  no-op and error cases on all machines.
- `test/machines/provision.sh <alias> <sandbox|floor|plain>`: run on all
  three machines; reports what it changed (on the existing machines:
  nothing). The `floor` kernel download/checksum code path was exercised by
  hand (the kernel was already installed, so the script skipped it).
- E2E state and scratch dirs are in `/var/tmp/hg-e2e` (`HG_E2E_DIR`), logs in
  `/var/tmp/hg-e2e-logs`; the runner and `setup` fail on tmpfs unless a
  scenario passes `--allow-tmpfs`.

## Does not work

Full list in `docs/notes.md` → Known gaps. Relevant now:

- No `begin`/`end`/`checkpoint`, `list`, `show`, `hgr` symlink (phase 1
  steps 2 and 3).
- No fsync counters by kind/reason, no `capture-fsync.sh` (step 6).
- Events lack `ppid` and the post-state expectations phase 2 needs; originals
  lack timestamps, all xattrs/ACLs and inode flags; regenerable apt caches are
  still copied; writes by daemons for the session are invisible.
- The state-dir guard is not enforcement (phase 5 threat model).

## Half-done

Nothing.

## Next

From `docs/phases/phase-1.md`:

1. Step 2: `begin`/`end`/`checkpoint`, control socket, bash hooks, nesting
   refusal, `hgr` symlink, pty-driven scenarios.
2. Step 3: `list`, `show`, `--tree`, `--json`, `ppid` and the new ops in
   `docs/events.md` and `CLAUDE.md`.
3. Step 6: fsync counters by kind and reason, `capture-fsync.sh`, the
   apache2 benchmark on 5.15 with `group`, the concurrency microbenchmark,
   then the proposal in `docs/notes.md`. Wait for the maintainer's OK, then
   implement the approved group-commit rule (candidate 4) with the invariant 1
   rewording and one scenario per case.
4. Push to the private GitHub remote when the maintainer provides it.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
  hg-deb13 has BPF LSM enabled but lockdown `none`.

## Run

```
zig build                     # zig-out/bin/hostgraph, zig-out/bin/hg-testhelper
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-u24 goal    # selected scenarios
test/remote.sh all            # whole matrix, summary table (~1-2 min)
test/remote.sh hg-u24@5.15 goal   # boot 5.15, run, return to 6.8
test/machines/provision.sh hg-deb13 plain   # (re)provision a recreated machine
```

On a test machine, as root:

```
echo old > /var/tmp/hgdemo
hostgraph trace --state-dir /var/tmp/hgtest -- sh -c 'echo new > /var/tmp/hgdemo'
cat /var/tmp/hgtest/tx/*/events.jsonl; ls -R /var/tmp/hgtest/tx/*/undo
hostgraph probe
```
