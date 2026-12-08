# Phase 0: supervisor spike

Read `CLAUDE.md` and `docs/HANDOFF.md` first. This phase de-risks the hardest part of Hostgraph: running
an arbitrary command under a seccomp user-notification supervisor, recording what
it executes and writes, and saving originals before they are overwritten. If this
works reliably, everything else is engineering. If it does not, we need to know now.

Scope is deliberately narrow. No CLI polish, no rollback, no dry run, no MCP.

## Goal

```
sudo ./zig-out/bin/hostgraph trace --state-dir /tmp/hgtest -- bash -c '
  echo hello > /etc/hg-demo.conf
  sed -i s/hello/world/ /etc/hg-demo.conf
  mv /etc/hosts /etc/hosts.bak && cp /etc/hosts.bak /etc/hosts
  rm /etc/hg-demo.conf
'
```

produces `/tmp/hgtest/tx/<txid>/events.jsonl` with every exec (argv + process
chain) and every file mutation in order, plus `undo/` blobs holding the original
content of every existing file that was overwritten, truncated, renamed over or
deleted. Original hashes must match what was on disk before the command ran.

## Steps

Propose a plan and file layout first, then wait for my OK before writing code.

1. **Project skeleton.** `build.zig`, `build.zig.zon`, `.zig-version` pinned to
   Zig 0.17.1. Static binary, no libc. `zig build test` runs unit tests.

2. **Spawn under seccomp.**
   - Parent creates a socketpair, forks.
   - Child: `prctl(PR_SET_NO_NEW_PRIVS)`, install the filter with
     `SECCOMP_FILTER_FLAG_NEW_LISTENER`, send the listener fd to the parent with
     `SCM_RIGHTS`, close it, `execve` the target.
   - Put the child into its own cgroup v2 (`/sys/fs/cgroup/hostgraph/<txid>`);
     use `clone3` with `CLONE_INTO_CGROUP` if practical, otherwise write the pid
     to `cgroup.procs` before exec. We will need the cgroup for policies and host-wide filtering later.
   - Parent: receive the fd, run the notification loop until the root process
     exits and the cgroup is empty. Exit with the child's exit code.

3. **Filter.** Classic BPF, built in Zig. Must:
   - check arch is `AUDIT_ARCH_X86_64`, otherwise `SECCOMP_RET_KILL_PROCESS`;
   - reject x32 (`nr & 0x40000000`) with `ERRNO(ENOSYS)`;
   - `ERRNO(EPERM)` for `io_uring_setup`;
   - `USER_NOTIF` for: `execve`, `execveat`, `open` (if present), `openat`,
     `openat2`, `creat`, `truncate`, `unlink`, `unlinkat`, `rename`, `renameat`,
     `renameat2`, `mkdir`, `mkdirat`, `rmdir`, `chmod`, `fchmodat`, `fchmodat2`
     (if the kernel has it), `chown`, `lchown`, `fchownat`, `link`, `linkat`,
     `symlink`, `symlinkat`, `setxattr`, `lsetxattr`, `removexattr`,
     `lremovexattr`;
   - `ALLOW` everything else.
   For `open*`, notify only if the flags include `O_WRONLY`, `O_RDWR`, `O_TRUNC`
   or `O_CREAT`, if that can be done in the filter (it can for `openat`; for
   `openat2` flags are in a struct in memory, so notify always and filter in the
   supervisor).

4. **Notification handling.**
   - Read path arguments with `process_vm_readv`, then
     `SECCOMP_IOCTL_NOTIF_ID_VALID`.
   - Resolve relative paths against the dirfd or cwd via `/proc/<pid>/...`.
   - For mutations of an existing regular file: copy it into
     `undo/<2 hex>/<sha256>` (real copy, preserve mode/uid/gid in the event),
     write the event, fsync both, then respond with
     `SECCOMP_USER_NOTIF_FLAG_CONTINUE`. Copy each path only once per
     transaction.
   - For `O_CREAT` on a non-existent path: record `create` (rollback will delete).
   - For rename onto an existing destination: save the destination.
   - For `execve*`: record argv (truncate long argv and say so) and maintain the
     pid → parent → argv map used for `chain` and `step`.
   - Files larger than `--max-copy-size` (default 256 MiB), special files, and
     anything we fail to read: `uncaptured` event with a reason, then CONTINUE.
   - Handle many concurrent notifications; a slow copy must not stall unrelated
     processes longer than necessary. A simple single-threaded loop is fine for
     phase 0 if you document the limitation.

5. **Events.** Implement the event schema from `CLAUDE.md` (`v`, `seq`, `ts`,
   `step`, `pid`, `chain`, `op`, `path`, `before`). JSONL writer with fsync.
   Record writable inherited fds at session start as `uncaptured`.

6. **E2E runner on the sandbox.** You are running on the sandbox VM (Ubuntu
   26.04, kernel 7.0, root, no `/dev/kvm`; details in `docs/notes.md`).
   `test/e2e/run.sh [scenario]` runs scenarios directly on this host as root,
   no containers, following the rules in `CLAUDE.md` → Testing:
   - per-scenario paths under `/tmp/hg-e2e/` and `/etc/hostgraph-test/`;
   - `test/e2e/fingerprint.sh` before and after the suite; any difference
     fails the run;
   - a non-zero exit and a readable diff when something leaked.
   Build the test package `hostgraph-testpkg` (a few files, one conffile, a
   postinst that writes a file) with `dpkg-deb`, from sources in the repo.

7. **Scenarios** (each checks events and undo hashes):
   - `echo x > existing` (truncate in place)
   - `sed -i` (temp file + rename over)
   - `mv a b` where `b` exists
   - `rm`, `rm -r` on a directory tree
   - `chmod`, `chown` on an existing file
   - `ln` and `ln -s`
   - a program writing via `openat2` and via `O_TMPFILE` + `linkat`
     (small C or Zig helper)
   - `dpkg -i` of a small local `.deb` that ships a conffile
   - io_uring is denied (helper that calls `io_uring_setup`, expects EPERM)
   - kill the supervisor mid-session: the session's next filtered syscall fails
     (fail closed), and the event log is still valid JSONL
   - a file over `--max-copy-size` produces `uncaptured`

8. **Feature probe.** `hostgraph probe` prints what the running kernel offers:
   seccomp user notification + CONTINUE, `openat2`, `CLONE_INTO_CGROUP`,
   cgroup v2, Landlock ABI version, whether `bpf` is in the LSM list, lockdown
   mode. Detect by trying the syscall, not by parsing the kernel version. Write
   the same data into `meta.json` of every transaction. This is how invariant 9
   (new kernel for development, old kernel as floor) is enforced.

9. **Optional, only if 1–8 are solid: Landlock spike.** In the session child,
   before exec, apply a Landlock ruleset that makes the state dir read-only for
   the session while the rest of the filesystem stays writable. Landlock only
   grants access to hierarchies, so "everything except X" means granting write
   to every sibling along the path to X; document how you did it and what it
   costs. Scenario: a session running as root tries to delete its own
   `events.jsonl` and gets EACCES. Do not try BPF LSM on this host: `bpf` is not
   in the LSM list and enabling it requires a reboot with a new kernel command
   line.

## Done when

- All scenarios pass on the sandbox (Ubuntu 26.04, kernel 7.0), with the leak
  check clean.
- The suite has been run at least once on an Ubuntu 22.04 VM (kernel 5.15, our
  floor). The maintainer provides that VM; if it is not available yet, say so in
  HANDOFF under Questions and do not mark the phase done.
- `docs/notes.md` contains: overhead measurements (wall time of `apt-get install`
  of a mid-size package with and without the supervisor), every kernel quirk
  found (with kernel version), the list of known gaps, and `hostgraph probe`
  output for every machine the suite ran on.
- `CLAUDE.md` is updated if the code layout or any decision changed.
- `docs/HANDOFF.md` is rewritten to describe the project state after this
  phase (rules in `CLAUDE.md`, section "Handoff"). Do this also if you stop
  before the phase is done.

## Report back

A short summary: what works, what does not, measured overhead, the gaps you
consider dangerous for phase 2 (rollback), and anything in `CLAUDE.md` you think
is wrong.
