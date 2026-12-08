# Handoff

## Phase

Phase 0 (supervisor spike): complete against its "Done when" list
(`docs/phases/phase-0.md`, with the maintainer's change: 5.15 floor run on
hg-u24 instead of a 22.04 VM). Waiting for maintainer review before phase 1.
Nothing is committed yet: the git repository has no commits.

## Works

Verified by the e2e suite (30 scenarios) via `test/remote.sh`:
hg-sandbox (Ubuntu 26.04, 7.0) 30/30 pass; hg-u24 (Ubuntu 24.04) on 6.8:
28 pass, 2 skip; on 5.15: 27 pass, 3 skip. Skips are kernel features that do
not exist there (`setxattrat`, `file_setattr`, Landlock ABI ≥ 2). Leak check
clean on all three. Unit tests (`zig build test`) pass on the Mac.

- `hostgraph trace -- CMD`: static no-libc x86_64 binary (Zig 0.17.1).
  Spawns CMD with `clone3(CLONE_INTO_CGROUP)` into
  `/sys/fs/cgroup/hostgraph/<txid>`, seccomp user notification filter
  (x86_64 arch check, x32 → ENOSYS, `io_uring_setup` → EPERM, open-family
  syscalls notified only with write flags), listener fd over SCM_RIGHTS.
  Exits with CMD's status; 125 on internal errors.
- Captured: execve/execveat (argv, chain, step); open/openat/openat2/creat/
  open_by_handle_at with write flags; truncate; unlink/unlinkat/rmdir;
  rename/renameat/renameat2 (incl. EXCHANGE, NOREPLACE); mkdir/mkdirat;
  mknod/mknodat; chmod/fchmod/fchmodat/fchmodat2; chown family; link/linkat
  (incl. `O_TMPFILE` + `AT_EMPTY_PATH`); symlink/symlinkat; all xattr
  set/remove variants incl. setxattrat/removexattrat; file_setattr. Each has a
  scenario.
- Write-ahead undo store: originals copied to `undo/<2>/<sha256>` (real copy,
  0600, dedup by content), fsynced, event fsynced, then CONTINUE. First-touch
  model (`before` once per path, `prior` after), symlink targets, hardlink
  detection (`same_inode_as`), `uncaptured` for over-size, unreadable,
  block devices, pseudo-fs paths, inherited writable fds.
- Event log and meta.json as documented in `docs/events.md`; meta.json
  includes the full probe result, NNP choice, Landlock decision, stats,
  leftover pids.
- Fail closed (supervisor SIGKILL → session gets ENOSYS), survives
  SIGHUP/SIGINT/SIGQUIT/SIGTSTP/SIGTTIN/SIGTTOU, Ctrl-C reaches the command,
  leftover processes supervised until the cgroup empties.
- State-dir guard: writes, truncate(2), unlink, rename, create beneath the
  state dir get EACCES + a `denied` event (best effort, see notes).
- `trace --landlock` (experimental, ABI ≥ 2): kernel-enforced read-only state
  dir via per-sibling rules.
- `hostgraph probe [--json]`: feature detection by trying syscalls.
- `test/bench/apt-install.sh`: overhead benchmark. apache2: +155%
  (`--fsync all`) / +66% (`first-touch`) on 7.0, +170% / +80% on 5.15;
  fsync latency dominates. Numbers and analysis: `docs/notes.md`.

## Does not work

Full list with details in `docs/notes.md` → Known gaps. The ones that matter
most for phase 2:

- Directory renames record the directory, not its subtree.
- Events are written before the syscall; failed syscalls still appear.
- Writes done by daemons on the session's behalf (systemd for `systemctl
  enable`, hostnamed, ...) are invisible.
- utimensat, `chattr` ioctls, other xattrs/ACLs of a file, and file_setattr
  old flags are not saved.
- Application-data exclusion (invariant 6) is not implemented.
- Single-threaded notification loop: one slow copy (apt's 56 MB
  `pkgcache.bin`) stalls the whole session.
- A root session can attack the supervisor (`pidfd_getfd`, `ptrace`,
  `process_vm_writev`); phase 5 must deny these with seccomp errno.
- `kill -9` of the supervisor leaves an empty cgroup dir and
  `status: running` in meta.json.
- No `hgr` symlink, no `show`, no `begin`/`end` (phase 1).

## Half-done

Nothing.

## Next

1. Maintainer review of phase 0; first commit.
2. Answer the questions below (they shape phase 1 and 2).
3. Phase 1: `observe` mode as a real command set (`trace`, `show --tree`,
   `begin`/`end`, `checkpoint`), `hgr` symlink, event reader.
4. `test/matrix/boot-kernel.sh <alias> <5.15|default>` to switch hg-u24
   kernels before matrix runs.
5. Add Debian 13 (6.12) to the matrix when the VM exists.

## Questions

- **fsync policy default**: `all` (+155–170% on apt) or `first-touch`
  (+66–80%; only events that record an original are synced before the
  syscall continues; a crash may lose later events on already-captured paths,
  never an original). Does `first-touch` satisfy invariant 1 as you mean it?
- **Invariant 7 wording**: a seccomp errno decided in the supervisor from a
  path read in tracee memory (the state-dir guard) is as TOCTOU-prone as
  CONTINUE. Only errno decided inside the BPF filter (syscall number,
  register args) is enforcement. Should the invariant say so?
- **Landlock**: keep state-dir protection opt-in and experimental (it blocks
  new entries directly in `/`, `/var`, `/var/lib`), or drop it until BPF LSM?
- **Caches and logs** (phase 2): record without copying regenerated caches
  (`/var/cache/apt/*.bin`, man db) and capture `O_APPEND` files by size only?
- Debian 13 VM: when available.
- A Secure Boot machine (lockdown `integrity`) will be needed for eBPF work in
  phase 5.

## Run

```
zig build                     # zig-out/bin/hostgraph, zig-out/bin/hg-testhelper
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check on the sandbox
test/remote.sh hg-u24 goal    # one scenario on hg-u24 (6.8 by default)
```

hg-u24 boots 6.8 by default; for the 5.15 floor run
`grub-reboot` to the 5.15 entry and reboot (a plain reboot returns to 6.8).

On a test machine, as root:

```
echo old > /tmp/hgdemo
hostgraph trace --state-dir /tmp/hgtest -- sh -c 'echo new > /tmp/hgdemo'
cat /tmp/hgtest/tx/*/events.jsonl; ls -R /tmp/hgtest/tx/*/undo
hostgraph probe
```
