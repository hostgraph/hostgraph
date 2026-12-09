# Notes

Durable findings: environment facts, kernel quirks, measurements, known gaps.
Each entry says where and on which kernel it was observed.

## Test machines

All test machines are disposable VMs (cattle). The provider (Verda) has no
snapshots: a dirty or broken machine is deleted, recreated from the
provider's image and provisioned with `test/machines/provision.sh <alias>
<role>`, run from the Mac. A recreated machine gets a new IP and host key
(update `~/.ssh/config` and `known_hosts`). Code and git live on the
maintainer's Mac; `test/remote.sh <alias>` builds there and runs the suite on
the machine. `provision.sh` disables unattended-upgrades and the apt timers,
so background package changes do not trip the leak check. Updates are
applied manually, or the machine is recreated.

| Alias | OS | Kernel(s) | Role |
|---|---|---|---|
| `hg-sandbox` | Ubuntu 26.04.1 LTS | 7.0.0-38-generic | main dev loop |
| `hg-u24` | Ubuntu 24.04.5 LTS | 6.8.0-151-generic (default boot); 5.15.227-0515227-generic (mainline, the floor) | matrix |
| `hg-deb13` | Debian 13 (trixie) | 6.12.118+deb13-cloud-amd64 | matrix |

Roles for `test/machines/provision.sh`: hg-sandbox `sandbox`, hg-u24
`floor`, hg-deb13 `plain`.

Matrix gaps: the 5.15 floor is tested with 24.04 userspace, so Ubuntu 22.04
userspace (its dpkg, apt, systemd 249) is untested. Debian 12 is not in the
matrix; its kernel 6.1 sits between 5.15 and 6.8.

### hg-sandbox

Observed by the maintainer:

- cgroup v2 (`stat -fc %T /sys/fs/cgroup` → `cgroup2fs`).
- LSM list `lockdown,capability,landlock,yama,apparmor,ima,evm`. Landlock is
  on by default. BPF LSM is **not** (no `bpf`); enabling it needs
  `lsm=...,bpf` on the kernel command line and a reboot.
- Lockdown `[none] integrity confidentiality`, i.e. off. Not representative of
  bare-metal servers with Secure Boot, where Ubuntu typically runs in
  `integrity` mode. eBPF features (phase 5+) must also be tested on such a
  machine.
- No `/dev/kvm`: no nested VMs.
- 4 vCPU, 15 GiB RAM, no swap. Root fs ext4 on `/dev/vda1`, no LVM: our main
  case (no filesystem snapshots, everything goes through the undo store).
- **`/tmp` is tmpfs.** fsync there is free; never benchmark with the state dir
  on `/tmp` (see Measurements).
- Coreutils are uutils (Rust). `mv`, `cp`, `rm` are symlinks to `gnumv`,
  `gnucp`, `gnurm` in `/usr/bin`; `touch`, `ls`, `truncate`, `sleep`, ... resolve
  to `/usr/lib/cargo/bin/coreutils/<name>`. Event `path` for exec is the
  canonical target, so scenarios must not hard-code `/usr/bin/mv`.

### hg-u24

- Default boot: stock 6.8. The 5.15 floor kernel boots one-shot via
  `test/matrix/boot-kernel.sh hg-u24 5.15` (`grub-reboot`;
  `GRUB_DEFAULT=saved` is set in `/etc/default/grub`); a plain reboot or
  `boot-kernel.sh hg-u24 default` returns to 6.8. A reboot takes ~20 s.
- `provision.sh hg-u24 floor` and `provision.sh hg-sandbox sandbox` were run
  on the existing machines and changed nothing (packages, units, snap holds,
  GRUB config and grub.cfg identical before and after).
- On 5.15: LSM list `lockdown,capability,landlock,yama,apparmor`, cgroup v2.
- `/tmp` is ext4 (not tmpfs).

### hg-deb13

- Provisioned with `provision.sh hg-deb13 plain` (installed `rsync`; python3
  was present; no snap). 4 vCPU, 15 GiB, root fs ext4 on `/dev/vda1`.
- Debian's **cloud kernel flavour** (`-cloud-amd64`), not the generic one:
  fewer drivers, same LSM set as far as we use it.
- LSM list `lockdown,capability,landlock,yama,apparmor,tomoyo,bpf,ipe,ima,evm`:
  **BPF LSM is enabled by default** here (unlike both Ubuntu machines). This
  is the only matrix machine for BPF LSM work (phase 5).
- `/tmp` is tmpfs (Debian 13 default): fsync there is free, as on the sandbox.
- GNU coreutils (no uutils), `/bin/sh` is dash, bash 5.2.37.
- Only one kernel installed; `boot-kernel.sh` supports `default` only.

### `hostgraph probe` per machine

| | hg-sandbox 7.0 | hg-u24 6.8 | hg-u24 5.15 | hg-deb13 6.12 |
|---|---|---|---|---|
| kernel | 7.0.0-38-generic | 6.8.0-151-generic | 5.15.227-0515227-generic | 6.12.118+deb13-cloud-amd64 |
| seccomp user notification / FLAG_CONTINUE | yes / yes | yes / yes | yes / yes | yes / yes |
| openat2 | yes | yes | yes | yes |
| cgroup v2 | yes | yes | yes | yes |
| clone3 CLONE_INTO_CGROUP | yes | yes | yes | yes |
| Landlock | ABI 8 | ABI 4 | ABI 1 | ABI 6 |
| state dir protection | experimental (`--landlock`) | experimental (`--landlock`) | not used: ABI 1 denies every cross-directory rename/link | experimental (`--landlock`) |
| LSM list | lockdown,capability,landlock,yama,apparmor,ima,evm | lockdown,capability,landlock,yama,apparmor | lockdown,capability,landlock,yama,apparmor | lockdown,capability,landlock,yama,apparmor,tomoyo,bpf,ipe,ima,evm |
| bpf LSM | no | no | no | **yes** |
| lockdown | none | none | none | none |
| fchmodat2 (6.6) | yes | yes | no | yes |
| setxattrat (6.13) | yes | no | no | no |
| file_setattr (6.17) | yes | no | no | no |
| pidfd_open | yes | yes | yes | yes |
| CAP_SYS_ADMIN | yes | yes | yes | yes |

Suite results (31 scenarios, `--fsync group` default): hg-sandbox 7.0 31
pass; hg-u24 6.8 29 pass, 2 skip (`xattrat`, `file-setattr`: syscalls
absent); hg-u24 5.15 28 pass, 3 skip (same two plus `landlock`: ABI 1);
hg-deb13 6.12 29 pass, 2 skip (`xattrat`, `file-setattr`). Leak check clean
on all.

Matrix run (`test/remote.sh all`, 1m09s wall; the 5.15 target includes a
~21 s reboot, the return to 6.8 another ~20 s):

```
target           kernel                      pass fail skip  leak          time
hg-sandbox       7.0.0-38-generic              31    0    0  clean        0m13s
hg-u24@default   6.8.0-151-generic             29    0    2  clean        0m13s
hg-u24@5.15      5.15.227-0515227-generic      28    0    3  clean        0m35s
hg-deb13         6.12.118+deb13-cloud-amd64    29    0    2  clean        0m11s
```

E2E scratch and state dirs are in `/var/tmp/hg-e2e` (disk-backed on every
machine; `/tmp` is tmpfs on hg-sandbox and hg-deb13). The runner refuses to
start if that dir is on tmpfs; a scenario can opt in with
`setup NAME --allow-tmpfs` (none does).

## Shell sessions (bash)

Findings from `hostgraph begin` (bash 5.3 on Ubuntu 26.04; scenarios
`begin-*` pass on all matrix targets, bash 5.2 on Debian 13 and 24.04):

- `bash --rcfile FILE -i` still reads `/etc/bash.bashrc` first (Debian's
  `SYS_BASHRC` build option); only `~/.bashrc` is replaced. Our rcfile
  sources `~/.bashrc` and nothing else.
- `PS0` is not expanded for an empty line, and is expanded once for a
  multi-line command (bash stores it joined in history: `for i in 1 2; do
  echo $i; done`).
- `PROMPT_COMMAND` runs before the very first prompt, which is what lets the
  hook report the initial history number (otherwise the first line with a
  leading space would be compared with nothing and labeled with HISTFILE's
  last entry).
- `PS1` command substitutions are expanded after `PROMPT_COMMAND`, so a
  first prompt with `$(git ...)` runs a process after the first end-hook
  report. Startup (step 0) therefore ends at the first `PS0` report, not at
  the first `PROMPT_COMMAND`; otherwise that process takes step 1 and typed
  lines start at 2.
- A `cmd &` job that installs `nohup` races with an immediate SIGHUP from
  `hostgraph end`: if bash forwards SIGHUP before `nohup` has set SIG_IGN,
  the job dies. Real sessions rarely hit it; `begin-end` waits for the job.
- `bash -c "a; b; mv x y"` execs the last simple command in place of
  itself: `mv` then runs as the session root (step 0 in a trace), not as a
  child with its own step. `show` reflects that faithfully.
- With `TERM=dumb` readline scrolls long lines horizontally (`<` prefix in
  the transcript); scenarios match on output, not on the echoed line.

## Kernel quirks

- **`open_by_handle_at` rejects an `O_PATH` mount fd** with `EBADF` (observed on
  7.0; the workaround passes on 6.8 and 5.15). The supervisor reopens the tracee's mount fd via
  `/proc/<pid>/fd/<n>` with `O_RDONLY|O_NONBLOCK|O_NOCTTY` before resolving the
  handle; if that fails the event is `uncaptured`. Reproducer:
  `test/helpers/testhelper.zig` `handle-write`, scenario `open-by-handle`.
- **`struct file_attr` is 24 bytes** (`fa_xflags` is u64). Passing 16 or 20
  gives `EINVAL` from `file_getattr`/`file_setattr` (7.0). Helper
  `file-setattr`.
- **`/proc/self` inside a path argument** means the tracee, not the
  supervisor. Paths are rewritten to `/proc/<tgid>` before resolution
  (all kernels; by design, not a bug, but easy to get wrong).
- **AppArmor and NO_NEW_PRIVS**: the expected breakage (NNP blocking profile
  transitions on exec) did not reproduce for root sessions on 7.0 or 5.15:
  confined binaries (`man`, `hostname`, `lsblk`, `locale`, `man ls`
  rendering) ran fine both with and without NNP. Root sessions skip NNP anyway
  (see `CLAUDE.md`); scenario `apparmor-exec` guards against regressions.
- **Landlock ABI 1 (5.15)** denies every rename or link into a different
  directory inside a domain (`EXDEV`), regardless of rules; ABI 2 (5.19) adds
  `REFER`. ABI < 3 (before 6.2) does not control `truncate(2)` by path.
- Not a kernel quirk but surprising: **dpkg never `mkdir`s a package
  directory in place**: it creates `<dir>.dpkg-new` and renames it.

## Measurements

### apt-get install apache2 (10 packages, ~845 paths)

`test/bench/apt-install.sh apache2 3`: packages pre-downloaded, one warm-up,
plain and traced runs alternate, purge with autoremove after each. State dir on
the root ext4 fs. Median wall time, current policies:

| Machine | plain | `--fsync group` (default) | `--fsync all` |
|---|---|---|---|
| hg-sandbox 7.0 | 9.32 s | 14.51 s (+56%) | 24.14 s (+159%) |

Per traced run: ~8955 notifications, 5756 events, 52 files copied plus 32
deduplicated, ~65 MB copied. fsyncs 1512 (`group`, of which 62 group commits)
vs 5455 (`all`). Time inside notification handling ~4.5 s vs ~14 s; the
slowest single notification ~300–340 ms (the pkgcache.bin copy).

Earlier measurement with a since-removed policy (`first-touch`: only
first-touch events synced, no timer), same method:

| Machine | plain | `all` | `first-touch` |
|---|---|---|---|
| hg-sandbox 7.0 | 9.34 s | 23.84 s (+155%) | 15.55 s (+66%) |
| hg-u24 5.15 | 8.84 s | 23.90 s (+170%) | 15.95 s (+80%) |

`group` has not been measured on 5.15 yet; expect it close to the 7.0 result
(fsync latency was the same on both VMs).

Where the time goes:

- **fsync dominates.** `fdatasync` costs ~2.1–2.7 ms on ext4 on both VMs;
  5450 × ~2.5 ms ≈ the whole overhead of `all`; `group` cuts fsyncs to ~1500,
  most of them for originals (blob, blob dir, event) and unlink/rename. With the state dir on tmpfs
  (an early, wrong run on the sandbox) overhead was +5% and supervisor CPU
  ~0.7 s.
- **56 of ~65 MB copied is `/var/cache/apt/pkgcache.bin`**, which apt unlinks
  and regenerates. The slowest notification is that copy. Other large copies:
  debconf `templates.dat` (2.4 MB), man `index.db` (1 MB), dpkg `status`
  (~689 KB, many times, deduplicated by content), logs.
- The loop is single-threaded: every process in the session waits while one
  notification is handled.

Ideas, not built (phase 2 decisions): "record, don't copy" for caches that
are regenerated (`/var/cache/apt/*.bin`, man db); size-only capture for files
opened `O_APPEND` (logs: rollback truncates to the old size); batching the
synced events of concurrent notifications once handling is multi-threaded.

## Landlock spike (step 9)

Goal: the session cannot modify the state dir, enforced by the kernel, even as
root. Landlock only grants rights on hierarchies, so "everything writable
except X" is built as: for each ancestor of X (`/`, `/var`, `/var/lib`), one
rule per sibling entry granting all handled write rights beneath it; X itself
gets none. Symlinks are skipped, directories get directory+file rights,
regular files get file rights. `src/landlock.zig`.

Cost, measured with the state dir in `/var/lib` (hg-sandbox 7.0): 74 rules,
built in ~0.35–0.55 ms per session. Behaviour inside the domain:

- writes, nested creates and removals in any sibling subtree, cross-directory
  renames (ABI ≥ 2): work;
- **creating or removing an entry directly in an ancestor** (`mkdir
  /var/lib/newthing`, `mkdir /var/newthing`, `mkdir /newdir`) fails with
  `EACCES`. A package that creates `/var/lib/<name>` (postgresql, most
  daemons) would fail to install;
- entries created in an ancestor *after* the ruleset was built (by processes
  outside the session) are not writable for the session.

Decision: Landlock state-dir protection is **opt-in (`trace --landlock`),
experimental, never default**, and **not used on ABI 1** (5.15–5.18) because
it would break every cross-directory `mv`. `hostgraph probe` and `meta.json`
report the ABI and this decision. The always-on protection is the
supervisor's state-dir guard (seccomp notification answering `EACCES` +
`denied` event for opens with write flags, `truncate(2)`, unlink, rename,
create beneath the state dir), which covers truncate on every kernel. It is
best effort, not security: it decides on a path read from tracee memory
(TOCTOU, invariant 7). It is a safety guard for the phase 0-4 threat model (mistakes), not
enforcement; the phase 5 candidate is a private mount namespace with a
read-only bind mount of the state dir (`CLAUDE.md` → Threat model).

## Known gaps

Capture and correctness:

- **Single-threaded notification loop.** A slow copy (pkgcache.bin, 300 ms+)
  stalls every process in the session.
- **TOCTOU.** Paths are read from tracee memory and resolved before the
  kernel executes the syscall; a multi-threaded tracee can change the path
  buffer or swap a symlink in between. Recording may name the wrong file.
- **Events precede the syscall.** A syscall that then fails (EACCES, ENOENT,
  EEXIST) is still logged as a mutation.
- **Directory renames** record the directory, not the subtree. The event log
  is a path-state model; phase 2 must decide whether rollback works on path
  states or inverse operations.
- **chroot / per-process root**: resolution uses `/proc/<pid>/root`, but
  `pivot_root` and mount namespaces created inside the session are untested.
- **Not captured**: `utimensat` (timestamps), `ioctl(FS_IOC_SETFLAGS)`
  (`chattr`), ACL and xattrs other than the one being changed (a snapshot
  stores mode/uid/gid, not all xattrs), old flags for `file_setattr`, mounts,
  kernel modules, sysctl, netfilter/network state (not on the roadmap),
  `ptrace`/`process_vm_writev` into processes outside the session.
- **Daemons acting for the session**: `systemctl enable` is done by PID 1,
  `hostnamectl` by systemd-hostnamed, and so on. These writes are outside the
  process tree and are not seen.
- **Hardlinks**: the first touch of an inode records `same_inode_as` for later
  paths of the same inode, but rollback of link relationships is not designed.
- **Inherited writable fds** are recorded as `uncaptured` (regular files only);
  writes through them are not seen.
- **Orphans**: a process reparented to the supervisor before its first
  filtered syscall has unknown ancestry: `chain` is `[root, "?", ...]`.
- **Step labels are hooks, not enforcement**: a bash session can remove or
  fake the `PS0`/`PROMPT_COMMAND` hooks. Removing both within one line leaves
  that line open, and every later command is attributed to it.
- **Application data** (`/var/lib/postgresql` etc.) is not excluded yet
  (invariant 6 is not implemented in phase 0).
- **Group-commit loss window** (`--fsync group`, the default): up to
  `--fsync-interval` ms (50) of exec/create/change-of-captured-path events can
  be lost in a power failure. Rollback may then leave new files behind.
- **`kill -9` of the supervisor** leaves the empty cgroup directory and
  `meta.json` with `status: running`. Fail-closed holds (the session gets
  `ENOSYS`).

Security (must be closed before sessions are a trust boundary, phase 5):

- **A root session can attack the supervisor**: `pidfd_getfd` the listener fd,
  `ptrace` or `process_vm_writev` the supervisor, and steal or answer
  notifications itself. Phase 5 must deny these with seccomp errno (no
  CONTINUE).
- Root can also `kill` the supervisor; fail-closed makes the session's
  filtered syscalls fail, which is safe but disruptive.
- The state-dir guard is TOCTOU-bypassable (see the Landlock spike).
