# Handoff

## Phase

Phase 0 (supervisor spike): done and reviewed by the maintainer. Phase 1 has
not started; it gets its own task file in `docs/phases/` from the maintainer.
The repository is committed locally on `main`; there is no remote yet (a
private GitHub repo will be added), so the Mac is the only copy.

## Works

Verified by the e2e suite (31 scenarios) via `test/remote.sh`:
hg-sandbox (Ubuntu 26.04, 7.0) 31/31 pass, leak check clean. hg-u24
(Ubuntu 24.04) passed the 30 scenarios that existed before the group-commit
change: 6.8 28 pass + 2 skip, 5.15 27 pass + 3 skip (skips are kernel features
that do not exist there). Unit tests (`zig build test`) pass on the Mac.

- `hostgraph trace -- CMD`: static no-libc x86_64 binary (Zig 0.17.1). Runs
  CMD via `clone3(CLONE_INTO_CGROUP)` in `/sys/fs/cgroup/hostgraph/<txid>`
  under a seccomp user-notification filter (arch check, x32 → ENOSYS,
  `io_uring_setup` → EPERM). Exits with CMD's status; 125 on internal errors.
  `meta.json` `mode` is `transact`: every supervised session saves originals.
- Captured, each with a scenario: execve/execveat; open family with write
  flags (incl. openat2, creat, open_by_handle_at); truncate; unlink, rmdir;
  rename family (EXCHANGE, NOREPLACE); mkdir, mknod; chmod and chown
  families incl. fchmodat2; link/linkat (incl. `O_TMPFILE`); symlink; all
  xattr set/remove variants incl. setxattrat; file_setattr.
- Undo store: originals copied to `undo/<2>/<sha256>` (real copy, 0600,
  content dedup). First-touch model (`before` once per path, `prior` after),
  symlink targets, hardlink detection, `uncaptured` with reasons.
- Durability (invariant 1 as reworded): originals and unlink/rmdir/rename/
  setxattr events are fsynced before the syscall continues; everything else
  is group-committed every ≤ 50 ms and at session end (`--fsync group`,
  default; `--fsync all` and `--fsync-interval MS` exist). apache2 install:
  +56% (`group`) vs +159% (`all`) on 7.0.
- Fail closed, signal handling (survives SIGHUP etc., Ctrl-C reaches the
  command), leftover processes supervised until the cgroup empties.
- State-dir safety guard (EACCES + `denied`); `trace --landlock`
  (experimental, ABI ≥ 2).
- `hostgraph probe [--json]`; `test/bench/apt-install.sh`.
- Formats: `docs/events.md`. Measurements, quirks, gaps: `docs/notes.md`.

## Does not work

Full list in `docs/notes.md` → Known gaps. Most relevant next:

- Events lack the post-state expectations phase 2's conditional reverse
  replay needs (identity with dev/btime, renames with `prior`, new objects'
  identity, xattr new values); listed in `CLAUDE.md` → Phase 2 direction.
- Originals do not include timestamps, all xattrs/ACLs, or inode flags.
- Regenerable paths (apt caches and lists) are still copied.
- Writes by daemons on the session's behalf are invisible; application-data
  exclusion (invariant 6) is not implemented.
- Single-threaded notification loop.
- The state-dir guard is not enforcement; a root session can attack the
  supervisor (phase 5 threat model).
- No `hgr` symlink, `show`, `begin`/`end`, `checkpoint` (phase 1).
- `--fsync group` has not been run on hg-u24 (6.8 or 5.15) yet.

## Half-done

Nothing.

## Next

1. Push to the private GitHub remote when the maintainer provides it.
2. Phase 1, from its task file (`docs/phases/phase-1.md`, to be written by
   the maintainer).
3. Run the suite on hg-u24 (6.8 and 5.15) with the group-commit change at the
   start of phase 1.
4. `test/matrix/boot-kernel.sh <alias> <5.15|default>`.
5. Debian 13 (6.12) in the matrix when the VM exists.

## Questions

- Debian 13 VM: when available.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/hostgraph, zig-out/bin/hg-testhelper
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check on the sandbox
test/remote.sh hg-u24 goal    # one scenario on hg-u24 (boots 6.8 by default)
```

hg-u24 boots 6.8 by default; for the 5.15 floor use `grub-reboot` to the 5.15
entry and reboot (a plain reboot returns to 6.8).

On a test machine, as root:

```
echo old > /tmp/hgdemo
hostgraph trace --state-dir /tmp/hgtest -- sh -c 'echo new > /tmp/hgdemo'
cat /tmp/hgtest/tx/*/events.jsonl; ls -R /tmp/hgtest/tx/*/undo
hostgraph probe
```
