# Notes

Durable findings: environment facts, kernel quirks, measurements, known gaps.
Each entry says where and on which kernel it was observed.

## Test machines

All test machines are disposable VMs (cattle). The provider has no
snapshots: a dirty or broken machine is deleted, recreated from the
provider's image and provisioned with `test/machines/provision.sh <alias>
<role>`, run from the driver. A recreated machine gets a new IP and host key
(update `~/.ssh/config` and `known_hosts`). Code and git live on the
driver server (`driver`, Linux) in the clone `/home/dev/hostgraph`
(no remote; the repository and its releases are on GitHub, pushed by
the maintainer from another clone).
`test/remote.sh <alias>` builds there and runs
the suite on the machine. `provision.sh` disables unattended-upgrades and the apt timers,
so background package changes do not trip the leak check. Updates are
applied manually, or the machine is recreated.

| Alias | OS | Kernel(s) | Role |
|---|---|---|---|
| `hg-sandbox` | Ubuntu 26.04.1 LTS | 7.0.0-38-generic | main dev loop |
| `hg-u24` | Ubuntu 24.04.5 LTS | 6.8.0-151-generic (default boot); 5.15.227-0515227-generic (mainline, the floor) | matrix |
| `hg-deb13` | Debian 13 (trixie) | 6.12.118+deb13-cloud-amd64 | matrix |

Roles for `test/machines/provision.sh`: hg-sandbox `sandbox`, hg-u24
`floor`, hg-deb13 `plain`.

**No console.** The provider (Verda) offers no console for these
machines: the only actions out of band are a reboot (a power cycle) and
a recreate from its panel. The GRUB menu is not reachable either
(`GRUB_TIMEOUT=0`: Debian 13's image sets it in
`/etc/default/grub.d/15_timeout.cfg` with `timeout_style=menu`, the
Ubuntu images with `GRUB_TIMEOUT_STYLE=hidden`; a 30 s menu appears only
after a failed boot, `recordfail`), and root's password is locked on
every target with no other account holding one. So
`hostgraph.norecover` and a console login are no way out here. No
target ever had a usable console: every earlier run noted "with the
maintainer at the provider's console" was protected by its safety net
alone. Rule since phase 3 step 1: **every risky run must be recoverable
by a power cycle from the panel** (`docs/phases/phase-3.md` -> Risky
work, per run).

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
- **uutils `stat` (0.10.0) `%.9Y`/`%.9Z` are not exact**: they go
  through a float and lose the last digits; `%y`/`%z`/`%w` print the
  exact nanoseconds, as GNU does. Reproducer: `touch -d
  @1600000000.123456789 f; TZ=UTC0 stat -c '%.9Y|%y' f` prints
  `1600000000.123456700|2020-09-13 12:26:40.123456789 +0000` (GNU:
  `.123456789` both). `rollback.sh` therefore compares `%y` strings and
  tests that at start (`docs/phases/phase-2.md` step 5). `touch -d
  @SEC.NSEC` is exact in both.
- **uutils `sort -t=` means an empty separator** (clap reads `-t=X` as
  `-t X`, so `-t=` gives `""`), not `=`. Write `sort -t '='`, which both
  accept.
- **uutils `sync FILE` (0.10.0) is `sync()`**: every filesystem, and
  sync(2) reports no error (GNU: open and fsync the file). `sync -f`
  (syncfs) does report one, at the same cost (200 calls on one directory:
  0.5 s against 0.7 s), `sync -d` is fdatasync, which on a directory does
  not have to commit a rename. `rollback.sh` uses `-f` where
  `sync --version` says uutils; before, a file it could not make durable
  counted as written there. Reproduce: `strace -f -e inject=syncfs:error=EIO sync -f DIR`.
- **uutils `sync` and `mkfifo` (0.10.0) reject arguments that are not
  UTF-8**: `sync -- "$(printf 'bad\377')"` fails with "invalid UTF-8 was
  detected" (exit 1), as does `mkfifo`. `stat`, `sha256sum`, `cat`,
  `chown`, `chmod`, `touch`, `ln`, `readlink`, `mkdir`, `mv`, `rm`,
  `rmdir`, `mktemp`, `getfattr`, `lsattr`, `chattr`, `setfattr` accept
  them. Workaround in `rollback.sh` (`syncp`, the fifo branch of
  `put_orig`): `cd` into the parent directory and pass the plain last
  component (`.` for a directory itself); if that fails too, a full
  `sync`. Found by rb-script's odd-names case (`d\376/bad\377`).
- **uutils `stat` (0.10.0) `%m` follows a symlink**: it prints the
  mount point of the link's target, and nothing (exit 0) for a dangling
  link; GNU prints the link's own. Reproducer: `ln -s /run l; ln -s
  /nonexistent d; stat -c '%i|%m' l d` prints `N|/run` and `M|` (GNU:
  `N|/` and `M|/`). `%i`, `%w`, `%y` and the rest describe the link
  itself, as in GNU. `rollback.sh` takes a symlink's mount from its
  directory (`st_parse`). Found by the rollback crash test (a
  no-binary resume found the session's unit link dangling, its unit
  file already removed, and stopped at "another object"); rb-ops has
  the cases.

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

Suite results (43 scenarios, end of phase 1, `--fsync group` default):
hg-sandbox 7.0 43 pass; hg-u24 6.8 41 pass, 2 skip (`xattrat`,
`file-setattr`: syscalls absent); hg-u24 5.15 40 pass, 3 skip (same two
plus `landlock`: ABI 1); hg-deb13 6.12 41 pass, 2 skip (`xattrat`,
`file-setattr`). Leak check clean on all.

Matrix run (`test/remote.sh all`; the 5.15 target includes a ~20 s reboot,
the return to 6.8 another ~20 s):

```
target           kernel                      pass fail skip  leak          time
hg-sandbox       7.0.0-38-generic              43    0    0  clean        0m18s
hg-u24@default   6.8.0-151-generic             41    0    2  clean        0m18s
hg-u24@5.15      5.15.227-0515227-generic      40    0    3  clean        0m39s
hg-deb13         6.12.118+deb13-cloud-amd64    41    0    2  clean        0m16s
```

Phase 2 after step 4b (64 scenarios, the same skips; directory mtimes in
every rollback fingerprint):

```
target           kernel                      pass fail skip  leak          time
hg-sandbox       7.0.0-38-generic              64    0    0  clean        1m06s
hg-u24@default   6.8.0-151-generic             62    0    2  clean        1m06s
hg-u24@5.15      5.15.227-0515227-generic      61    0    3  clean        1m26s
hg-deb13         6.12.118+deb13-cloud-amd64    62    0    2  clean        1m01s
```

End of phase 2a (66 scenarios; skips: `xattrat`, `file-setattr` where the
syscalls are absent, `landlock` on ABI 1; hg-sandbox's `rb-script` alone
takes ~2.4 min, uutils):

```
target           kernel                      pass fail skip  leak          time
hg-sandbox       7.0.0-38-generic              66    0    0  clean        3m29s
hg-u24@default   6.8.0-151-generic             64    0    2  clean        2m11s
hg-u24@5.15      5.15.227-0515227-generic      63    0    3  clean        2m34s
hg-deb13         6.12.118+deb13-cloud-amd64    64    0    2  clean        2m08s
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
- **A netfilter drop in the output hook is not a loss on the wire** (7.0).
  With an nft `output` rule dropping a TCP connection's packets, the
  transmit fails locally: the data stays unsent (`tcpi_unacked` 0,
  `tcpi_retransmits` 0) and the kernel runs the zero-window probe timer
  (`tcpi_probes` and `tcpi_backoff` rising every few seconds). A real
  loss gives `unacked` > 0 and rising `retransmits`. Tests that simulate
  a lost peer drop at the receiver (input hook, or tc ingress on the
  peer's link). Reproducer: `test/spike/sshd-silent.sh dropcheck` (the
  receiver-side drop) against the same case with an output-hook drop.
- **Landlock ABI 1 (5.15)** denies every rename or link into a different
  directory inside a domain (`EXDEV`), regardless of rules; ABI 2 (5.19) adds
  `REFER`. ABI < 3 (before 6.2) does not control `truncate(2)` by path.
- Not a kernel quirk but surprising: **dpkg never `mkdir`s a package
  directory in place**: it creates `<dir>.dpkg-new` and renames it.
- **btrfs `st_dev` never matches mountinfo.** Every btrfs subvolume has its
  own anonymous device number, and even files in the top-level subvolume
  report a different `st_dev` than the mount's `major:minor` in
  `/proc/self/mountinfo` (7.0: mountinfo 0:59 vs st_dev 0:60 for the
  top level, 0:61 for a subvolume). All share the UUID. So the filesystem
  map finds btrfs mounts by path and records `subvol_id`
  (`BTRFS_IOC_INO_LOOKUP`, unprivileged with treeid 0 and objectid 256).
  Reproducer: scenario `btrfs-subvol`.
- **An immutable file's other flags cannot change**: `chattr +a` on a
  file with `i` set fails with `EPERM` (7.0). The `setattr` event is still
  written (events precede the syscall).
- **File timestamps lag the realtime clock.** mtime/ctime come from
  `CLOCK_REALTIME_COARSE` (updated once per tick), so a change made
  after `clock_gettime(CLOCK_REALTIME)` can carry an earlier time.
  Measured (write right after reading the clock, 2000 times; then with
  idle gaps): 6.12 (Debian, 4 ms ticks) every write earlier, by up to
  6.4–6.7 ms; 7.0 (1 ms ticks) up to 1.8 ms after idle gaps, 0 when the
  file's ctime was just read (multigrain timestamps give a fine time
  only to an inode whose time was queried). So ctime cannot order a
  change against an event timestamp closer than about two ticks.
  Rollback of a crashed session uses a window of 3 ticks + 1 ms
  (`clock_getres(CLOCK_REALTIME_COARSE)`, `src/rollback/exec.zig`
  `ctimeWindow`). Reproducer: scenario `rb-crashed`, last case.
- **An append-only file cannot be renamed**: `renameat2` of a file with
  `FS_APPEND_FL` (or `FS_IMMUTABLE_FL`) as the source fails with `EPERM`,
  and so does replacing such a file (observed on 7.0). The rollback
  sets flags only after the rename of its temporary file, and clears
  `i`/`a` on a target before replacing or removing it. Reproducer:
  scenario `rb-metadata` (`chattr +a` on a file, then a rollback).

## Measurements

### apt-get install apache2 (10 packages, ~845 paths)

`test/bench/apt-install.sh apache2 3`: packages pre-downloaded, one warm-up,
plain and traced runs alternate, purge with autoremove after each. State dir on
the root ext4 fs. Median wall time, current code (group-commit of
session-created objects and hash before copy, step 6):

| Machine | plain | `--fsync group` (default) | `--fsync all` |
|---|---|---|---|
| hg-sandbox 7.0 | 9.21 s | 10.55 s (+15%) | 23.37 s (+154%) |
| hg-u24 6.8 | 8.41 s | 10.67 s (+27%) | 22.85 s (+172%) |
| hg-u24 5.15 | 8.95 s | 10.70 s (+20%) | 24.11 s (+169%) |

`group` per run now: ~215 fsyncs (was ~1505): 20 undo blobs (was 51; 31
duplicates no longer written), 20 `undo/xx/`, 58–60 synced events (55
originals, 1 rename over a pre-session file, 1 unlink of a hard link to
the pre-session dpkg `status`, 2 uncaptured), ~100 group commits; 1294–1300
events deferred (`deferred_rename` ~1004, `deferred_unlink` ~282,
`deferred_rmdir` ~11). Time inside notification handling ~1.2 s (was
~4.5 s). The plain baseline varies by ±0.5 s between runs on the same VM,
so the percentages are rough; the traced wall times are within 0.15 s on
all three kernels. Every deferral was checked against a replay of the log
(`sync-reasons.py`, existence-aware): it agrees on all but the hard-link
case, where the path-based replay is wrong and the supervisor syncs.

Before step 6 (same method):

| Machine | plain | `--fsync group` | `--fsync all` |
|---|---|---|---|
| hg-sandbox 7.0 | 8.85 s | 14.08 s (+59%) | 23.70 s (+168%) |
| hg-u24 6.8 | 8.86 s | 14.04 s (+58%) | 23.43 s (+164%) |
| hg-u24 5.15 | 8.90 s | 14.01 s (+57%) | 25.52 s (+187%) |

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

Where `group`'s fsyncs went before step 6 (one run per machine, identical
within ±1% on all three; `test/bench/sync-reasons.py`):

| | count | fsync time |
|---|---|---|
| undo blobs | 51 | ~240 ms |
| `undo/xx/` | 20 | ~40 ms |
| `undo/` | 18 | ~0 ms |
| synced events: originals | 54 | |
| synced events: unlink/rename/rmdir of a pre-session object | 39–41 | |
| synced events: unlink/rename of an object created in the session | 1257–1263 | |
| synced events, all | ~1355 | 3.2–3.6 s |
| group commits | 52–67 | ~250 ms |

93% of the synced events, and ~3 s of the ~5 s overhead, are removals and
renames of objects created in the same session (counted, not broken down by
name; consistent with dpkg unpacking to `*.dpkg-new` and renaming into
place over nothing for a new package).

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

### Cost of the rollback data (phase 2, step 1)

Same benchmark (`test/bench/apt-install.sh apache2 3`) after phase 2 step 1
(object identity on every event, full metadata with every original,
`utimes` and chattr ioctls notified, `identity` and `final` events).
Median wall time:

| Machine | plain | `--fsync group` | before step 1 | `--fsync all` | before step 1 |
|---|---|---|---|---|---|
| hg-sandbox 7.0 | 9.15 s | 11.22 s (+23%) | 10.55 s | 25.52 s | 23.37 s |
| hg-u24 6.8 | 8.89 s | 11.01 s (+24%) | 10.67 s | 25.07 s | 22.85 s |
| hg-u24 5.15 | 8.97 s | 11.50 s (+28%) | 10.70 s | 26.84 s | 24.11 s |

Per traced run (identical across runs on each machine):

- Notifications 8955 → ~9750: dpkg sets the times of every file it unpacks
  (`futimens`), 801–827 `utimes` events. No `setattr`: apt and dpkg do not
  chattr.
- Events 5756 → ~9630: + ~810 `utimes`, ~1165 `identity` (each object the
  session created and that still existed at the next notification), ~1910
  `final` (one per path touched). `events.jsonl` ~3.2 MB.
- fsyncs with `group` unchanged (~218): `identity` and `final` are
  group-committed; `utimes` events touch session-created `.dpkg-new` files
  (prior set). With `all`, +~770 event fsyncs (the `utimes` events), hence
  +2 s.
- The `final` pass at session end: 320–360 ms, hashing 72–76 MB. Most of
  that is the 56 MB `pkgcache.bin`; once caches are record-only (step 9)
  their content need not be hashed either.
- Handling time per run ~1.3 s (was ~1.2 s): full metadata (xattrs, flags,
  times) of the ~55 originals, `utimes` notifications.

So step 1 costs ~0.3–0.8 s per apache2 install with `group`: about half is
the `final` pass, the rest the extra notifications.

### Reflink ioctls need a writable destination (phase 2, after step 9)

Whether `FICLONE`/`FICLONERANGE`/`FIDEDUPERANGE` can change a file through
an fd whose open Hostgraph did not capture (read-only). Loop-mounted btrfs
(all three machines) and XFS (hg-sandbox, hg-u24); 64 KiB files, source
`A`s, destination `B`s; kernels 6.8 (hg-u24), 6.12 (hg-deb13), 7.0
(hg-sandbox); on 5.15 only btrfs, through the `ficlone` scenario in the
matrix (XFS on 5.15 not run):

| ioctl | destination fd | result |
|---|---|---|
| `FICLONE`, `FICLONERANGE` | `O_RDONLY` | `EBADF`, unchanged |
| `FICLONE`, `FICLONERANGE` | `O_WRONLY | O_APPEND` | `EBADF`, unchanged |
| `FICLONE`, `FICLONERANGE` | `O_WRONLY`, `O_RDWR` | cloned |
| `FIDEDUPERANGE` (as root) | `O_RDONLY` or `O_WRONLY`, same content | deduplicated (status 0), content unchanged |
| `FIDEDUPERANGE` (as root) | either, different content | status 1 (`FILE_DEDUPE_RANGE_DIFFERS`), unchanged |

The kernel's `generic_file_rw_checks` requires `FMODE_WRITE` and no
`O_APPEND` on the clone destination; dedupe's permission check
(`allow_file_dedupe`) lets root use a read-only fd, but dedupe compares
the ranges first. Reproducer: the Python in `test/e2e/scenarios/ficlone.sh`.

### Packages (phase 2, step 10)

`apt-get install -y apache2` (debs downloaded first, `--no-download` in
the session) and its rollback, release build, state dir on the root fs:

| Machine | packages | paths | session | rollback | steps |
|---|---|---|---|---|---|
| hg-sandbox (7.0) | 10 installed | 918 | 10.8 s | 1.75 s | 947 done, 2 already |
| hg-u24 (6.8) | 10 installed | 910 | 10.8 s | 2.15 s | 945 done, 2 already |
| hg-deb13 (6.12) | 15 installed | 3108 | 11.8 s | 10.74 s | 3493 done, 2 already |

After each: `dpkg --audit` clean, `dpkg-query -W` identical, `dpkg
--verify` as before, `fingerprint.sh` identical once the apache2 processes
(left running: step 11) were stopped. The rollback names them ("pid N
(apache2): /usr/sbin/apache2"); `/proc/<pid>/maps` shows the binary as
`/usr/sbin/apache2.dpkg-new (deleted)`: the kernel keeps a deleted file's
last name, and rollback moved the session's file back to dpkg's temp name
before removing it. Debian 13's apache2 pulls in more (perl modules: 3108
paths, 397 directories), hence the longer rollback: most of it is
batch barriers ("Deferred to phase 3": rollback batches end at every
directory a rollback removes). Saving the end content of
`/var/lib/dpkg/status` costs one copy per session (`final_saved`).
`hostgraph-testpkg` 1.0 -> 2.0 and back: 0.25-0.65 s; with big.bin over
`--max-copy-size`, + ~0.6 s for the `dpkg -i` of the kept `.deb`.

dpkg's database files rotate: per dpkg run, `unlink status-old`, `link
status status-old`, `rename status-new status` (debconf: `x.dat ->
x.dat-old`, `x.dat-new -> x.dat`). A rollback puts `status` back over the
session's file (`replace`, displacing it) and recreates `status-old`.
Linked files (`ln f g`, then a write through g) are captured lazily: the
first change through a linked name of a pre-session inode carries its
`before` (docs/events.md). Measured on hg-sandbox: `cp -al` of 3711 files
untraced 0.07 s, before this change 0.92 s, with lazy capture 0.93 s; with
the rejected eager capture at `link` time (the inode's content saved at
every link) 30.7 s.

`rollback.sh` of the crash workload with the package install (3412
steps) on hg-sandbox: 242 s (3373 steps without it: 228 s).

### Units (phase 2, step 11)

Cost of the unit snapshot each session takes at start, end and every
checkpoint (`src/units/systemd.zig`), against the alternative phase-2.md
named (`systemctl list-unit-files`), per call, warm, five runs:

| Machine | `list-unit-files` | `list-units --all` | `systemctl show` of every active service (rollback restarts) |
|---|---|---|---|
| hg-sandbox (systemd 259) | 595-617 ms | 13-17 ms | 190 ms |
| hg-u24 (systemd 255) | 479-508 ms | 8-13 ms | 196 ms |
| hg-deb13 (systemd 257) | 289-315 ms | 15 ms | 164 ms |

`list-unit-files` makes PID 1 scan every unit directory; the links in
`/etc/systemd/system` and `/run/systemd/system` say the same about
enablement (what a session can change) at a fraction of the cost, so the
snapshot reads them as symlinks. Not covered: user units
(`systemctl --user`, `--global`: `/etc/systemd/user`), which step 11 does
not handle.

**What step 11 costs a session** (release builds, median of 10-15 runs,
the binary before step 11 against the one after, state dir on the root
fs; "one file written" and the script column with the committed code,
the other columns partly with the build before rollback.sh's restart
list reused the end snapshot, which changes neither):

| Machine (active services / units) | `trace -- true` | 3 checkpoints | one file written | `rollback TX --script` alone | one snapshot |
|---|---|---|---|---|---|
| hg-sandbox (60 / 448) | 29 -> 99 ms | 48 -> 225 ms | 55 -> 447 ms | 15.7 -> 351 ms | 29 ms |
| hg-u24 (55 / 430) | 25-31 -> 93 ms | 59 -> 212 ms | 48 -> 349 ms | 10.5 -> 258 ms | 27 ms |
| hg-deb13 (36 / 284) | 23-33 -> 82-84 ms | 56 -> 184 ms | 46 -> 317 ms | 9.4 -> 228 ms | 25 ms |

A snapshot (start, end, each checkpoint) is `list-units --all` (17-24 ms
here) plus reading the links and two fsyncs. The session end of a session
that changed files pays for rollback.sh's restart list: one
`systemctl show` of every active service, about 4 ms per service whatever
properties are asked (sandbox, 60 services: 0.25-0.27 s for one property
or all of them), plus one `dpkg-query -S` of their unit files (56 ms).
So it grows with the host's services. The maintainer chose to narrow
rollback.sh's restart list instead (`docs/rollback.md` -> Units,
`rollback.sh`): services whose own unit files it puts back, and those of
a package whose files it puts back (packages the session changed, the
owners of restored conffiles from dpkg's status), active at session end.
After that, same machines and method:

| Machine | `trace -- true` | one file written | `rollback TX --script` alone |
|---|---|---|---|
| hg-sandbox | 37 -> 102 ms | 51 -> 114 ms | 14.5 -> 20.7 ms |
| hg-u24 | 30 -> 94 ms | 43 -> 112 ms | 7.7 -> 13.6 ms |
| hg-deb13 | 32 -> 83 ms | 46 -> 97 ms | 9.4 -> 12.2 ms |

What is left is the two snapshots (start and end). The binary's
rollback still runs the full check. Before the change, on a big session
it was already small:
`test/bench/apt-install.sh apache2 3` on hg-u24 6.8 after step 11: plain
8.94 s, `--fsync group` 10.72 s (+1.78 s, +20%; D8 build: 8.52 -> 10.09
s, +1.57 s), `--fsync all` 28.87 s; the session's own counts unchanged.

**systemd 255 cannot disable a unit whose file is gone.** On hg-u24
(Ubuntu 24.04, systemd 255.4):

```
printf '[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/x.service
systemctl enable x.service; rm /etc/systemd/system/x.service
systemctl disable x.service   # "Unit file x.service does not exist.", rc 1, the link stays
```

systemd 257 (hg-deb13) and 259 (hg-sandbox) remove the dangling link
(rc 0). So a rollback disables before its file steps remove unit files
(`docs/rollback.md` -> Units, order).

`apt-get install apache2` in a session, rolled back with nothing stopped
by hand (hg-sandbox 2.69 s, hg-u24 2.39 s, hg-deb13 10.87 s for the whole
rollback): `apache2.service` and `apache-htcacheclean.service` stopped
("its unit file goes"), no apache2 process left, port 80 free,
`dpkg-query -W` and `dpkg --verify` as before, fingerprints identical.
`packagekit.service`, started by apt's D-Bus hook during the session on
the Ubuntu machines, is reported and left running (D6).

**Units across a real reboot** (`test/crash/reboot-units.sh`, sysrq b
during the rollback, the boot unit finishes it): `late` crashes at the
20th file step (stops and disables done), `early` before any unit
action (the boot starts unit a from the session's enabling link; the
recovery disables it and stops it, which cancels that start). bin early,
nobin early and bin late pass on hg-sandbox, hg-u24 and hg-deb13 with
the committed code; nobin late passed on all three with an earlier
build (after the run-config verify fix, before the restart-list change
and the `before-units` failpoint). Each time: a disabled and inactive, b enabled and started ("its
enablement went back"), c unmasked, d inactive, the drop-in in /run gone
with the boot and not counted as a mismatch, 40 files restored.

A unit the session started that did not stay up (inactive before,
`failed` at the end) counts as started by the session: a reinstall that
starts it again is followed by a stop. Seen in `rb-pkg-upgrade`, whose
loop of sessions restarts the test package's service: systemd's start
rate limit (default 5 starts in 10 s) fails the 6th start. Reproducer
(hg-sandbox systemd 259, hg-u24 255, hg-deb13 257, same result): a unit in `/run/systemd/system`, seven
`systemctl restart` in a row: the 6th and 7th fail ("start of the
service was attempted too often"), `ActiveState=failed`,
`Result=start-limit-hit`. The scenario runs `systemctl reset-failed`
before each session so it does not depend on it.

`systemctl enable` and friends make their links through PID 1 (D-Bus),
so seccomp does not see them; `deb-systemd-helper` (maintainer scripts)
makes its links itself, so those are captured as file changes too.

### Sysctl (phase 2, step 12)

Snapshot of `/proc/sys` (in-process walk, `src/sysctl/sysctl.zig`;
about 1000 readable keys after the volatile ones: hg-sandbox 1058,
hg-u24 995, hg-deb13 1007): the two snapshots of a session together
14-30 ms (hg-u24 14-15 ms warm, one cold run 101 ms; hg-sandbox 16-28
ms; hg-deb13 29-31 ms), i.e. 7-15 ms each. `sysctl -a` takes 17-25 ms
for the same. `trace -- true` now takes 72-131 ms (hg-u24 72-74 ms
warm, hg-deb13 111-114 ms, hg-sandbox 89-131 ms), mostly the four
snapshots (units 34-60 ms for both).

Namespaces (kernel 6.8, 6.12, 7.0): a value under `/proc/sys/net` is
the one of the network namespace of the process that opened the file,
not of the `/proc` mount: the supervisor reading the tracee's file
through its own fd sees the host's value. So `unshare -n sh -c 'echo 1 >
/proc/sys/net/ipv4/ip_forward'` changes only the new namespace, and
capture compares the writer's namespace (`/proc/<tid>/ns/net`) with its
own before reading. Same for uts (`kernel.hostname`,
`kernel.domainname`), ipc (`kernel.shm*`, `msg*`, `sem*`,
`fs.mqueue.*`) and user (`user.*`) keys. Other keys are the host's from
any namespace: `vm.swappiness` written after `unshare -n` is captured
and restored (scenario `rb-sysctl` case 6).

Write-only keys (`vm.drop_caches`, `vm.compact_memory`) cannot be read
(mode 0200: `open` for reading fails with `EACCES`, even for root): recorded as `uncaptured` (an action, nothing to put
back). `kernel.printk` reads tab-separated (`4\t4\t1\t7`) and is
written with spaces: values compare with whitespace collapsed.

The boot unit is ordered `Before=systemd-sysctl.service` (restored
`/etc/sysctl.d` files in place before it applies them). No ordering
cycle on systemd 255, 257, 259 (`systemd-analyze verify`, and a real
reboot, `test/crash/reboot-units.sh`). systemd-sysctl has no ordering
against `local-fs.target`, so on every boot it now waits for the local
filesystems.

### Network baseline (phase 2, step 13, before any code)

Tools by default (read-only check): hg-sandbox and hg-u24 have `nft`,
`iptables` (nft backend, `xtables-nft-multi`), `iptables-legacy-save`,
`ufw`; no `ipset`. hg-deb13 (Debian 13 cloud) has **no `nft`**, no
`ufw`, no `ipset`; `iptables` is the nft backend. No machine has legacy
tables in use (`/proc/net/ip_tables_names` empty) or any ruleset at all.

First run on hg-deb13 (safety net: heal at +5 min, reboot at +10 min,
both cancelled after): a `trace` session that adds an iptables chain and
a `tcp/9 DROP` rule in INPUT, a blackhole route to 198.51.100.0/24 and a
dummy link. Hostgraph records only the seven `exec` events; rollback has
nothing to do. Snapshots: `iptables-nft-save` + `ip6tables-nft-save` 5
ms, six `ip -j` calls 16 ms. Findings for the design:

- `iptables-nft` creates the `filter` table on first use; removing the
  rules and chain leaves the table (empty, policies ACCEPT). Without
  `nft`, the iptables tools cannot delete a table, so on Debian 13 the
  exact pre-session state (no table) is reachable only through netlink
  (the binary) or `nft` (not installed): `rollback.sh` cannot do it.
  The test reboot cleared it.
- `iptables-save` prints packet counters (`:INPUT ACCEPT [1:52]`):
  volatile, they must be ignored when diffing.
- A new link adds its per-interface sysctl keys (`net.ipv4.conf.hgt13.*`,
  `net.ipv6.conf.hgt13.*`): the sysctl plan ignores keys that appear, as
  intended.

### Network rollback findings (phase 2, step 13)

- **`iptables-nft-save -t TABLE` invents tables** (iptables 1.8.11,
  Debian 13, kernel 6.12): for a table that does not exist it prints
  `*TABLE`, its builtin chains with policy ACCEPT and `COMMIT`, exit 0.
  Without `-t` it lists only tables that exist. Snapshots and
  `rollback.sh` use the full output and cut the table out. Reproducer
  in a fresh netns: `ip netns add x; ip netns exec x iptables-nft-save
  -t mangle` prints a mangle table; `nft list ruleset` there is empty.
- `iptables-legacy-save -t T` (and any legacy command) loads that
  table's module, creating the table empty with ACCEPT policies; a
  legacy table cannot be removed once loaded. Hostgraph and
  `rollback.sh` read legacy tables only when listed in
  `/proc/net/ip{,6}_tables_names`, and an empty accepting legacy table
  counts as absent.
- A nat rule (even in a private network namespace) loads `nf_conntrack`
  for the whole host, which adds `net.netfilter.nf_conntrack_*` sysctl
  keys; modules are never unloaded or rolled back. The e2e scenarios use
  the mangle table (ufw loads conntrack too). With the conntrack modules
  also come `net.netfilter.nf_flowtable_*` on kernel 7.0 and
  `net.netfilter.nf_hooks_lwtunnel` on 5.15, where `nf_conntrack.ko`
  registers it (it appears on `modprobe nf_conntrack`, goes on `modprobe
  -r`; 6.8 and later have it without conntrack). `fingerprint.ignore`
  lists them as `appear:` keys: dropped only when absent from the start
  fingerprint, so a changed value is still a leak. `nf_log.N` stays fully
  ignored (the slots exist before nf_log_syslog loads; it fills them).
- **The provider's Ubuntu images allow SSH in ufw**: `/etc/ufw/user.rules`
  on hg-sandbox and hg-u24 holds `allow 22/tcp` ("Added by the provider in
  case ufw is enabled without allowing SSH first"); the Debian 13 image
  has no user rule. On Ubuntu, `ufw default deny incoming && ufw enable`
  does not cut SSH: `rb-net-ufw` deletes the rule in its session where it
  exists, and the rollback puts it back. A recreated machine gets it
  again; `provision.sh` leaves it.
- **The firewall safety net** (`net_host_setup`, `test/goal/lockout.sh`)
  saves `/etc/ufw` and ufw's sysctl keys in `/var/tmp` before arming;
  its heal step disables ufw and puts `/etc/ufw` back before it flushes
  the ruleset, and the reboot timer runs the heal step first, so a boot
  never loads the session's ufw (ENABLED=yes, a deleted SSH rule).
- `nft add set ... { type inet_service }` fails without the `;` before
  `}`: plans add it to every braced definition.
- ipset sends no netlink notification for element changes: changes
  during the session are attributed by step (the steps that ran
  `ipset`), never by commit.
- **`ip netns exec` hides cgroup v2** (iproute2 6.x, every target): it
  runs the command in a new mount namespace and remounts `/sys` for the
  network namespace, so `/sys/fs/cgroup` is an empty sysfs directory and
  `hostgraph trace` refuses (cgroup v2 missing). `nsenter --net=/run/netns/X`
  changes only the network namespace and works. Reproducer: `ip netns add
  x; ip netns exec x stat -f -c %T /sys/fs/cgroup` prints `sysfs`. The
  refusal names the mount namespace as a possible cause.

**Snapshot cost** (`test/bench/net-snapshot.sh 5`: `trace -- true`, median
per snapshot; a session takes two, a rollback one more for the live
state; tools run in parallel):

| Machine | host (default rules) | empty netns | 10 100 iptables-nft rules + 10 000 ipset elements |
|---|---|---|---|
| hg-sandbox 7.0 | 12.1 ms | 7.7 ms | 273 ms |
| hg-u24 6.8 | 11.9 ms | 11.2 ms | 314 ms |
| hg-deb13 6.12 | 12.1 ms | 12.3 ms | 311 ms |

In the large case on hg-deb13, alone: `nft -s list ruleset` 172 ms (it
lists the iptables-nft tables too), `iptables-nft-save` 66 ms, `ipset
save` 10 ms, `ip -j route show table all` 4 ms. A docker host with that
many rules pays about 0.6 s per session.

Capture cost after step 13 (six snapshots per session: units, sysctl,
network at start and end; netlink sockets, legacy replaces and SIOC*
ioctls notified): `trace -- true`, median of 7: hg-sandbox 165 ms,
hg-u24 141 ms, hg-deb13 151 ms (72–131 ms after step 12).
`test/bench/apt-install.sh apache2 3` on hg-u24 6.8: plain 8.66 s,
`--fsync group` 10.49 s (+21%; +18% after D8 in step 9), `--fsync all`
24.88 s; 9723 notifications, handling 849 ms. `rb-net-ufw` on hg-deb13:
the ufw session's rollback 658 ms (binary), 511 ms (`rollback.sh`).

Tools by default before provisioning are listed under Network baseline.
`provision.sh` now installs `nftables`, `iptables`, `ipset` and `ufw`
(disabled) on every machine, so `nft` is present on hg-deb13 too.
`rb-net-iptables` hides it from PATH to cover the Debian 13 default.

### Risk-zone pre-copy (phase 2, step 14: approved with one change, implemented)

`test/bench/risk-zone.sh 5` (`hg-testhelper risk-bench`, the capture
code's syscalls: statx, xattrs, read + sha256, write, fsync), median of 5
runs with a warm page cache unless "cold" (`drop_caches` first), state on
the root filesystem (ext4), `/etc` as provisioned and with apache2
installed (then purged):

| | hg-sandbox 7.0 | hg-u24 6.8 | hg-deb13 6.12 |
|---|---|---|---|
| `/etc` entries / files / bytes | 1720 / 879 / 2.36 MB | 1708 / 867 / 2.36 MB | 1306 / 604 / 1.73 MB |
| with apache2 | 1941 / 1040 / 2.47 MB | 1928 / 1027 / 2.46 MB | 1529 / 766 / 1.84 MB |
| largest file | `ssh/moduli` 581 KB | 620 KB | 592 KB |
| files over 1 MiB, with xattrs (getfattr, checked with `os.listxattr`) | 0, 0 | 0, 0 | 0, 0 |
| manifest only (path, identity, times, metadata, xattrs, sha256), one fsync | 24 ms (27) | 39 ms (37) | 36 ms (39) |
| the same, cold cache | 558 ms (671) | 456 ms (496) | 493 ms (497) |
| + one blob per content, each fsynced as written | 2558 ms (3239) | 2475 ms (3130) | 1530 ms (2314) |
| + blobs, fsynced by 16 processes at once | 380 ms (437) | 412 ms (451) | 264 ms (332) |
| + blobs, one `syncfs` | 97 ms (96) | 106 ms (129) | 65 ms (104) |
| + blobs not synced, the manifest synced | 71 ms | 50 ms | 48 ms |
| + one pax tar (`tar --xattrs` reads it), one fsync | 81 ms (75) | 71 ms (83) | 69 ms (78) |
| session end: rewalk (statx; sha256 only if identity, size, mtime or ctime differ), diff | 5 ms (8) | 8 ms (9) | 5 ms (6) |
| tar size / blob store size | 5.2 MB / 2.3 MB | 5.2 MB / 2.3 MB | 3.9 MB / 1.7 MB |

(In parentheses: with apache2. The unsynced row is from a third run, 7
runs each, whose manifest and tar rows were within ±40 % of the first:
manifest 43/24/36 ms, tar 75/63/59 ms. Run-to-run noise is of that order,
so differences under ~15 ms are not significant.) 849 of 879 files
have distinct contents on hg-sandbox. The tar carries two 512-byte headers and a pax record per
entry, hence twice the content. Reading `/etc` dominates the cold case
(the first session after a boot); hashing it warm costs 24–39 ms.

`apt-get purge --autoremove apache2` on Debian 13 keeps `perl`,
`perl-modules-5.40`, `libperl5.40` and `libgdbm-compat4t64` (installed
packages recommend perl, so autoremove keeps it) and the `ssl-cert`
group (ssl-cert's postinst adds it, its purge does not remove it):
both removed by hand after the measurement.

Proposal (approved with one change: under `/etc/systemd/` only unit
links are left to the unit snapshots; files PID 1 writes there, such as
`systemctl set-property` drop-ins in `system.control/`, are in the
pre-copy like any file; implemented as below, the measured cost after
the list):

- **Scope.** `--risk-zone PATH` (repeatable, default `/etc`;
  `--risk-zone none` turns it off), for every supervised session. The
  walk does not cross mount points (a mount point inside the zone is
  named in `meta.json` as not covered); paths of a record-only class and
  the state dir are left out. Regular files, symlinks and directories;
  other types get a manifest line only.
- **Format: one pax tar and a manifest, durable at start.**
  `risk/<n>.tar` (n: the zone's index; `tar --xattrs -xf` extracts it
  without Hostgraph, invariant 4) and `risk/<n>.manifest.jsonl`, one line
  per entry: path, `id`, the full `before` metadata of `docs/events.md`
  (mode, owner, times, xattrs, flags), size, sha256, symlink target and
  the content's offset in the tar. Both fsynced once, with their
  directory: 59–83 ms warm, ~0.5 s with a cold cache (the first session
  after a boot reads `/etc` from disk).
- **Why the tar**: it is the only durable form that costs about as much
  as no durability at all (unsynced blobs with a synced manifest: 48–71
  ms; one blob per file: 256–414 ms with concurrent fsyncs, 1.5–3.2 s in
  a row; `syncfs` flushes every dirty page of the filesystem, other
  workloads' included, so its cost on a busy host has no bound). Durable
  at start, a crashed session keeps every pre-session original. Unsynced
  blobs could never go into `undo/` directly: a capture that finds its
  hash already there fsyncs only the directory, trusting the content
  (`src/capture/undo.zig`). The tar holds about twice the bytes of the
  content (headers) and is deleted at session end.
- **Into `undo/` when used.** When a file turns out changed outside the
  session, its pre-copy goes from the tar into `undo/` through the
  capture path (temp, fsync, rename, directory fsync), and only then is
  its `external` event written. `undo/` and `rollback.sh` stay as they
  are. Invariant 1 is not touched: no syscall waits on the pre-copy.
- **Size caps.** 1 MiB per file (the largest file in `/etc` on the
  matrix is `ssh/moduli`, 581–620 KB) and 64 MiB per session (the matrix
  `/etc` is 1.7–2.5 MB); a file over either is in the manifest with its
  hash only, and its external change becomes `uncaptured` (reason
  `risk-zone cap`).
- **Rescan at each checkpoint and at session end** (5–9 ms): statx
  against the manifest (identity, size, mode, owner, mtime, ctime), sha256
  only of what differs or whose ctime falls within `clock.coarse_res_ns`
  of the walk (a change in the same clock tick keeps ctime: the
  racy-git case). Each path that differs and has no session event in the
  interval becomes an `external` event (`before` from the manifest, or
  `null` for a new path), with a `final` at the end. At a checkpoint the
  changed file's current state is saved into `undo/` (as a capture is)
  and its manifest entry replaced, so the next interval's `before` is its
  state at the checkpoint (`rollback --to N`). At session end the tar is deleted: what stays is
  the manifest (~200 KB) and the changed files' copies in `undo/`.
- **Attribution as specified**: ctime inside a step that ran a daemon
  client (`isDaemonClient`: `systemctl` verbs, `hostnamectl`,
  `timedatectl`, `localectl` `set-*`) is restored (conditional on the
  live state being the `final` one, as for files), the rest is reported
  (D6). Two additions: a path that a transaction running at the same time
  logged is never attributed (it is reported as changed by that
  transaction; its log is in the state dir), and unit files and links
  under `/etc/systemd/` stay with the unit step (their `external` events
  are recorded and shown, the unit snapshots roll them back, so nothing
  is done twice).
- **Crashed sessions**: no rescan ran, so there are no `external` events;
  a rescan at rollback time cannot tell the session's daemons from
  whatever ran after the crash. Their rollback says that external changes
  in the risk zone were not determined, and `show` lists the paths that
  differ from the manifest, unattributed; their originals are in the tar
  (kept for a crashed session), for a human or a later `--external`
  option.
- **On by default**: +59–83 ms per session start (today `trace -- true`
  takes 141–165 ms), 3.9–5.7 MB written and freed again at the end, 5–9
  ms per checkpoint and at the end. Not measured on XFS/btrfs (one fsync
  of a few MB: the filesystem matters less than for capture),
  nor on hg-u24's 5.15 kernel (its `/etc` is hg-u24's).

As implemented (the pre-copy is a forked child that runs while the
systemd, sysctl and network snapshots are taken; the session command
starts when all are done), `trace -- true`, release build, median of 15
interleaved runs, state on ext4:

| | hg-u24 6.8 | hg-deb13 6.12 |
|---|---|---|
| `/etc` files / size | 868 / 6.2 MB | 604 / 4.5 MB |
| `trace -- true`, default / `--risk-zone none` | 200 ms / 107 ms | 154 ms / 125 ms |
| pre-copy (meta.json `risk_zone` `ms`) | 75-107 ms | 79 ms |
| the other start snapshots it runs beside (systemd + sysctl + net) | 41-55 ms | ~50 ms |
| rescan at the end (`stats.risk_rescan_ns`) | 10-21 ms | 7 ms |
| `_risk-zone precopy /etc` to tmpfs / to ext4 (fsync's share) | 48-68 / 77-110 ms | 47-68 / 58-84 ms |

With the start's own counters (`risk_wait_ns`, `risk_load_ns`), hg-u24,
warm, 5 runs: `trace -- true` 187-234 ms against 152-159 ms with
`--risk-zone none`; the wait for the pre-copy after the other snapshots
38-59 ms, loading its manifest 7-9 ms, the rescan at the end 10-21 ms:
together the difference. The first session after a boot (cold cache):
pre-copy 569 ms, wait 528 ms.

The pre-copy is on the critical path by 30-60 ms (it outlasts the
snapshots), the rescan adds 10-20 ms at the end. Of the pre-copy, the
fsync of the tar and manifest is 10-40 ms: the next saving would be to
start the command once the walk is done and sync in the background
(durable by the session's first rescan; a crash before that loses the
pre-copy, and the crashed session's rollback says the zone's
differences could not be determined, where today it lists them).
Decided against by the maintainer: the tar stays synced at session
start, crash safety is why it exists.

Found while testing the implementation (all fixed, each with a test):

- A session's change through another name of an inode (a write via `a`,
  then a chmod via its hard link `b`) was taken for an outside change at
  `b`'s first touch: the first-touch check now uses the same ownership
  test as the rescans (paths, identities, renamed or removed trees).
- ext4 sets `EXT4_INDEX_FL` (htree) on a directory once it outgrows a
  block: 1500 files created by the session made their directory look
  changed outside it. The rescan compares only the flags a process can
  change (`FS_FL_USER_MODIFIABLE`, as rollback does).
- A rollback that ended under a second before the next session started
  counted as running at the same time (`end` compared in whole seconds
  with one second of slack): now in milliseconds.
- Every scenario now fails when its own files under
  `/etc/hostgraph-test/` get a risk-zone record (`hgcheck.py
  stray-externals` in `lib.sh`'s cleanup; `rb-external` opts out): it
  found the two bugs above and `rb-checkpoint` writing its own
  fingerprints next to the tree during the session (a real outside
  change, moved to the scenario's scratch dir).

### Record-only classes (phase 2, step 9)

`test/bench/apt-install.sh apache2 3` after step 9 (log, runtime,
shell-history, cache and app-data no longer copied; `final` of those paths
not hashed). State dir on the root ext4. Median wall time:

| Machine | plain | `--fsync group` | after step 1 | `--fsync all` | after step 1 |
|---|---|---|---|---|---|
| hg-sandbox 7.0 | 8.75 s | 10.63 s (+21%) | 11.22 s (+23%) | 26.06 s | 25.52 s |
| hg-u24 6.8 | 8.64 s | 10.56 s (+22%) | 11.01 s (+24%) | 28.10 s | 25.07 s |

Per traced run (identical across runs):

- Copied: 13 files, 6.4 MB (was 52 files plus 32 deduplicated, ~65 MB).
  Not copied: 40–41 first touches of record-only objects, 58.7–62.8 MB
  (`pkgcache.bin`, `srcpkgcache.bin`, logs, `/var/cache/man`, ...). The
  debconf database is `dpkg-db` now and is still copied (`templates.dat`,
  2.4 MB).
- `final` pass: 79–108 ms, hashing 14 MB (was 320–360 ms, 72–76 MB); 78–80
  of ~1985 `final` events are record-only.
- Slowest notification 39–48 ms (was 300–340 ms, the `pkgcache.bin` copy);
  time handling notifications 0.89–0.97 s (was ~1.3 s).
- fsyncs unchanged in kind: record-only events are still synced (58–59
  synced events, 54–55 of them originals: 40–41 are record-only). `--fsync
  all` is dominated by its ~6130 event fsyncs, as before.

**D8** (record-only events group-committed; in effect since step 9, after the
invariant 1 wording): same benchmark on hg-u24 6.8 with that build: plain
8.52 s, `group` 10.09 s (+18%), synced events 58 -> 18 (fsync time in
synced events 187 -> 59 ms): 40 events newly group-committed (of 71
record-only events a sync rule applies to, 31 were already
group-committed as objects created in the session). About
0.13 s of fsync per install; the rest of the difference is within the
±0.5 s noise of the plain baseline.

**State dir on XFS and btrfs** (hg-sandbox 7.0; `test/bench/loopfs.sh`: an
8 GiB image on the root ext4, `mkfs.xfs`/`mkfs.btrfs` defaults, mounted
with `-o loop`, `BENCH_DIR=/mnt/hg-bench-<fs>`). Every fsync goes through
the loop device into the ext4 image file, so these compare the state
dir's filesystem under the same disk, not bare-metal XFS or btrfs.
`apt-install.sh apache2 3` (only the state dir moves; apt writes to the
root ext4):

| State dir | plain | `--fsync group` | `--fsync all` | handle ms (`group`) |
|---|---|---|---|---|
| ext4 (root) | 8.75 s | 10.63 s (+21%) | 26.06 s (+198%) | 927 |
| XFS (loop) | 9.18 s | 10.99 s (+20%) | 41.00 s (+347%) | 1066 |
| btrfs (loop) | 8.82 s | 11.17 s (+27%) | 44.01 s (+399%) | 1281 |

`capture-fsync.sh 200 3` (work dir and state dir on the filesystem),
`--fsync group`, per operation, fsync ms / wall ms:

| Case | fsyncs | ext4 | XFS (loop) | btrfs (loop) |
|---|---|---|---|---|
| distinct originals, fresh store | 3.71 | 6.4 / 6.9 | 11.6 / 12.2 | 21.9 / 22.7 |
| content already in the store | 1.03 | 2.5 / 3.0 | 4.5 / 5.0 | 5.4 / 6.1 |
| distinct, `undo/xx/` mostly exists | 3.29–3.33 | 8.8 / 9.6 | 12.2 / 12.4 | 15.3 / 15.5 |
| rename of a session-created file | 0.01–0.02 | 0.08 / 0.66 | 0.11 / 0.66 | 0.12 / 0.89 |

`hg-testhelper fsync-pattern` (median µs per capture, 3 runs): `event`
2.0–2.6 ms ext4, 4.3–5.3 ms XFS, 4.7–4.8 ms btrfs; `seq` 5.9–7.7, 10.9–11.1,
14.8–15.6 ms; `conc` 3.3–3.5, 6.7–6.9, 7.2–10.1 ms. With `group` the
default stays within 6 points of ext4 on all three, because few events are
synced; `--fsync all` costs about twice as much on XFS and btrfs, whose
single fdatasync is about twice ext4's here. Concurrent syncs (D10) would
save about 40% per new original on every filesystem (`conc` vs `seq`).

### Fsync cost per capture (phase 1, step 6)

`test/bench/capture-fsync.sh 200 3` (state dir on the root ext4 fs, virtio
disk; each case a fresh transaction, so `undo/` starts empty), `--fsync
group`. Per operation, median of 3 runs; "fsync ms" is time inside fsync
calls (meta.json `fsync_*_ns`), "wall" the whole session divided by N:

| Case | fsyncs (blob + xx/ + undo/ + event) | 7.0 fsync ms / wall | 6.8 | 5.15 |
|---|---|---|---|---|
| overwrite distinct existing file, fresh store | 1 + 1 + 0.7 + 1 = 3.7 | 7.0 / 7.4 | 6.4 / 6.7 | 6.9 / 7.4 |
| same, `undo/xx/` mostly exists | 1 + 1 + 0.3 + 1 = 3.3 | 5.5 / 5.7 | 6.6 / 6.9 | 6.0 / 6.2 |
| overwrite with content already in the store | 1 + 0 + 0 + 1 = 2.0 | 4.5 / 4.8 | 4.7 / 5.1 | 5.0 / 5.3 |
| rename a file created in the session to a new name | 0 + 0 + 0 + 1 = 1.0 | 2.2 / 2.5 | 2.5 / 3.0 | 3.0 / 3.6 |

After step 6 (same runs): content already in the store 1.02 fsyncs,
2.3–2.7 ms (was 2.0, 4.5–5.0 ms); rename of a session-created file 0.01
fsyncs, 0.04 ms (was 1.0, 2.2–3.0 ms); distinct originals unchanged
(3.3–3.7 fsyncs, 6.5–8.4 ms).

This confirms the expected table in `docs/phases/phase-1.md` step 6 except
for one thing: the `undo/` fsync after a new `undo/xx/` costs ~0 ms, because
the `undo/xx/` fsync just before it commits the journal transaction that
already holds the `mkdir`.

`hg-testhelper fsync-pattern DIR 1000 MODE` (the same pattern outside the
supervisor, 4 KiB blobs, 3 runs each), median latency per capture:

| Mode | 7.0 | 6.8 | 5.15 |
|---|---|---|---|
| `event`: append + fdatasync log only (one journal commit) | 2.0–2.2 ms | 2.3–2.5 ms | 2.1–2.5 ms |
| `seq`: blob fsync, rename, xx/ fsync, append, fdatasync (today) | 6.0–6.1 ms | 5.8–7.2 ms | 6.5–7.2 ms |
| `conc`: rename + append, then the three syncs at once | 3.4–3.5 ms | 3.3–3.4 ms | 3.2–3.3 ms |

Concurrent syncs cost ~1.4 journal commits instead of ~3 (p99 6–8 ms vs
9–12 ms). XFS and btrfs (loop-mounted): phase 2 step 9 section above.

### Proposal (approved: items 1 and 2 implemented, 3 deferred to phase 2, 4 dropped)

Order by what it buys:

1. **Group-commit events that touch no pre-session object** (candidate 4,
   approved in principle). apt apache2: synced events ~1355 → ~97, about
   3.0–3.3 s of fsync time removed; expected `group` overhead ~+2 s
   (+20–25%) instead of +5 s, to be measured after implementing. Invariant
   1 still holds because the events that stay synced are exactly those
   whose loss could lose, overwrite or misplace a pre-session object: an
   original's event, and every unlink/rename/rmdir/setxattr whose source,
   destination, or anything beneath them existed before the session. A
   lost group-committed event is a removal or move of a session-created
   object: rollback then either leaves that object behind (allowed) or
   finds it already gone (a conditional step, skipped). Every fdatasync
   still covers all earlier lines, so the log stays a prefix. How the
   supervisor knows: a set of objects created in the session, keyed by
   (dev, ino) as seen right after the create (learned at the next
   notification on that path or by `statx` before CONTINUE of the next
   event on it), plus "holds a pre-session object" marks on session-created
   directories, set when a pre-session object is moved or linked into their
   subtree and inherited by renames. Anything not provably session-created
   is synced (a path below a directory it no longer tracks, an inode it
   never saw created, a hard link to an inode with nlink > 1 at its first
   touch). As implemented, at the maintainer's request: identity is (dev,
   ino, birth time), or the inode generation (`FS_IOC_GETVERSION`) without
   birth time, else not provable; an object leaves the set when its last
   name is removed (inode reuse; scenario `inode-reuse`). The rewording of invariant 1 is the maintainer's text in
   `docs/phases/phase-1.md`; one scenario per case as listed there, checked
   through `synced_*` counters.
2. **Hash before copy** (candidate 1). For files up to the copy buffer
   (1 MiB), read the whole file into memory, hash it, and if
   `undo/xx/<sha256>` exists skip the temp file and its fsync; otherwise
   write from memory (no second read). Saves one fsync (~2.3 ms, ~45% of
   the capture) per duplicate; apt: 31 duplicates, ~0.07 s; repetitive
   config runs (dpkg `status`, files rewritten by every Ansible run with the
   same content) gain more. Invariant 1 holds: a blob present in the store
   was fsynced, with its directory, before the CONTINUE of the capture that
   created it, and the supervisor handles one capture at a time; the event
   that references it is still synced before this CONTINUE.
3. **Concurrent syncs** (candidate 2): ~45% per capture with a new original
   (6–7 ms → ~3.3 ms), but only ~0.15 s for apt (51 captures). Recommend
   deferring it to phase 2. Its safety argument depends on two rollback
   rules that do not exist yet (skip a path whose current content already
   equals `before`; verify a blob's hash before restoring from it): until
   CONTINUE the original is still in place, so a crash that leaves the event
   durable and the blob not is harmless only if rollback checks both. It
   also adds two sync threads to a supervisor that is single-threaded today.
4. **Flat undo layout** (candidate 3): drop. The `undo/` fsync costs ~0 ms
   on ext4 (measured above); the `undo/xx/` fsync remains either way,
   since a blob's directory entry must be durable.

After 1 and 2, the remaining apt overhead is mostly notification handling
outside fsync (~0.5–1 s) and the 56 MB `pkgcache.bin` copy (the slowest
notification, ~0.3 s), which the `cache` class stops copying in phase 2.

### Rollback timing (phase 2, step 6)

`test/crash/node.sh reference`: the crash workload (`test/crash/workload.py`:
2000 originals written, 500 removed, 300 renamed, 11 directory renames,
xattrs, flags, 310 created; 3373 plan steps) as a `trace` session, then an
uninterrupted `hostgraph rollback`. ext4, state dir on the root fs.

| Target | Session | Rollback, per-step write-ahead | Rollback, batched |
|---|---|---|---|
| hg-sandbox (7.0) | 21.3 s | 34.6 s | 2.6 s |
| hg-u24 (6.8) | 21.0 s | 36.7 s | 2.8 s |
| hg-u24 (5.15) | 22.2 s | 35.7 s | 3.3 s |
| hg-deb13 (6.12) | 22.1 s | 32.8 s | 2.8 s |

Per-step write-ahead, `strace -f -w -c` on hg-sandbox: 10950 `fsync`
(~21.8 s, ~2 ms each) and 3330 `fdatasync` (~8 s), about 4.2 syncs per
step. Batched (up to 256 independent steps, `syncfs` barriers, step 6 As
built): a 3373-step rollback is 8-13x faster and well under the session.

**`rollback.sh` on the same plan** (`node.sh script`: the same session,
then `sh rollback.sh` instead of the binary; phases from its output):

| Target | First linear version | Data as functions, trusted pass 2, grouped verify | + batched writes | pass 1 / pass 2 / verify |
|---|---|---|---|---|
| hg-sandbox (7.0, uutils) | 931 s | 339 s | 228 s | 75 / 141 / 12 s |
| hg-u24 (6.8) | | | 140 s | 38 / 91 / 11 s |
| hg-u24 (5.15) | | 188 s | 149 s | 44 / 94 / 12 s |
| hg-deb13 (6.12) | | 178 s | 152 s | 51 / 92 / 10 s |

Every run: the host equal to the binary's rollback except the 15
directories without a `final` (their mtimes, Known gaps), 3301 paths
verified. hg-sandbox is slowest because uutils' multi-call binary starts
slower than GNU coreutils' programs. Measured before the batch also read
and cleared immutable/append-only on its targets (one `lsattr` more per
batch).

**dash: every program it starts costs more the more variables it holds.**
dash keeps variables in a 39-bucket hash table and walks all of them to
build the environment of every program it runs; lookups scan a bucket's
chain. Measured on hg-sandbox (dash, Ubuntu 26.04), `x=$(stat -c %i
/etc/hostname)` 200 times after defining N variables, and one `eval`
read:

| N variables | per `$(stat)` | per variable read |
|---|---|---|
| 0 | 2.9 ms | 4 µs |
| 20 000 | 3.5 ms | 11 µs |
| 50 000 | 3.9 ms | 13 µs |
| 100 000 | 13.8 ms | 71 µs |

Reproducer: `i=0; while [ $i -lt N ]; do eval "V_$i=abcdefgh_$i";
i=$((i+1)); done`, then time the loop. Functions do not count (50 000
functions, no variables: 3.4 ms). The first linear `rollback.sh` held
~11 variables per step plus per-step runtime state (~90 000 for 3373
steps), so each of its ~10 programs per step cost ~12 ms; the plan's
data are now functions (`s_N`, `i_N`, `a_O`, like the objects' `o_N`),
and runtime state is a few variables per step.

**What the passes start, per step, `strace -f -e trace=execve` (30 s
samples, first linear version):** pass 1 ~6 `stat` and one each of
`sha256sum`, `getfattr`, `lsattr`; pass 2 ~12.6 (stat, touch x2, lsattr
x2, cat, sync, chown, chmod, getfattr, mv; syncs 0.8 s of 30 s); verify 4
per path. Now pass 2 runs per original put back `cat`, `mv` and about one
`stat`; owners, modes, xattrs, times, flags, identities and syncs are one
program per batch (64 steps) and distinct value; verify reads 100 paths
per program. Pass 1 is unchanged (reads one path at a time).

### Rollback crash test (phase 2, step 6)

`test/crash/rollback-crash.sh all [RANDOM [NOBIN [FAILPOINTS]]]` from the
driver (the Mac at steps 6 and 7): per target an uninterrupted reference rollback of the Rollback
timing workload (3373 steps), then rollbacks of the same session crashed
with sysrq b (no sync), at a failpoint or after a random delay.
`hostgraph-recover.service` finishes each at boot; the host's fingerprint
must equal the reference, except the mtimes of the 15 directories
without a `final` (Known gaps). Nobin iterations remove the binary
first, so the boot unit falls back to `rollback.sh --pending`.

A random crash that lands before the rollback was durably started
(nothing pending at boot: `rerun`) or after it ended (`ended-first`)
recovers nothing and is not counted as one; the driver adds another
random crash for each.

**Two runs, combined.** Run 1 at 4d9aa79 (every failpoint twice, 4
random, 3 nobin per target), run 2 at 9b8e9ac (`all 18 3 0`: 18
recovered random, 3 nobin); both are WIP commits on branch `step6-wip`,
kept after the squash into step 6 on `main`. Between them only `rollback.sh`'s logic
changed, which the binary embeds to write `rollback.sh` and never runs;
the binary's rollback (exec, WAL, recovery) is the same:

```
$ git diff --stat 4d9aa79 1447a62 -- src/rollback src/cmd/rollback.zig
 src/rollback/script.sh | 98 ++++++++++++++++++++++++++++++++++++++------------
 1 file changed, 76 insertions(+), 22 deletions(-)
$ git diff --stat 4d9aa79 9b8e9ac -- src/rollback src/cmd/rollback.zig
 src/rollback/script.sh | 137 +++++++++++++++++++++++++++++++++++++------------
 1 file changed, 103 insertions(+), 34 deletions(-)
```

(Hunks in `gen`, `pf_t_la`, `pf_lines`, `pf_sha`, `settimes`/`syncp`,
`put_orig`, `finish_one`, `act_exchange`, `flush_grouped`, `q_clear_ia`,
`q_flags`, `q_identities`, `q_dirs_sync`, `finish_pending`: grouped reads
checked record by record, non-UTF-8 names for `sync` and `mkfifo`.)

Combined, per target (every iteration recovered and identical; none
failed, none unreachable):

| Target | Failpoints (5 x 2) | Random, recovered | Random, missed (run 1 + 2) | Nobin, current script |
|---|---|---|---|---|
| hg-sandbox (7.0) | 10 | 21 (3 + 18) | 1 + 0 | 3 |
| hg-u24 (6.8) | 10 | 20 (2 + 18) | 2 + 3 | 3 |
| hg-u24 (5.15) | 10 | 21 (3 + 18) | 1 + 1 | 3 |
| hg-deb13 (6.12) | 10 | 22 (4 + 18) | 0 + 0 | 3 |

Phase 2's "Done when" (at least 20 random sysrq crashes plus every
failpoint once, per target) is met on every target. Failpoints are
`after-wal`, `after-temp-write`, `after-rename`, `before-rb-done`,
`before-pending-removal`; the nobin ones `after-wal`, `after-rename`,
`before-rb-done`.

Nobin, boot unit time (s) for after-wal / after-rename / before-rb-done:

| Target | Run 2 (counted) | Run 1, old script (listed, not counted) |
|---|---|---|
| hg-sandbox | 82.1 / 162.5 / 129.0 | 159.4 / 92.0 / 135.5 |
| hg-u24 (6.8) | 75.2 / 108.2 / 86.7 | 92.6 / 63.7 / 97.4 |
| hg-u24 (5.15) | 102.5 / 102.6 / 74.8 | 90.4 / 100.9 / 88.9 |
| hg-deb13 | 68.8 / 67.3 / 96.9 | 79.9 / 108.6 / 91.4 |

Run 1's 12 nobin iterations ran `rollback.sh` from 4d9aa79, before the
record checks of the grouped reads; all were identical, but they test
a script that no longer exists. Times vary a lot between iterations
(how much of the rollback the crash left to do), so they say nothing
about the two scripts' speed. With the binary, the boot unit took 0-8 s.

### Rollback crash test with `--to` (phase 2, step 7)

`CRASH_TO=1 test/crash/rollback-crash.sh all` (defaults: every failpoint
once, 20 recovered random crashes, 3 nobin) at fea2214 (branch
`step7-wip`). The workload (`test/crash/workload.py`) sets checkpoint 1
after its writes and half its removals, with a file held open across it,
prints the trees' fingerprint there, then changes files written before
again. The crashed rollback is `rollback --to 1` (1778 plan steps);
after recovery the trees must equal that run's checkpoint fingerprint
(except the mtimes of the 15 directories without a `final`,
`no_final_to`), then a full rollback must give the state before the
session (`chained`); after a nobin iteration, where `rollback.sh`
finished the `--to`, it must be refused (it records nothing to plan
from). Every iteration passed, none unreachable:

| Target | Failpoints | Random (recovered) | Missed (rerun + ended first) | Nobin (by rollback.sh) | Chained ok / refused | Reference `--to` |
|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 5 | 22 (20) | 2 + 0 | 3 (3) | 27 / 3 | 1.73 s |
| hg-u24 (6.8) | 5 | 23 (20) | 1 + 2 | 3 (3) | 28 / 3 | 1.99 s |
| hg-u24 (5.15) | 5 | 28 (20) | 3 + 5 | 3 (3) | 33 / 3 | 2.18 s |
| hg-deb13 (6.12) | 5 | 22 (20) | 2 + 0 | 3 (3) | 27 / 3 | 1.83 s |

Nobin, boot unit time (s) for after-wal / after-rename / before-rb-done:
hg-sandbox 61.3 / 66.6 / 44.9, hg-u24 (6.8) 14.2 / 13.3 / 24.6, hg-u24
(5.15) 19.5 / 35.5 / 32.4, hg-deb13 34.0 / 35.3 / 20.4. The reference's
chained full rollback restored every directory's times
(`chained_no_final_mtimes=0`): before the checkpoint no directory had
been renamed, so each has a `final` within the range.

Two bugs found on the way, fixed before this run (phase-2.md step 7, As
built): `rollback.sh --pending` kept the interrupted binary's time on a
directory without a `times` step (first sandbox trial, nobin-after-wal);
a resumed rollback recorded no `final` for directories whose times its
interrupted run had already put back, the `utimes` lost with the crash
(first matrix run, hg-u24 random; that run was stopped, its logs are not
counted). Logs, on the maintainer's Mac only: `test/crash/logs.run-step7-fea2214`
(this run), `logs.try-step7-c3e` and `logs.stopped-step7-6a8790c` (the
two that found the bugs). `step7-wip` is kept after the squash, as
`step6-wip` is.

After step 8 (chains after `rollback.sh`, with the ctime window at the
script's end), `CRASH_TO=1 test/crash/rollback-crash.sh all 0 3 0` at
the code of be89675 ("Rollback chains: ctime window at the script's
end") (logs `test/crash/logs/20261212T081346Z-to-17372`): the
full rollback after the `--to` that `rollback.sh` finished is planned
from the state rebuilt from that rollback's plan and must succeed
(`chained=ok`; refused before step 8). Every iteration recovered by
`rollback.sh`, identical to the reference, chained full rollback ok:

| Target | Nobin (by rollback.sh) | Identical | Chained ok | Boot unit s (after-wal / after-rename / before-rb-done) | Reference `--to` |
|---|---|---|---|---|---|
| hg-sandbox (7.0) | 3 (3) | 3 | 3 | 60.9 / 35.2 / 33.1 | 1.71 s |
| hg-u24 (6.8) | 3 (3) | 3 | 3 | 35.4 / 37.2 / 28.2 | 1.97 s |
| hg-u24 (5.15) | 3 (3) | 3 | 3 | 25.2 / 20.4 / 18.6 | 1.95 s |
| hg-deb13 (6.12) | 3 (3) | 3 | 3 | 36.1 / 20.3 / 33.4 | 1.70 s |

The same iterations had passed on step 8's first build (before the
window). In that run hg-sandbox's `nobin-before-rb-done` first never
crashed in 3 tries: the failpoint fires only for a step that acts, and
the harness armed any step of a kind that reaches it; about a third of
the plan's second half are restores already done (the workload's
`removexattr` of `user.a` on files that never had it: logged, failed in
the kernel). `node.sh` now arms only steps the dry run found to do.

**`after-end-times` with sysrq** was not in the crash test's failpoints
until step 8 (it was added in step 7 and tested with `kill` in
`rb-checkpoint` only). `CRASH_FAILPOINTS=after-end-times
test/crash/rollback-crash.sh all 0 0 1` (full rollback; logs
`20261212T081006Z-16537`): recovered by the binary at boot, identical,
on every target (boot unit 2.1–2.6 s; reference rollback of the 3373
steps 2.57–2.87 s, session 25–27 s: the workload grew in step 7, so not
comparable with step 6's 21–22 s).

### Rollback crash test at the end of phase 2a

`test/crash/rollback-crash.sh all` with the defaults (6 failpoints: the
five of step 6 and `after-end-times`; 20 recovered random crashes; 3
nobin) at 49b1e5d ("rb-resume: crash every step of a rollback that
relinks a broken hard link"), the final 2a rollback code (logs
`test/crash/logs/20261212T082749Z-19795`; its `run.txt` names the
commit by its hash before the history was rewritten, c0db9cd).
Every iteration recovered at boot and identical to the uninterrupted
rollback; none failed, none unreachable:

| Target | Failpoints | Random (recovered) | Missed (rerun + ended first) | Nobin (by rollback.sh, identical) | Boot unit s: failpoints | random mean / max | nobin (after-wal / after-rename / before-rb-done) | Reference rollback |
|---|---|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 6 | 25 (20) | 4 + 1 | 3 (3, 3) | 0.1–6.5 | 4.6 / 5.9 | 138.2 / 93.2 / 106.9 | 2.77 s |
| hg-u24 (6.8) | 6 | 22 (20) | 1 + 1 | 3 (3, 3) | 0.1–5.9 | 4.8 / 6.5 | 75.7 / 109.3 / 93.4 | 2.61 s |
| hg-u24 (5.15) | 6 | 25 (20) | 3 + 2 | 3 (3, 3) | 0.1–6.3 | 4.9 / 6.7 | 69.5 / 100.7 / 69.4 | 3.01 s |
| hg-deb13 (6.12) | 6 | 21 (20) | 1 + 0 | 3 (3, 3) | 0.1–7.0 | 4.6 / 6.6 | 77.7 / 116.7 / 77.6 | 2.66 s |

The boot unit times include unit start and the final verification;
`before-pending-removal` (0.1 s) only removes the marker. `rollback.sh`
here finishes a full 3373-step rollback (70–138 s); the step 8 nobin
run above finished a `--to` (18–61 s). Sessions 26.6–30.0 s.

### Rollback crash test with packages (phase 2, step 10)

`test/crash/rollback-crash.sh all` with the defaults, now 9 failpoints
(the 6 of 2a plus `pkg-after-wal`, `pkg-after-rename`,
`pkg-before-rb-done`: the crash hits a step on `/var/lib/dpkg/`) and the
session ending in `dpkg -i` of `hostgraph-testpkg` 2.0 over 1.0; the
fingerprint has a packages section (dpkg-query, audit, status and
status-old hashes, package files, the package's user). 3 nobin
(`nobin-after-wal`, `nobin-pkg-after-rename`, `nobin-after-rename`).
Logs `test/crash/logs/20261212T152201Z-54563` (step 10 code, before
its commit). Every iteration recovered at boot and identical to the
uninterrupted rollback, packages included; none failed, none
unreachable:

| Target | Failpoints | Random (recovered) | Missed (rerun + ended first) | Nobin (identical) | Boot unit s: pkg failpoints | random mean / max | nobin (after-wal / pkg-after-rename / after-rename) | Reference rollback |
|---|---|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 9 | 22 (20) | 2 + 0 | 3 (3) | 5.9–6.9 | 4.6 / 6.8 | 129.2 / 99.8 / 161.9 | 2.95 s |
| hg-u24 (6.8) | 9 | 21 (20) | 1 + 0 | 3 (3) | 6.3–6.9 | 4.4 / 6.3 | 94.4 / 70.4 / 107.7 | 2.93 s |
| hg-u24 (5.15) | 9 | 21 (20) | 0 + 1 | 3 (3) | 6.5–7.5 | 4.6 / 6.6 | 87.8 / 65.8 / 100.9 | 3.42 s |
| hg-deb13 (6.12) | 9 | 25 (20) | 2 + 3 | 3 (3) | 2.3–6.5 | 4.2 / 6.7 | 114.7 / 72.7 / 78.6 | 3.20 s |

Reference: 3412 steps, sessions 26.9–28.9 s. The package failpoints
cost no more at boot than the file ones; the reinstall does not run
here (every file of the testpkg is saved, so its `debs/` stays empty).
`nobin-pkg-after-rename` waits for the binary to be removed
(`--test-crash-wait`) before it crashes, so `rollback.sh` finishes the
package database too.

### Rollback crash test with units (phase 2, step 11)

The same test (9 failpoints, 20 random, 3 nobin; no units in its
workload: the rollback takes its unit snapshots and plans nothing),
logs `test/crash/logs/20261212T181102Z-71927`, on the step 11 commit,
before the follow-ups that changed `rollback.sh`'s unit code and
verify's run-config checks. Every iteration recovered at boot and
identical, none failed:

| Target | Failpoints | Random (recovered) | Missed (rerun + ended first) | Nobin (identical) | Boot unit s: pkg failpoints | random mean / max | nobin (after-wal / pkg-after-rename / after-rename) | Reference rollback |
|---|---|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 9 | 22 (20) | 0 + 2 | 3 (3) | 6.8–7.1 | 4.7 / 7.1 | 131.1 / 245.2 / 163.6 | 3.82 s |
| hg-u24 (6.8) | 9 | 23 (20) | 3 + 0 | 3 (3) | 6.9–8.5 | 5.3 / 7.8 | 102.7 / 63.9 / 69.5 | 3.90 s |
| hg-u24 (5.15) | 9 | 25 (20) | 3 + 2 | 3 (3) | 3.1–7.6 | 5.0 / 6.7 | 94.4 / 142.2 / 100.6 | 4.19 s |
| hg-deb13 (6.12) | 9 | 23 (20) | 3 + 0 | 3 (3) | 2.6–8.9 | 4.1 / 6.7 | 85.6 / 74.8 / 113.4 | 3.69 s |

Rerun with fewer crashes on the follow-ups (9 failpoints, 5 random,
1 nobin; logs `test/crash/logs/20261212T201734Z-85866`): every iteration
recovered and identical on the four targets (hg-u24 5.15: 10 random for
5 recovered, 4 reruns, 1 ended first), nobin after-wal 83-133 s,
reference rollback 3.58-4.15 s.

The same reduced run on step 12 (sysctl after the units; logs
`test/crash/logs/20261213T022820Z-98497`): 0 fail, every iteration
identical on the four targets (hg-u24 6.8: 1 rerun; 5.15: 2 ended
first), nobin after-wal 72-163 s, reference rollback 3.41-4.31 s.

The reference rollback takes 0.5-0.9 s more than at step 10 (2.9-3.4 s):
its unit work: two snapshots and the restart check that every
rollback with file steps runs (`systemctl show` of every active service,
`dpkg-query -S`; see the cost table above).

### Rollback crash test, step 15 (phase 2b: packages, units, network, sysctl)

The workload of step 15: the file workload with its checkpoint, then
hostgraph-testpkg 1.0 and its upgrade to 2.0, `systemctl enable --now`
of its unit, an nft table (`inet hgcrash`) and two routes in table 177
(test objects only, a 10-minute self-healing timer removes them should a
run stop halfway). 13 failpoints (also `before-units`, `before-net`,
`after-net-action`, `before-sysctl`), 20 random, 3 nobin; logs
`test/crash/logs/20261213T125432Z-130096`. The binary was the step 13
commit plus the reinstall work (before step 14's code and the fixes
below):

| Target | failpoints | random | recovered / identical | nobin (rec / identical) | fail | reference session / rollback |
|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 13 | 20 | 30 / 30 | 3 (3 / 3) | 3 | 33.0 s / 3.68 s |
| hg-u24 (6.8) | 13 | 20 | 32 / 32 | 3 (1 / 1) | 3 | 34.2 s / 3.80 s |
| hg-u24 (5.15) | 13 | 21 | 33 / 34 | 3 (3 / 3) | 0 | 29.1 s / 4.12 s |
| hg-deb13 (6.12) | 13 | 20 | 33 / 33 | 3 (3 / 3) | 0 | 31.3 s / 3.59 s |

Boot unit 0.0-8.3 s at the failpoints; nobin 70-165 s. Three causes,
all fixed since:

- **A unit the session enabled and started ran on after a reboot**
  (hg-sandbox: 3 random, hg-u24: 1 random; the crash came before the
  rollback's marker, the check reran the rollback after the boot): the
  boot started `hostgraph-testpkg.service` from the session's links;
  the rollback removed its files and links but stopped units only within
  the session's boot (step 11). A unit whose file the rollback removes
  is now stopped in any boot (queued with `--no-block` at boot), by the
  binary and by `rollback.sh` (`UA=1`); `docs/rollback.md` -> Units.
- **`rollback.sh` finishing a rollback killed after dpkg's `status` went
  back** (hg-u24, nobin-pkg-after-rename at plan step 14): dpkg rotates
  `status` to `status-old` on each run, so the plan puts the first
  `status` back at `status-old` (step 1), then at `status` (14), then
  unlinks it from `status-old` (15) and recreates the original
  `status-old` (16). The script, which keeps no log, took the copy at
  `status-old` for someone else's (the same original was now also at
  `status`), kept it, and stopped at step 16 with "exists (created after
  the session)". Reproduced without a crash (SIGKILL failpoint, then
  `rollback.sh --pending`); a copy equal to the original at a name where
  an earlier step of the plan puts that object is now that step's copy
  (`earlier_put_copy`, `JEP`; the same rule in `exec.zig` for a binary
  resuming a run the script began). `rb-script` has the case with plain
  files; it fails without the fix.
- **The iteration after that one** (hg-u24, nobin-after-rename): the
  stopped rollback had put dpkg's status back, so the package's
  remaining files and its system user were unknown to dpkg and survived
  `dpkg --purge`; the next iteration inherited them (its own rollback
  was right: 3325 paths verified). `node.sh` now removes the test
  package's leftovers when dpkg does not know it, and reports an
  iteration whose start differs from the reference run's start ("not
  clean at the start").

A smoke run of the fixed code (hg-deb13: 2 failpoints, 2 random, 1
nobin) then failed every binary recovery with exit 4: the any-boot stop
of a unit whose file goes ran `systemctl stop` at boot for a unit whose
file an earlier file step had already removed, and systemd refused it
("Unit ... not loaded"). An inactive unit systemd has no file for
(`LoadState` `not-found`) has no start job either: no stop then (binary
and `rollback.sh`, also for the stop after a disable or mask in another
boot). The same smoke run then passed (5 of 5, no dirty start).

The full run on the fixed code (13 failpoints, 20 random, 3 nobin; logs
`test/crash/logs/20261213T162637Z-149778`), with step 14's risk zone on:

| Target | failpoints | random | recovered / identical | nobin (rec / identical) | fail | reference session / rollback |
|---|---|---|---|---|---|---|
| hg-sandbox (7.0) | 13 | 22 | 33 / 35 | 3 (3 / 3) | 0 | 29.6 s / 4.06 s |
| hg-u24 (6.8) | 13 | 23 | 33 / 36 | 3 (3 / 3) | 0 | 34.3 s / 4.00 s |
| hg-u24 (5.15) | 13 | 22 | 33 / 35 | 3 (3 / 3) | 0 | 32.4 s / 4.12 s |
| hg-deb13 (6.12) | 13 | 21 | 33 / 34 | 3 (3 / 3) | 0 | 32.3 s / 3.74 s |

Random counts above 20 are reruns (a random crash that came before the
rollback's marker reruns the iteration). Boot unit up to 7.4-8.5 s
with the binary, 70-164 s for `rollback.sh` (nobin). No iteration
started dirty.

### The 2b Goal: apache2 (phase 2, after step 15)

`test/goal/apache2.sh` on each target (default state dir, debs
downloaded first, risk zone on): `apt-get install -y apache2` in a
session, then `hostgraph rollback`; afterwards `fingerprint.sh` equal to
before, no apache2 process, port 80 free, `dpkg-query -W` equal,
`dpkg --audit` clean.

| Target | packages | session | rollback | steps | paths verified |
|---|---|---|---|---|---|
| hg-sandbox (7.0) | 10 | 13.23 s | 2.60 s | 947 done, 2 already | 908 |
| hg-u24 (6.8) | 10 | 14.06 s | 2.66 s | 945 done, 2 already | 906 |
| hg-u24 (5.15) | 10 | 13.94 s | 3.03 s | 946 done, 1 already | 906 |
| hg-deb13 (6.12) | 14 | 12.63 s | 10.90 s | 3475 done, 2 already | 3083 |

The rollback stops `apache2.service` and `apache-htcacheclean.service`
("its unit file goes"); on Ubuntu `packagekit.service`, started by
apt's hook through D-Bus, is reported and left running (D6). No
`external` events in any of the four sessions (the units' links are
deb-systemd-helper's, seen by seccomp); risk-zone rescan 9-12 ms, wait
3-39 ms.

`test/bench/apt-install.sh apache2 3` on hg-u24 6.8 after step 14 (risk
zone on, every traced install undone by `hostgraph rollback`, checked
against the package set; plain ones purged): plain 8.96 s, `--fsync
group` 10.43 s (+1.47 s, +16%; +20% after step 11), `--fsync all` 27.60
s; 9723 notifications, 13 originals copied, 163 fsyncs, handling 864 ms.
The step-14 start (pre-copy beside the other snapshots) is lost in the
run-to-run spread (group 10.28-10.63 s). The first run of the new
cleanup failed: it passed the transaction's directory, not its id, and
left apache2 installed (rolled back by hand, then fixed).

### The 2b lockout Goal (phase 2, after step 15)

`test/goal/lockout.sh` from the driver, safety net armed (heal at 4
min, heal and reboot at 10 min), at the agreed time with the maintainer
available (the machines have no console: Test machines; the safety net
alone protected these runs). Session over one SSH connection: `ufw delete
allow 22/tcp` (the provider's Ubuntu rule; none on Debian 13), `ufw
default deny incoming && ufw --force enable`, `exit`; a new SSH
connection from the driver then times out; `hostgraph rollback` over the
first connection (it survives); a new connection works again, ufw is
inactive, `/etc/ufw` hashes equal the ones before (the SSH rule back).

| Target | session step | rollback | result |
|---|---|---|---|
| hg-deb13 (6.12) | not recorded | not recorded | ok (an earlier agreed window, step 13 code; no Ubuntu-style SSH rule to delete) |
| hg-sandbox (7.0) | 0.9 s | 18 actions: ip and ip6 filter (36 and 35 objects as before), ufw.service restarted, 4 sysctl keys back; 7 paths verified | ok |
| hg-u24 (6.8) | 1.0 s | the same | ok |
| hg-u24 (5.15) | 1.2 s | the same, plus `snapd.service` reported (stopped during the session by no step of it) | ok |

Every run took about 23 s from arming to disarming; no heal fired. The
`nf_log.*` keys ufw's logging fills are reported as changed during the
session, not by it, and left as they are (D6). The Goal's second half,
rules added outside the session survive, is not exercised by the script
on the host: `rb-net-concurrent` shows it in a network namespace on every
target (another process's chains in a table the session changes,
during and after the session, survive; the same change to a chain the
session changed is a conflict).

### Deferred to phase 3

What phase 2 left for later, decided with the maintainer (HANDOFF's
Next points here); 1-6 in the order the maintainer named them:

1. Unattended rollback after lost SSH (access first).
2. Network rollback of a crashed session.
3. The session's snapshots in parallel.
4. One `syncfs` barrier per removed tree, not per removed directory.
5. The boot unit's own copy of the binary.
6. Conflict wording for dependent steps.
7. `final` for directories whose ancestor was renamed (done in phase 3b,
   `docs/events.md` -> End state).
8. Kernel modules, mounts and tc qdiscs: recorded and rolled back like
   sysctl and the firewall (added by the maintainer before the alpha).
   **Not in phase 3** (maintainer, phase 3 review): not in the roadmap,
   never decided for a phase; proposal below (Kernel modules, mounts
   and tc: a proposal).
9. Processes the session left running are stopped by rollback, not only
   systemd units (added by the maintainer before the alpha).

Open question (not decided): containers a session starts with `docker
run` are created by dockerd, outside the session's tree; their rollback.

The rest of what is not covered is in Known gaps below and in
`docs/rollback.md` -> Limits.

- **Unattended rollbacks restore access first.** A user-run rollback stops
  on any conflict before changing anything (phase 2, D4). An unattended
  one (the `try --confirm` timer expiring, lost SSH) must not: it skips
  conflicts and reports them, and network and firewall steps are never
  blocked by conflicts elsewhere. Getting the operator back in comes
  before completeness.
- **A crashed session puts nothing back on the network** (after step 13).
  Done in phase 3 step 12 (`docs/rollback.md` -> Network -> No end snapshot).
- **Take the session's snapshots in parallel** (backlog after step 13).
  `trace -- true` costs 141–165 ms, mostly the six snapshots (units,
  sysctl and network, at start and at end, one after another); running
  each end's three concurrently should take that towards the slowest.
- **Rollback batches end at every directory a rollback removes**
  (maintainer, after step 11: removing a tree the session created is
  idempotent, so one barrier per tree, or per batch, should do; not now). The
  apache2 rollback on hg-deb13 (3493 steps) ran 788 batches of 4.4 steps
  on average (447 of one step); 9.3 s of its 10.1 s are batch barriers
  (gaps of 5 ms or more between events), the steps themselves 0.6 s.
  dpkg creates each directory as `<dir>.dpkg-new` and renames it, so its
  rollback moves the directory back and removes it, and both steps are
  related to the files beneath it (Batches). Debian's apache2 pulls in
  perl's module trees: 397 directories removed against 41 on hg-u24
  (110 barriers, 1.7 s of 1.9 s). Ordering the removals of a tree that
  goes entirely (files, then directories bottom-up, a level per batch)
  would cut the barriers to the tree's depth. A plan-order change, so it
  needs the crash tests again; not done.
- **The boot unit owns its binary** (backlog from the 2a review). When
  `hostgraph-recover.service` is installed, copy the binary to a stable
  place the unit owns (e.g. `/var/lib/hostgraph/bin/hostgraph`) and point
  the unit there, instead of following whichever binary ran the last
  rollback (today a copy deleted later leaves the unit to fall back to
  `rollback.sh`). Mind invariant 10 (the state dir is never rolled back)
  and upgrades (replace the copy atomically when a newer binary installs
  the unit).
- **Kernel modules, mounts and tc qdiscs.** Today they are neither
  recorded nor rolled back; a rollback lists them as not covered when
  the session ran `modprobe`, `insmod`, `rmmod`, `mount`, `umount` or
  `tc` (`not_covered_cmds` in `src/rollback/model.zig`; Known gaps ->
  Kernel state outside phase 2). Goal: snapshot and roll them back as
  sysctl and the firewall are.
- **Processes the session left running.** Today rollback stops systemd
  units (Units) and leaves a plain background process the session
  started (`nohup foo &`) running; a package rollback only names the
  processes that still map a removed or replaced file. Goal: stop what
  the session left running, not only units.

Dropped: concurrent syncs (proposal item 3), revisited at steps 9 and 10
(D10): not needed.

### Kernel modules, mounts and tc: a proposal (not scheduled)

Drafted as part 3c of the phase 3 spec and taken out at its review: it
is in no roadmap row and was never decided for a phase. Kept here as a
starting point; nothing below is approved. The README lists it under
"Later".

**Measure first.** On each target: the cost of snapshotting
`/proc/modules` (and `/sys/module/*/parameters`),
`/proc/self/mountinfo` and `tc -j qdisc|class|filter show`, and what an
apt run, a `docker` start and a `mount` of a test image add.

**Capture and snapshots.**
- Notify `init_module`, `finit_module`, `delete_module` (attribution
  events, like `net`) and the mount family: `mount`, `umount2`,
  `fsmount`, `move_mount`, `open_tree`, `mount_setattr`, `fsconfig`.
  None is notified today. Every new notified syscall gets an e2e
  scenario and a measured cost; anything newer than 5.15 is detected at
  runtime.
- tc changes already arrive as `net` events (netlink route); `tc` joins
  the network snapshot (`net/*.txt`), per link.
- Modules the kernel autoloads for the session (an nft expression, a
  filesystem) show in the snapshots' diff, attributed to a step by
  time, like D6.

**Rollback.**
- Modules the session loaded: `modprobe -r` after the network and file
  steps when nothing uses them (refcount 0), else reported. Modules it
  removed: loaded again with their parameters, before the network steps
  (a firewall may need them).
- Mounts the session added: unmounted after the file steps beneath them
  (those steps need the mount); a busy mount is a conflict, never a lazy
  unmount. Mounts it removed: mounted again from the snapshot (source,
  type, options) before the file steps, only in the session's boot.
  Persistent ones come back through `/etc/fstab`, a file.
- tc: with the network, as one more object kind, only in the session's
  boot.
- `not_covered_cmds` (`src/rollback/model.zig`) shrinks; `rollback.sh`
  mirrors it (`modprobe`, `mount`, `umount`, `tc`).

**Tests** on test-only objects: `rb-module` (a module no target loads
by default, e.g. `nlmon` or `dummy`, checked on each), `rb-mount` (a
loop image and a tmpfs under `/var/tmp/hg-e2e`), `rb-tc` (qdiscs on a
dummy link in a namespace), and modules, mounts and tc in the crash
workload. Risk: a wrong `modprobe -r` or `umount` can take a machine
down, so the first runs need an agreed time.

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

## Demo video (`demo/`)

The demo tooling lives untracked in `demo/` on the driver (`tools.sh`,
`node.sh`, `make.sh`, `post.py`, `music.py`, the tape, `assets/`), with
`/demo-video` in `.claude/commands/demo-video.md`; both are in
`.git/info/exclude` and never committed (`demo/assets/music.mp3` is under
the Pixabay license: no redistribution on its own).

Recorded with VHS 2.0.0 on the driver (`demo/tools.sh`: pinned, user-local,
no root). VHS 2 runs the shell and draws frames itself: no ttyd, no
browser; it needs ffmpeg on PATH and finds fonts through `XDG_DATA_DIRS`
(no fontconfig on the driver). Without any font directory it fails ("no
font directory found"); an unknown `FontFamily` falls back to a font it
found. A `Wait` that times out fails the run (exit 1). `Output x.txt` writes a screen snapshot per change, separated by lines
of `─`. `Wait+Line` matches the cursor's line with trailing blanks trimmed
(`/#$/` for a `# ` prompt). The session's rcfile sources `~/.bashrc` and
then prefixes the marker, so the demo's short prompt comes from a demo
`HOME` (`/var/tmp/hg-demo/home`); a history file there is not in the
shell-history class, so the demo shell has none (`unset HISTFILE`).
procps-ng 4.0.4 (Ubuntu 26.04): `sysctl -q --system` is quiet,
`sysctl --system -q` prints every key (the flag must come first).

Lossless frames: `Output frames/` writes VHS's PNG layers
(`frame-text-NNNNN.png` 1800x930 RGB, `frame-cursor-NNNNN.png` RGBA,
`bar.png`, `mask.png`) only along with a video output, and it moves them
there from its temporary directory with a rename: with `/tmp` on tmpfs and
the output on another filesystem the directory silently stays empty
(`TMPDIR` on the output's filesystem fixes it). `demo/post.py` composes the
layers as VHS's own ffmpeg graph does, in RGB. VHS 2.0.0's video is H.264
crf 20 yuv420p (~0.3-0.4 Mbit/s for the demo: text blurs after every
scroll). Terminal size at 1920x1080, padding 32, margin 28: font 28 is 25
rows x 103 columns, 32 is 21 x 88, 34 is 20 x 84. The nginx rollback's
output (command, plan, report) is 18 rows at 88 columns, 22 when apt woke
packagekit (most runs), 26 with a second unit started meanwhile (sysstat's
or fwupd's timer): at 32 or 34 the command line scrolls off unless neither
appears. With the caption band (the tape's Height 1016, VHS's frame
above a 92 px band) font 32 gives 19 rows x 89 columns (cells 20 x 43.1
px): the rollback (18 rows) fits only when no unit line is added; with
packagekit's (22) its command line scrolls off by 3. So `node.sh prepare`
starts packagekit before the video's fingerprint (it idles out after
300 s; `finish` stops it when it did not run before).

VHS 2.0.0 does not keep up with `Framerate 60` on the driver (4 CPUs): it
captures 45-55 frames per real second and skips the rest, so the video
plays fast (the demo's 39.8 s recording came out as 34.5 s, up to 1.5x while
typing). It is rendering, not the disk (tmpfs is no better); at 30 it keeps
up: every `Sleep` is frame-exact, and keystrokes timed by a raw-mode
reader (108 keys at `Type@12ms`: 1.307 s) take 1.267 s of frames at 30,
0.900 s at 60. Frame mtimes are write times (bursty, a few % off): no
clock. So the demo records at 30 and composes and encodes at 60 (each
terminal frame shown twice; zooms, fades and captions computed per 60 fps
frame); `demo/post.py` refuses a recording whose fingerprint command
plays faster than its keys or whose final hold differs from the tape's
last `Sleep` (1.5% plus 2 frames). ffmpeg: a `split` branch consumed only
at the end (the poster's last frame) holds every frame until then
(14.5 GB at 60 fps): the poster has its own graph.

`demo/assets/intro.png` is set in Inter Display (SemiBold 72 px, white;
Regular 40 px, #a6adc8; centred, glyph tops at y 596 and 677): Inter 4.1's
static faces redraw its text to within a pixel's width. Neither Inter nor
JetBrains Mono has "⏩" (U+23E9); Inter's "▶▶" stands in.

What a demo would want from `show` (not built; for the maintainer):

- **A compact view.** `show` of the nginx session is 114 lines at 103
  columns: on a 24-row screen the header (packages, changes) scrolls
  away and the viewer sees the tail of the file list. Candidate: a
  summary (header, packages, units, sysctl, network, then counts per
  class and top directory).
- **sysctl writes that changed nothing.** `sysctl --system` rewrites every
  key in `sysctl.d`; `show` lists all 20 as `M`, 17 of them `1 → 1` and
  the like. Only 3 changed (`kernel.core_pattern` from apport's pipe to
  `core`, and the two keys the session meant).
- **`show last`** (or `rollback last`): the tape cannot read the screen, so
  it completes the id from `$TX`, which the demo shell sets before each
  prompt.

## Daemon entries in directories the session created (fixed gap)

Found by the demo video rehearsal (hg-sandbox, Ubuntu 26.04, kernel 7.0,
nginx 1.28.3-2ubuntu1.14). `apt-get install -y nginx` in a session: dpkg
creates `/var/lib/nginx` (as `nginx.dpkg-new`, renamed), the postinst
starts nginx through PID 1 (outside the session's tree), and nginx
creates `body`, `fastcgi`, `proxy`, `scgi`, `uwsgi` (www-data, 0700) in
it. No event covered them, and the rollback's `remove
/var/lib/nginx.dpkg-new` was an unforceable conflict ("directory holds
uwsgi"): the whole rollback stopped (exit 3). With `--skip-conflicts`
the rename was undone and the removal skipped, leaving
`/var/lib/nginx.dpkg-new` with the five directories.

Fixed at capture time (maintainer's decision; no rollback-time
heuristic): every directory the session created is walked at
checkpoints and at the end, and what a daemon put there is an
`external` `created` event, attributed by birth time (rule (a): a
daemon client's run; rule (b): a unit the session started, whose
package lists the directory). `docs/events.md` -> Directories the
session created. Two ownership findings on the way:

- dpkg's `dir.dpkg-new` -> `dir` rename made everything beneath `dir`
  the session's (any renamed directory's tree was): daemon entries
  there, also in `/etc`, were silently "owned". A directory the session
  created no longer confers ownership (unless a pre-session object was
  moved beneath it).
- That exception must not apply to a pre-copy entry that is gone: `mv
  c.d c.d.old; mkdir c.d` leaves a created directory at `c.d`, and
  `c.d/a`'s absence is still the session's rename (`ownedBy`'s
  `present`; found by `rb-conflict`, `rb-dirrename`, `rb-resume`).

Real repro after the fix (hg-sandbox, same nginx): `hostgraph begin`,
`apt-get install -y nginx`, end; the five directories are `external`,
attributed by rule (a) (nginx made them at 19:08:49.74 while `systemctl
--quiet --system start nginx.service` ran, 49.706 to ~49.85; rule (b) is
exercised by e2e `rb-daemon-dir`); `rollback --dry-run`: 146 to do, 0
conflicts; the rollback: exit 0, fingerprint equal, `/var/lib` listing
equal, no nginx process or port 80. End walk: 37 candidates, 10
directories, 25 entries, 10.5 ms (the risk zone's rescan: 22 ms).

Cost of the walks (hg-sandbox, Ubuntu 26.04, kernel 7.0, 4 CPUs, ext4;
`test/bench/apt-install.sh`, `--fsync group` and `all`, every traced
install rolled back; meta.json `stats.created_rescan_*`):

| Install | Walk at the end | At a checkpoint after the install | Candidates, dirs walked, entries per walk |
|---|---|---|---|
| apache2 (10 packages, 845 paths), 5 runs | 1.6–2.3 ms | 1.9–4.0 ms (`CHECKPOINT=1`, 3 runs) | 85, 23, 512 |
| linux-headers-7.0.0-48 (5 packages, 21 656 paths), `CHECKPOINT=1`, 3 runs | 87–91 ms | 101–109 ms | 16 252, 4, 21 651 |

For comparison, the risk zone's rescans of the same runs: 12–24 ms
(apache2), 35–38 ms in all (linux-headers); `final` events for
linux-headers: ~900 ms (43 352 events, 90 MB hashed). Wall time of the
apache2 install, the same machine, 5 runs each: the binary before this
change 10.81 s median with `--fsync group` (plain 9.26 s, +17%), after
it 10.91 s (plain 9.03 s, +21%): within the run-to-run spread; the walk
itself is 2 ms of it. The linux-headers install is slow under any
supervision (230 000 notifications: plain 5.7 s, `--fsync group`
38.8 s, `--fsync all` 392 s); the walks add 0.2 s of it. Candidates
are every `mkdir` path and directory rename destination (dpkg: two per
directory), each looked at with one `statx` per rescan.

Feeding `hostgraph begin` through `script -qec` with piped input loses
the lines after the first (bash drops typeahead it reads before its
prompt): end such a session with `kill -HUP` of its shell (a normal end,
`end_reason: hangup`), or drive it with `test/e2e/hgpty.py`.

## Phase 3 step 1: runs and spikes

Test scripts in `test/spike/` (no product code): `run.sh ALIAS SCRIPT`
copies them to the machine and runs one there; `watcher-unit.sh ALIAS`
and `boot-drive.sh ALIAS ...` run from the driver. Results per target
below; a target still missing a row has not run that spike yet.

### Runs

`test/remote.sh all` on the phase 3 spec's HEAD (no product change since
the alpha): every target green, leak check clean.

| Target | pass | fail | skip | duration |
|---|---|---|---|---|
| hg-sandbox (7.0) | 85 | 0 | 0 | 10m57s |
| hg-u24 (6.8) | 83 | 0 | 2 | 8m32s |
| hg-u24 (5.15) | 82 | 0 | 3 | 8m54s |
| hg-deb13 (6.12) | 83 | 0 | 2 | 8m18s |

The crash tests (full, then `CRASH_TO=1`) on hg-u24@default,
hg-u24@5.15 and hg-deb13: see "Rollback crash test, phase 3 step 1"
below.

The lockout run with SSH really cut (`test/goal/lockout.sh hg-sandbox`,
18:31:14-18:31:37): OK. The session's ufw deny cut new connections;
the rollback did its 3 steps; the table `lockout_outside`, added
outside the session, survived; neither stage of the safety net fired
(both timers stopped, boot id unchanged), the net was disarmed.

### Rollback crash test, phase 3 step 1

`test/crash/rollback-crash.sh` on the phase 3 spec's HEAD (no product
change since the alpha), before the recover fix. Every result `ok`, every
end state identical to an uninterrupted rollback.

Full run (`random=20 nobin=3`, every failpoint once):

| Target | failpoints | random | recovered | identical | reruns | ended first | nobin (recovered, identical) | fail |
|---|---|---|---|---|---|---|---|---|
| hg-u24 6.8 | 13 | 21 | 33 | 34 | 1 | 0 | 3 (3, 3) | 0 |
| hg-u24 5.15 | 13 | 23 | 33 | 36 | 2 | 1 | 3 (3, 3) | 0 |
| hg-deb13 | 13 | 24 | 33 | 37 | 1 | 3 | 3 (3, 3) | 0 |

`CRASH_TO=1` (`rollback --to 1` crashed, then the full rollback chained;
`random=5 nobin=1`):

| Target | failpoints | random | recovered | identical | reruns | ended first | nobin | chained | fail |
|---|---|---|---|---|---|---|---|---|---|
| hg-u24 6.8 | 13 | 7 | 18 | 20 | 2 | 0 | 1 | 21 | 0 |
| hg-u24 5.15 | 13 | 5 | 18 | 18 | 0 | 0 | 1 | 19 | 0 |
| hg-deb13 | 13 | 5 | 18 | 18 | 0 | 0 | 1 | 19 | 0 |

Iterations per target: 40 (hg-deb13), 39 (hg-u24 5.15), 37 (hg-u24
6.8) in the full run; 19, 19, 21 with `CRASH_TO=1`; 175 in all. None is
missing: each target runs every failpoint once (13), RANDOM random
crashes the boot unit recovered, and NOBIN runs without the binary; a
random crash that misses the rollback (a rerun: before it was durably
started; ended first: after it ended) recovers nothing and is followed
by one more (hg-deb13 4, hg-u24 5.15 3, hg-u24 6.8 1 in the full run;
hg-u24 6.8 2 with `CRASH_TO=1`).

These runs had phase 2's boot unit, with no start timeout: a resume that
hung would have hung every boot, and a power cycle would not have
recovered the machine. None hung.

### Rollback crash test, phase 3 step 5 (the boot split, commit 0943428)

`test/crash/rollback-crash.sh all 20 3 1` on commit 0943428 (the boot
split, with the WIP put-back after a reinstall, 8570446, reverted since),
2026-12-20 01:48 to 03:52 Europe/Helsinki (logs
`test/crash/logs/20261219T234832Z-344216`, gitignored). Every result
`ok`, every end state identical to an uninterrupted rollback.

| Target | ok | fail | random |
|---|---|---|---|
| hg-sandbox (7.0) | 41 | 0 | 25 |
| hg-u24 6.8 | 40 | 0 | 24 |
| hg-u24 5.15 (all 70 boots on 5.15.227) | 41 | 0 | 25 |
| hg-deb13 (6.12) | 36 | 0 | 20 |

Reboots the rollback requested (R2'), per failpoint (sandbox, u24 6.8,
u24 5.15, deb13; `boots` = reboots + 1 in every result, never 2):
- 0 everywhere: `after-end-times`, `before-pending-removal`,
  `before-sysctl` (the crash came after the last change: the boot that
  resumed changed nothing).
- 1 everywhere: `after-wal`, `after-temp-write`, `before-rb-done`,
  `before-units`, `before-net`, `after-net-action`, `pkg-after-wal`,
  `nobin-after-wal`, `nobin-after-rename`, `nobin-pkg-after-rename`.
- Mixed, all explained: `after-rename` 0 on hg-sandbox (plan step
  3332), 1 elsewhere; `pkg-after-rename` 0 on hg-sandbox (step 3408) and
  hg-u24 6.8 (3409), 1 elsewhere; `pkg-before-rb-done` 0 on hg-u24 6.8
  (3409), 1 elsewhere. The reference plan (hg-sandbox) has 3415 steps;
  3234 to 3414 are all `times` (181), with no other kind after
  them: a crash inside that run leaves only times to put back, and times
  alone are not a change (`stepped`), so that boot is clean.
- random: 36 at 0 reboots, 58 at 1.

### Timeline (2026-12-18, Europe/Helsinki)

Start and end of every run of step 1, so overlaps can be checked. From
the logs' times and the driver's command times (UTC + 2 h).

| Run | Target | Start | End |
|---|---|---|---|
| `test/remote.sh all` (before the fix) | hg-sandbox | 15:30:03 | 15:41:00 |
| | hg-deb13 | 15:30:03 | 15:38:21 |
| | hg-u24 6.8, then 5.15 | 15:30:03 | 15:48:02 |
| spike 1d | hg-sandbox | 15:42:51 | 15:42:53 |
| spike 1a survey | hg-sandbox | 15:43:04 | 15:43:09 |
| spike 1a netem | hg-sandbox | 15:43:21 | 15:46:24 |
| spike 1a idle, output, ka, outage (first run, output-hook drop: discarded) | hg-sandbox | 15:43:14 | 15:52:34 |
| spike 1a dropcheck | hg-sandbox | 15:56:01 | 15:56:01 |
| spike 1a idle | hg-sandbox | 15:56:15 | 18:10:28 |
| spike 1a output | hg-sandbox | 15:56:15 | 16:12:09 |
| spike 1a outage | hg-sandbox | 15:56:16 | 16:02:52 |
| spike 1c | hg-sandbox | 15:56:26 | 15:56:52 |
| spike 1a ka (rerun, restore fixed) | hg-sandbox | 16:25:20 | 16:52:59 |
| crash test, full | hg-deb13 | 15:48:02 | 16:33:45 |
| | hg-u24 6.8 | 15:48:02 | 16:32:35 |
| | hg-u24 5.15 | 16:32:35 | 17:21:50 |
| spike 1a survey | hg-deb13 | 15:40:23 | 15:40:28 |
| spike 1a survey (again, read only) | hg-deb13 | 16:36:25 | 16:36:30 |
| spike 1a idle | hg-deb13 | 16:36:39 | 16:44:37 |
| spike 1a outage | hg-deb13 | 16:36:39 | 16:43:20 |
| spike 1a output | hg-deb13 | 16:36:39 | 16:52:20 |
| spike 1a ka | hg-deb13 | 16:36:40 | 16:55:59 |
| spike 1c | hg-deb13 | 16:36:40 | 16:37:02 |
| crash test, `CRASH_TO=1` | hg-deb13 | 17:22:11 | 17:44:07 |
| | hg-u24 6.8 | 17:22:11 | 17:46:13 |
| | hg-u24 5.15 | 17:46:13 | 18:09:58 |
| spike 1a survey, then idle, output, ka, outage | hg-u24 6.8 | 18:10:45 | 20:24:48 |
| spike 1b prepare (plain) | hg-deb13 | 18:11:24 | 18:11:30 |
| lockout run, SSH cut | hg-sandbox | 18:31:14 | 18:31:37 |
| spike 1b disarm, prepare again (one-shot units) | hg-deb13 | 18:59:50 | 18:59:58 |
| spike 1b reboot (run 1, plain), collect, restore | hg-deb13 | 19:00:17 | 19:03:42 (SSH back 19:03:32) |
| dummy-unit test (re-triggered early unit) | hg-sandbox, hg-deb13, hg-u24 | 19:11:28 | 19:12:05 |
| `rb-recover-live` (old code: fails; then the fix) | hg-sandbox | 19:13:55 | 19:19:47 |
| spike 1c | hg-u24 6.8 | 19:20:15 | 19:20:39 |
| `test/remote.sh` (the fix) | hg-sandbox, hg-deb13 | 19:20:14 | 19:31:34 |
| crash test, full (the fix) | hg-deb13 | 19:31:45 | 20:13:28 |
| spike 1b prepare (split) | hg-deb13 | 20:13:41 | 20:13:48 |
| spike 1b reboot (run 2, split), collect, restore | hg-deb13 | 21:34:09 | 21:34:39 (SSH back 21:34:30) |
| `test/remote.sh` (the fix) | hg-u24 6.8, then 5.15 | 21:38:35 | 21:56:46 |
| split experiment (interleaved session, no reboot) | hg-sandbox | 21:40:11 | 21:45:38 (script to 21:40:25, then put back by hand) |
| `daemon-reload` timing (3 each) | hg-sandbox, hg-deb13, hg-u24 6.8 | 22:21:04 | 22:21:12 |
| same-content experiment (no reboot) | hg-sandbox | 22:21:26 | 22:21:29 |
| spike 1a output, ka, outage (boot 5.15 first, then back to 6.8) | hg-u24 5.15 | 22:23:08 | 23:14:42 |
| probe test (no reboot) | hg-sandbox | 22:24:42 | 22:24:49 |
| spike 1b prepare (hang, probes) | hg-deb13 | 22:25:03 | 22:25:09 |
| spike 1b reboot (run 3, hang, probes), collect, restore | hg-deb13 | 22:25:17 | 22:27:19 (SSH back 22:27:01) |
| spike 1b prepare (split, probes) | hg-sandbox | 22:39:15 | 22:39:23 |
| spike 1b reboot (run 4, split, probes), collect, restore | hg-sandbox | 22:39:30 | 22:40:07 (SSH back 22:39:51) |
| spike 1b prepare (split, probes) | hg-u24 6.8 | 23:14:52 | 23:15:00 |
| spike 1b reboot (run 5, split, probes), collect, restore | hg-u24 6.8 | 23:15:02 | 23:15:37 (SSH back 23:15:24) |

Overlaps: spike 1c ran while spike 1a's connections opened, on
hg-sandbox and on hg-deb13 (1c sets `KillUserProcesses=yes` for about
4 s and kills only processes of a login that ends then; 1a's
connections did not end, and their results came in). Spike 1c on hg-u24
ran during 1a's idle case (same: that connection stayed open). No
spike ran on a machine during a crash test or a matrix run.

### Spike 1a: sshd and a silent peer

`test/spike/sshd-silent.sh`. Each case: a network namespace, a second
sshd on port 2299 run with the machine's own `sshd_config`, an ssh client
in the host namespace across a veth. **A loss is dropped at the receiver
on both ends** (the namespace's nft input hook for the client's packets,
a tc ingress `matchall drop` on the host-side veth for the server's). A
drop in the sender's output hook is no loss: see Kernel quirks -> "A
netfilter drop in the output hook". The first sandbox run used it; its
idle, output, ka and outage numbers were discarded and rerun.

Survey (all targets, read only, before the spike):

| | hg-sandbox | hg-u24 | hg-deb13 |
|---|---|---|---|
| OpenSSH | 10.2p1 | 9.6p1 | 10.0p2 |
| per-connection process | `sshd-session: root [priv]` -> `sshd-session: root@notty` | `sshd: root@notty` under the listener | as sandbox |
| `clientaliveinterval` / countmax | 0 / 3 | 0 / 3 | 120 / 3 (the Verda image) |
| `ssh.socket` | enabled (`sshd-socket-generator`) | enabled (`sshd-socket-generator`) | disabled; `ssh.service` |
| `tcp_keepalive_*`, `tcp_retries2` | 7200/75/9, 15 | same | same |
| `ptrace_scope` | 1 | 1 | 0 |

**Where hg-deb13's `ClientAliveInterval 120` comes from:** the Verda
image. Debian's packaged default (`/usr/share/openssh/sshd_config`)
leaves it commented out (0); the image appends `ClientAliveInterval 120`
at the end of `/etc/ssh/sshd_config` (with `PasswordAuthentication no`)
and ships `sshd_config.d/dc_hardening.conf` (no dpkg owner; algorithms
and `PerSourceMaxStartups` only). `provision.sh` changes nothing in
sshd. Effective values: hg-sandbox 0/3, hg-u24 (6.8 and 5.15, one
userspace) 0/3, hg-deb13 120/3. So **a stock sshd on Ubuntu 24.04,
26.04 and Debian 13 never notices a silent peer by itself**: only the
kernel's keepalive (7200 + 9 x 75 s) or `tcp_retries2` with output
pending ends the connection.

`systemd-ssh-generator` (systemd's own, AF_VSOCK and AF_UNIX) is present
on every target; it is not the one deriving port 22.

A channel over a ControlMaster connection runs under the master's
per-connection process, whose start time is the master's (seen on 10.0
and 10.2): a confirmation rule on the per-connection process's start
refuses it, as D15 needs.

`pidfd_getfd` as an unprivileged user against sshd fails cleanly with
`EPERM` (the same `ptrace_may_access` check that `ptrace_scope` 3
refuses with; 3 cannot be set and lowered without a reboot).

Timing, hg-sandbox (7.0):

| Case | Result |
|---|---|
| idle prompt, sshd closes | 8053 s (the kernel's keepalive: 7200 + 9 x 75 s, plus the idle before the drop and the 60 s sampling) |
| output pending, sshd closes | 954 s (`tcp_retries2` 15; `unacked` 1 and `retransmits` rising the whole time, `probes` 0) |
| (e) 3 unanswered probes, idle prompt | 40 s (42 s in the discarded run) |
| (e) 3 unanswered probes, silent command | 39 s |
| (e) count back to 0 after the peer answers | 9-10 s (the next probe) |
| (e) kernel reset with 30/10/127 | 1326 s (30 + 127 x 10 s + the idle before the drop); rerun with the fixed restore: 1325 s |
| (e) `TCP_KEEPINTVL` 10 -> 600 after 2 probes | one more probe on the old schedule, then none in 90 s: stretching holds the reset off |
| (e) on a healthy connection | probes answered at 30 s idle, nothing else changes |
| outage 60 s / 300 s, output | survived, command untouched; `probes` 0, `lastack` up to 57 s / 296 s, then 0 |
| outage 60 s / 300 s, silent | survived, command untouched; `probes` up to 4 / 28, back to 0 |
| netem 300 ms + 20% loss each way, output, 180 s | survived; `lastack` reached 71 s |

Timing, hg-deb13 (6.12; sshd `ClientAliveInterval 120`, count 3):

| Case | Result |
|---|---|
| idle prompt, sshd closes | 478 s (sshd's ClientAlive: 120 s x 3 unanswered, plus the wait to the next check) |
| output pending, sshd closes | 941 s (`tcp_retries2`, as on hg-sandbox; ClientAlive did not end it first, mechanism not examined) |
| (e) 3 unanswered probes, idle prompt / silent command | 40 s / 39 s |
| (e) count back to 0 | 10-11 s |
| (e) kernel reset with 30/10/127 | not measured: sshd's ClientAlive closed the connection after 477 s |
| (e) stretch | not measured: the connection was already closed by ClientAlive (pidfd_open: ESRCH) |
| outage 60 s / 300 s, output and silent | all survived, commands untouched; silent-300: `probes` up to 6, then retransmissions (ClientAlive's own messages are data, so `unacked` > 0, `backoff` 10, `lastack` 376 s): with ClientAlive on, a silent command is seen by (d), not (e) |

Timing, hg-u24 (6.8, OpenSSH 9.6p1, ClientAlive 0):

| Case | Result |
|---|---|
| idle prompt, sshd closes | 8029 s (the kernel's keepalive, as on hg-sandbox) |
| output pending, sshd closes | 956 s |
| (e) 3 unanswered probes, idle prompt / silent command | 39 s / 39 s |
| (e) count back to 0 | 9-11 s |
| (e) kernel reset with 30/10/127 | 1327 s |
| (e) stretch 10 -> 600 s after 2 probes | 2 -> 3 in 90 s (one more probe on the old schedule), then none |
| outage 60 s / 300 s, output | survived; `probes` 0, `lastack` up to 57 s / 295 s |
| outage 60 s / 300 s, silent | survived; `probes` up to 4 / 27, `lastack` up to 68 s / 306 s |

Timing, hg-u24 (5.15 mainline, the same userspace: OpenSSH 9.6p1,
ClientAlive 0, 22:23-23:14 Helsinki):

| Case | Result |
|---|---|
| idle prompt, sshd closes | not measured: expected as on 6.8 (the same sshd and keepalive settings; the maintainer's call) |
| output pending, sshd closes | 949 s |
| (e) 3 unanswered probes, idle prompt / silent command | 41 s / 41 s |
| (e) count back to 0 | 10-11 s |
| (e) kernel reset with 30/10/127 | 1329 s |
| (e) stretch 10 -> 600 s after 2 probes | 2 -> 3 in 90 s, then none |
| outage 60 s / 300 s, output | survived; `probes` 0, `lastack` up to 57 s / 300 s |
| outage 60 s / 300 s, silent | survived; `probes` up to 4 / 28, `lastack` up to 68 s / 309 s |

What it means for D13:
- (e) does not see a loss while output is pending (keepalive does not
  run with data in flight); (d) does (`unacked` > 0, `lastack` growing).
  The two together cover both cases.
- (d) at 60 s fires on a very lossy healthy link (71 s at 20% loss each
  way). Under the loss-clock rule that only starts a clock, which the
  next ACK cancels; the threshold could be 90-120 s at little cost.
- The old values are read through the same fd first and put back
  exactly (`SO_KEEPALIVE` 1, as sshd sets it for `TCPKeepAlive yes`,
  7200/75/9), read back equal. sshd's own `SO_KEEPALIVE` is on: a
  restore must write the values read, never defaults.

### Spike 1c: the watcher's unit

`test/spike/watcher-unit.sh`, from the driver over fresh logins.

| | hg-sandbox (systemd 259), hg-deb13 (257), hg-u24 6.8 (255): the same |
|---|---|
| `NetworkNamespacePath=` | runs in the namespace (`lo`, the test dummy only) |
| `Restart=on-failure` after `kill -9` | restarted, `NRestarts` 1 |
| `is-active` from another login | active |
| reuse after `stop` | works (LoadState `not-found` after the stop) |
| reuse after a failure | refused ("already loaded") until `reset-failed`; `--collect` unloads it |
| login ends, default logind | unit active, `nohup sleep` of the login alive |
| login ends, `KillUserProcesses=yes` | unit active, `nohup sleep` killed |

**logind never kills root's processes while `KillExcludeUsers` is
empty**: `KillExcludeUsers=` (empty) keeps root excluded, as the default
does. To make `KillUserProcesses=yes` apply to root, the list must be
non-empty without root (`KillExcludeUsers=nobody`). logind stops a
released session's scope at once then; with root excluded the session
stays `closing` with its processes.

**The watcher's unit properties** (phase 3 step 5, hg-deb13, systemd
257, 16:40 Helsinki; the same on hg-u24 (255) and hg-sandbox (259),
2026-12-19 17:48 Helsinki): `systemd-run --collect -p
Restart=on-failure -p RestartSec=1s -p StartLimitIntervalSec=0 -p
OOMScoreAdjust=-900 -p KillMode=mixed -p TimeoutStopSec=30s` is accepted
(`systemctl show` echoes every value; the process has `oom_score_adj`
-900).
- A unit exiting 1 every ~4 s with the limit off: 7 restarts in 30 s,
  still `active`.
- `/bin/false` with the default limit (5 in 10 s): within 5 s
  `start-limit-hit`, and `--collect` unloads it (`LoadState not-found`),
  so the name is free for a new `systemd-run`.
- `/bin/false` with `StartLimitIntervalSec=0` (RestartSec 100 ms): 20
  restarts in 5 s, still being restarted.
So the watcher runs with the limit off and 1 s between restarts. The
backstop starts a new one with `systemd-run` after `reset-failed` of the
name (a failed unit without `--collect` would refuse it, spike 1c).

**An inactive timer is not listed** (systemd 255, 257, 259): a timer that was
never enabled, after `start` and `stop`, appears in neither `systemctl
list-timers` nor `list-timers --all` (nothing references it, so it is
unloaded); `systemctl show` loads it again and says `inactive`. So a
host with nothing armed shows no `hostgraph-try.timer` in `list-timers`.

### Spike 1d: Hostgraph's own fixed paths

`test/spike/own-paths.sh`, hg-sandbox. A session with `--state-dir
/var/tmp/hg-spike/1d` writes beneath `/var/lib/hostgraph/pending/` and
two test directories beside it:
- every path is class `system`: recorded, a changed pre-session file's
  original copied to `undo/`;
- `rollback --dry-run` plans to remove the created pending entry, restore
  the changed file and put back the times of `/var/lib/hostgraph` and
  `pending/` (11 plan lines name `/var/lib/hostgraph`).

With the default state dir the same writes are denied (3 `denied`
events, the guard). So today a session under another state dir can
create, change or remove pending markers, and its rollback would undo
what a concurrent `hostgraph` did there. Proposal (D14): one fixed rule
whatever `--state-dir` is, `/var/lib/hostgraph/**` guarded, never
restored, record-only.

### Spike 1b: a fresh rollback at boot

`test/spike/boot-rollback.sh` on the machine, `boot-drive.sh` from the
driver (`prepare plain|hang`, then `reboot` only after the maintainer's
"go", or `disarm`). The dry run on hg-sandbox (prepare, then disarm and
put back, no reboot): the session's plan has 63 actions (the `.deb`
reinstall of hostgraph-testpkg, the stop of hostgraph-testpkgd, the
account files), 0 conflicts; the put-back leaves `dpkg --audit` empty
and the fingerprint equal to the one before.

Every run is one-shot (the test machines have no console; a power cycle
from the panel must recover): the spike unit removes its arm file,
synced, before the rollback; the late unit acts only in that boot; a
drop-in bounds `hostgraph-recover.service` to 180 s while a run is
prepared.

**Run 1, plain, hg-deb13 (6.12, systemd 257).** Reboot at 19:00:17
Helsinki; the spike unit started at 4.3 s uptime.
- The rollback's own steps (files, the dpkg database as files, the
  unit stop of testpkgd, daemon-reload) were done about 1.3 s after it
  started (its last `final` event at 17:00:25.583 UTC): `app.conf` back,
  both comment files gone, testpkgd removed.
- Then the `.deb` reinstall (a supervised part, `trace --part-of`): the
  postinst's `deb-systemd-invoke` ran `systemctl restart
  hostgraph-testpkg.service` at 6.2 s, and that job waits for
  `sysinit.target`, which waits for the spike unit: **the deadlock the
  spec expected.** At 184.4 s systemd killed the unit (`TimeoutStartSec`
  180); the boot went on: `sysinit.target` 186.3 s, sshd 186.4 s, SSH
  from the driver 195 s after the reboot command. The queued restart
  ran after `basic.target` (hostgraph-testpkg active at 186.3 s).
- **It found a phase 2 bug**: that restart's job pulled in
  `sysinit.target`'s wants again, `hostgraph-recover.service` (skipped
  at 4.3 s, nothing pending) started at 6.3 s, saw the live rollback's
  marker and removed it ("is not unfinished; marker removed"). After
  the kill nothing was pending, the late unit's recover did nothing,
  and the rollback stayed interrupted: hostgraph-testpkg `iF` (half
  configured). See "`recover` removed a live rollback's marker" below.
- The put-back: `dpkg --configure -a` and the purges left `dpkg
  --audit` empty; the leak check differed in two per-boot values
  (`kernel.random.boot_id`, `net.ipv4.tcp_fastopen_key`; now ignored by
  the spike's put-back) and an empty cgroup the killed reinstall's
  supervisor left (`/sys/fs/cgroup/hostgraph/<txid>`; removed by hand,
  Known gaps).
- For the split: files at boot take about a second; anything that runs
  a maintainer script or a `systemctl` job before `sysinit.target`
  deadlocks. Packages and unit actions belong in the late part.

Run 2 (split, today's binary): the session does the packages first,
then `hostgraph checkpoint files`, then the file changes; the early unit
(`TimeoutStartSec=60`) runs `rollback TX --to 1 --no-units` (the files
only), the late unit the full rollback after `multi-user.target`.
This only works because the session's file changes are the log's tail
(a `--to 1` range, then a chain); the product cannot choose the
session's order (Boot split below).

Run 2 result (21:34 Helsinki, binary with the recover fix): SSH back
20 s after the reboot command. Early part: started at 4.27 s uptime,
exit 0 at 4.78 s (5 actions: `app.conf` back, both comment files gone,
two directories' times); `ufw.service` and `systemd-sysctl` became
active at 4.79-4.83 s, after it, with the restored files. The late
unit (8.37 s) ran the full rollback: exit 4, 53 done, 4 already done,
1 skipped: `remove /var/lib/hostgraph-testpkgd` ("directory holds
main.2, which the session's record does not name (kept)"). **That is
the split's own effect**: the early part did no unit work, so the boot
started `hostgraph-testpkgd.service` from the session's link (active at
7.34 s, its start job queued at PID 1's startup) and the daemon wrote
`main.2` before the late part began. The reinstall of testpkg (big.bin
over `--max-copy-size`) ran in the late part, supervised, without
trouble; `dpkg-query -W` as before the session. The put-back's leak
check was clean, but only because it purges the test packages and
removes their directories: the product would have left
`/var/lib/hostgraph-testpkgd` with `main.2`.

**Split experiment on hg-sandbox (no reboot).** An interleaved session
(testpkg 1.0 installed before it): `sed -i` of testpkg's conffile, then
`dpkg -i --force-confnew` of testpkg 2.0 (the conffile replaced again,
a `.dpkg-old` link), `dpkg -i` of testpkgd, a file written into
`/usr/libexec/hostgraph-testpkgd` (a directory that package created),
`sed -i` of a plain file. The plan (53 actions) is grouped 3, 0, 3, 2,
1 by session step: reverse replay interleaves the package files and the
dpkg database with the session's own files, and every action is a file
action (packages roll back as files, D5). The conffile is one `replace`
(the original from the first touch) plus an `unlink` of the
`.dpkg-old` link; the session's file in the package's directory is
removed before the directory. Then the rollback was killed at
`after-end-times` (the whole file plan done, one WAL: what an early part
would leave, except that today's binary also ran its unit stops before
the files, so testpkgd was stopped through `systemctl`), a "boot service" appended a line to the conffile and to
the plain file, and the rollback was resumed: dry run 51 already done,
2 conflicts, both "replaced by another file after the session"; the
resume stopped with exit 3. The wording is wrong for this case (the
file changed after the rollback put it back, not after the session),
and an unattended run would force it if it were an access file
(overwriting what the boot did). The machine was put back by hand
(packages purged; the account files' backups `/etc/*-`, rewritten by
`userdel`, copied back from an undo store by their hashes; marker
removed); fingerprint as before.

Run 3 (hang, with the D14 probes; 22:25 Helsinki): the early unit
(`TimeoutStartSec=90`) ran the probes, then the rollback, stopped with
SIGSTOP once its marker existed (5.00 s uptime). systemd's timeout at
94.48 s: SIGTERM reached the unit's shell (its trap recorded "SIGTERM
at 94.48" and synced: a timed-out early part can mark its attempt),
the rollback died (exit 143), the unit failed with result `timeout`,
and the boot went on: `ufw` and `systemd-sysctl` active at 94.5 s, ssh
at 97.2 s, SSH from the driver 104 s after the reboot command. The
late unit (97.36 s) resumed the rollback with `recover`: exit 0, 55
done, 4 already done, `dpkg-query -W` as before the session. Window
between the parts: 2.6 s to `basic.target` (the probe after it started
at 97.12 s), 2.9 s to the late unit; every job of the boot was queued
behind the hang.

The probes (the product's order: files, enablement calls with
`--no-reload`, one `daemon-reload`, then `--no-block` jobs; at 4.46-4.84
s, before `sysinit.target`):
- **A drop-in put back early is not in effect until a reload:**
  `NeedDaemonReload=yes` and the loaded `ExecStart` the session's
  (`sleep 999999`) after the file was removed; after the
  `daemon-reload`, `no` and the restored one; the unit ran `sleep
  infinity`. Observed.
- **A link removed early cancels no queued job, even after a
  `daemon-reload`:** hg1b-link's start job (queued at PID 1's startup)
  stayed, and the unit started at 97.13 s though disabled. Observed: the
  product must `stop --no-block` every unit whose links go back.
- **A unit whose binary the early part removed fails:** 203/EXEC
  ("Unable to locate executable"), left failed. Observed.
- **`disable --no-reload` + `stop --no-block` cancels the queued start
  job:** hg1b-cancel's job gone after the call; never activated
  (`InactiveExitTimestampMonotonic=0`). Observed.
- **A masked ssh unit unmasked and enabled early, started with
  `--no-block`, comes up in this boot:** its job was queued at 4.81 s,
  sshd listening on 127.0.0.1:2298 at 97.2 s (when the boot reached it),
  banner answered. Observed.
- **Call times at boot:** enablement calls 7-17 ms, `daemon-reload` 200
  ms, `--no-block` jobs 15 ms (on the running system: 16-22 ms and
  282 ms on hg-sandbox).
- **The late part after `basic.target`:** the probe unit (Type=oneshot,
  default dependencies, wanted by `multi-user.target`) started at
  97.12 s with the system "starting"; its waiting `systemctl restart`
  of the ssh probe took 35 ms and `systemctl start` of another unit 23
  ms: no deadlock.

The put-back's leak check failed on values the boot sets, not the run:
`kernel.threads-max` 127792 -> 127791 and the nine
`user.max_*_namespaces` 63896 -> 63895. The kernel derives them from
the memory available at boot, which varies by about 100 KB between
boots on hg-deb13 (`Memory: 16352136K..16352272K/16776664K available`
over the last four boots); runs 1 and 2 happened to get the same
value. Everything else was put back (packages, units, probes, files;
pending empty, `dpkg --audit` empty); the run's files are in
`/var/tmp/hg-spike/1b-runs/20261218T202750Z`. Proposed: add these keys
to the spike's per-boot ignore list. Stopped here before the next boot,
as agreed for a surprise.

Run 4 (split, probes; hg-sandbox, systemd 259, 22:39 Helsinki): SSH
back 21 s after the reboot command. Early unit 7.64-9.23 s uptime: the
`--to 1 --no-units` rollback exit 0 at 8.62 s (5 actions, 1.0 s), the
probes' calls 8.73-9.16 s. `ufw` and `systemd-sysctl` active at 9.28-9.30
s, `ssh.socket` at 10.94 s, `ssh.service` at 11.25 s. Late rollback
13.61-16.73 s: exit 4 for the same reason as run 2 (testpkgd, started by
the boot from the session's link at 11.16 s, wrote `main.2` before it).
Probes as on hg-deb13: drop-in not in effect until the reload
(`NeedDaemonReload=yes`, the session's `ExecStart`), then the restored
one; the removed link's queued job kept, hg1b-link started though
disabled; hg1b-nobin 203/EXEC; hg1b-cancel's job cancelled, never
active; hg1b-ssh2 unmasked, enabled, started `--no-block`, listening at
11.29 s, banner answered. Calls: enablement 22-31 ms, `daemon-reload`
277 ms, `--no-block` 12-24 ms. After `basic.target` (11.06 s, system
"starting"): waiting `restart` of the ssh probe 69 ms, `start` of
another unit 68 ms. Window: early end 9.23 s to the probe after
`basic.target` 11.06 s (1.8 s), to the late unit 12.00 s (2.8 s).

Leak check: two kinds of keys differed, both explained, neither left by
the run: `kernel.threads-max`-style limits (not this time) and **every
`nf_conntrack` key** (`net.netfilter.nf_conntrack_*`,
`nf_flowtable_*`, `net.nf_conntrack_max`) present before and absent
after: hg-sandbox had been up since Dec 15, earlier e2e scenarios
(`rb-net-ufw`) and step 1's lockout run enabled ufw, whose rules load
`nf_conntrack`, and the reboot dropped the module (ufw is inactive on
the test machines, nothing loads it at boot). Added to the spike's
per-boot ignore list (the maintainer's rule: kernel values that differ
between boots are not a surprise); with it the fingerprint is clean.
Run files: `/var/tmp/hg-spike/1b-runs/20261218T204053Z` on hg-sandbox.

Run 5 (split, probes; hg-u24 6.8, systemd 255, 23:15 Helsinki): SSH
back 21 s after the reboot command. Early unit 5.62-7.04 s: the rollback
exit 0 at 6.59 s (1.0 s), the calls 6.67-6.99 s. `ufw` and
`systemd-sysctl` active at 7.08-7.10 s, `ssh.socket` at 9.79 s
(`ssh.service` starts on the first connection). Late rollback
11.34-14.07 s: exit 4, as runs 2 and 4 (this time the daemon's
`ExecStartPre` wrote `pre.2`). Probes as on hg-deb13 and hg-sandbox.
Calls: enablement 13-24 ms, `daemon-reload` 229 ms, `--no-block` 9-31
ms; after `basic.target` (9.88 s): waiting `restart` 104 ms, `start` 67
ms. Window: 2.8 s to `basic.target`, 3.5 s to the late unit. Leak check:
`net.ipv4.tcp_mem` and `udp_mem` differed (sized at boot from free
memory, like `threads-max`), added to the per-boot list; clean with it.
Run files: `/var/tmp/hg-spike/1b-runs/20261218T211554Z` on hg-u24.

Across runs 3-5 (systemd 255, 257, 259): early calls 7-31 ms,
`daemon-reload` 200-277 ms, `--no-block` 9-31 ms; waiting calls after
`basic.target` 23-104 ms; window 1.8-2.8 s to `basic.target`, 2.8-3.5 s
to the late unit after `multi-user.target`.

**cloud-init does not rewrite the network configuration at boot on the
test machines:** `/etc/netplan/50-cloud-init.yaml` is dated Dec 8 (the
first boot) on hg-deb13 and hg-u24 after dozens of reboots today
(`cloud-init status`: done). For D17's candidate list: no evidence that
the boot itself changes an access file; it stays possible on other
clouds (`manual_cache_clean`, a changed datasource).

### `recover` removed a live rollback's marker (phase 2 bug, fixed)

Found by spike 1b's first boot on hg-deb13. **v0.1.0-alpha.1 has this
bug.** `hostgraph recover` decided without the state dir's rollback lock
(`<state dir>/rollback.lock`, taken only by `execute`). For a rollback
whose `meta.json` says `running` with a live hostgraph pid (`.alive`),
`newestUnfinished` found nothing unfinished, `runOne` returned "nothing
pending", and recover removed the marker. If that rollback was then
interrupted, nothing resumed it: no marker, `list` shows "rollback
interrupted", only a rerun of `hostgraph rollback TX` by hand finishes
it.

Three ways in:
- **recover while a rollback runs.** In spike 1b the spike's own
  rollback ran at boot (not through recover); the `.deb` reinstall's
  postinst ran `systemctl restart`, whose job pulled in `sysinit.target`
  and its wants again, so `hostgraph-recover.service`, skipped at 4.3 s
  (nothing pending), started at 6.3 s with the live rollback's marker
  there, and removed it. On a running system: `hostgraph recover` run by
  hand or by a script during a rollback (scenario `rb-recover-live`
  fails on the old code exactly so), or `systemctl start
  hostgraph-recover.service` / `sysinit.target`.
- **Not through ordinary systemctl use on a running system.** A
  dummy unit wired as `hostgraph-recover.service` (`DefaultDependencies=no`,
  before `sysinit.target`, `WantedBy=sysinit.target`, skipped once by its
  condition, then the condition made true), on hg-u24 (systemd 255),
  hg-deb13 (257), hg-sandbox (259), the same everywhere:

  | operation | the early unit ran again |
  |---|---|
  | `systemctl start` / `restart` of a service with default dependencies | no |
  | `systemd-run --wait` (transient service) | no |
  | `systemctl daemon-reload` | no |
  | `systemctl restart systemd-journald` | no |
  | `systemctl start basic.target` / `multi-user.target` | no |
  | `systemctl start sysinit.target` | **yes** |

  Before `sysinit.target` is reached (boot), any start job of a unit with
  default dependencies pulls it in again. The lockout run's
  `ufw.service` restart (18:31:35 Helsinki) is no evidence either way:
  ufw has `DefaultDependencies=no`; the journal shows no recover then.
  The two recover starts on a running hg-sandbox in the journal are
  `rb-resume`'s own `systemctl start`.
- **A reused pid.** `.alive` means "a process with the recorded pid whose
  `/proc/PID/exe` is a hostgraph binary". A resumed rollback records the
  resuming process's pid; if a boot-time resume is interrupted (a second
  power loss), the next boot's recover can get the same pid and take
  the rollback for alive. Boot pids repeat: on hg-deb13, 87 boots with a
  resume today, recover's pid was 566 in 10 of them, 564 in 9, 563 in 8.
  Over 97 boots with a recover pid in the journal (spread 542-773,
  most within 545-578), two boots get the same pid with a probability
  of about 6% (the sum of the squared frequencies). In alpha.1 that is
  the only route at boot (by reading, not tested): the unit that
  resumes is recover itself, and a second start of an active unit
  starts nothing.

**Fix:** recover takes the state dir's rollback lock (non-blocking)
before it decides anything about a marker. Lock busy: the marker stays,
recover says so ("rollback X of Y is running (pid N); marker kept", or
"another rollback is running in DIR"), exit 0. Lock held: it is passed
to the resumed rollback (`Opts.lock_fd`), and no rollback of that state
dir can be alive, so a recorded `running` is a crash (reused pid). The
parts hints (`pending-parts/`) are removed only under the lock too.
Scenario `rb-recover-live`: a rollback stopped at a failpoint (alive,
lock and marker held), `recover` and `recover --boot` keep the marker
and exit 0; after the kill, recover resumes it; a killed rollback whose
`meta.json` names a live hostgraph process (another session's
supervisor) is resumed.

Verified on the fix: `test/remote.sh all` green, hg-sandbox 86 pass,
hg-deb13 84 pass 2 skip, hg-u24 6.8 84 pass 2 skip, hg-u24 5.15 83 pass
3 skip, every leak check clean; the full crash test on hg-deb13: 36
iterations, all recovered and identical.

**Why the phase 2 tests missed it:** every crash test crashes the machine
during a rollback and lets the boot unit resume it, and `rb-resume`
kills the rollback before it runs recover. No test ran recover while a
rollback was alive, and in phase 2 nothing else starts at boot that could
start the unit again: `recover --boot` runs no maintainer scripts (a
`.deb` reinstall is reported instead) and starts units with
`--no-block`. The crash tests never crash a boot-time resume, so the
reused pid never came up.

**The unit (proposal, no code):** keep `hostgraph-recover.service`
startable again after the boot. With the lock, a second start is
harmless: it resumes what is interrupted and leaves what is alive, and
`systemctl start hostgraph-recover.service` stays a way to resume by
hand. `RemainAfterExit=yes` would not stop it anyway: a unit skipped
by its condition stays inactive and is pulled in again. For step 5's
boot rollback this means: the early part (in the unit) holds the lock
while it runs and calls nothing that starts a job (no `systemctl`, no
maintainer scripts), so it cannot start itself again; the late part takes
the lock as any rollback does, and a recover started meanwhile (by
hand, or `sysinit.target` started again) leaves it alone.

### Boot split (proposal for the step 1 report, D14)

**Superseded in part:** the maintainer chose option (b) (calls to
systemd that never wait for a job, after the file plan), and the
decided design is in `docs/phases/phase-3.md` -> step 5, Reboot while
armed, with the report's proposals and the size estimate (Report
(step 1)). This section keeps the reasoning and the experiments; where
it says "calls nothing in systemd" or recommends (a), step 5 wins.

What step 5's boot rollback of an armed transaction does early (in
`hostgraph-recover.service`, before `sysinit.target`) and what it leaves
to the late part (a unit after `multi-user.target`). From spike 1b runs
1 and 2 and the split experiment above. No code.

**The early part calls nothing in systemd and runs no other program.**
No `systemctl` at all: not a job (run 1's deadlock: a `systemctl
restart` in a postinst waits for `sysinit.target`, which waits for the
unit), and not a query either (`systemctl list-units`, which today's
binary runs for the unit plan even with `--no-units`), no `dpkg`, no
maintainer script, no `rollback.sh`. It reads files and changes files.

**The partition is by action kind, not by session step.** Reverse
replay interleaves the package files and the dpkg database with the
session's own files (the experiment's plan is grouped 3, 0, 3, 2, 1),
but a package already rolls back as files (D5): no maintainer script
runs. So the early part runs **the whole file plan, in the plan's own
order** (structure, content and metadata, directory times, flags),
under the rollback's WAL, with D17's unattended policy (pure: access
objects and account files forced, a database conflict skips the package
steps except access files). Nothing inside the file plan moves. What
the late part does is everything that is not a file step: unit actions,
the `.deb` reinstall of files not saved, the dpkg checks, the reports.
Network and kernel parameters are not written after a reboot anyway
(phase 2: the restored files apply at boot; run 2: `ufw` and
`systemd-sysctl` started right after the early part, from the restored
files). Run 2's `--to 1` emulation is not evidence for this: it worked
only because the session's file changes were the log's tail.

The three cases asked about, with the experiment's plan:
- *A file the session changed, then a later package step changed again*
  (`sed -i` of a conffile, then an upgrade with `--force-confnew`): one
  `replace` of the conffile with the original saved at the first touch,
  plus an `unlink` of dpkg's `.dpkg-old` link. Both are file steps of
  the early part. Between the parts the package is back at the old
  version (database and files), except files that were not saved (over
  `--max-copy-size`, run 2's `big.bin`), which stay new until the late
  part's reinstall: a service started in between sees a package whose
  database says 1.0 with a 2.0 file. Phase 2's `recover --boot` has the
  same window (it reinstalls nothing at boot). The report says so.
- *An access file that belongs to a package* (`/etc/ufw/user.rules`,
  `ssh.service` and its drop-ins): one step in its package's group; the
  early part does it with the rest of the package. Under a database
  conflict, the package's steps are skipped and the access file is
  forced (precedence: access before package), in the early part, by the
  same pure policy. Nothing of it is left for the late part, except
  for units:
  - **unit files and drop-ins are on disk early but (expected, not
    observed) not in effect in this boot**: PID 1 loaded the units and
    queued the boot's start jobs at its startup, before the early part
    ran; what it put back takes effect at the late part's
    `daemon-reload` and restart;
  - **enablement links made through PID 1** (`systemctl enable`,
    `disable`, `mask`) are not file steps at all: seccomp does not see
    them, they go back from the snapshots, by `systemctl`, so only in
    the late part. Only deb-systemd-helper's links are file steps (and
    a link removed early cancels no job already queued: expected, not
    observed). The lockout case: a session that disabled or masked
    `ssh.service` or `ssh.socket` gets SSH back when the late part
    enables (unmasks) and starts it, after `multi-user.target`.
  Files a service reads when it starts (`sshd_config`,
  `/etc/nftables.conf`, `user.rules`) are in effect at once: those
  services start after the early part (run 2: ufw and systemd-sysctl).
  To check at the hang run's boot, under its go: a dummy unit with a
  drop-in the early part removes (`NeedDaemonReload`, the running
  ExecStart), a link it removes (the queued job), a unit whose binary
  it removes (the failure).
- *A directory a package created that holds a session file* (a file
  written into `/usr/libexec/hostgraph-testpkgd`): the session's file is
  removed before the directory, both early. What a service writes there
  between the parts is run 2's case: the directory is kept and reported
  (exit 4). With the whole file plan early, testpkgd's binary and unit
  file are gone before its queued start job runs: the start fails
  (expected 203/EXEC, not observed; a unit with `StateDirectory=` would get its directory made
  again by systemd first), and the unit is left failed.

**Which file steps are safe early, out of order:** all of them, in their
own order; "out of order" applies only against the unit actions that
today run before the files (stops, disables). After a reboot the
stops are moot (nothing the session started runs yet), except units
with `DefaultDependencies=no` already running before the boot unit
(they keep the old files open until restarted: reported, restarted by
the late part). Steps on a filesystem not mounted yet (a mount point
missing from the map) are refused early, as today, and done late.

**The cost of "no call to systemd" (for the maintainer).** Phase 2's
`recover --boot` does three things through systemd at boot that the
early part no longer can, and none of them waits for a job:
`systemctl list-units` (the unit plan), `daemon-reload`, and `stop
--no-block` / `start --no-block` (which cancel the boot's queued start
jobs of units whose enablement goes back; phase 2 ran them at boot
in `test/crash/reboot-units.sh`). Without them, every unit
the session enabled starts in this boot (run 2's testpkgd), with the
unit file PID 1 loaded at startup; an access unit the session enabled
(`nftables.service`) starts with the restored ruleset file. And
systemd 255 refuses `disable` once a unit file is gone, so the late
part cannot disable a unit whose file the early part removed. Two
options:
- (a) no call at all (as asked): the late part handles the units the
  boot started in between (below). Access by unit-level settings
  (`ssh.socket`'s `ListenStream`, an `ssh.service` drop-in) comes back
  only with the late part.
- (b) the early part may make calls that never wait for a job:
  `daemon-reload` when it put back a unit file, a drop-in or a link,
  and `stop --no-block` / `start --no-block` for units whose enablement
  goes back. Phase 2 has run these at boot; `list-units` stays out (the
  live state would have to come from files: the links, and probably
  `/run/systemd`, not checked).
I recommend (a) for step 5, and (b) only if the drop-in check above
shows that an access unit's settings matter before the late part.

**One rollback transaction, two parts.** The early part is the first
run of the rollback (its WAL, its marker); it ends with a durable
`files done` mark and leaves the marker. The late part is a resume of
the same transaction: every file step is evaluated again, and a step
the WAL shows done counts as done (the experiment: 51 of 53 "already
done"). Two separate rollbacks (run 2's way) would make the late part
see the early part's work as changes outside the session: directory
times kept as "changed after the session" (run 2's late output), copies
not recognised by the log.

**What the late part does with what the early part did:**
- a step the early part finished and that still holds: done, nothing
  twice;
- a step the early part finished and whose path changed since (a
  service wrote it at boot): today a conflict, "replaced by another
  file after the session" (the experiment). Proposed: a new verdict,
  "changed after the rollback put it back", left as it is and
  reported. Whether an access object is then forced again (D17 forces
  access objects; here the change is the boot's, e.g. cloud-init
  regenerating the network configuration) is a question for the
  maintainer; I would not force it;
- a step the early part skipped (a conflict, a filesystem not mounted):
  evaluated again; the same conflict is reported once, not twice;
- units, after a `daemon-reload`: the enablement goes back, and units
  follow it: disabled ones stopped, enabled or unmasked ones started
  (exists: "the unit follows the enablement put back"); a unit whose file the early part removed has its links removed
  by the late part from the snapshot's link list when `disable` fails
  (systemd 255), and its failed state from this boot reset; active
  services whose unit file, drop-in or a file they read the early part
  put back, and that started before the early part ended, are
  restarted (the restart rule already takes steps an earlier run did,
  `acted`);
- then the reinstall of files not saved, the dpkg checks, the reports.

**A recovery that hung is not retried early.** Before its first action
the early part writes a durable `attempt` mark (the boot id) in the
rollback's transaction directory. At the next boot, an attempt from
another boot without `files done` means the early part hung or was
killed there: the early part is skipped, reported (journal, `list`),
and the late part resumes the rollback after `multi-user.target`. A
power cycle from the panel therefore always gets past a hang.

**The early part's start timeout: 90 s.** Measured: the binary's
batched rollback of the crash workload's 3373 steps takes 2.6-3.3 s
(Rollback timing); run 2's early part 0.5 s; run 1's file part 1.3 s.
90 s covers a plan about 30 times the crash workload's (a large
`apt-get dist-upgrade`) and is a tolerable boot delay without a console.
`rollback.sh --pending` (no binary) needs 140-228 s for the same 3373
steps, and it calls `systemctl` and `dpkg`: it cannot be the early
part. Proposed: without the binary the early part does nothing and the
late part runs the script. That changes invariant 5's boot behaviour
("the same unit runs `rollback.sh --pending`") and the crash test's
no-binary path (question for the maintainer; step 5 also gives the
unit its own binary, so this path gets rarer). A kill at the timeout leaves
the marker and the attempt mark: the boot goes on, the late part
resumes.

**Departure from the earlier framing** ("files early, packages and unit
actions late"): the dpkg database and the package files go early too.
Splitting them out would cut reverse replay (case 1's conffile belongs
to the session's step and the package's) and would leave the database
and the files of a package at different versions between the parts; as
files they are as safe early as any other file. Only what runs a
program (the reinstall, the dpkg checks) stays late.

**Resumed rollbacks.** Proposed: the same rule for every rollback the
boot unit runs, phase 2's resumes included: `recover --boot` today
calls `systemctl` (`list-units`, `daemon-reload`, `--no-block` jobs);
it would do the file plan only, and the late part the rest. One code
path, one timeout (the spec already applies the timeout to every
rollback the unit runs). Question for the maintainer.

**Same content rewritten after the early part (measured on hg-sandbox,
no reboot, 22:21:26-22:21:29 Helsinki):** a session `sed -i` of five files, its
rollback killed at `after-end-times`, then each file rewritten; the
resume's dry run: a new file with the same content and the same mode,
owner and times (`cp -p`, `mv`): already done; the same content with new
times, as a new file (`cp`, `mv`) or in place (same inode): CONFLICT
"replaced by another file after the session"; the same content with
another mode: CONFLICT (right). The done-check compares content and
metadata, times included; identity is not required.

**`systemctl` call times on the running targets** (for the per-call
limit): `daemon-reload` 0.27-0.31 s (hg-sandbox, systemd 259, 456
units), 0.22-0.24 s (hg-deb13, 257, 294 units), 0.22-0.25 s (hg-u24,
255, 435 units); `systemctl show` 15-17 ms. At boot: spike 1b runs 3-5.

**Model change and size.** No change to the plan or the conditional
step model: the file plan is partitioned from the rest by action kind,
which the code already separates (`execute`: `stopPhase`, file run,
reinstall, `afterPhase`). New:
1. an early mode of `execute`: the file plan only, no unit `prepare`
   (no `list-units`), the D17 policy, the `attempt` and `files done`
   marks (`docs/events.md`: two fields of the rollback's `meta.json`);
2. the late resume: the "changed after the rollback put it back"
   verdict for steps the WAL shows done;
3. the units of another boot: link removal when `disable` fails,
   `reset-failed` of units whose file went, restarts of services
   started before the early part ended;
4. the boot unit: skip on a stale attempt, `TimeoutStartSec=90`, the
   late unit.
5. without the binary: `rollback.sh --pending` in the late part, the
   crash test's no-binary path changed with it;
6. option (b), if chosen: the early calls and the live unit state
   from files.
About 600-900 lines with unit tests, three e2e scenarios (early then
late on a running system by a failpoint after the file plan; a path
changed between the parts; a unit whose file goes), the crash test with
failpoints in each part and its no-binary path, and a spike 1b run with
the product. Three to four days, inside step 5.

### The dummy-unit boot check (phase 3 step 5)

`test/spike/late-unit.sh drive hg-sandbox`, one reboot, systemd 259
(kernel 7.0), 2026-12-19 01:20 EET; log in `test/spike/logs/` (not in
git), the machine's copy in `/var/tmp/hg-spike/late-runs/`. Dummy units
only (`hg5-*`), removed after.

- **A. Nothing waits for the late unit** (`DefaultDependencies=no`,
  `After=basic.target`, `Before=`/`Conflicts=shutdown.target`, wanted
  by `multi-user.target`): started at 9.68 s, `multi-user.target`
  reached at 10.44 s while it slept 10 s; no `After=` on the target, not
  in its critical chain. SSH back as usual.
- **B. A waiting `systemctl start` of a unit ordered after
  `multi-user.target`**, from the late unit: 0.05 s, rc 0; an ordinary
  unit 0.04 s. No deadlock.
- **C. A unit's file and its `multi-user.target.wants` link removed as
  files by an early unit** (after `local-fs.target`, before
  `sysinit.target`), then `daemon-reload` (0.31 s, rc 0): after the boot
  the unit is `not-found`, inactive, not failed, no job. The boot had
  queued its start job from the link; the reload fails that job
  (journal: "Failed to start hg5-gone.service.", `JOB_RESULT=failed`,
  `JOB_TYPE=start`, no "Starting" line: nothing ran). The `stop
  --no-block` after the reload exits 5 ("Unit hg5-gone.service not
  loaded."): the early part counts "not loaded" as nothing to stop, and
  the report explains the journal's "Failed to start" line.
- The early unit ran at 7.14-7.50 s; `list-jobs` then showed the boot's
  start jobs waiting (ssh.service, multi-user.target, ...), as expected
  before `sysinit.target`.
- **Second run, hg-u24, systemd 255 (kernel 6.8), 2026-12-19 02:53 EET**,
  with the early part's decided order for `hg5-gone` (file and link
  removed, `stop --no-block` while PID 1 still has the unit loaded: rc 0,
  with systemd's "changed on disk" warning; then `daemon-reload`, 0.27 s)
  and the first run's order for `hg5-gone2` (removed, reload, then
  `stop --no-block`: rc 5, not loaded). A, B and C hold (collect exit 0;
  SSH back after 21 s). `hg5-gone`: no journal line at all, the stop
  cancelled the queued start job. `hg5-gone2`: "Failed to start", as on
  systemd 259. Both not-found, inactive, not failed, no job. Unexplained
  and immaterial: `list-jobs | grep hg5` before the removal showed only
  hg5-early, though hg5-gone2's failed job proves one was queued.

### A raw D-Bus call on /run/systemd/private in the same write as BEGIN (systemd 259)

hg-sandbox, 2026-12-21, systemd 259.9-0ubuntu0.1, as root, no session
involved. A client that connects to `/run/systemd/private`, authenticates
(`\0AUTH EXTERNAL 30`, `OK ...`) and then sends `BEGIN\r\n` and a
`StartUnit` method call in one `sendto` gets no reply, and PID 1 does
nothing (no job, no journal line), for as long as the connection stays
open and quiet. Closing the connection makes PID 1 act on it. With
`BEGIN\r\n` sent alone and the call 0.2 s later, the reply (a job path)
comes within ms, inside a session as outside it. So the call that arrives
in the same read as BEGIN is seen only at the socket's next event.
try-crash leg 3's `dbus.py` (a leftover that starts a unit after the
supervisor died: only unfiltered calls) sends them apart; until then the
leg failed with "the leftover did not start the unit" on every run.

### unmask --no-reload, then start (systemd 259, no reboot)

hg-sandbox, 2026-12-19, a dummy unit in `/usr/local/lib/systemd/system`,
enabled, masked, reloaded (`LoadState=masked`). `systemctl unmask
--no-reload U` (rc 0, link removed) leaves PID 1's `LoadState=masked`;
`systemctl start --no-block U` then fails, rc 1, "Unit U is masked". With
`unmask` (its own reload) the start works. So the early part cannot
make its enablement calls after its one `daemon-reload` and then start:
a masked unit would not come back. The early part's order becomes: the
file plan (links included), `stop --no-block` (units still loaded),
the enablement calls with `--no-reload` (links as files where the unit
file is gone), one `daemon-reload`, `start --no-block`.

### The boot split across real reboots (phase 3 step 5, `test/boot/split.sh`)

hg-sandbox (Ubuntu 26.04, kernel 7.0, systemd 259), 2026-12-19, each
case one sysrq reboot during an unattended rollback armed in a test
state dir; the host's own sshd, its units and its network were never
the subject. A test sshd (`hgt-ssh.socket` on 127.0.0.1:2222,
`hgt-ssh.service`, its config in `/etc/hostgraph-test/split/`) stands
for the host's through the hidden `--test-ssh-units` /
`--test-sshd-config`.

- `ssh`: a session moved the test socket to 2223 with a drop-in; the
  rollback (`--unattended check-failed`) crashed at `before-units`.
  Early part: 3 file steps, one reload, done 7.06 s after boot
  (monotonic); late part: the units, finished, `resumes` 2. The socket
  was back on 2222 when checked; both units `Result=success`, no
  "Failed to start" in the boot's journal. Startup: 1.1 s kernel + 2.6 s
  initrd + 8.3 s userspace.
- `fw`: a session unit `hgt-fw.service` (enabled `--now`) loads the nft
  table `inet hgtfw`; the rollback crashed before its units. The early
  part removed the unit's `multi-user.target.wants` link as a file (an
  `unlink` event of no plan step), `stop --no-block` and `disable
  --no-reload` of the unit, then one reload; it ended 7.42 s after
  boot. The late part finished it (2 paths verified); the unit did not
  start at that boot and nothing failed.
- `reload` (no reboot): an open connection to the test sshd, a Banner
  added by the session and an outside change; `--unattended
  check-failed` forces the config back and reloads `hgt-ssh.service`
  (no socket restart): the connection survives, `MainPID` is unchanged,
  new connections have no banner.
- Found on the way, in the test only: the test sshd needs `UsePAM yes`
  (root has a locked password on the cloud images, and with `UsePAM no`
  sshd refuses a locked account even with a key: "User root not allowed
  because account is locked"). `systemctl restart` of a socket whose
  service is running is refused ("Socket service ... already active,
  refusing") unless the service is bound to it; the test socket has
  `RequiredBy=` its service, as Ubuntu's `ssh.socket` has. ssh prints a
  Banner at `LogLevel=INFO`, not at `ERROR`.

The runs below predate the boot split's redesign (R1-R5, R2') and
describe the design they ran on; they are history, not results for the
current code. The boot paths that had not run at a real boot, hg-sandbox, 2026-12-19
(Europe/Helsinki), real binary, the test units in
`/usr/local/lib/systemd/system` (so `mask` can use `/etc`). SSH back
within 20-110 s each time.

- `ssh` (17:00, the control after the move to that directory): early
  part done at 7.17 s, files_done written, late part finished; PASS.
- `hang-slow` (17:00, `--test-early-slow 80000`): the early part's own
  75 s deadline: "time ran out at step 1 of 3", the daemon-reload "not
  done: the early part's 30 s for calls to systemd ran out", outcome
  `timeout`, no `files_done`; the boot went on (userspace 1 min 22 s);
  the late part did the 3 steps, its first unit call "restarted
  hgt-ssh.socket" (access first); PASS.
- `hang-kill` (17:02, `--test-early-hang 1`): the unit's 90 s start
  timeout: the SIGTERM handler's line, outcome `timeout`, early unit
  `Result=timeout`; userspace 1 min 37 s; the late part as above; PASS.
- `hang-held` (17:04, the same, the late unit held by a drop-in
  condition), then `next` (17:06): first boot outcome `timeout`,
  `starts=1`, the marker kept; at the second boot "early part skipped
  (the early part timed out at an earlier boot (a hang repeats))", boot
  in 7.8 s userspace, the late part: 2 done, 1 already done, the
  socket restarted first; PASS.
- `recheck-session` (17:13): a session unit (`DefaultDependencies=no`,
  `WantedBy=sysinit.target`, enabled by the session) appends a Banner
  to the test sshd's config once the config is back. It ignores SIGTERM
  and exits after the rewrite: the early part's `stop --no-block` is
  queued, not waited for. Rewrite at 13.00 s, early part ended at
  13.20 s; the late part "[forced: changed after the rollback put it
  back ...]", the config as before the session, the rewritten version in
  the rollback's `undo/`, exit 0; PASS. The first two runs failed: the
  unit as first written was stopped before it wrote (the test), and then
  the late part did not force (a bug, fixed): the early part had
  stopped and disabled the unit, it had exited, and after the
  daemon-reload nothing referenced it, so systemd unloaded it; loaded
  again in the late part it had `InactiveExitTimestampMonotonic=0`, as
  if it never ran in this boot. The early part now records those units
  in `files_done` (`units_ran`) before its unit calls.
- `recheck-other` (17:14; PASS on a second `check` of the same boot,
  a fresh run owed): the same unit enabled before the session:
  not the session's, so not stopped; rewrite at 13.14 s, late part
  started at 14.92 s: "[SKIPPED: changed after the rollback put it
  back ...]", the rewrite kept, exit 4 (late unit `Result=exit-code`);
  PASS (the check's expectations of the first run were wrong: exit 4,
  and the timing compared with the early part's end).
- `mask` (17:15): a session `mask --now hgt-ssh.socket`; the early part
  unmasked it, reloaded, started it (another boot: units follow the
  enablement); enabled and listening after the boot; PASS.

`test/crash/reboot-units.sh` (17:17-17:30): bin late, bin early and
nobin late PASS. **nobin early FAIL**: `vm.vfs_cache_pressure` 137 (the
session's) after the boot, want 100. Without the binary the early unit
only says "no hostgraph binary: hostgraph-recover-late.service runs
rollback.sh"; `systemd-sysctl` started at 7.72 s and applied the
session's `/etc/sysctl.d/99-hgt-rbr.conf`; `rollback.sh --pending` in
the late unit removed it at ~13 s and, after a reboot, writes no value.
Its line "the restored files apply at boot (systemd-sysctl runs after
the recovery)" is false there. It passed before the boot split, when the
one boot unit ran `rollback.sh --pending` before `systemd-sysctl`.
`nobin late` passes only because its crash comes after the file is
removed. Inferred, not run: the binary has the same gap when its early
part is cut short or skipped before a file `systemd-sysctl` reads.
Waiting for the maintainer.

`split.sh netplan` (17:56, current code): a session added
`/etc/netplan/99-hgt-dummy.yaml` (a dummy interface `hgtdummy0`,
10.254.254.1/32; validated with `netplan generate --root-dir` first);
the rollback crashed before its units. PID 1's generators finished at
4.99 s and read the session's file (`/run/systemd/network/10-netplan-hgtdummy0.*`);
the early part removed the file and ended at 6.92 s without a reload
(no unit file changed); `systemd-networkd` started at 7.23 s from the
generator's output: `hgtdummy0` existed after the boot. FAIL: the
generator gap is real.

**Soft-reboot from before `sysinit.target`** (hg-sandbox, systemd 259,
18:00 Helsinki, dummy units only): a oneshot `DefaultDependencies=no`,
`After=local-fs.target`, `Before=sysinit.target systemd-sysctl.service`
ran `systemctl --no-block soft-reboot` at 6.98 s ("Failed to connect to
system scope bus" from the logind check, exit 0: the request went
through PID 1's private socket). "Soft-rebooting" at 13.99 s (stopping
what had started took ~7 s, mostly `cloud-init-main`); the second boot
ran the unit again at 15.12 s (a durable mark: no second request),
multi-user at 18.16 s; "Soft-reboot finished in 11.173s". Killed in the
first boot: `cloud-init-local`, `systemd-binfmt` ("signal"),
`cloud-init-main`. Started during the transition: `dbus.service`,
`apparmor.service` (no `Conflicts=shutdown.target`, so its queued start
ran). Kept across it: `boot_id`, CLOCK_MONOTONIC (uptime went on), `/run`
(a probe file), kernel state (a dummy link made before the request; a
sysctl value written before it). `SoftRebootsCount` exists on 257 and
259, not on 255; `soft-reboot.target` exists on 255, 257, 259. Units
without `Conflicts=shutdown.target` on all three: `apparmor`, `ufw`,
`systemd-udevd`; with it: `systemd-sysctl`, `nftables`,
`systemd-networkd`, `systemd-modules-load`, `systemd-tmpfiles-setup`,
`systemd-binfmt`.

**A full reboot from before `sysinit.target`** (hg-sandbox, systemd
259, 19:09-19:10 Helsinki, dummy units only): a unit ordered as the
early unit (`DefaultDependencies=no`, `After=local-fs.target`,
`Before=sysinit.target shutdown.target systemd-tmpfiles-setup.service
systemd-sysctl.service`, `Conflicts=shutdown.target`) ran `systemctl
--no-block start reboot.target --job-mode=replace-irreversibly`: taken;
the requester got SIGTERM 0.13 s later; a unit wanted by
`multi-user.target` did not run in that boot (its queued start was
cancelled); the journal (persistent on the sandbox) kept the lines; 49 s
from the request to SSH back.

**Ordering cycle check** (`Before=systemd-tmpfiles-setup.service` on the
early unit): no cycle on systemd 255 (hg-u24), 257 (hg-deb13), 259
(hg-sandbox); the control (`Before=local-fs.target`) showed one on all
three.

**`journalctl -b` takes a boot id without dashes only** (systemd 255,
257, 259): `journalctl -b 0f3a...-...` (as `/proc/sys/kernel/random/boot_id`
prints it) is taken for a match, not a boot: "Failed to add match
'052f80d1-...': Invalid argument" on stderr, no entries (checked again
on 255 and 257, 2026-12-19 21:5x Helsinki), so a harness check "no
line X in boot B" passes on empty output. The harnesses strip the dashes (`${b//-/}`) and require each
boot's boot-unit journal to be non-empty.

**One reboot was not enough** (`split.sh recheck-session`, 20:46
Helsinki, on a tree before the R2' commit: not a result, the finding
only). The session enabled `hgt-rw.service` (`DefaultDependencies=no`,
started at boot from the session's link). In B1 it started at
18:45:41.94 UTC, before the early part removed its link; the early part
finished the files and requested the reboot at 18:45:48.25; the writer
rewrote the test sshd config about 0.1 s later, on the way down. B2
forced it back (an access object), which the one-reboot rule then had
to leave to a person. R2' (a clean boot, at most two reboots) is the
answer: reboot 2 removes what the session's configuration wrote on its
way down; `split.sh` cases recheck-session, stopwrite and recheck-other
cover the writer before, at and after the restore.

`test/boot/bootheal.sh` (16:58): armed, ufw enabled with `allow 22/tcp`,
reboot: the heal finished at 7.10 s, `ufw.service` started at 7.12 s,
`/etc/ufw` as before (`diff -r`), ufw inactive, the unit gone; SSH back
65 s after the reboot; PASS.

### The boot split, R2', at real boots and in the matrix (phase 3 step 5)

2026-12-19, Europe/Helsinki; each result names its commit.

- `split.sh guard-test` (22:19, 911d835): with the guard's count at 4,
  the first boot after the crash held both boot units (their condition
  drop-in), nothing resumed, the marker kept: the guard works.
- `split.sh` on hg-sandbox (22:19-22:35, a1493de), all PASS, each with
  its boots' journals non-empty and no unit call by the boot parts:
  ssh, fw, mask, netplan, netplan-slow, hang-slow, hang-kill, hang-held,
  recheck-session (two reboots, exit 0), stopwrite (its ExecStop wrote
  on the way down from B1; two reboots, exit 0), recheck-other (the
  writer ran in all three boots; two reboots, then exit 4,
  `reason=limit`, the marker removed, the test sshd answering);
  `reboot-units.sh nobin early` (one reboot, the sysctl.d value applied
  in the boot after it). A crash to ready takes 40-75 s; with two
  reboots about 75 s.
- `split.sh reload` (22:36, ab27255; harness fix only since a1493de):
  PASS. Its first run failed on the harness: "the host's ssh.service was
  acted on" was its start at boot a minute earlier (`--since -2min`).
- `test/remote.sh all` (2061712): hg-u24 6.8 96/0/2, hg-u24 5.15 95/0/3,
  hg-deb13 96/0/2, hg-sandbox 97/1/0, leak checks clean. The failure,
  `rb-leftover` case 6, passed 3 of 3 reruns: the dry run judges a
  file a leftover process keeps writing by ctime against the session's
  last event, and the writer loop's `sleep` execs keep moving that
  event past the write, so the preview's verdict is timing-dependent
  (`todo` instead of a provisional conflict). The rollback itself stops
  the leftovers first and judges from the finished log. Before it, on
  ab27255, `rb-leftover` and `rb-leftover-resume` failed on 5.15 with
  exit 2: a poll `TX=$(ls tx | head)` under `set -euo pipefail` ends the
  scenario when it runs before `tx/` exists (harness, fixed in 2061712).
- Crash test (2061712, random=20 nobin=3, every failpoint): hg-sandbox
  39 ok, hg-deb13 37 ok, hg-u24 6.8 40 ok, no failure, each with one
  reboot. **hg-u24 5.15: stopped** after 2 ok and 5 "came back on 6.8,
  not 5.15": the harness arms 5.15 as a one-shot (`grub-reboot`); the
  crash's boot uses it, and the rollback's own reboot (R2') boots the
  default kernel. The two ok are the failpoints after the files were
  back (`after-end-times`, `before-pending-removal`): a clean boot, no
  reboot, 5.15 kept. Waiting for the maintainer (GRUB).

### Decision: the unattended path's forced table stays a table of categories

Decided by the maintainer: unattended, somebody else's change is overwritten
only where it decides whether one can get in, because "force everything" would
overwrite other people's data with nobody there. The table is
`pathclass.access_table` (D17); the files a boot reads before sshd outside it
are in `docs/try.md` -> Limits. `/boot/**` and the initramfs's inputs are
phase 6's.

### Decision: an armed `try` at a boot without any working binary stays a limit

Decided by the maintainer: the copy in `/var/lib/hostgraph/bin` is guarded from
the session (`recover-bin` leg 6), and a second implementation that plans from
the log would be a second rollback to keep right. `docs/try.md` -> Limits.

### Decided and built: a chain that somebody else changed too is named

A chain the session changed goes back to its state of the start; a rule that
somebody else added to it meanwhile goes too. v0.2.0 says so, in the dry run and
the report: a note, no conflict (`docs/rollback.md` -> Network). Why not a
conflict: the log names the chain, not the rule, and a restart of a real dockerd
29.1 commits to FORWARD, OUTPUT, PREROUTING and POSTROUTING without changing
what is in them, so every session with one `iptables -A FORWARD` would stop
there. The conflict by rule, for after v0.2.0, with the measurements:
`docs/later.md`.

### Decided and built: a crashed session rolled back several boots later

By hand the start of this boot is the session's end only if the journal's boot
before this one is the session's; else its last event is (`docs/rollback.md` ->
The session's end). No list of boots, for these reasons, measured:

- `journalctl --list-boots` takes 0.3 s (hg-sandbox, 160 boots) to 5 s (hg-u24,
  100; hg-deb13, 162, cold). `-b ID+1` ignores the offset on systemd 255,
  without an error. `-b -1 -n 1` gives the previous boot on 255, 257 and 259, in
  11 to 27 ms.
- **A boot that ends in a crash is often not in the journal**: 34 boots of a
  crash test (`sysrq b`, 1 to 2 minutes each) are in hg-u24's `wtmp`, none in
  its journal. So a list has holes exactly where it is needed, and a missing
  boot must not count as "no boot between". Accepted cost: after such a crash a
  person gets a conflict to answer although no boot was between.

### Decided and built: a reserve for a full disk

`<state dir>/reserve`, 64 MiB (`docs/rollback.md` -> The reserve). It works in
the lowest place, for every record, and what must not use it says so: added to
each kind of record, every new one could forget it. Measured, loop filesystems
on hg-sandbox (7.0), hg-deb13 (6.12), hg-u24 (6.8):

- **What a session's end and a rollback write**, without the copies: 0.9 to
  2.5 times the session's log, up to 5 KB a step (postgresql on hg-deb13: 5564
  steps, 28 MB; mariadb-server on hg-sandbox: 8793 steps, 42 MB). The rollback's
  own copies (`undo/`): 12 to 288 MB, what the session installed; no fixed size
  holds them, so they have no share.
- **The space comes back at once** after truncate on ext4, ext3, xfs (also under
  an xfs project quota) and btrfs: the first 256 KiB with fdatasync in 5 to
  27 ms. `fallocate` made 32 MiB in 1 to 14 ms; written, 150 to 190 ms. vfat has
  `fallocate` too. Not tried: ZFS, NFS, btrfs qgroups, user quotas.
- **A writer that goes on filling takes what is freed**: given back whole, the
  log got 0.5 to 0.8 of 20 MiB; in slices of 1 MiB, 8. In slices of 4 MiB, each
  taken for the log at once (`fallocate`, KEEP_SIZE): all 20 on ext4 and xfs;
  on btrfs 4 to 8, also with `syncfs` between (it frees at its commit).
- **During the session too**: with the log's write failed once, every later
  change fails with EIO, also the `rm` that would free the disk (hg-deb13).

### D24: files from the .deb, not a reinstall (decided, phase 3 step 5)

Decided by the maintainer after the paper review below: the rollback no
longer runs `dpkg -i`. A package file whose original was not saved is
put back from the package's kept `.deb`: the wanted member of
`dpkg-deb --fsys-tarfile`, taken out alone and written as an ordinary
file step of the rollback (its log, its WAL, its undo store), then the
captured metadata of the original applied. `dpkg -i` leaves the
rollback, and with it the parts (`trace --part-of`), `pending-parts/`,
part finals and the `reinstalled` mark. D5 now reads so
(`docs/phases/phase-2.md`). Conditions:
- **Done** is the file equal to the member's sha256 (recorded with the
  member when a .deb is kept: in the plan and in `rollback.sh`) and the
  recorded metadata; `info/P.md5sums` is not used.
- **One mapping** between a live path and a package member, for the
  decision which .deb to keep and for the extraction: /usr-merge
  aliases, diversions from the pre-session list, hard links (fixes the
  `ownedPaths` gap, below).
- **No hash at capture** (an open schema question, below): the original
  is judged by size and mtime against the member's. Differ: the step
  does not run ("the original was not the package's version; not
  restored"). Equal: it runs, and the report lists the path apart
  ("restored from the package archive; the original's content was not
  recorded"), never as plain "restored".
- **Outcomes, one rule** (the maintainer's answer to the outcome cases):
  - *Failed step* (blocks the reboot, R5): an error the machine returned
    to our own calls, EIO, ENOSPC, EROFS, wherever it happens, the read
    of the kept .deb included.
  - *Cannot be done* (reported, exit 4, does not block the reboot): the
    material is missing or wrong, and the path was not touched.
  - The path is never left in between: bytes and all metadata go to the
    temp name, fsync, then one rename, through the file plan's own
    replace step (not a second one). No in-place write from a .deb.
  Under that rule:
  - no .deb kept, the version no longer downloadable, a conffile, the
    size/mtime test fails: cannot be done ("original not saved", or "the
    original was not the package's version; not restored");
  - the kept .deb's hash differs from the record: cannot be done, "the
    kept .deb is damaged"; so is a member missing or not a regular file
    (it cannot happen with an intact .deb: the member was hashed when the
    .deb was kept);
  - the extracted bytes differ from the recorded sha256: cannot be done,
    the temp removed;
  - the .deb's hash is checked with the rollback's own read first: an EIO
    there is a failed step; after it matches, `dpkg-deb` missing or
    failing is cannot be done, and the report shows its stderr;
    `rollback.sh` tells a failed read by `sha256sum` from a differing
    hash (two results);
  - a transaction kept without member records (`packages.debs[].members`,
    before D24): cannot be done, with the repair command;
  - only exception "restored from the package archive": exit 0, the list
    apart in the report, the JSON and `show`.
- **Derived files** a reinstall's maintainer scripts or triggers rewrote
  (`/etc/ld.so.cache`, `/usr/share/info/dir`; condition 1's one
  difference): accepted as a limit. The reinstall healed such a file by
  accident, and only when the same package needed a .deb; an unsaved one
  is reported like any unsaved system file. No triggers, no program runs
  (`docs/rollback.md` -> Limits).
- **A rollback's end keeps the newer .deb** (review (f)): as a session
  end does, for an extraction step whose overwritten file the rollback
  could not save. Live: after the file and unit steps, 60 s per package
  and one total bound; at boot: apt's cache only, never in the early
  part. When it cannot be kept, the rollback's log says the file is not
  saved and names the repair command.
- **Through `rollback.sh`**, both readings where they exist: every
  extraction scenario also runs with the session rolled back by its
  `rollback.sh`; when a rollback gets a generated `rollback.sh` of its
  own, the rollback of the rollback with the file over the limit also
  runs through that script. A rollback made by `rollback.sh` keeps no log
  and cannot be rolled back: nothing to test there, the docs say so.
- **Boot:** the early part runs the file plan without the extraction
  steps; the late part of the same boot runs them and their
  directories' times, counted as changes (`stepped`), then the reboot
  under R2'. R3, R5, invariant 5 and the stops table say so.

Open schema question: a hash of an uncaptured original at capture
(`before.sha256` for a file over the copy limit). It would make "the
original was the package's version" exact instead of size and mtime;
its cost is one full read of every file over the limit at its first
touch, before the syscall continues (the file's size over the disk's
read rate, in the session's path; not measured), and a `before.sha256`
on events whose original is not in `undo/` (`docs/events.md` today:
`sha256` null for an uncaptured original).

#### The paper review (background)

Work on the reinstall is stopped (the fifth finding with one cause: D5 says
a package rolls back as files with no maintainer script, yet one step runs
`dpkg -i`). The proposal under review: an unsaved package file takes its
bytes from the kept .deb (the wanted member of `dpkg-deb --fsys-tarfile`
alone), written as an ordinary file step in the rollback's log, with the
metadata capture recorded for the original; "done" is "the content equals
the pre-session `info/P.md5sums` line". No script, no database write, no
part, no `reinstalled` mark.

**(a) What `dpkg -i` does that the extraction does not** (`src/pkg/rb.zig`
runs `dpkg -i --force-confold --force-confdef` of the pre-session version
after the file steps, when `dpkg --verify` reports the path):
- Rewrites every file of the package (`.dpkg-new` + rename), not only the
  unsaved one: the cause of rb-pkg-admin (an admin's restored file
  overwritten). Not needed: the other files are back from the undo store.
- Writes the database (status, `info/P.*`, `triggers/`, `updates/`).
  Not needed: the restored `dpkg-db` class is the pre-session database.
- Runs preinst/postinst (adduser, `deb-systemd-helper`, `daemon-reload`,
  `deb-systemd-invoke restart`): rb-pkg-upgrade asserts the stop of a
  unit "started by the reinstall"; at boot that is a unit action R3
  forbids. Not needed: what the scripts wrote before the session is back
  as files (passwd, links).
- Triggers (ldconfig, man-db, systemd): their outputs are files the
  session's own triggers rewrote and capture saved (`/etc/ld.so.cache`),
  back as files, made for the pre-session library set, which is what the
  extraction writes. Caches are record-only. Not needed.
- statoverride: applied by dpkg at unpack; the extraction has the
  archive's mode/owner (measured below). Needed, and in the original's
  recorded `before` (mode, uid, gid).
- Modes/capabilities set by postinst (`setcap cap_net_raw` on Ubuntu's
  ping, mtr-packet): not in the archive (measured). Needed, and in
  `before.xattrs` (every xattr, `security.capability` included; restore
  order: chown, chmod, xattrs).
- Diversions: dpkg unpacks member M to the divert-to name. Needed: a map
  from the live path to M from the pre-session `/var/lib/dpkg/diversions`
  (a diversion applies to every package but its diverter).
- /usr-merge aliases: the member may be `./lib/x` for the live `/usr/lib/x`.
  Needed: the alias map (the measurement script does it).
- Hard links in the archive (`h` members): extracted together they are one
  inode (measured, perl). Needed: the member's link target; the plan's
  identity model already handles other names.
- Conffiles: `--force-confold` keeps the live one (the session's), so
  today's reinstall does not restore a conffile either. Proposal: never
  from the .deb (an admin edit is the normal case; conffiles are not in
  md5sums but in status `Conffiles:`): reported.
A rollback needs only the bytes and the metadata; the rest is already put
back by the reverse replay.

**Pre-existing gap found:** `txpkg.ownedPaths` matches the captured
(canonical) path against `info/P.list` as a raw string. A file the list
names through a /usr-merge alias (`/lib/...`; 10016 list lines on hg-u24,
mostly kernel modules, 39 on hg-sandbox, 0 on hg-deb13) or a diverted
file (live at the divert-to name) is never found: no .deb kept, no
reinstall, only "original not saved". Not fixed (frozen with the rest).

**(b) What capture records for an original it did not copy:** the full
`before` (kind, mode, uid, gid, size, nlink, ino, times, every xattr,
inode flags, identity), but **no hash**: `undo.Store.save` returns on the
size before reading, and the event sets `before.sha256 = null`. So the log
cannot prove the original was the package's version. Size and mtime give
a one-sided test (dpkg and `tar -p` set the archive's mtime, measured
equal everywhere): if they differ from the member's, the original was
certainly not the package's version; equal is likely, not proven. Options
for the maintainer: that test for existing logs, or a hash at capture (a
streamed sha256 without a copy, one read of the file while the syscall
waits; a schema change to `uncaptured`). Setting the recorded metadata is
enough for mode, owner, caps, xattrs, flags and times.

**(c) Which cases reinstall today** (a pre-session object with an
`uncaptured` reason in a changed package's pre-session list, `txpkg.analyze`):
over `--max-copy-size` or grew past it while copying; open or read failed
(EIO, a FUSE mount); the undo store failed (ENOSPC or EIO on the state
dir's filesystem: then every original of the upgrade); an inherited
writable fd at session start; a file held open for writing across a
checkpoint over the limit (`for: held`). Risk-zone entries over their caps
do not (replayed as `external`). No file on the three machines is over the
default 256 MiB (the largest: libLLVM 21, 138 MB, hg-sandbox), so at the
default a reinstall means a lowered limit or one of the failures above.

**(d) Measured** (`test/bench/deb-extract.sh`, on 0943428's tree, before
the crash run, each host's fingerprint, diversion and statoverride lists
unchanged; member extracted alone as root vs `dpkg -i` of the same .deb):

| Case | Debian 13 | Ubuntu 26.04 | Ubuntu 24.04 |
|---|---|---|---|
| testpkg big.bin (2 MiB) | equal | equal | equal |
| libicudata (31-33 MB) | equal | equal | superseded |
| libmagic-mgc magic.mgc (8-10 MB) | equal | equal | equal |
| libssl3t64 libcrypto.so.3 | equal | superseded | superseded |
| iputils-ping ping | equal (no cap) | cap_net_raw only after dpkg -i (postinst) | same |
| mtr-tiny mtr-packet | not installed | cap_net_raw only after dpkg -i | same |
| dbus launch helper (statoverride root:messagebus 4754) | mode, gid differ | mode, gid differ | superseded |
| vim-tiny help.txt (diverted by vim-runtime) | equal at help.txt.vim-tiny | superseded | superseded |
| perl-base perl + perl5.40.1 (hard link) | equal, one inode | superseded | superseded |
| testpkg, local diversion one.txt -> one.txt.local, statoverride two.txt root:mail 0640 | content equal at one.txt.local (one.txt absent); two.txt mode, gid differ | same | same |

Content, size, mtime and (statoverrides aside) owner were equal in every
case; every difference is metadata that `before` carries. "Superseded":
the installed version is no longer downloadable (Ubuntu keeps only the
latest in -updates/-security), so session end's `apt-get download` of
the pre-session version fails unless apt's cache has it: a limit of
either design. Pending (machines busy): `trace -- dpkg -i` of a
same-version .deb to list every write that is not a package file or
dpkg-db; a direct check that dpkg writes `info/P.md5sums` for a package
that ships none (testpkg ships none, yet `dpkg --verify` reports its
big.bin in rb-pkg-upgrade, so dpkg has its md5s).

**(e) Deleted if it holds:** `pkg/rb.zig` reinstall, `needsReinstall`,
`reinstallArgv`, `Supervise`, the lock hand-off; `trace --part-of`,
`meta.json` `part_of`/`parts`, ownParts/loadPartFinals/loadPartCopies,
the parts-first rollback of a rollback, `pending-parts/` and its recover
hints, the dry-run/JSON "parts not rolled back" stop, the crashed-part
limit; R3's ".deb reinstall", R5's "a failed reinstall" (a failed file
step blocks as any step does), "Reinstall, reboot, resume", the
`reinstalled` mark (binary and rollback.sh) and rollback.sh's "After a
reinstall" limit (its file pass after the reboot comes back), the stops
row "A failed reinstall", the units' "started by the reinstall" stop;
items 2 and 3 (8570446's re-put). Boot order: the early part runs the
file plan without the extraction steps (they run a program); its step 3
keeps one clause, "no extraction step is left"; the late part of that
boot runs them (and their directories' times), they count as changes
(`stepped`), then the reboot under R2'.

**(f) A rollback of such a rollback:** the extraction step overwrites the
session's version (the newer package's file), so by D3 the rollback R
saves it in its own `undo/` first; R's store has the session's limit
(`maxHash`), so a file over it is `uncaptured` in R's log, and R's
rollback can put it back only from the newer version's .deb: R's end
keeps it in R's `debs/` as a session end does (the same code), else
reports "not saved; to repair: apt-get install --reinstall P=V2". Today's
part has the default 256 MiB limit (`reinstallArgv` passes none), so
rb-pkg-admin's `rb RID` works only because its file is 2 MiB.

#### Condition 1: what a same-version `dpkg -i` writes besides package files and dpkg's database

`test/bench/dpkg-trace.sh` (2026-12-20, binary of commit 50323a7)
traced `dpkg -i --force-confold --force-confdef` of each package's
installed version, as the reinstall ran it (`src/pkg/rb.zig`: PATH,
`LC_ALL=C`, `DEBIAN_FRONTEND=noninteractive`), under `hostgraph trace`,
and classified every mutation event, every program run, the unit,
sysctl and network snapshots and the e2e fingerprint before and after
(equal for every package on every machine). One package per mechanism,
at a version that can still be downloaded:

| Mechanism | Ubuntu 26.04 | Debian 13 | Ubuntu 24.04 |
|---|---|---|---|
| setcap in postinst | iputils-ping | iputils-ping (no setcap there) | iputils-ping |
| no maintainer scripts | libmagic-mgc | libmagic-mgc | libmagic-mgc |
| a library (ldconfig) | libicu78 | libexpat1 | liblz4-1 |
| update-alternatives | nano | vim-tiny (diverted help.txt) | nano |
| conffile, unit, adduser, postinst writes | hostgraph-testpkg 1.0 | same | same |

What was written besides package files and `/var/lib/dpkg/**`, by
whom, and why the rollback without a reinstall does not need it:
- **Record-only** (never restored, nothing to need): `/var/log/dpkg.log`,
  `/var/log/alternatives.log`, `/run/needrestart/unpacked`,
  `/run/adduser`, `/var/cache/man/**` (man-db's trigger, about 50
  paths), `/var/cache/ldconfig/aux-cache`, `/var/mail/hostgraph-testpkg`
  (app-data).
- **Derived files, `system` class, original saved:** `/etc/ld.so.cache`
  (libc-bin's ldconfig trigger), `/usr/share/info/dir` and `dir.old`
  (install-info's trigger). The session's own dpkg run fires the same
  triggers on the same paths, so the reverse replay holds their
  pre-session originals (small files, far under any cap); an extraction
  writes the original bytes of package files back, which changes no
  input of these files' content.
- **Maintainer-script writes:** `/etc/hostgraph-testpkg/postinst-wrote`
  (`system`, saved) and deb-systemd-helper's state (`dpkg-db`, saved):
  the session's run wrote them too; the replay puts them back.
- **Metadata on package files:** iputils-ping's postinst runs `setcap
  cap_net_raw+ep /bin/ping` and `chmod u-s` (Ubuntu). A member taken out
  of the .deb has no capability (`deb-extract.sh`); the pre-session
  capability is in the capture's `before.xattrs`, which the extraction
  step applies after the content (condition 3's capability scenario).
- **Unit actions:** hostgraph-testpkg's postinst runs `systemctl
  daemon-reload` and `deb-systemd-invoke restart` of its unit. Without
  the reinstall nothing starts or restarts a unit from a package
  script; the restart rule restarts an active service whose package's
  file was put back (`docs/rollback.md` -> Units, item 9).
- **Diverted members:** on Debian 13 dpkg writes vim-tiny's
  `help.txt.vim-tiny` and `tags.vim-tiny` (the diverted names;
  `info/vim-tiny.list` names `help.txt`, `tags`). The trace's
  classifier, a raw `info/*.list` lookup, counted them as "other":
  the same gap as `ownedPaths` (condition 3's mapping).
- `dpkg` writes `info/hostgraph-testpkg.md5sums` (6 lines) although the
  .deb has no `md5sums` member: dpkg computes it.

Not exercised (file-trigger interests here, `/var/lib/dpkg/triggers/File`,
and explicit triggers): systemd (unit files, sysusers, tmpfiles), udev
(rules), dbus, procps (`sysctl.d`), ufw (application profiles), glib
schemas, shared-mime-info, appstream, rsyslog, plymouth, sgml-base,
base-files, debianutils, libselinux1, update-notifier-common,
grub-cloud-amd64 (Debian 13), and the explicit `update-initramfs`,
`update-ca-certificates`, `linux-update-*`, `shim-*`,
`twisted-plugins-cache`. Their effects are derived files and service
reloads of the same kind: the session's run fires them on its own
changes and the replay holds those originals; a reload the session's
changes needed is the unit step's (`daemon-reload` after unit files,
the restart rule). initramfs and grub are left out on purpose: an
initrd or grub.cfg rewritten on a machine without a console is not
recoverable by a power cycle, and `/boot` is phase 6's.

Verdict: no write seen in the traces that a rollback needs and the
reverse replay does not put back, with one difference (put to the
maintainer as a question, condition 1): a file the reinstall's
maintainer scripts or triggers rewrote (`/etc/ld.so.cache`,
`/usr/share/info/dir`, `/etc/hostgraph-testpkg/postinst-wrote`, or a
trigger not exercised here) whose pre-session original was not saved
is reported "original not saved" by the replay; the reinstall rewrote
it as a side effect (from the package files it put back), the
extraction runs no script or trigger and rewrites nothing. Reachable
whatever the file's size: an undo store that fails (ENOSPC or EIO on
the state dir's filesystem, review answer (c)) leaves every original
of the run unsaved, and an inherited writable fd, a failed read or a
copy limit set low do it for one file. (`/etc/ld.so.cache` is 23 KB and
`/usr/share/info/dir` 12 KB on Ubuntu 26.04.)

### D24 implemented: what the scenarios found (phase 3 step 5)

The mapping, the outcome rule and the rollback's end, as they came out
of the scenarios on hg-sandbox (kernel 7.0, Ubuntu 26.04), commits
f5f9f70 to 2474a9b:
- **dpkg's `.dpkg-tmp` backup links** (dpkg links each old file to
  `P.dpkg-tmp` before renaming the new one over it, then unlinks the
  backup) give every unsaved object a second name in the log. Only the
  names an object had before the session get an extraction step: the
  reverse replay drops a name when it meets the `link` that made it
  (`dropExt`). Before that, every package rollback with an unsaved file
  reported the `.dpkg-tmp` name as "not put back" (exit 4).
- **Hard links in a package** (`rb-pkg-hardlink`): dpkg installs them as
  one inode with several names. Session end now records every name the
  package lists for an unsaved object (from the log's events, not only
  the object's first name). The rollback puts the first name back from
  the member and links the others to it (one inode again).
- **The rollback's own uncaptured overwrite by `rename`** had no
  `before` (the other two paths had it): a rollback of a rollback found
  "original state not recorded" for an over-limit file. Fixed; found by
  `rb-pkg-rbrb`.
- **A rollback waiting for session end** (`stopped`, `rollback-started`)
  must not cancel the member pass: its result is what that rollback
  needs. Only downloads are cancelled; the member pass gets 8 s once it
  sees the rollback (which waits 10 s). `rb-pkg-leftover`: a package
  session with a process left running, rolled back attended in 1.9 s
  and unattended in 1.7 s (from `rollback` to its exit, including the
  stop and session end), big.bin from the member, exit 0.
- **The rollback's end downloads** the newer `.deb` when it is not in
  apt's cache: for the test package (no repository) `apt-get download`
  fails at once ("Version '2.0' ... was not found"), and the report
  says a rollback of the rollback cannot put the file back.
- A rollback finished by `rollback.sh` (`completed`) now refuses to be
  rolled back (exit 2): before, the binary planned from the log the
  binary had written before the script took over, missing everything
  the script did.
- **Real boots on hg-sandbox (2474a9b, 2026-12-20, kernel 7.0):**
  `test/boot/split.sh pkg`: the upgrade session's unattended rollback
  crashed (sysrq b) before its first action; B1's early part put 30
  steps back and left big.bin to the late part, which took it from the
  member and requested the reboot (1 of at most 2); B2 clean, rollback
  exit 0, big.bin the 1.0 file, `dpkg --verify` clean; boots of about
  11 s. `pkg-nobin` (the binary and the boot unit's copy deleted once
  the marker existed): B1's late unit ran `rollback.sh --pending
  --at-boot`, which staged big.bin's member (`dpkg-deb | tar`), put it
  back and wanted the reboot; B2 its rerun found everything done,
  `completed` written. PASS both.
- **Matrix on 2474a9b** (`test/remote.sh all`, 2026-12-20): hg-sandbox
  7.0 111 pass; hg-u24 6.8 109 pass, 2 skip; hg-u24 5.15 108 pass, 3
  skip; hg-deb13 6.12 109 pass, 2 skip; 0 fail, leak check clean on
  all four. The skips are kernel features (`file_setattr`, `setxattrat`
  on all but 7.0, Landlock ABI 1 on 5.15). `rb-pkg-admin` passes
  everywhere with no special rule.
- **Review after the matrix (fixed after 2474a9b):** (1) the
  rollback's own keep (`apt-get download` of the versions it took away)
  ran before its summary and the marker's removal: an unreachable mirror
  would have added up to 120 s to a deadline's lateness. It now runs
  after both (lock still held). `pkg-fetch-cancel` part 2, hanging
  mirror via `rollback --test-apt-config`: summary 1.2 s, marker gone
  1.2 s, exit 61.3 s; part 1 (session end's download cancelled) 1.4 s.
  (2) the session end's member-pass grace (8 s) was per package; one
  clock for the whole session end now (the `.deb` copy before a pass is
  still not bounded by it). (3) `rollback.sh` found a skipped file's
  package by `grep -Fx` in the live `info/*.list`, missing aliased and
  diverted names (the ownedPaths gap again); the binary now decides it
  when writing the script (`PCS`, per package through the mapping).
  `member_owned` legs in rb-pkg-alias and rb-pkg-divert: a conflict on
  the package's file reported under its package (binary and
  rollback.sh), and the file left with the package part while dpkg's
  lock is held (unattended, exit 4).
- **Matrix on 5a492ea** (`test/remote.sh all`, 2026-12-20): hg-sandbox
  111 pass; hg-u24 6.8 109 pass, 2 skip; hg-u24 5.15 108 pass, 3 skip;
  hg-deb13 109 pass, 2 skip; 0 fail, leak check clean on all four (the
  same kernel-feature skips as on 2474a9b).

### Four items before `try` (phase 3 step 5)

- **One clock, the rollback's end keep** (80774f1): `pkg-fetch-cancel`
  on hg-sandbox: part 1, the session end's download cancelled, 1550 ms
  to the summary; part 2, during the rollback end's hanging download
  (locks released, `keeping`): `list` 13 ms, `show` 38 ms, a rollback of
  another transaction exit 4 in 606 ms, dpkg's lock free, `--script` of
  the keeping rollback refused (exit 2), marker gone at 1194 ms, exit
  after 61.2 s (the download's 60 s); part 3, a rollback of the rollback
  cuts the download: 1051 ms. A 298 MB `.deb` (pacemaker-doc): hash
  0.3 s, copy and sync 0.3 s, one tar pass (395 MB, 3124 entries)
  0.65-0.9 s.
- **The outcome rule's failed half** (dac8a13, `rb-pkg-failed`): a
  failed extraction step at the boot end is exit 1 with `needs_person`
  `exit_code=1` (the stops table's "(1)"), not exit 4 as first expected;
  `needs_person` stays as the record after a person's run (`list`:
  finished). `rollback.sh`'s real ENOSPC hits the write of its
  `.stage-N.list` before the member.
- **Hard links** (d363032, 4da4bae): dpkg's `.dpkg-tmp` link makes a
  package file's recorded `nlink` one too high per name (see Known gaps
  -> nlink counts the session's own links). The first version scanned
  the plan per step: `rollback --script` on a plan of 4000 pairs of
  linked files replaced in two directories plus 4000 created files
  (hg-sandbox): dac8a13 1.95 s, d363032 3.54 s, 4da4bae (one index per
  plan) 1.98 s; with 12000: 15.97 s, 30.87 s, 16.16 s. The rest of the
  script's writing is itself superlinear (3x the steps, 8x the time on
  dac8a13): not from this change, open.
- **`try` and `confirm` by hand** (f1f8657, hg-sandbox, `try --confirm
  90s -- sh -c "echo x > /etc/hostgraph-test/smoke/f"` over SSH from the
  driver): armed, keepalive set (old 7200/75/9, new 30/10/127), watcher
  record 0.8 s after `armed`, keepalive back at the root's exit, an
  `exit` clock; `confirm` from a new SSH connection 6 s later: accepted
  (`kind: new`, the driver's address, sshd-session newer than the
  create), marker gone, watcher and timer inactive, the file kept. With
  `--confirm 30s` and no confirm: `warned`, `expired`, the unattended
  rollback (2 steps, verified), `rolled_back`, marker and timer gone.
  `--confirm` under 30 s is refused (exit 2). A `confirm TX` after that
  says "not waiting for confirmation" (it reads only armed markers):
  fixed with the decision (`confirm TX --state-dir DIR` reads it).
- **Writing the plan and `rollback.sh` was superlinear** (profiled on
  4da4bae, `perf` on hg-sandbox, `rollback --script` of 36003 steps,
  16 s): the model's replay 66% (`moveTree` 33% and `dropTree` 20%,
  each a scan of every name per rename or rmdir; `unmovedBefore` 8.5%, a
  scan of the renames), the plan's merge of removes 14-16% (a scan of
  the steps per step), the script's render 15.5% (`lastLater` 11%, a
  scan of the later steps per step). Each is an index now (6a2308a):
  names by directory (a rename or rmdir with nothing beneath scans
  nothing), renames by destination, the merge through an index of the
  steps' paths, `last_mv` per object. `--script`, linked pairs plus
  created files, hg-sandbox: 4005 / 12003 / 36003 steps took 345 / 1958
  / 16064 ms on 4da4bae, 188 / 555 / 1668 ms on 6a2308a; the generated
  scripts identical (without the comment lines).
- **Matrix on d363032 and on 4da4bae** (`test/remote.sh all`,
  2026-12-20, each): hg-sandbox 112 pass; hg-u24 6.8 110 pass, 2 skip;
  hg-u24 5.15 109 pass, 3 skip; hg-deb13 110 pass, 2 skip; 0 fail, leak
  check clean on all four (the same kernel-feature skips). The same on
  6a2308a (hg-sandbox 112; hg-u24 6.8 and hg-deb13 110 pass, 2 skip;
  hg-u24 5.15 109 pass, 3 skip; leak clean on all four).

### `try`: the decision and the bound (phase 3 step 5, A and B)

- **Findings while writing the scenarios** (working tree, hg-sandbox,
  then fixed): (1) `try-race` round 13 of the first run: one decision,
  but two `confirmed` records: the watcher followed the decision while
  `confirm` had not yet written its own. Now the decision carries the
  decider's pid and start time and a follower leaves the rest to a
  decider that still runs. (2) Next run: a `confirm` killed after its
  decision was followed by the backstop 30 s later, not by the watcher:
  the watcher saw the decider still alive (the SIGKILL not yet taken)
  and exited. It now waits until the marker is gone or the decider is.
  (3) 200 rounds take ~450 s, over the runner's 300 s: `# timeout:`
  per scenario (run.sh).
- **`try-race`** (571c3fb, `test/remote.sh all`): 200 rounds on each
  target, exactly one decision and matching records, actions and
  messages each round. Confirmed / expired: hg-sandbox 102 / 98,
  hg-u24 6.8 passed (447 s; its counts went with its log, overwritten by
  the 5.15 run), hg-u24 5.15 102 / 98, hg-deb13 101 / 99. Where
  the two meet, `confirm` started 31-36 ms before the deadline on
  hg-sandbox and hg-deb13 (its checks before the decision), 5-6 ms on
  hg-u24 5.15.
- **`try-decision-kill`** passes on all four (571c3fb).
- **`try-bound`** (571c3fb, all four): the bound holds, the rollback
  starts 0.0-0.1 s after the deadline (the session's root had exited,
  the cgroup was empty), and ends 30.2-30.7 s after it (the 30 s for
  the supervisor). A session hung before or after its finals: the
  session's last write (`echo new > f`, the file's ctime after the
  session's last event) is skipped, "changed at or after the session's
  last event, which changed it too", exit 4. The same write followed by
  an exec 0.5 s later: rolled back, exit 0. Waiting for a design answer.
- **Matrix on 571c3fb**: hg-sandbox 114 pass, 1 fail; hg-u24 6.8 112
  pass, 1 fail, 2 skip; hg-u24 5.15 111 pass, 1 fail, 3 skip; hg-deb13
  112 pass, 1 fail, 2 skip; the fail is `try-bound` everywhere; leak
  check clean on all four.
- **Driver disk**: the main tree's `.zig-cache` had grown to 37 GB and
  filled the driver's disk (the compiler then crashed with "DWARF TODO:
  NoSpaceLeft"). Removed; it rebuilds.

### `try`: Q1, Q2, the boot, the scenarios (phase 3 step 5)

- **Matrix on bd26afb** (`test/remote.sh all`): hg-sandbox 118 pass;
  hg-deb13 116 pass, 2 skip; hg-u24 6.8 1 fail (`pkg-fetch-cancel`);
  hg-u24 5.15 1 fail (`try-deferred`); leak check clean on all four.
  Both failures were scenario bugs, fixed in bd9783b and da92754, then
  passed on hg-u24 6.8 and 5.15 at da92754. `pkg-fetch-cancel` part 2
  passed only when the 1.0 and 2.0 builds' `big.bin` had the same mtime
  second (part 1 leaves 2.0's file; part 2 now reinstalls 1.0 first);
  `try-deferred` killed a `flock` that may have exited already.
- **`try-bound`** (bd26afb, all four): every leg as wanted. The last
  write, a write after the finals and a write with a later exec are
  rolled back (E case `stopped`, exit 0); a plain file changed after E
  is a conflict ("outside", exit 4); an access object changed after E
  is forced back (exit 0). The rollback ends 30.3-30.8 s after the
  deadline (the supervisor's 30 s).
- **`try-race`** (bd26afb, per kernel now: `/var/tmp/hg-e2e-logs/<kernel>`).
  Deadline mode, 200 rounds, confirmed / expired: hg-sandbox 102 / 98,
  hg-u24 6.8 101 / 99, hg-u24 5.15 104 / 96, hg-deb13 102 / 98. Person
  mode (Q2), 100 rounds, confirmed / requested (of the confirmed, then
  rolled back by an ordinary rollback): hg-sandbox 48 / 52 (39),
  hg-u24 6.8 49 / 51 (39), hg-u24 5.15 50 / 50 (30), hg-deb13 48 / 52
  (34). Where the two meet (deadline mode), `confirm` started 32-33 ms
  before the deadline on hg-sandbox, 29-34 ms on hg-deb13, 3-6 ms on
  hg-u24 5.15 (person mode: 30-32, 19-32, 3-5 ms before the rollback);
  hg-u24 6.8's ranges were not kept (the driver's copy and the machine's
  log were replaced by later runs before they were read).
- **A crashed `try` at a real boot** (`test/boot/split.sh arm try`,
  hg-sandbox): da92754 and 657ae5e, both PASS. B1's early part decided
  `expired`, E case `boot` (B1's start), the file back, a reboot; B2
  clean. On da92754 the rollback began with conflicts `stop` in its
  marker and meta.json (the resume forced `skip_conflicts`;
  `rollback.sh --pending` would not have): fixed in 657ae5e, which
  prints `skip_conflicts` from B1 on. hg-sandbox boots in ~6 s: B1 ran
  from 00:26:35 to 00:26:41, B2 started at 00:26:47.
- **Again after step 6** (`test/boot/split.sh arm try`, hg-sandbox,
  9acbe1a, the default checks against the host's sshd): PASS. Armed and
  crashed at 11:17:00 Europe/Helsinki, ready 30 s later. B1: `expired`
  (reason boot), E case `boot` at B1's start (11:17:05.623), the early
  part 1 step done, a reboot; B2 clean, the late part finished it (exit
  0, 2 resumes, 1 reboot).
- **The namespace harness** (`test/e2e/trynet.sh`): `ip netns exec`
  remounts `/sys` in a mount namespace of its own, without cgroup2, so a
  `try` started from an sshd launched that way refuses to run ("missing:
  cgroup v2"): sshd starts with `nsenter --net`. With `UsePAM no`, sshd
  refuses a key login to root on the cloud images (root's password is
  locked); `UsePAM yes`. A silent cut is tc netem on the host end of the
  veth, one connection by its client port (a u32 filter). The `prio`
  qdisc's default priomap sends ssh's `af21` traffic to band 3, which
  would cut new logins too, so every priority maps to band 2.
  `sch_netem` stays loaded after a run (modules are not in the
  fingerprint).
- **Found by the scenarios before they ran**: `confirm` read the root's
  pid at meta.json's top level, where it is not (`supervisor.root_pid`),
  and the supervisor wrote meta.json after the clone only when a new
  filesystem appeared. So `confirm` during a `loss` or `max` clock always
  refused ("the session's root (pid 0) did not end"). An abort after the
  watcher set keepalive (its record later than `try` waited) left the
  login socket with the try's values: `try` now puts them back from the
  record.
- **Unexplained**: one run on hg-sandbox (3525610 plus edits) lost
  `try-request.log` and `try-deferred.log` from the log directory; three
  later runs did not, and the journal names neither file.
- **The client's keystroke chaff decides which loss signal fires**
  (OpenSSH >= 9.5 `ObscureKeystrokeTiming`, on by default with a pty):
  after input the client sends chaff for up to ~3 s and sshd answers. A
  cut 2 s after the last typed line could drop the client's ACK of an
  answer: sshd's data stays in flight, the kernel sends no keepalive
  probe while `packets_out` (`tcp_keepalive_timer`), and only unacked
  output (90 s) or the idle limit can fire. That is why keepalive "did
  not fire first" (try-silent run 1: idle at 57.9 s; run 3 and
  try-confirm-running leg 4: unacked at ~92 s). With 5 s before the cut
  (ab9d282, hg-sandbox 7.0): sshd's side 3 s after the cut shows
  `timer:(keepalive,21sec,0)` and every byte acked, and keepalive starts
  the clock at 47-50 s (try-silent runs 1 and 3, try-outage leg 2). The
  product's rule is right in both cases (unacked output covers the
  first); the scenarios wait 5 s. A real outage during chaff behaves
  the same: unacked output at 90 s instead of keepalive at ~50 s.
- **Scenarios that ended with exit 1 and no word** (try-crash,
  try-outage, try-confirm-running, try-leftover part 3; 222d177):
  `tn_kill`'s `[ -f "$f" ] && kill ...` stops a `set -e` script when the
  client has already exited (the last command of an `&&` list counts).
  Fixed in trynet.sh; lib.sh's `setup` now installs an ERR trap that
  names the command, file and line of any such stop.
- **try-keepalive leg 3** (`--test-watcher-slow`): the scenario saw
  its `try` only after the abort, 10 s late, and read the restored
  timer. `hg_newtx` skipped a transaction directory without meta.json,
  and a `try` writes meta.json when its session starts, after the
  watcher's record (late on purpose here). It now also takes a
  directory with try.jsonl. Its readings and timestamps are logged.
  Also, the watcher's `keepalive` record is durable before its
  `setsockopt` (the old values first, by design), so the scenario polls
  until the timer shows the values. Legs 4 and 5 grepped `try`'s lines,
  which it prints after the watcher's record, without waiting. All
  pass at 3d39b10.
- **Health checks (step 6), first run** (ab9d282, hg-sandbox):
  `try-check-pre` 11.1 s, `try-check-fail` 32.6 s, `try-check-ssh`
  45.7 s, all pass; the netns scenarios with the default checks on (the
  test sshd a transient unit) pass as before. Scenarios that run `try`
  in the host's namespace pass `--checks none` (try-race's ~600 banner
  probes would meet the host sshd's `PerSourcePenalties`, and try-bound's
  and try-race's numbers stay comparable); `try-check-pre` leg 4 and
  `test/boot/split.sh` keep the defaults against the machine's sshd.
- **Matrix on 3d39b10** (step 6, `test/remote.sh all`): hg-sandbox 135
  pass, 2 fail; hg-u24 6.8 133 pass, 2 fail, 2 skip; hg-u24 5.15 132
  pass, 2 fail, 3 skip; hg-deb13 132 pass, 3 fail, 2 skip; leak check
  clean on all four. Two causes. (1) `try-confirm-running` and
  `try-leftover` on all four: `tn_root` read the `try`'s meta.json at
  once, and since d3cf437 `tn_watching` sees the `try` before it (a
  scenario bug of that commit; `tn_root` waits now). (2) `try-check-pre`
  leg 4 on hg-deb13: `confirm`'s banner probe said "bad address". Debian
  13's sshd has no socket unit, and its first listener is `[::]:22`; the
  probe took the IPv4 path for a `::` wildcard and parsed `::` as IPv4.
  On Ubuntu `ssh.socket` gives a bare port, so the IPv4 path was right.
  Fixed in 164adbd, which also makes the listener check honour
  `IPV6_V6ONLY` (sshd's own `[::]` socket does not take IPv4).
- **One cause, found twice**: a `try` is visible (its directory with
  try.jsonl: the armed and watcher records) before its meta.json, which
  its session writes when it starts. `hg_newtx` skipped it until
  meta.json existed (try-keepalive leg 3 saw its `try` only after the
  abort); d3cf437 made it see the `try` early, and then `tn_root`, which
  read meta.json at once, failed on all four targets. The rule is now
  stated once, in trynet.sh above `tn_newtx`: `tn_newtx`/`tn_watching`
  see a `try` early; anything that reads its meta.json waits for it
  (`tn_root`) or runs after the command ran (try-crash's supervisor pid,
  try-leftover's `finished`, try-check-fail's `ended`, polled). Swept:
  no other reader.
- **Matrix on 6d9ed35** (`test/remote.sh all`, ended 07:39 Europe/Helsinki;
  with 164adbd, the IPv6 listener fix, and the `tn_root` wait): green.
  hg-sandbox 137 pass (56m41s); hg-u24 6.8 135 pass, 2 skip (52m08s);
  hg-u24 5.15 134 pass, 3 skip (52m04s); hg-deb13 135 pass, 2 skip
  (51m46s); leak check clean on all four. Skips: `file-setattr` and
  `xattrat` (not in the kernel) on the three older kernels, `landlock`
  (ABI 1) on 5.15. Before it, at 8f71e0c on hg-deb13 alone:
  try-check-pre, try-check-ssh, try-confirm-running, try-leftover,
  try-silent pass.
- **Matrix on 3c05740** (the ssh check without IPv6; ended 09:26
  Europe/Helsinki): hg-sandbox 137 pass, hg-u24 6.8 135 pass 2 skip,
  hg-deb13 135 pass 2 skip; hg-u24 5.15 133 pass, 1 fail, 3 skip:
  `try-keepalive` leg 4, `confirm` refused, "this SSH connection is
  older than the last change (step 1, chown /root/.bash_history,
  07:01:27 UTC)". Leak check clean on all four. The journal: the
  shell's exit clock at 07:01:27.913 UTC, the confirming connection's
  pam session at 07:01:28.100. The cause is inferred, not measured: the
  scenario typed `exit` and connected as soon as the exit clock was
  recorded, and sshd forks the per-connection process at accept, well
  before pam, so that process may have started within D15's 20 ms
  window (plus up to 10 ms of `/proc` start-tick rounding) of bash's
  history write, which refuses. Its start time and the margin `confirm`
  computed were not captured, and the refusal was not reproduced; the
  leg had passed on all four at 3d39b10 and 6d9ed35. Legs 4 and 5 wait
  0.2 s now (green at 373a30f: one run, no proof). Open: a script that
  runs `try -- CMD` and confirms at once over a fresh connection can
  meet the same refusal, and its text ("older than the last change ...;
  multiplexed?") is then false for it (question to the maintainer:
  wording, or printing the margin).
- **hg-sandbox at b8cf034** (the changed scenarios; ended 15:14
  Europe/Helsinki, 2026-12-21): 8 pass, 2 fail, leak check failed.
  try-crash leg 3: the test's raw D-Bus call was never acted on (BEGIN
  and the call in one write, "A raw D-Bus call ..." above); its cleanup
  hook dropped `tn_down`, which left the namespace's veth: the leak.
  try-check-fail leg 4: the watcher decided `check_failed` before the
  test's second confirm ("confirm's refusal ..." below). Fixed in the
  test at aad4cbb.
- **Matrix on e5c688e** (step 7's hooks and harness, with aad4cbb's
  test fixes; ended 17:39 Europe/Helsinki, 2026-12-21): green.
  hg-sandbox 137 pass (59m22s); hg-u24 6.8 135 pass, 2 skip (54m27s);
  hg-u24 5.15 134 pass, 3 skip (54m37s); hg-deb13 135 pass, 2 skip
  (53m26s); leak check clean on all four. Skips: file-setattr,
  xattrat (and landlock on 5.15), as before.
- **Matrix on 373a30f** (the last commit of step 6; ended 11:14
  Europe/Helsinki): green. hg-sandbox 137 pass (56m55s); hg-u24 6.8 135
  pass, 2 skip (52m10s); hg-u24 5.15 134 pass, 3 skip (53m05s);
  hg-deb13 135 pass, 2 skip (51m13s); leak check clean on all four.
  `try-race`, deadline mode, confirmed / expired, confirm's start from
  the deadline (confirmed range / expired range): hg-sandbox 101 / 99,
  -98..-32 / -33..13 ms; hg-u24 6.8 102 / 98, -98..-35 / -37..28; hg-u24
  5.15 103 / 97, -82..-4 / -6..62; hg-deb13 101 / 99, -99..-30 /
  -35..24. Person mode, confirmed / requested (confirmed, then rolled
  back), ranges from the rollback: hg-sandbox 48 / 52 (30), -78..-23 /
  -28..32; hg-u24 6.8 48 / 52 (38), -107..-24 / -34..38; hg-u24 5.15
  50 / 50 (34), -62..-6 / -3..45; hg-deb13 48 / 52 (40), -96..-27 /
  -31..26.
- **`try-race`** (6d9ed35). Deadline mode, 200 rounds, confirmed /
  expired, `confirm`'s start from the deadline (confirmed range /
  expired range): hg-sandbox 102 / 98, -94..-34 / -31..24 ms; hg-u24
  6.8 101 / 99, -99..-37 / -37..21; hg-u24 5.15 103 / 97, -74..-6 /
  -6..53; hg-deb13 102 / 98, -91..-32 / -32..30. Person mode, 100
  rounds, confirmed / requested (confirmed, then rolled back):
  hg-sandbox 48 / 52 (33), -92..-29 / -31..23 ms; hg-u24 6.8 47 / 53
  (35), -103..-18 / -36..23; hg-u24 5.15 50 / 50 (31), -47..-5 /
  -4..53; hg-deb13 48 / 52 (29), -71..-29 / -32..44.
- **`try-race`** (3d39b10, each kernel its own log). Deadline mode, 200
  rounds, confirmed / expired, and where `confirm` started relative to
  the deadline (the confirmed range, then the expired range):
  hg-sandbox 103 / 97, -92..-33 / -32..27 ms; hg-u24 6.8 102 / 98,
  -90..-35 / -36..24 ms; hg-u24 5.15 103 / 97, -82..-6 / -5..54 ms;
  hg-deb13 103 / 97, -91..-29 / -34..27 ms. Person mode (Q2), 100
  rounds, confirmed / requested (of the confirmed, then rolled back):
  hg-sandbox 48 / 52 (36), hg-u24 6.8 48 / 52 (35), hg-u24 5.15 50 / 50
  (41), hg-deb13 48 / 52 (34); `confirm`'s start relative to the
  person's rollback (confirmed range / requested range): hg-sandbox
  -71..-26 / -29..37, hg-u24 6.8 -87..-36 / -36..18, hg-u24 5.15
  -65..-2 / -5..48, hg-deb13 -82..-32 / -30..32 ms. The ranges meet
  (and on hg-u24 6.8 touch at -36 ms): who wins is decided by the link,
  not by a fixed margin. hg-u24 5.15 is ~30 ms later than the others in
  both modes, as at bd26afb.

### Step 7 crash tests: proposal (go given with (a); built, first runs below)

The modes below are built (`test/crash/node.sh` try-*, boot-*;
`CRASH_STEP7`); results in "Step 7: first runs". `test/crash/rollback-crash.sh` and `node.sh`
gain these modes beside phase 2's 13 failpoints, 20 random and 3
no-binary iterations (counts per target, all four targets).

- **`try-window`** (3: two at a fixed point after the exit clock, one at
  a random delay within the window). The workload runs under
  `hostgraph try --confirm 30m -- ...`. Its last command writes a file
  after the session's last exec, so the case 3 check covers the last
  command's file (owed by Q1). sysrq b comes while the `try` is armed.
  - Check: B1's `recover --boot` decides `expired` (by the boot), E
    case `boot`, the file back.
  - The end state equals a reference: the same `try`, uncrashed, rolled
    back by `rollback --unattended expired`.
- **`try-rb-POINT`** (4: after-wal, after-rename, before-units,
  before-pending-removal). The deadline's rollback (the watcher's,
  unattended) crashes at POINT.
  - New hook: `try --test-rollback-crash-at POINT`, recorded in the
    armed marker and passed by the watcher to its rollback.
  - Check: resumed at boot; the end state equals the uncrashed one.
- **`try-pre-change`** (1). sysrq b after the armed marker is durable,
  before the session's first change. New hook: `try --test-crash-at
  after-marker`.
  - Check: decided `expired` at boot; nothing to roll back; the host
    equals the state before it.
- **Boot split parts** (5). A boot-time failpoint fires once, at boot:
  `boot-crash:early-files:N` (plan step N of the early part),
  `boot-crash:early-reboot` (before the early part's reboot request, its
  only systemd call), `boot-crash:between` (`files_done` written, before
  the late part), `boot-crash:late:N`; and a timed-out early part
  (`early-hang:N`, existing).
  - Each is recorded in meta.json `test`. A durable mark, written before
    the sysrq, makes it one-shot.
- **`--max-copy-size` below big.bin's 2 MiB** (1 run of the failpoints,
  `pkg-*` only). The package file comes from the kept `.deb` (D24) in
  the late part.

Estimate: about 65 iterations per target, against 41 at step 5, so
about 3.5 h with the four machines in parallel.

**Recoverable by a power cycle.** Every mode reboots by sysrq (one-shot,
no boot configuration changed). A boot-time failpoint fires only once,
by its durable mark. node.sh's guard unit holds both boot units from the
fifth boot of an iteration (a loop ends there). The host's sshd and
network are never the subject: test paths, the test package, a test
nft table and test routes. `try-*` modes pass `--checks none`, so no
probe hits the host's sshd at every boot.

**Decision for the maintainer: no-binary and armed `try`.** The phase
file wants no-binary iterations, but an armed `try` at boot without a
binary is not rolled back: the late unit's `rollback.sh --pending`
handles `pending/` only, and a crashed `try` has no `rollback.sh`.
- (a) No-binary iterations stay ordinary rollbacks (as today), plus one
  `try-rb-POINT` without the binary. Its rollback already has a pending
  marker and a script, so `--pending` finishes it. The armed-at-boot gap
  stays in Limits.
- (b) Close the gap first: `rollback.sh --pending` also takes armed
  markers. This needs a script for a session that has none, so it is
  new design.

Recommended: (a) for 3a.

### Step 7: first runs (hg-sandbox, stopped at the first surprise)

One iteration each of try-window, try-pre-change, try-dec-expired,
try-dec-confirmed, try-dec-requested on hg-sandbox (kernel 7.0), run
2026-12-21 13:38-13:46 UTC (15:38-15:46 Helsinki), on aad4cbb with the step 7 hooks and
harness uncommitted (the same code committed as e5c688e; only docs
changed during the run). Log: `test/crash/logs/20261221T133820Z-412765`.
- Preliminary (a run on an uncommitted tree is not a result; owed
  again at a commit): ok: try-pre-change (decided `expired` by `recover (boot)`, nothing to
  roll back, the host equals the state before), try-dec-expired (the
  watcher's decision, the boot rolled back, identical, one reboot),
  try-dec-confirmed (the boot followed `confirmed`: nothing rolled
  back, the session's files kept; a person's rollback after it:
  identical), try-dec-requested (the record and decision `requested`,
  no `expired` record, the boot rolled back, identical).
- **fail: try-window.** The `try` crashed while armed (root exited, a
  leftover holding the session: no `final` events). The boot decided
  `expired`, E = the boot (case 3, 13:40:16 UTC). The early part ran
  3361 steps and skipped 28 as "changed after the session's end (... the
  start of the first later boot this rollback ran in) (ctime
  13:40:26-29)"; the late unit exited 4, the rollback is `incomplete`,
  28 files differ (xattrs the session set, contents).
  Cause: each of the 28 objects has two plan steps. Example
  d00/f06.conf: step 697 renames it back (WAL seq 1465, 13:40:26.793),
  which sets its ctime; step 1998, its metadata (the session's
  `user.b` xattr), is judged at run time against the live host
  (`Run.run` -> `evaluate`; `r.ops` cleared, no overlay) and
  `vsFinal`'s E branch (`src/rollback/exec.zig`: no `final`, `end_ns`
  set) calls a ctime at or after E a conflict. The rollback's own
  change counts as one after the session's end. The check before the
  run (overlay) passes the same step.
  Reproduced without a crash on hg-sandbox at e5c688e (2026-12-21
  14:50-14:51 UTC): a `trace` session renames a file that existed and
  then sets an xattr on it (`mv a b; setxattr b user.x`).
  - E = a rollback's stop (the supervisor killed, a leftover running):
    the dry run marks the metadata step provisional; the rollback moves
    `b` back to `a`, then skips the metadata step "changed after the
    session's end (14:50:26 ...) (ctime 14:50:26)": exit 4, `a` keeps
    `user.x`.
  - No E (the supervisor killed, the cgroup empty by itself, a later
    event on another file `c`): the dry run judges `a`'s metadata step
    ready; the run (`--skip-conflicts`, past `c`'s designed "cannot
    tell which" conflict) moves it back and skips it, "changed after
    the session's last event (ctime 14:51:15)": exit 4, `a` keeps
    `user.x`. So the last-event branch (D4, phase 2) has it too; the
    tag v0.1.0-alpha.1 has the same rule and the same run-time
    re-judging (its binary run, below).
  Reached when a session has no `final` events (a crashed session, a
  dead supervisor) and an object has more than one plan step: the run
  re-judges each step on the live host, where the rollback's own
  earlier step moved the ctime. With `final` events the condition is
  the recorded end state, which ctime does not enter. try-crash and
  try-boot pass because their objects have one step each; the
  try-window reference had its supervisor alive (`final` events after
  the stop). `rollback.sh` has the same rule (`script.sh`,
  `changed_after`).
  Run with the v0.1.0-alpha.1 release binary (the tarball in
  `zig-out/release`, SHA256SUMS `de3730c8...`, binary `67e16f61...`)
  and with d85368a, on hg-u24 (Ubuntu 24.04, 6.8), 2026-12-21
  16:55-16:56 UTC (18:55 Helsinki): a `trace` session `mv a b;
  setxattr b user.x; sleep 1; sleep 3`, the supervisor killed during
  the last sleep, the cgroup empty by itself (no E; the last event,
  the second sleep's exec, about 1 s after the xattr). Each binary,
  then the `rollback.sh` it writes (`rollback TX --script`): the dry
  run says "3 to do, 0 conflicts"; the run moves `b` back to `a` and
  skips the restore, "[SKIPPED: changed after the session's last
  event (ctime ...)]", exit 4; `a` keeps `user.x`. Four runs, the same
  result. d85368a with E (a leftover `sleep 600`, the rollback's
  stop): the same skip, "changed after the session's end ... (this
  rollback emptied the session's cgroup)", exit 4. alpha.1 has no
  stop of leftovers (no E), so only the last-event case applies to
  it. The e2e scenario for the fix will carry the same steps.
  Not fixed: it changes how a step's condition is judged (invariant 5);
  a design answer first.

### Step 7: shake-down of the modes the skipped-step fix does not touch (hg-sandbox)

Not the gate (that is the full run after the fix): one iteration each,
to shake down the hooks and node.sh. Kernel 7.0. Times UTC (Helsinki
+2).
- d85368a, 16:52-17:16 (`logs/20261221T165231Z-416833`): ok
  try-rb-after-wal, try-rb-after-rename, try-rb-before-units,
  try-rb-before-pending-removal, boot-early-files, boot-early-reboot,
  boot-between, boot-late, boot-early-hang. **fail
  try-nobin-rb-after-rename**: identical, but finished by the binary,
  not rollback.sh. The boot unit falls back to the binary that installed
  it (`/root/hostgraph/zig-out/bin/hostgraph`, the try's); the mode
  removed only the boot unit's copy. A harness bug: the person's nobin
  modes run from a copy and remove it too. Fixed in 92a5603 (the try
  runs from a copy, removed with the boot unit's).
- 92a5603, 17:18-17:35 (`...T171833Z-419641`): try-nobin-rb-after-rename
  twice, ok, by rollback.sh.
- 92a5603, 17:35-17:52 (`...T173556Z-420357`), `CRASH_MAXCOPY=1048576`:
  pkg-after-wal, pkg-after-rename, pkg-before-rb-done, nobin-after-wal,
  nobin-pkg-after-rename: ok. **Not a result for the .deb path**: the
  session installed 1.0 and upgraded to 2.0 itself, so the package
  was not installed before it, the rollback removes it, and no .deb is
  ever read whatever the max copy size; the fingerprint listed package
  files by name only. A harness design error (e5c688e). Fixed in
  57fd12d: under `CRASH_MAXCOPY` 1.0 is installed before the session
  (its .deb in apt's archives), the check wants big.bin's kept member,
  the fingerprint hashes the package files.
- 57fd12d, 17:54-18:15 (`...T175456Z-421174`), `CRASH_MAXCOPY=1048576`:
  the same five, try-dec-expired, boot-late: ok (the member kept in
  each session that ended; big.bin's content back).
- 57fd12d, 18:15-18:19 (`...T181501Z-421887`), default max copy size:
  pkg-after-rename, try-dec-expired: ok with the new fingerprint.

### The skipped second step: how a session with `final` events judges it (for the design answer)

Asked before building on the proposal "the rollback takes the missing
end record once, before its first change". Read in d85368a
(`src/rollback/exec.zig`, `src/rollback/script.sh`).

- With `final` events, a step's condition on an object the session left
  is `vsFinal` -> `live.differsExcept` against its `final`: type, mode,
  owner, group, content (sha256; size alone when it was too large to
  hash), link target, xattrs, inode flags, project id, mtime. Never
  ctime. The rollback's own move back of a renamed file changes none of
  them, so the object's next step is `ready`. rollback.sh is the same
  (`final_differs`, `FS=1`).
- It excuses the rollback's own changes in two places, each by
  attribute and from the plan, before any step runs, not by time:
  - a directory's mtime is not compared (the rollback's entry changes
    move it). Directory times are judged once, before the first action
    (`decideTimes`: mtime and ctime against the `final`, or ctime
    against E or the last event), recorded in the rollback's meta.json
    `dir_times` and the `dir_times` file. A resumed run, the boot parts
    and `rollback.sh --pending` read them back and do not judge again
    ("its times are kept, as decided when this rollback started").
  - the i/a flags the plan's `unflag` steps clear (`ia_end`, from the
    plan) are left out of the comparison with the `final`; those its
    `flag` steps set again (`ia_orig`) out of the one with the original.
- The notes on moved-only objects (`decideNotes`, ctime against the
  `final`'s ctime) are also judged once, before any step.
So no time rule is judged again at a later step there. The cause of the
skipped step is the no-`final` branch alone. But the finals branch does
excuse the rollback's own changes by rule: two attribute exclusions.
Their cost: a change made after the session to a directory's mtime
alone, or to the session's i/a bits alone, is not seen by the step
(the directory's times step and the `unflag` step judge it instead).
Directory times are already decided once, persisted and reused, which
is the shape the proposal asks for.

Run: the same two-step object in a session that ends normally (`mv a
b; setxattr b user.x`, 4 `final` events), hg-sandbox at 7c8bf44,
2026-12-21 18:27 UTC: `hostgraph rollback` and `rollback.sh` each "3
steps done, 0 skipped", exit 0; `a` back without `user.x`.

`has_final` also changes the plan, not only the verdicts
(`plan.zig` `eligible`: created directories; the end note;
rollback.sh's `HAS_FINAL`). A record the rollback takes cannot pose as
the session's `final` events in the model. It has to be the rollback's
own input to the verdicts alone.

### confirm's refusal on a failing check names the wrong time by default

`try-check-fail` leg 4 at b8cf034 (hg-sandbox, 2026-12-21 13:12 UTC):
`confirm --end` refused as specified ("... it is rolled back at T
unless confirmed ..."), and the `try` was then rolled back before T.
The watcher runs the checks from the clock's start (the `max` clock
included) every 10 s (`src/try/watch.zig`), so a check that keeps
failing decides `check_failed` at its `--check-failures`-th run (3 by
default: about 20 s after the clock's start), before T. Inferred from
the code and "too late: rolling back since 13:12:12" before T; the
decision file was not kept. The leg now passes `--check-failures 1000`,
which tests the text but hides this. The refusal without `--end`
("the clock keeps running: rolled back at T unless confirmed") has the
same gap. Fixed in 8738087: both refusals say "unless confirmed, or
sooner if CHECK keeps failing (K of N in a row)" (K: the watcher's
count, from try.jsonl); leg 4 runs without `--check-failures 1000` and
sees the watcher's `check_failed` before the deadline. hg-u24 (6.8) at
8738087, 2026-12-21 17:01-17:05 UTC: try-check-fail, try-check-pre,
try-check-ssh pass, leak clean.

D15's record-only skip (bbba7ba): try-keepalive without its 0.2 s waits
3 of 3 on hg-u24 at bbba7ba (17:08-17:15 UTC), the confirm scenarios
pass except try-confirm once: leg 1 opened its second login 26 ms after
the session's own write (a restorable file: "too close to tell", by
design, not the record-only change). Fixed in 820c831 (0.2 s before
that login); 5 of 5 at 820c831 (17:15-17:17 UTC).
At 7c8bf44 (leg 5 added: after `confirm --end` and a failing check,
confirmed once it passes), hg-u24 6.8 and 5.15, 2026-12-21
18:26-18:47 UTC: try-check-fail, try-confirm and try-keepalive (5
times) pass on both, leak clean; the machine ended on 6.8.

### The end record: first runs (phase 3 step 7, Q1)

The fix for the skipped second step (the session's end record, taken
once before the first change; `docs/rollback.md` -> The session's end,
`docs/events.md` -> The end record) at 101d17f:

- `rb-end-record` on hg-u24 (6.8.0-151), 2026-12-21 20:40 UTC: pass,
  leak clean. Legs: the two-step object with E (case stopped) and
  without (case last_event), binary and rollback.sh, a conflict after
  the session (exit 3, then `--force`), killed between the two steps and
  resumed by `recover` and by `rollback.sh --pending`, and a resume of a
  rollback started by the binary before the change (91cd5ba):
  "taken at this resume" (since withdrawn, below).
- `test/boot/end-record.sh` on hg-u24 (6.8.0-151), 20:41-20:44 UTC:
  pass. Case 3 in the later boot: `bin` every step done; `sh` killed
  between the steps, `rollback.sh --pending` read the binary's record
  (not taken again); `crash` (sysrq b at after-rename:0): the early
  part redid all 3 steps (the rename had not reached the disk), one
  reboot (R2'), a clean boot, the late part finished it; all judged
  from the record.
- Step 7's try modes on hg-u24 (6.8.0-151) at 1052b28 (the crash check
  adds `endrec=objects/ms`), 20:45-20:54 UTC: try-window,
  try-window-random, try-pre-change, try-dec-confirmed, -expired,
  -requested all ok (identical to the reference). The try-window
  rollbacks judged 2282 objects.
- **The pass's time.** It is in the record file's head (`ms`) and later
  runs keep it (before, meta.json said 0 after a boot rollback: the
  early part takes the record, the late part only reads it). try-window
  on hg-u24 (6.8.0-151), 2026-12-21 22:46 UTC, in the early part of the
  boot after the crash (nothing cached): **2282 objects in 122 ms**
  (0.05 ms each), 0.2% of the bound B's 60 s and of the early part's
  75 s. Measured on the uncommitted tree on top of df7689b; step 7's
  runs print it for every target.
- The hg-sandbox full suite started at 101d17f is not a result: the
  worktree moved to 1052b28 while it ran.

### /run/sshd put back restarts the host's ssh.service (Q2, stopped)

`rb-run-login` leg 3 (uncommitted tree, hg-deb13, 6.12.118, 2026-12-21
20:49 UTC): the session removed the test sshd's /run/sshd in a private
mount namespace (a transient unit with TemporaryFileSystem=/run, the
session and rollbacks through `nsenter -m`); a person's rollback put it
back, and the unit step's restart rule (`src/units/rb.zig` `affected`:
a restored path under a service's `*Directory=`, ExecStart paths,
EnvironmentFile) restarted every active service naming /run/sshd: the
host's `ssh.service` (`RuntimeDirectory=sshd`) and the test unit (its
ExecStart names /run/sshd; the restart gave it a new private /run). The
host's sshd came back by itself, connections survived. A private /run
does not isolate a rollback from the host's units. Before /run/sshd was
run-config it was never restored, so the rule never fired. Proposed:
`RuntimeDirectory=` never triggers a restart (systemd makes it at the
unit's start, sshd checks /run/sshd per connection); the test unit
starts through a script so its ExecStart names no /run path.

Decided and fixed as proposed (`docs/rollback.md` -> Units, item 9).

- **A dry run did not decide restarts** (until step 16a): it named none,
  so "the dry run lists no action on a host unit" was true of the build
  that restarted ssh.service as well. Now it names them by the run's own
  rule, and leg 3 relies on it.
- **The runner checks the rule** (`test/e2e/hostunits.sh`). Proven once
  on hg-sandbox (2026-12-21 22:42 UTC, from a copy of the test tree,
  `HG_HOST_UNITS=hgt-guard.service`, a `sleep` with `ExecReload=true`):
  a scenario that restarts it fails by name (new InvocationID), one that
  reloads it too (same InvocationID, a later state change), a listed one
  passes with its reason printed, one that does nothing passes; the
  host's ssh units were unchanged.
- **A runner started from a copy rewrites the boot units**: they name
  the installing binary's path as their fallback, so after the copy was
  deleted that path was dead (the first choice,
  `/var/lib/hostgraph/bin/hostgraph`, still worked). `recover
  --install-unit` from `/root/hostgraph` put it back.

### The end record not taken by its own rollback at its start (step 7, decided)

`/code-review high` over e5c688e (the last green matrix) to the
uncommitted tree on df7689b, 2026-12-21: six findings, all real. Two had
causes of their own and are fixed (1: the binary refused, for ever, a
record rollback.sh wrote without nanoseconds, `N|c|no_ns|-`; also when
only its `mktemp` failed. 6: confirm's leftover refusal told the user to
kill a daemon that wrote once and idles; the text now names the
condition). The other four, each reproduced on hg-sandbox (7.0.0-38)
22:52 UTC, had one cause and one design answer:

- **2. A resume without a record misses what lies beneath a directory
  the rollback already moved back.** Session: `mv d d2; echo new >
  d2/conf`, supervisor killed. The older binary (91cd5ba) is killed after
  moving d2 back; this binary's resume: "restore d/conf [CONFLICT: not
  found where the session left it when this rollback started]", exit 3.
  Only the directory counts as acted on (`endrec.acted`); `judgeEnd`
  looks at the session's path. The older binary's ctime check at the
  step's path judged such a file ready (by code, not run).
- **3. The same resume with a session process still running cannot
  start**: "cannot write .../end_record (errno 2) ... nothing was
  changed", exit 1, at every try. Its verdict is provisional and may not
  be written; the stop comes later (`execute`). Reproduced with
  v0.1.0-alpha.1, which leaves such processes running.
- **4. The binary adopts a hand-run rollback.sh's record, judged by a
  worse end.** The script does not stop what the session left running
  and knows only the last event. A leftover's own later write is
  `c|last` in its record; `hostgraph rollback` then stops the leftover
  (E is that stop, the write is before it) and still reports the
  conflict: exit 3 with the processes stopped. Without the script's run
  before it: every step done. No older version involved.
- **5. A rollback.sh from before the record stays.** `execute` writes
  the session's script only when there is none. Record written, killed
  between the two steps, `rollback.sh --pending` by the old script:
  "CONFLICT: changed after the session's last event", exit 3, the xattr
  left. The skipped second step again, through the boot fallback.

One cause: the record is right only when the rollback that judges by it
took it, after the stop of what the session left running and before its
own first change. 2 and 5 are the original finding again (the rollback's
own earlier step taken for a change after the session); 3 and 4 are the
stop on the wrong side of the record. 2, 3 and 5 need a rollback or a
script from before the record (an upgrade in between); 4 does not.

**Decided** (`docs/rollback.md` -> The session's end): the end record
belongs to one rollback, which takes it at its start: stop the session's
processes, judge, write the record, change. It is read only to continue
that rollback. So 2 and 3: nothing is built at a resume any more; a
rollback that changed something without a record is refused and finished
with the version that started it. 4: `rollback.sh` stops the session's
processes first, and marks its record finished at its end. 5: every
rollback writes its own `rollback.sh` before the marker names it.
Rejected: rebuilding from an older rollback's log what it had done.
Tests: `rb-end-record` legs 2 and 5 to 10; `hostgraph-old` is gone.

Found while building it:

- **A process the stop cannot end made the rollback loop for ever**
  (uninterruptible sleep; a write to a frozen loop filesystem). The run
  after the failed stop found the process again and stopped it again,
  15 s a turn, nothing rolled back, an unattended (deadline) rollback
  included. Reproduced on hg-sandbox: 3 turns in 50 s, then killed. Now
  tried once; what that process may still change is left, the rest goes
  back (`rb-unkillable`).
- **What a process writes on SIGTERM was a conflict**: E was taken the
  moment the cgroup was empty, and a ctime within the window before E
  (three coarse ticks and 1 ms) counts as after it. E is now taken the
  window later (rollback.sh: 0.1 s): any instant between the empty
  cgroup and the first change is an end.
- v0.1.0-alpha.1 has no copy of its binary in `/var/lib/hostgraph/bin`,
  so the way out needs its release binary.

The published v0.1.0-alpha.1 (the release tarball, sha256 `de3730c8...`
as in `SHA256SUMS`) by hand on hg-sandbox, 2026-12-21 23:21 UTC: a
session that moves a directory and edits a file beneath it, renames a
file and changes its mode, and rewrites 3000 files. The only difference
left is the size of the directory `many` itself (ext4 does not shrink a
directory):

```
hostgraph 0.1.0-alpha.1 (x86_64-linux, zig 0.17.1)
hostgraph 0.1.0-alpha.1-dev (x86_64-linux, zig 0.17.1)
=== 1. a crashed session
alpha.1's rollback killed: 1023 of 3000 files back; log: 4103 events; status "status":"running"
--- this version:
hostgraph: rollback 15aec7 of 97a1db, started by hostgraph 0.1.0-alpha.1, changed something and has no record of the session's end state (/var/tmp/hgt-alpha1/state/tx/20261221T232140.054Z-15aec7/end_record): hostgraph 0.1.0-alpha.1-dev cannot tell its changes from later ones; nothing was changed.
  Finish it with hostgraph 0.1.0-alpha.1 (HOSTGRAPH below: the path of that version's binary, from its release):
    HOSTGRAPH rollback --state-dir /var/tmp/hgt-alpha1/state 97a1db --dry-run    shows what is left
    HOSTGRAPH rollback --state-dir /var/tmp/hgt-alpha1/state 97a1db --force      finishes it; what changed after the session is overwritten too
exit 2
--- the way out: --dry-run (its end)
exit 3
dry run: 1978 to do, 1028 already done, 1 conflict, it can be forced; nothing changed
--- the way out: --force
exit 0
the session did not end cleanly (no final events): changes from seq 3012 (2026-12-21 23:21:36 UTC) on are judged by identity and ctime
rolled back 97a1db: 3006 steps done, 1 already done, 0 skipped, 0 failed; 3005 paths verified
rollback transaction 20261221T232140.054Z-15aec7 (hostgraph show 15aec7)
5c5
< ./many d 755 65536 
---
> ./many d 755 69632 
--- this version, after it:
dry run: 0 to do, 3007 already done, 0 conflicts; nothing changed
=== 2. a session that ended (final events)
alpha.1's rollback killed: 1022 of 3000 files back; log: 4098 events; status "status":"running"
--- this version resumes it:
exit 0
resuming rollback 7cff44: rolling back d4e4a7 (trace, root, started 2026-12-21 23:21:42 UTC): 3005 actions
rolled back d4e4a7: 3005 steps done, 0 already done, 0 skipped, 0 failed; 3004 paths verified
rollback transaction 20261221T232204.731Z-7cff44 (hostgraph show 7cff44)
5c5
< ./many d 755 65536 
---
> ./many d 755 69632
```

The second review (changes since e5c688e) found four more, all fixed:

1. `hostgraph rollback` ignored a record that `rollback.sh --pending`
   had taken for a rollback still `"planned": false`, and took its own
   over the script's changes. The record itself now says that the
   rollback has started (`rb-end-record` leg 12).
2. A stopped pending run advises `sh .../tx/RID/rollback.sh`; without
   `--pending` that run took a second record. A rollback's own script now
   goes on with that rollback while it is unfinished (leg 13).
3. The way out for a rollback without a record left out `--to N` (and,
   in the script, `--state-dir`); the older version refuses another
   target (leg 14).
4. `confirm` advised to kill the command still running in the old shell
   when it had made the last change (`try-confirm-running` leg 5;
   `docs/try.md`).

1 and 2 are one cause, two readers that did not recognize the rollback
they continue; the rule decided above answers it, no new design.

The matrix at 2d228db (2026-12-22 00:12 UTC) had one red scenario,
`rb-end-record` leg 9 on hg-u24 (6.8): `rollback.sh --dry-run` stops
nothing, and a write by a process of the session between the judgment
and the check of the step counted as a change after the session (exit 3).
Now it is the session's; the leg writes every 2 ms.

The third review (changes since e5c688e, with that fix) found five:

1. A crashed session's edited file was not put back when the session's
   last rename was logged and never done: the record looked only at the
   rename's destination ("not found where the session left it"). Fixed
   (`rb-end-record` leg 15).
2. An unattended rollback continued by its script by hand lost D17.
   Fixed (leg 16).
3. A later rollback in a later boot took that boot's start as E,
   although an earlier rollback of the session had judged by an earlier
   one: an admin's edit, a conflict for the first run, was overwritten
   without a word by the second, the binary and `rollback.sh` alike.
   Decided: E is a fact about the session, recorded once in its
   directory (`docs/rollback.md` -> The session's end). On the
   code before the fix `rb-session-end` (hg-deb13) overwrites the edit
   after a first run with --skip-conflicts, after `--to 1` and after a
   refused one, by both.
4. `rollback.sh` stopped the session's processes, then refused because
   dpkg ran. Fixed (`rb-stop-dpkg`).
5. The same cause as the second review's fourth: `confirm` knew a running
   command only by bash's step marker. On the code before the fix
   `try-confirm-idle` (hg-sandbox) shows a shell with a silent `sleep` in
   sh, or a background job in bash, ended and confirmed as if at its
   prompt, and `--wait` in sh that does not wait. Decided: the kernel's
   session id says whether the shell is idle, the refusals give no advice
   about a process, `--end` ends what it names, `--wait` judges the login
   again (`docs/try.md` -> When the old shell is idle).

The fourth review (changes since e5c688e, uncommitted, with E in the
session's directory and `confirm`'s rule from the kernel) found nine. The
table in `docs/rollback.md` did not cover them, which stopped for a design
answer. Fixed since: 1 and 9 on their own, 2 to 5 by the one-file design
(what they read wrong no longer exists), 6 to 8 with scenarios that fail
without the fix (`rb-dry-end`, `rb-stop-dpkg` on btrfs, `rb-sync-fail`).
"Seen": shown by a throwaway scenario on hg-deb13 or hg-sandbox; the
others are read in the code.

1. `confirm --end` judges the login before it ends what runs, never
   after. Seen: a command that writes a file on SIGTERM; confirmed as
   "newer than the last change", that change being later. Fixed: the
   login is judged right before the decision, for every way the session
   ends (`docs/try.md`). Without that judgment `try-confirm-late`
   (hg-u24) confirms all three of its cases: a write on SIGTERM
   (`--end`), an idle bash's EXIT trap, a daemon's write while a health
   check runs in `confirm`.
2. A rerun after exit 4 does not read that run's record when a rollback
   that only stopped processes lies in between.
3. Nor when the incomplete rollback itself came after `--to N`.
4. `rollback.sh`, the session's or the rollback's own, does not read the
   record of an incomplete rollback by the binary or `--pending`. Seen.
5. `rollback.sh.end_record` of an incomplete run for another plan is
   refused by the script and the binary, for good (the table said: taken
   anew). Seen.
6. `rollback.sh --dry-run` with processes left ignores a recorded E: 0
   conflicts, where the real run stops with one (exit 3). Seen, with E
   recorded by hand.
7. On btrfs `rollback.sh` does not see that the holder of dpkg's lock is
   the session's own process, and refuses instead of stopping it.
8. `writeTxFile` ignores a failed directory fsync, so a rollback can
   change files with an end record that is not durable. Since the one-file
   design it writes the marks of the boot split and `needs_person`: a
   rollback whose `stepped` is not durable now stops before its first
   change; the snapshots of units, parameters and network say so too.
   `decision.follow` still ignores it, on purpose: a `try` whose decision
   cannot be synced again must still be rolled back.
9. After a stop, when `end_record` or the marker cannot be written, the
   command says "nothing was changed" and leaves the pending marker: the
   next boot runs the rollback unasked. Fixed as a property, in one
   place, by the rollback's log (`docs/rollback.md` -> A run not at
   boot). On 2d228db `rb-marker-unchanged` (hg-u24) is red in four of
   its five legs: the marker is left by a record or a marker that cannot
   be written and by a conflict after a run killed at `after-stop`, and
   an unattended run ends with exit 1 instead of being run again. The
   log alone does not decide: `rollback.sh --pending` keeps none, so its
   `stepped` mark counts too; run by hand and killed after unit actions
   only, it has left neither (a gap: the marker then goes with the next
   person's run that changes nothing).

2 to 4 cost at most a conflict too many, never a change overwritten.

**The check before the stop judges by the session's last event, which is
the wrong instant** (throwaway scenario, hg-deb13, 6.12.118, the
uncommitted tree, a process left running in each leg):

- The process left behind appends to `w.conf` every 0.2 s; somebody
  writes `a.conf`, which the session had written. `rollback`: exit 0,
  `a.conf` is the original: the edit is gone without a word. The last
  event was later than the edit, and `final` took it for the session's.
- The session writes `a.conf`, sets `vm.stat_interval` and leaves a
  silent `sleep`; nobody else does anything. `rollback`: exit 3, two
  conflicts (the file "at or after the last event", the key "the session
  crashed: the value it left is unknown"). `--skip-conflicts`: all put
  back, exit 0.
- The same, and somebody sets the key to 9: `--skip-conflicts` writes the
  value before the session over it.
- The session's last command is a `dd` that writes `a.conf` for 4 s after
  its open: exit 3 for the session's own write.
- `a.conf` replaced (`sed -i`) while the silent process runs: a conflict
  before and after the stop, the edit is kept.

The texts "the session did not end cleanly" and "the session crashed" in
these runs are wrong too: the supervisor was alive.

### The session's end in one file (phase 3 step 7)

Built, in the supervisor, the binary and `rollback.sh`:
`docs/rollback.md` -> The session's end (the table), `docs/events.md` ->
The session's end state. The third and fourth review and a throwaway
scenario (above) had found one cause: what is known about a session's end
was spread over files that belong to runs, and the check before the stop
judged by the session's last event. `rb-left` shows both on 658e291: with
a process left running, somebody's edit was overwritten without a word
(exit 0), also when that process ended by itself first.

**Why L, not the last event** (rows 3, 10 to 12; a throwaway scenario on
hg-deb13, 6.12.118, the code as it is, a process left running each time):

- A process left behind logs events on another file; somebody edits a
  file of the session. The last event is later than the edit, so the
  check sees no conflict: exit 0, the edit is overwritten without a word.
- The session's last command writes a file for 4 s through one open file.
  Its open is the last event, so the check takes the session's own file
  for somebody's edit: exit 3. The line would make that permanent.
- The session edits a file and starts a daemon within the clock's window:
  the same.

So the supervisor records L: the time, the processes left, what they hold
open for writing, and a snapshot of units, kernel parameters and network
as at a checkpoint (41-55 ms for the three, only in a session that leaves
processes).

Rows 10 to 12 (units, kernel parameters, network) need no judgment on
file: a snapshot at L, and per object the end snapshot instead where a
process left running changed it since. Before that, a session that set a
kernel parameter and left a process running was refused (exit 3) though
nobody changed anything, and after the stop somebody else's value was
taken for the session's and overwritten (`rb-left-state`). The snapshot is
taken before L, not after: an edit in between must not count as the
session's.

Two older defects of `rollback.sh` and the binary came up with it:

- **`rollback.sh` lost its newline** (since the network step, v0.1.0-alpha.1
  included): a network object's label was stored in `NL`, which holds the
  script's newline. In a session that changed a network object every loop
  over lines failed afterwards. Seen (`rb-net-units`): a unit the session
  enabled stays enabled ("its links changed after the session"), files
  with several xattrs are skipped ("xattrs changed after the session"),
  then the script never ends (a loop that takes no line off its list,
  100 % of a CPU).
  Shell variables are global, so this is a class: of the script's 742
  names 173 are assigned by more than one function, and an analysis (who
  assigns a name, calls something that assigns it too, and reads it
  afterwards; generated data functions included) gave 61 places, all
  read. The others are results read right after the call that sets them,
  counters shared on purpose, or saved around the call (`UR`); `NL` was
  the only one somebody expected to keep. A unit test in `script.zig`
  fails when the generated data and the script set the same name, but
  for eight listed with their reason.
- **`--skip-conflicts` stopped (exit 3) with something left to do**: the
  binary when only units or kernel parameters were left besides the
  conflicts, `rollback.sh` for units. Network objects were counted in
  both (`rb-skip-only`: every pair of kinds).
- **A second `rollback.sh` restarted a service**: the decision on
  directory times is on record now, so a rerun sets them again after the
  units' links changed them, and the script took that for a file step.
  Times are no reason for a restart, as in the binary (`rb-units`).

A run on 2026-12-22 was cut on all three test machines at once: the
provider froze the VMs from about 15:22 to 15:34 UTC (one gap in all three
journals, `jbd2` blocked for minutes, a soft lockup on hg-u24). What it
leaves in a fingerprint until the next boot: `kernel.tainted` 16384,
`kernel.hung_task_detect_count`, `kernel.hung_task_warnings`. Not a leak
of a scenario; the exit code of a cut run says nothing, only its
`summary` line does.

The content's hash is part of an object's line, up to the session's copy
limit. The pass of row 6 runs in the early boot part (75 s): to be measured
cold, after a reboot, on a session with a real apt full-upgrade; above
15 s on any target: stop and ask.

**A `sleep 1000000` left on hg-deb13**: the keeper of a test
connection's stdin (`tn_bg`, `tn_bg_tty`). Every path of a scenario kills
it but one: the scenario's shell killed by SIGKILL (`timeout
--kill-after`, a run cut with the machine frozen), then no cleanup runs.
Reproduced so, by both functions; that it was the case then is not
proven. Clients and keepers now die with the scenario's shell
(`setpriv --pdeathsig KILL`), and `procleft.py` names a scenario that
leaves a process.

**A generator** checks the table: random sequences with a printed seed (the
session writes, a leftover writes with and without an open fd, somebody
edits, the leftover ends or is stopped, the supervisor is killed, a run
is refused, interrupted or skips, a later boot, the binary or the
script, full or `--to N`), at least 300 per target. After each: an edit
made after L to an object that was not reachable survives everything
but `--force`; with L or `final` events the session's own change is
never a conflict; an object gets the same verdict from every later run;
the dry run and the real run agree except where the dry run says
provisional. It must find the known defects on the code before the
design. A violation without a row in the table stops the work.

What it accepts as a conflict of the session's own change is computed per
sequence, not excused in general (row 5 and 3b, a supervisor killed):

- the ctime is within the clock window of the session's last event (three
  coarse ticks and 1 ms: 4 ms at 1000 Hz, 13 ms at 250 Hz);
- later than that, only for the object of the last event itself, up to the
  kill (the write that was under way: the event's sync lies between the
  event's time and the write; 8 ms seen on hg-u24), and for a file the
  session's command keeps writing through one open file (no event);
- a kernel parameter or link with no snapshot at L nor at the end.

The general excuses it had before ("the supervisor died before L", "a
write in the last 0.5 s") hid two defects, both fixed (`rb-left-state`,
`nol` and `nete`): a rollback that stopped the leftovers of a session
killed before L took the end snapshots, but judged a kernel parameter as
"unknown" in the same run (a conflict; the next run knew it); and
`rollback.sh` did not name a link the leftover changed with no snapshot
at the end (row 11: left, and said), nor in a dry run why the network is
left at all.

**The generator's regression seeds** (`rb-end-gen`): every sequence that
ever ended in a violation, defects first. They hold as long as
`gen-end.py` draws from its random numbers in the same order. Checked by
running them on old code: 19 of the 22 of real defects break a rule at
c865b5c; six at 62c6d91. The program must be called `hostgraph`: a
rollback recognizes a live supervisor by that name, and with another one
takes it for dead (`gen-end.py` refuses it).


A trap met while reproducing: a scenario-like script whose cleanup hook
failed left two pending markers and three writer processes on
hg-sandbox (removed; the markers would have been resumed at the next
boot).

### Identity by proof: numbers (phase 3 step 7)

`test/bench/full-upgrade.sh`: a real `apt-get full-upgrade` in a chroot
copy of the machine's own system (no service of the host restarted, no
boot loader touched), the same upgrade for every run; before = a451c79.
"Found": from the reply to a create to the look that found its object.

| Machine | Packages, objects made | Before | After | Found p50 / p99 / max |
|---|---|---|---|---|
| hg-sandbox, 7.0 | 159, 70 628 | 415.5, 428.5 s | 426.1, 405.3 s | 0.13 / 1.5 / 21.8 ms; 0.10 / 1.6 / 17.8 ms |
| hg-u24, 6.8 | 117, 48 791 | 257.8, 255.9 s | 258.6, 274.4 s | 0.11 / 1.2 / 15.9 ms; 0.12 / 1.2 / 13.3 ms |
| hg-u24, 5.15 | 117, 48 779 | 272.6 s | 266.4 s | 0.14 / 1.2 / 9.1 ms |
| hg-deb13, 6.12 | 17, 4 308 | 44.0, 43.1 s | 42.4, 43.6 s | 0.17 / 1.6 / 9.4 ms; 0.12 / 1.7 / 16.4 ms |

The runs of one binary differ by up to 6 % (hg-u24, after: 258.6 and
274.4 s), more than before and after differ; a cost under that is not
excluded. The supervisor's own time for the notifications: 162 and 163 s
before, 167 and 175 s after on hg-u24; 248 and 258 s before, 254 and
244 s after on hg-sandbox. The `untracked` ones (4 and 2) are creates that failed.
5.15: one pair of runs (179 and 170 s for the notifications).

**tmpfs without birth times (5.15)**: `/run/nologin` made by a session
could not be proven its own and stayed (`rb-run-login` failed on 5.15).
A tmpfs mount numbers its inodes from one counter in the order they are
made: 3 000 creates of four kinds between two `O_TMPFILE` probes, and
5 000 with the create on another CPU: all in order; the probe does not
change the directory's mtime.

### The pass that judges a session without `final` events, cold

A real `apt full-upgrade` in a session, made one whose supervisor was
killed (no `final` events, no end snapshots: every object is judged),
rolled back complete under `MemoryMax=512M`, `MemorySwapMax=0`, nothing in
the page cache (`test/bench/rollback-large.sh`, a new snapshot of the
session per run). Limits: judging 15 s, start to first change 30 s.

| Machine, kernel | Objects, steps | Judging | First change | Whole | Peak rss | Exit |
|---|---|---|---|---|---|---|
| hg-sandbox, 7.0 | 63 141, 105 078 | 8.9 s | 24.7 s | 463 s | 496 MB | 0 |
| the same, one CPU (*) | | 10.4 s | 26.7 s | 475 s | 498 MB | 0 |
| half of it (*) | 24 335, 55 760 | 3.75 s | 9.4 s | 213 s | 297 MB | 0 |
| hg-u24, 6.8 | 46 085, 73 313 | 6.5 s | 16.1 s | 314 s | 448 MB | 0 |
| hg-u24, 5.15 | the same | 6.6 s | 17.7 s | 306 s | 436 MB | 0 |
| hg-deb13, 6.12 | 3 734, 7 448 | 1.0 s | 2.7 s | 29 s | 107 MB | 0 |

Before: judging 32.7 s, first change after about 2 minutes, 2.2 to 2.7 GB
(hg-sandbox). No step skipped or failed in any run. Half the objects take less
than half the time: it grows linearly. Measured at 28b7f2c; the rows with
(*) once, on an earlier tree of the same design (there hg-sandbox took
8.4 s, 24.3 s, 469 s). One earlier run on hg-u24, 6.8, ended with exit 4:
the session's own boot, no end snapshot of the network, and one program of
the upgrade (`landscape-sysinfo`) opened a netlink socket, which counts as
network activity; after a reboot the network is not compared.

*`rollback.sh` on the same session* (time and memory only; nothing was
changed for it): it checks the whole plan step by step before its first
change. hg-sandbox, half of it (55 764 steps): first change after 4 h
20 min (3.6 steps checked a second), then
2.7 steps carried out a second; stopped by hand 10 minutes later at 1633
steps done, about 6 more hours left at that rate; 288 MB rss, 1.26 GiB peak
of its unit (page cache included). hg-u24, 6.8, all of it: stopped by hand
after 3 h 31 min at step 12 600 of 73 313, no file changed yet, rss 426 MB,
about 6 more hours of checking left. Without the binary a session of this
size is not rolled back in a useful time.

*What it was.* (1) `resolve()` went through every earlier step for each
path: quadratic. Steps are found by path now; the old one is the oracle of
a unit test (random put, gone, move, swap). (2) One small file after
another: several threads read and hash, one judges in the old order
(`src/rollback/hashpool.zig`). (3) The check of the plan read every file a
second time; it takes the hash of the pass before it if device, inode,
size, mtime and ctime are the same and the ctime is older than 2 s. A step
still reads its file itself before it acts. (4) Memory: every rebased path
stayed in the run's arena, the logs were held whole, once per reader; the
log is mapped now, once. The kernel may drop its pages, so peak rss is near
the limit where the limit is, and about 400 MB of it is needed.

*A real boot with it pending* (hg-u24, 6.8, 73 167 steps; the machine
crashed by sysrq before the units), 3 min 53 s from the crash to the end:

| Time | What |
|---|---|
| 23:25:13 | the crash |
| 23:25:25 | early part starts; judged after 4 s, first change after 13 s |
| 23:26:41 | early part out of time (75 s) at about step 29 500, leaves the rest |
| 23:26:50 | `multi-user.target`; the late part goes on |
| 23:28:31 | files back, reboot requested |
| 23:28:41 | clean boot: early part skipped (it had timed out) |
| 23:29:06 | done: 73 130 steps, 37 already done, 0 failed, 58 172 paths verified |

### The review before the step 7 matrix (changes since e5c688e, at cba3f7f)

Eight findings, each checked in the code. Fixed, each with a test that
failed first:

1. A full rollback after an incomplete `--to N` that died between its
   first `meta.json` and `from.jsonl` was resumed as if nothing had gone
   before it; what `--to N` had left out stayed (`rb-incomplete`, `dies`).
2. A network object left as it is because its state at the session's end
   is not known was named by the dry run only (`rb-left-state`, `nete`);
   the JSON report has it as `unknown`. The exit code stays 0 (open
   question, Known gaps).
3. A process that made a change while the snapshots at L were taken and
   ended before the walk was in no list (`snap_pids` in `left`; unit test
   "what the session left running can reach").
4. A directory on a moved path that is a symlink by now ended the whole
   rollback, also a first one, in the batches (`rb-incomplete`, `sym`).
6. After an exchange that stays in effect, `from.zig` lost where its two
   names were (unit test "follow: an exchange that stays ...").

Not fixed: 5, 7 and 8 have one cause (Known gaps, "Could not look").

### A rollback after an incomplete one (phase 3 step 7)

**Rule** (the maintainer's): every step of the earlier rollback R (to
checkpoint N) is either *done*: its object is expected as R left it; or
*not done*: its object is expected as the session left it (its line in
`end_state`, or its `final` event), and what the step was to undo is part
of the new plan. One plan, straight to the target T; R is not run again.
An interrupted R is resumed first, as now.

How it works: `docs/rollback.md` -> Chains (`src/rollback/from.zig`; what
stayed in effect is in the new rollback's `from.jsonl`). The cases, as
written down before it was built; all of them follow from the rule:

"By the rule" below: done, expected as R left it; not done, expected as
the session left it, in the new plan. B: R ended by the binary, S: by
`rollback.sh` (`completed`), where that differs.

| What | R's step is done if | Then | Not done: what the new plan does | Follows |
|---|---|---|---|---|
| a file's content and metadata | the file is as at N (all that a rollback compares) | expected as it is now; goes on to T | the events after N stay: restored straight from the session's end to T, with the original of T | yes |
| changed by somebody after R (or while R was interrupted) | it is not as at N | - | the file differs from what the session left: a conflict; `--force` puts T back | yes |
| not saved at checkpoint N | never (R cannot force it) | - | `--to N` again: the same conflict. Full: the session's original is there, the events after N stay, it is restored | yes |
| made after N | the session's object is gone from where it is | not in the plan | its create stays: removed, or named as a conflict. Before: left without a word | yes |
| made after N, never provable (no identity), or in a class never restored | no step: R left it and named it | - | stays in effect: named again | yes |
| removed after N | what is there is the original of N | the copy R made is the object from now on | recreated with T's original, or nothing if it was made after T | yes |
| a rename after N | the object is at its old name, not at the new one | the rename is dropped | stays: everything beneath is expected at the session's name, and moved back once | yes |
| ... that replaced another object, only one half done (moved back; the replaced one could not be put back) | per half | the move is dropped | the replacement stays, as a removal of the replaced object at that name | yes |
| something skipped beneath a directory whose rename R undid | - | - | it is at the directory's old name now: looked for there. Before: `--to N` again said "already done" and "finished", and the file stayed (found by hand, `hostgraph` 000f546; v0.1.0-alpha.1 too) | yes |
| hard links | each name by its own step | as files | the names left are the session's object | yes |
| directory times | the directory has the times of N | expected with the times R left (B: R's `final`; S: now, if its ctime is before the script's end) | expected as the session left it; R changed its entries, so its times are kept, and the report says so. Never a conflict | yes |
| packages | their files and dpkg's database are file steps; R leaves them all or does them all | as files | the whole part stays: files and database from the session's end to T | yes |
| package files not saved, in a kept .deb | R `--to N` cannot take them (`ext` is for a full rollback) | - | full: taken from the .deb | yes |
| units: active state, enablement | the unit is as in the snapshot at N | expected so | expected as in the session's end (or L) snapshot; the units are those named anywhere after T | yes |
| a unit in a third state (R's own start failed) | no | - | neither: left as it is and said, as after any rollback | yes |
| kernel parameters, written or changed outside | the value is the one at N | expected so | expected as the session left it; else a conflict | yes |
| network objects | the object is as in the snapshot at N (or as absent there) | expected so | expected as in the end (or L) snapshot; else a conflict. Taken per object, a table as a whole | yes |
| after a reboot | - | - | units: enablement only; kernel parameters and network: reported, nothing to do (own rule) | yes |
| R to N again (the same target) | the same | - | the same rule with T = N: the plan is what is left. A finished R: as now ("nothing to do") | yes |
| a chain (R1 to 5, R2 to 3, full) | each R by its own `from` | - | what stayed in effect after R1 and was not done by R2 | yes |
| S, incomplete, keeps no record of what it skipped | the host says it | file times after the script's end are not R's | the refusal goes | yes |
| `rollback.sh --to N` run by hand (no rollback transaction) | nobody knows that it ran | - | not this case: as documented (Chains), its changes are changes after the session: conflicts | unchanged |

What the building showed (`rb-incomplete`, `rb-incomplete-sh`):

- **Units, kernel parameters and network are not in `from.jsonl`.** Each
  is judged at every start: as at the earlier rollback's checkpoint, or
  as the session left it. A resume finds the same, unless somebody
  changed the value in between; then it is a conflict, or a unit left as
  it is.
- **A hard link's name that `--to N` made anew is a file of its own.** The
  full rollback after it did not know that file: the name kept N's
  content without a word, also after a `--to N` without exceptions.
- **A path saved at its first change and over `--max-copy-size` at a
  later checkpoint** was "original not saved" for a full rollback too,
  which has the original.
- **An event with `seq` 0** is the first of a log: "after checkpoint 0"
  must include it.
- A `final` is not written for a step that was left out; a run whose only
  steps left are conflicts ends with exit 3 and changes nothing.

**Never resumable**: (1) a rollback of a crashed session, interrupted by
v0.1.0-alpha.1 after its first change: no E (`docs/rollback.md` -> The
session's end, row 9); the message names the version that can finish it.
(2) One whose session cannot be read any more (`meta.json` or
`events.jsonl` damaged or removed). A rollback that needs a person, or
waits for a disk or a lock, is resumable.

### Hostgraph's own files that cannot be read

Built (`src/own.zig`, `src/pending.zig`; `try-unread-*`, `rb-own-files`,
`rb-end-unread`,
`rb-external` 4b). **Rule** (the maintainer's): only `ENOENT` means absent. Damaged content
and a directory that cannot be listed are errors like a failed read. By
hand: stop, name the file and the errno. Unattended: a file of *another*
transaction never stops the run; what it could have said is unknown, the
object is a conflict under D17, the report names the file. A file of
*this* session or of its own rollback: tried again for up to 30 s, then
`rollback.sh --pending` ("the script" below), as when the binary is
missing; without a script `needs_person`.

At boot and not at boot are the same row unless it says otherwise: at boot
"unattended" is the early and the late part, else the watcher, the
backstop or `rollback --unattended`.

| File | Who reads it | What is decided from it | By hand | Unattended | Follows |
|---|---|---|---|---|---|
| another transaction's `meta.json`, `events.jsonl` | rollback: earlier rollbacks, later transactions that changed the same objects, running sessions | whose change an object's state is; whether a session still runs | stop | goes on: the objects it might have touched are conflicts (access objects forced, the rest skipped), the file named. A running session is seen by its cgroup. If its pending marker names this session it is this session's own rollback: next row but one | yes |
| the same, at a session's end | the risk zone's `external` events (`concurrentPaths`) | whether an outside change belongs to the other transaction | - | no rollback: the change is recorded and not attributed, so never restored; the reason in the event | yes |
| this session's `meta.json`, `events.jsonl`, the snapshots (units, kernel parameters, network), `end_snapshots` | rollback, dry run, `--script` | the plan | stop | again for 30 s, then the script; none: `needs_person` | yes |
| this session's `end_state` | rollback, rollback.sh | what is the session's | stop | damaged counts as unreadable. Again for 30 s (the early part leaves it to the late one), then the binary goes on without it: nothing judged anew, nothing written to it. `final` events and nothing left running: by those events, directory times kept, said. Else what the session left is not known: an object that is not its original is a conflict (access objects and the network forced, the rest skipped), the file named, exit 4 | decided |
| its own rollback's `meta.json`, `events.jsonl`, `from.jsonl` | a resume, `recover` | what is done, the conflict choice, whether it finished | stop | as above. The script takes the marker's word that this rollback is pending when it cannot read the `meta.json` either | yes |
| the list of `tx/` | finding this session's own rollbacks | whether there is one to go on from | stop | as above | yes |
| `completed` | `list`, a resume | that a script finished the rollback | said | present is enough: finished, its exit code unknown, said | yes |
| at boot: `early`, `files_done` | both boot parts | whether the early part may run | - | left to the late part | yes |
| at boot: `stepped` | the reboot rule | whether this boot changed something | - | taken as "it did" | yes |
| at boot: `rebooted` | the reboot rule | how many reboots were made | - | no reboot (it could be a loop): files put back, then `needs_person` | yes |
| the lists `pending/`, `armed/`; a marker in `pending/` | `recover`, `list`, the watcher | what waits | stop | again for 30 s. Then an error of the unit: nothing names a script to hand over to. A damaged marker's name is the rollback's txid: looked for in the default state dir | yes |
| a marker in `armed/` | the watcher, the backstop, the boot, `confirm` | whether a `try` waits, and until when | `confirm` goes by the `armed` record too; both unreadable: refused, it is being rolled back | only `ENOENT` is "not armed". Its name is the txid and the `armed` record in `try.jsonl` has the times (default state dir); both unreadable: roll back | decided |
| a `try`'s `decision` | the watcher, the backstop, the boot, `confirm`, a person's rollback | whether the `try` was confirmed | stop | below | decided |
| a `try`'s `try.jsonl` | the watcher (at its start and while it runs), the backstop, `confirm` | the clock, the root's exit, the login | `confirm` works by the marker and the log | below | decided |
| a `try`'s `checks` | the watcher, `confirm` | what must pass | `confirm` refuses, names the file and says when it is rolled back | the clock goes on as it was; no checks run, said once | decided |

**`decision` unreadable** (it exists; `ENOENT`: nobody has decided). Tried
again for the bounded time, then *all* the evidence is read again (a
`confirm` that has just linked its decision needs a moment for its record
and the marker), in this order:

1. a pending marker of its rollback: roll back;
2. `try.jsonl` says `confirmed`: keep; `expired`, `requested`,
   `check_failed`: roll back;
3. neither, and the armed marker is there: roll back;
4. no evidence and no armed marker: nothing runs unattended.

For that `confirm` may say "it will not be rolled back" only when its
record or the removal of the marker is durable. Neither: it says that the
decision is written but could not be secured and that the change may still
be rolled back, and does not exit 0.

**`try.jsonl` unreadable**: one full `--confirm` period from now, said on
the terminals and in the journal, *once*: the deadline goes into the armed
marker (temp file, sync, rename, directory synced), the first one stands,
nothing cancels it; the watcher, the backstop and `confirm` read it there.
It cannot be written: roll back now. The same in a running watcher, which
learns of the root's exit only from `try.jsonl`. `confirm` judges the login
by the last change in `events.jsonl`; if it cannot, there is no extra
time: roll back at once, since a period nobody can use only prolongs the
outage.

One reader with three answers (there, absent, error), one new field in the
marker, no other new state.

Found on the way (the review since 944866e and the runs of the new
scenarios):

- **Two devices with one UUID.** `/dev/disk/by-uuid/X` leads to one of
  them, and any udev `change` event may move it to the other (seen with a
  loop device and a device-mapper target on it: `udevadm trigger -c change
  /dev/loopN`). A mount's UUID was then known on one side only, recorded or
  live, and every object counted as another file. Now the mount point
  decides in that case, as in `rollback.sh` (`fsmap.sameFs`; `rb-unread`
  uuid).
- **A worker that checks a flag, then loads the futex word** can sleep
  through the wake that came between the two: `hashpool.zig` loads the word
  first. Not seen in 1000 runs of its test; with 1 ms between the loads the
  old order hangs and the new one does not.
- **A content that cannot be read says nothing about whose file it is.**
  The first version of "`--force` overrides an unreadable file" stopped
  looking there, so a file somebody had put at the session's path was
  forced away with a bad block in it, and could not even be saved. The step
  is now evaluated again with only the content unknown
  (`exec.zig` `evaluateBlind`; `rb-unread` other, move). Where only the
  content could tell a copy of the session's file from somebody's, a
  remove is a conflict that says so, never "done" (`rb-unread` copy);
  that is decided in the remove's own rule, after its guards (a check
  added behind it missed them: `rb-unread` late).
- **`/dev/stdout` is what the program's root says.** In a chroot without
  `/proc` it may be a regular file; taken for the program's descriptor, its
  original was lost (`look-limits`).
- **5.15 starts a program of its own at the first legacy iptables call of a
  boot**: `bpfilter_umh`, a child of kthreadd in the root cgroup, there
  until the reboot. Not a process a test left (`procleft.py`).
- **`unshare --boottime` of util-linux 2.39 takes no negative offset**
  ("Numerical result out of range"), so the later-boot scenarios were
  skipped on Ubuntu 24.04 as if its kernels had no time namespaces. They
  use `test/e2e/laterboot.py` (the system calls) now.
- **`openvt` leaves its child under the caller's login for a moment**:
  a `confirm` on that console before openvt has exited finds the SSH login
  above it, and says so (`try-confirm-console`, once in the matrix).
- **`rb-end-record` leg 2 was a race of the test**: its supervisor was
  sometimes killed before the session's last command was logged, so the
  change stood at the log's end and was rightly a conflict.
- **On 5.15 `drop_caches` leaves a directory's block in memory** when a
  CPU's own list of recently used blocks (buffer heads) still holds it.
  With the block's sectors turned into a device-mapper error segment, the
  directory can then still be listed: `rb-unread` stopped on hg-u24@5.15
  ("can still be read", a fault of the test). Measured on a loop image of
  4 KiB blocks (mkdir, sync, error segment, `echo 3 > drop_caches`, `ls`),
  still readable: 8 of 25; dropped twice, 12 of 25; listed on every CPU
  first (`taskset -c N ls`), 25 of 25, also dropped twice. With `blockdev
  --flushbufs` before `drop_caches`, on the mounted device or on any other
  one: 0 of 50 each. On 6.8.0-151, 6.12.118 and 7.0.0-38: 0 in every case.
  The second way a directory's block stays cached, after the shared page of
  1 KiB blocks; the flush on the mounted device drops the lists and the
  cached blocks.

### Looks the rollback swallowed

One pass over every `catch null`, `catch continue`, `catch return` (and
`catch ""`, `catch 0`, `orelse`) of `exec.zig`, `live.zig`, `endstate.zig`
and `from.zig`. A look that fails was an answer in these, and it decided
something; fixed together:

| Where | A failed look was | What it led to | Now |
|---|---|---|---|
| `foreignEntry` | an empty directory | `rmdir` fails, a failed step ends the run, the rest stays undone (`rollback.sh`: the same) | a conflict on that directory, the rest runs; `rollback.sh` skips it (`rb-unread` dir) |
| `syncTargets` | nothing to sync | `rb_done` for an action that may not be durable | the run stops as for a failed `syncfs`; only `ENOENT` is skipped (unit test) |
| `notMoved` (`nowAt`) | the move was not done | a file an earlier run left out, now elsewhere, counted as removed: "already done" | a conflict; the failed look is not remembered (unit test) |
| a session's `final` with a `reason` (`vsFinal`) | as the session left it | somebody's later change overwritten without a word | a conflict, "could not be read when the session ended"; `rollback.sh` too (`rb-unread` final) |
| `Log.finals` | absent | the same for a rollback of this rollback | the `final` has the `reason` (unit test) |
| `openBlob`, `checkBlob`, `writeOriginal` | "saved original is missing" | not tried again unattended, and the wrong word | "cannot be read (errno N)", tried again (`rb-blob`) |
| `copy` (a file restored in place) | the same, after the file was truncated | half a file, reported as skipped | a failed step |
| `Host.init`: `/proc/self/mountinfo` | no mounts | no recorded object recognised: all of them "another file" | refused before anything is changed (no test) |
| `snapshot`: a link's target | a link without a target | an original lost without saying so | `uncaptured` (no test) |
| `verify`: a removed name, a directory's times | verified; "missing" | "rolled back" for what was not checked | a mismatch, "cannot examine", exit 4 (no test) |

These decide nothing, or decide for the safe side, and stay:

| Where | Why it may stay |
|---|---|
| `sameContent` (two looks) | the conflict it could have lifted stays |
| `evaluateStep`, `evaluateBlind`, `Batch.inode` | the step itself looks and is the conflict |
| `unnamed`, `siblingSource` | a copy instead of a hard link, and the report says so (`linkNotes`); exit 4 if the session had changed the file |
| `linkNotes`, `noteGone`, `originalContent`, `decideNotes`, `tick` | text of the report only; `decideNotes`: a file moved back whose content cannot be read has no "changed after the session" note |
| `keptTimes`, `dirTimes`, `Log.parentTimes` | a directory's times stay changed, and nothing says so (times only) |
| `setXattrs` (`llistxattr`), `setFlags`, `getFsx` | `verify` compares them and reports the difference |
| `clearIA`, `iaOf` | the action after it fails with its own errno |
| `finalState`: the content's hash; `Judge.one`: xattrs, flags | recorded without them, so a later run compares size and mtime, or not the xattrs |
| `stateOf`: a link's target, xattrs, flags | they then differ from every record: a conflict |
| `desc` (`fsmap.describe`) | only out of memory; on btrfs a subvolume id that cannot be read makes the object "another file" (kept) |
| `endState`, `from.zig` `finalLines` | no line: judged by what the session left, a conflict |
| `Log.idOf` | "absent right after it was created": not proven, never removed |
| `endstate.zig` `find`, `changedSinceLast`, `supervisorLines` | a symlink on the way is an answer; "it may have"; no line, a rollback judges it |
| `holdsAction`, `from.zig` `J.parse` | logs checked for damage before; a torn last line was not durable |

### The runs after the review of step 7 (phase 3)

Every `rb-*` and `try-*` scenario (107) at e088457, 2026-12-23
15:23-18:26 UTC (17:23-20:26 Helsinki):

| Target | Kernel | Pass | Fail | Skip | Leak check | Time |
|---|---|---|---|---|---|---|
| hg-sandbox | 7.0.0-38 | 107 | 0 | 0 | clean | 96 min |
| hg-u24 | 6.8.0-151 | 107 | 0 | 0 | clean | 91 min |
| hg-u24@5.15 | 5.15.227 | 106 | 1 | 0 | clean | 90 min |
| hg-deb13 | 6.12.118 | 107 | 0 | 0 | clean | 90 min |

The red one is `rb-unread`, a fault of the test: its parts `dir` and
`final` did not run there (see "Found on the way" above).

At dc28793, which changes that test and documentation only (both binaries
identical by their SHA-256), `rb-unread` passes on all four targets, leak
checks clean, and so do the crash test's two variants, 2026-12-23
18:48-22:01 UTC (20:48-00:01 Helsinki):

| Target | `CRASH_TO=1`: crashes | Missed | Failed | `CRASH_MAXCOPY=1048576`: crashes | Missed | Failed |
|---|---|---|---|---|---|---|
| hg-sandbox | 40 | 4 | 0 | 21 | 0 | 0 |
| hg-u24 (6.8) | 42 | 6 | 0 | 21 | 0 | 0 |
| hg-u24@5.15 | 42 | 6 | 0 | 22 | 1 | 0 |
| hg-deb13 | 45 | 9 | 0 | 23 | 2 | 0 |

`CRASH_TO=1`: 13 failpoints, 20 random, 3 without the binary; the crashed
rollback is a `--to 1`, and a full rollback followed each one
(`from.zig`'s first crash test). `CRASH_MAXCOPY`: 13 failpoints, 5 random,
3 without the binary; the package's file comes from its kept .deb.
"Missed": before the rollback was durably started or after its end,
followed by another. All 256 ended with the reference's tree, packages,
units and network objects (set aside as before: 15 directories' times
without a `final`), with at most one reboot asked for. Not run:
`CRASH_STEP7`'s modes with `CRASH_MAXCOPY`.

### Step 8: the 3a Goal on all four targets

**hg-deb13.** At dc28793, 2026-12-23 22:01-23:02 UTC (24 December, 00:01-01:02 Helsinki).
Raw output: `docs/phases/step-8-transcript.txt`. All four runs of
`test/goal/try-lockout.sh` ended OK, the net fired in none:

| Run | SSH was cut | The rollback's first change | What brought SSH back | Nine kernel parameters |
|---|---|---|---|---|
| expire | 186 s (new connections) | 0.17 s after the deadline | the `try`'s own rollback, by its watcher | as before |
| confirm | not | none by itself: the state stayed 85 s past the deadline; then by hand | - | as before |
| reboot | 31 s, the reboots included | not the deadline: the first boot, 1.3 s after its kernel started, 2 min 47 s before the deadline would have come | the boot units; sshd ran in the second boot | as before |
| silent | 274 s (every connection) | 0.05 s after the deadline (the session's processes stopped), the firewall 0.26 s | the `try`'s own rollback, by its watcher | as before |

- The times of a cut are measured by a login every 5 s, from the session's
  command.
- `silent`: the loss was seen by unacknowledged output, 93.5 s after the
  last acknowledgement; keepalive and the idle limit (5 min) were not
  needed.
- `reboot`: the early part put six objects back and asked for one reboot
  before sshd started; the second boot changed nothing and ended the
  rollback. ufw loaded the restored files in both.
- The nine kernel parameters are those named in `/etc/ufw/sysctl.conf`,
  compared by hand with their values before the first run. `ufw enable` had
  changed four of them (`accept_redirects`, 1 -> 0). The script's end check
  does not look at them.

Before them, with SSH never cut:

- `REHEARSAL=1`, the same four runs: OK, the net did not fire. `reboot`: SSH
  back in the second boot, 28 s after the command. `silent`: with no cut the
  loss is the idle limit.
- The net without its wait for the late boot part, `disarm` under the lock
  (2026-12-24, hg-deb13, SSH allowed): three reboots with both stages at
  once: exactly one extra reboot each, `/etc/ufw`, `/etc/default/ufw`, the
  rules and the nine kernel parameters as before, no timer left, SSH back
  for good after 21 to 22 s. One disarm that had the lock (its `systemctl`
  slowed down) while both stages waited for it: exit 0; both stages then
  ended without doing anything: the same boot, ufw still active with its
  rules, nothing left. Output: part 5 of the transcript.
- The net's two stages at once, five reboots of hg-deb13 (script at
  11ef423, gap 2 s, both times passing during the boot, ufw enabled with
  22/tcp allowed, SSH never cut): both stages started in the same second
  each time (the first stage won the lock four times, the second once: the
  first then did nothing); exactly one extra reboot; `/etc/ufw`,
  `/etc/default/ufw`, the rules and ufw's nine kernel parameters as before;
  no timer left; SSH back for good 21 to 23 s after the reboot command.
  Real output: `docs/phases/step-8-transcript.txt`, part 4 (the last).
- The net alone (`test/goal/healnet.sh`), by hand: ufw enabled with 22/tcp
  allowed, the reboot 10 s before AT. AT passed 3 s after the new kernel's
  start; the timers started 1 s after AT and the first stage fired at once
  (`Persistent=true`). ufw's files, the rules and its kernel parameters as
  before. The second stage rebooted once, at AT + 5 min; no other boot in the
  10 min after it, no timer left; after `disarm` no unit, stamp or directory.

**hg-sandbox, hg-u24 on 6.8 and on 5.15.** The binary of 6d86062 (sha256
`c36e822dff0f782b...`), the scripts at 54c38be, 2026-12-24 15:45-16:29 UTC
(17:45-18:29 Helsinki). All twelve runs of `test/goal/try-lockout.sh` ended
OK, the net fired in none, the nine kernel parameters of
`/etc/ufw/sysctl.conf` were as before after each. Raw output: part 6 of the
transcript.

| Target | Run | SSH was cut | The rollback's first change | What brought SSH back |
|---|---|---|---|---|
| hg-sandbox (7.0) | expire | 187 s | 0.21 s after the deadline | the `try`'s watcher |
| | confirm | not | none by itself; by hand 86 s past the deadline | - |
| | reboot | 42 s, the reboots included | the first boot, 7.3 s after its kernel started (2 min 42 s before the deadline) | the boot units, in the second boot |
| | silent | 276 s | 0.06 s after the deadline (the session's processes), the firewall 0.38 s | the `try`'s watcher |
| hg-u24 (6.8) | expire | 186 s | 0.22 s after the deadline | the `try`'s watcher |
| | confirm | not | none by itself; by hand 86 s past the deadline | - |
| | reboot | 39 s, the reboots included | the first boot, 5.7 s after its kernel started (2 min 44 s before the deadline) | the boot units, in the second boot |
| | silent | 276 s | 0.06 s after the deadline, the firewall 0.36 s | the `try`'s watcher |
| hg-u24@5.15 | expire | 187 s | 0.18 s after the deadline | the `try`'s watcher |
| | confirm | not | none by itself; by hand 86 s past the deadline | - |
| | reboot | 47 s, the reboots included | the first boot, 7.1 s after its kernel started (2 min 42 s before the deadline) | the boot units, in the second boot |
| | silent | 274 s | 0.07 s after the deadline, the firewall 0.33 s | the `try`'s watcher |

- `silent`: the loss was seen by unacknowledged output each time, 93.3 to
  93.5 s after the last acknowledgement.
- `reboot`: the rollback asked for one reboot, before sshd started; the
  second boot changed nothing. The kernel's start is the journal's
  wall clock less its monotonic time at `recover`'s first line.
- On 5.15, `REHEARSAL=1` with `reboot` came first (OK, nothing cut): the
  guard (`test/crash/node.sh guard`) kept every boot of it and of the real
  run on 5.15.

**The no-IPv6 boot** (Q3; hg-u24, 6.8.0-151, 2026-12-24 16:13 UTC, same
binary): one GRUB entry with `ipv6.disable=1`, booted once, back after 16 s.
No `/proc/net/if_inet6`; `ssh.service` and `ssh.socket` active,
`ssh.socket` listens on `0.0.0.0:22` alone. A `try` with the `ssh` check:
passed before the session, at the clock's start (banner included) and at
`confirm`; every record says "no IPv6 in this kernel: IPv6 listeners not
checked"; confirmed from a new login, then rolled back by hand. The entry
removed, `grub.cfg` equal to the copy, the next boot has IPv6.

Not shown by any of it: the net healing a real lockout, a power cycle
instead of `systemctl reboot`, the net firing while a boot rollback runs.

### The matrix at 6d86062 (phase 3, after step 8 on hg-deb13)

2026-12-24, 00:50-03:57 UTC, after `rb-end-unread`, `rb-own-files` and
`rb-marker-unchanged` alone on all four targets (green):

| Target | Kernel | Pass | Fail | Skip | Leak check | Time |
|---|---|---|---|---|---|---|
| hg-sandbox | 7.0.0-38 | 167 | 0 | 0 | clean | 98 min |
| hg-u24 | 6.8.0-151 | 165 | 0 | 2 | clean | 93 min |
| hg-u24@5.15 | 5.15.227 | 164 | 0 | 3 | clean | 94 min |
| hg-deb13 | 6.12.118 | 165 | 0 | 2 | clean | 92 min |

Skipped: `file-setattr` and `xattrat` (no such call in the kernel),
`landlock` on 5.15 (ABI 1). At 11ef423 `rb-own-files` and
`rb-marker-unchanged` were red (hg-sandbox, hg-u24 on both kernels): they
looked for a message whose words had changed.

### The crash test at 6d86062 (phase 3, "Done when (3a)")

2026-12-24, 16:30-18:58 UTC, `test/crash/rollback-crash.sh all 5 3`: per
target the 13 failpoints, 5 random crashes, 3 without the binary and
step 7's 17 modes (12 of a `try`, one of them without the binary, and 5 of
the boot parts). Every crash is `sysrq b`:

| Target | Crashes | Failed | Tree identical | Finished by the binary / by `rollback.sh` | Random crash missed the rollback |
|---|---|---|---|---|---|
| hg-sandbox 7.0 | 38 | 0 | 38 | 34 / 4 | 0 |
| hg-u24 6.8 | 38 | 0 | 38 | 34 / 4 | 0 |
| hg-u24@5.15 | 40 | 0 | 40 | 36 / 4 | 2 |
| hg-deb13 6.12 | 40 | 0 | 40 | 36 / 4 | 2 |

156 crashes. A random crash that misses the rollback (it came before its
marker or after its end) is followed by one more. After the run no machine
had anything armed or pending, nor a failed unit. Not run at this commit:
`CRASH_TO=1` and `CRASH_MAXCOPY` (last at dc28793, before the last changes
to `src/`).

### The leak check sees what a `try` leaves (phase 3, "Done when (3a)")

`test/e2e/fingerprint.sh` lists what is in `/var/lib/hostgraph/armed`, every
loaded `hostgraph-try-*` unit with its state, and whether
`hostgraph-try.timer` and `.service` are active. Shown to fail, 2026-12-24 on
hg-deb13, through `run.sh` with one throwaway scenario each (not in the
repository), each removed before the next; the runner's exit was 1 each time,
and 0 with nothing planted, before and after:

| Planted | Line in the LEAK report |
|---|---|
| a marker | `+/var/lib/hostgraph/armed/20261224T000000.000Z-ffffff` |
| a transient unit that failed | `+hostgraph-try-ffffff.service loaded failed failed` |
| the timer, started | `-hostgraph-try.timer inactive`, `+hostgraph-try.timer active` |

It compares the start and the end of a suite, so it does not name the
scenario. A timer left with nothing armed stops itself at its next run, 30 s
later (`src/try/backstop.zig`): it is seen only when left in the last 30 s.

### A full shell history, and the stopped matrix at a4a011c (phase 3)

The matrix at a4a011c (2026-12-24, 19:17-20:54 UTC; the `src/` of 6d86062,
the leak check extended) went red on hg-deb13 and was stopped before
hg-u24@5.15, because `src/` had to change:

| Target | Pass | Fail | Skip | Leak check |
|---|---|---|---|---|
| hg-sandbox | 166 | 1 (`try-crash`) | 0 | clean |
| hg-u24 6.8 | 165 | 0 | 2 (`file-setattr`, `xattrat`) | clean |
| hg-deb13 | 162 | 3 (`try-confirm-idle`, `try-confirm-running`, `try-keepalive`) | 2 (the same) | clean |
| hg-u24@5.15 | not run | | | |

- **hg-deb13, the product**: `confirm` refused a login, the last change
  being "rename /root/.bash_history-78658.tmp". readline writes a history at
  its limit under a temp name (histfile.c, `history_tempname`: the name, `-`,
  the pid's last five digits, `.tmp`) and renames it over the file; the path
  table knew only the file, so the temp name was `system` and counted (D15).
  root's history there had just reached 500 lines, bash's default limit;
  Ubuntu's `.bashrc` sets 2000. A login from a second terminal, made before
  the first shell's exit, was refused the same way. Both rollbacks left the
  history as it was, also before the fix. The second finding of its kind
  (above: "chown /root/.bash_history" at 3c05740). Now the history list has a
  match of its own that takes that name too (`src/pathclass.zig`);
  `try-confirm-history` fails on the binary of 6d86062 and passes now. With
  the fix, on all four targets: it, every `try-confirm-*`, `try-keepalive`
  and `try-crash` pass, hg-deb13 with root's 500 lines as they were.
- **hg-sandbox, the test**: `try-crash` leg 3 killed the supervisor as soon
  as `pgrep -f dbus.py` matched, which the `sh -c` line itself does. A
  program of the session that had not started yet then fails ("sleep:
  Function not implemented"), all of them exit, and the watcher finds an
  empty cgroup. Shown with both programs started 0.5 s later: the old test
  fails, the new one, which waits until they run, passes.

### The matrix at 64181a8, and a test login too close to a change (phase 3)

2026-12-24 21:15 to 2026-12-25 00:22 UTC, 168 scenarios, the extended leak
check and the history fix:

| Target | Kernel | Pass | Fail | Skip | Leak check | Time |
|---|---|---|---|---|---|---|
| hg-sandbox | 7.0.0-38 | 168 | 0 | 0 | clean | 98m41s |
| hg-u24 | 6.8.0-151 | 166 | 0 | 2 (`file-setattr`, `xattrat`) | clean | 93m07s |
| hg-u24@5.15 | 5.15.227 | 164 | 1 (`try-confirm-idle`) | 3 (the same, `landlock`) | clean | 94m19s |
| hg-deb13 | 6.12.118 | 166 | 0 | 2 (the same) | clean | 92m29s |

The red one, leg g, is the test's: "this connection started within 27 ms of
the last change (step 2, truncate /etc/hostgraph-test/try-confirm-idle/g,
23:34:00 UTC): too close to tell which came first; open a new connection and
confirm again". `confirm --wait` looks every 500 ms whether the old shell is
idle; when the command writes just before such a look, the refusal comes at
once and the scenario's next login starts within D15's 20 ms. Legs f and g
share that step. Repeated 20 times on each of three machines (a copy of leg
f, sh), the time from the change to the login's start was at least 22 ms on
hg-deb13, 51 on hg-sandbox, 178 on hg-u24 6.8.

The second finding with this cause: `try-confirm` leg 1 met it at bbba7ba
(26 ms) and got a wait of its own (820c831). Now every login that runs
`confirm` waits 0.2 s first, in one place (`tn_later` in
`test/e2e/trynet.sh`): what these scenarios need is a login certainly later
than the change. The rule itself (newer, too close, older) is covered by the
unit tests of `src/try/login.zig`.

At eedc09e (the wait; `src/` as at 64181a8), 2026-12-25:

- Legs f and g as written, 20 times each on hg-u24@5.15: 40 logins accepted,
  232 ms or more after the last change (median 330, at most 706).
- Every scenario that sources `trynet.sh`, 01:05-02:28 UTC: hg-sandbox 22,
  hg-u24 22, hg-u24@5.15 22, hg-deb13 22 pass; none failed, none skipped,
  leak checks clean; 41 min per target. With the matrix at 64181a8 this
  closes 3a; no second full matrix was run.

### What `try` costs over `trace` (phase 3, "Done when (3a)")

2026-12-24, binary of 6d86062, state dir on ext4, medians. `CMD` is `true`
(15 runs; 4 with the default checks), then `cp -a /usr/share/zoneinfo`
(about 510 files, 5 runs). Not measured on 5.15. The script was a throwaway,
not in the repository.

| | hg-sandbox 7.0 | hg-u24 6.8 | hg-deb13 6.12 |
|---|---|---|---|
| `trace -- true` | 251 ms | 269 ms | 227 ms |
| `try --checks none` | 463 ms (+211) | 469 ms (+200) | 409 ms (+181) |
| `try --checks units` | 512 ms (+261) | 524 ms (+255) | 424 ms (+197) |
| `try`, default checks | 572 ms (+321) | 553 ms (+284) | 514 ms (+286) |
| `trace -- cp` | 429 ms | 389 ms | 343 ms |
| `try --checks units -- cp` | 670 ms (+241) | 671 ms (+282) | 613 ms (+270) |
| of it: `armed` record to the watcher's | 102 ms | 95 ms | 110 ms |
| `confirm`, default checks | 327 ms | 321 ms | 372 ms |

- The cost is one at the start, 0.2 to 0.3 s, not one per event: a
  workload of 510 files pays the same. About half is the wait for the
  watcher (`systemd-run`, its first record).
- Checks: `ssh` 32 to 55 ms per run, `units` 23 to 29 ms before the
  session, under 1 ms after it.
- The watcher while nothing happens: 56 to 66 ms of CPU in 29 s (0.2 % of
  one CPU), 0.5 MB of memory, at most 2.1 MB.

### The runs that close step 7 (phase 3)

The matrix at 09fdb80, the first green one since e5c688e:

| Target | Kernel | Pass | Fail | Skip | Leak check | Time |
|---|---|---|---|---|---|---|
| hg-sandbox | 7.0.0-38 | 166 | 0 | 0 | clean | 94 min |
| hg-u24 | 6.8.0-151 | 164 | 0 | 2 | clean | 88 min |
| hg-u24@5.15 | 5.15.227 | 163 | 0 | 3 | clean | 89 min |
| hg-deb13 | 6.12.118 | 164 | 0 | 2 | clean | 87 min |

Skipped: `file-setattr` (file_setattr) and `xattrat` (setxattrat) where the
kernel has no such call, `landlock` on 5.15 (ABI 1). The run before it, at
690823b, had two red scenarios, both faults of the tests:
`try-confirm-console` on hg-sandbox (openvt had not exited) and
`net-events` with the leak check on 5.15 (`bpfilter_umh`); see "Found on
the way" above.

`test/boot/end-record.sh` at the same commit, on all four targets (on
5.15 every boot of the run on that kernel, by the crash test's guard):
passed. The sessions' boot over; the binary, `rollback.sh --pending` after
a kill between the two steps, and the boot units after a crash there: one
object judged, nothing skipped, the tree as before the session.

Step 7 in full at bc6dc43 (documentation only since 09fdb80), 2026-12-23
11:24-14:37 UTC (13:24-16:37 Helsinki), 13 failpoints, 20 random, 3
without the binary, 17 try and boot modes:

| Target | Crashes | Failed | By the binary at boot | By `rollback.sh` | Ended before or after the rollback |
|---|---|---|---|---|---|
| hg-sandbox | 57 | 0 | 49 | 4 | 4 |
| hg-u24 (6.8) | 58 | 0 | 49 | 4 | 5 |
| hg-u24@5.15 | 53 | 0 | 49 | 4 | 0 |
| hg-deb13 | 55 | 0 | 49 | 4 | 2 |

Every one ended with the reference's tree, packages, units and test
network objects. Set aside, as before: the times of 15 directories without
a `final` (Known gaps). At most one reboot was asked for. A random crash that missed the rollback is
followed by another; the one `try-dec-confirmed` per target rolls nothing
back at boot, as it must. The real output: `docs/phases/step-7-transcript.txt`.
Not run: `CRASH_TO=1`, `CRASH_MAXCOPY`.

### A closed connection under sudo (phase 3b, step 9a)

What the four targets have as `sudo` (hg-u24 the same on both kernels):

| Target | sudo |
|---|---|
| hg-sandbox | sudo-rs 0.2.13 (0.2.13-0ubuntu1.2); sudo 1.9.17p2 is installed too, not the default |
| hg-u24, hg-u24@5.15 | sudo 1.9.15p5 (1.9.15p5-3ubuntu5.24.04.4) |
| hg-deb13 | sudo 1.9.16p2 (1.9.16p2-3+deb13u5) |

All three run the command on a terminal of their own (`hostgraph` <- sudo <-
sudo <- the login's sshd). When the SSH connection closes, sudo 1.9 closes
that terminal, so the shell's read fails. sudo-rs keeps it open and sends
SIGHUP to its command alone, the supervisor, which ignored it: the shell, a
command in it and `try -- CMD` ran on, no clock started, `begin` stayed open.
Reproduced with the real binary on hg-sandbox (`try-sudo` legs a, b, c, f, g).
The supervisor now passes the hangup on to the session's root.

- **Setting a signal to SIG_IGN discards a pending one**, blocked or not. One
  that arrives while it is ignored and blocked is queued, and a signalfd
  delivers it (5.15 to 7.0); one only ignored is dropped. So the supervisor
  blocks SIGHUP, together with SIGCHLD, before `clone3` and never ignores it:
  none is lost from then on. Under nohup it stays ignored and is not blocked.
- **The tools the supervisor starts inherit SIGHUP blocked**, and keep it so:
  none is started with another mask, and `systemctl`, `nft`, `iptables-save`,
  `ipset`, `ip`, `dpkg-query`, `dpkg-deb` and `apt-get` with their children
  neither unblock it nor change what it does (strace; 7.0, 6.12, 6.8).
- **The command's signals are the caller's** (the maintainer's rule): the child
  no longer resets dispositions and mask. All that reset could undo was what
  the caller had chosen, since the supervisor sets its own after `clone3`:
  `nohup hostgraph trace -- CMD` lost its nohup. `sighup` compares `SigIgn`
  and `SigBlk` of the command with and without hostgraph.
- **With SIGCHLD ignored the kernel reaps our children** before we can wait for
  them, and `trace` refused with a false "missing:
  SECCOMP_USER_NOTIF_FLAG_CONTINUE". `main` sets it to its default, which the
  command then has too.
- **One SIGHUP more is nothing new for a command**: a plain hangup of a login
  shell on a terminal already sends its foreground command two (hg-u24, bash:
  one from the shell, one from the kernel when the shell exits).
- `ssh -t HOST hostgraph trace -- CMD` without sudo: the supervisor leads the
  terminal's session, and the kernel sends the hangup to the leader only. CMD
  now gets it too, as `ssh -t HOST CMD` would.
- Measured by `try-sudo` with the fix, on the four targets: the exit clock
  starts 13 to 25 ms after the close (a, b, c); after a silent cut the loss
  clock starts by keepalive after 49.5 to 49.7 s, so the login's socket is
  found through both sudos (before the fix, sudo-rs: 49.7 s). Before the fix
  on hg-sandbox: no clock 5 s after the close, `begin` still open after 15 s.

### The nf_tables generation, and commits a killed supervisor did not log (phase 3b, step 12)

**How many commits are lost** (hg-sandbox, a private namespace, before the
change): `kill -9` of the supervisor right after `nft -f` returned. Idle, it
had logged 50 of 50 commits. Busy saving originals, it had logged 0 of 50.
The netfilter socket was in the log 100 of 100 times: that event is written
before its syscall continues, a commit's only when the supervisor reads its
message.

**A socket without a commit is no sign**: `iptables-nft-restore` commits once
per table from one process, so its first commit in the log hides the missing
second one (`rb-net-crashed` leg 9).

**The generation is** (`NFT_MSG_GETGEN`; the same on 7.0, 6.8,
5.15 and 6.12):

| What | Generation |
|---|---|
| a new network namespace | 1 |
| `nft -f` with a table and a chain, one file | +1 |
| `nft add chain` for one that exists | +1 |
| `iptables-nft -A` | +1 |
| `nft list ruleset`, `iptables-nft -L`, `iptables-nft-save` | 0 |
| `nft -c -f`; an `nft -f` that fails; an empty one | 0 |
| `nft add table` for one that exists; `flush chain` of an empty chain; `iptables-nft-restore` of empty tables | 0 |

Asking for it loads `nf_tables`, so with the module not loaded nobody asks:
it is 1, as in a new namespace. Unloading the module starts again at 1; an
end below its start counts as not known.

**The case a gap does not show by itself**: when the listener's buffer
overflows (`ENOBUFS`), a commit can be cut. Its `NEWGEN` arrives, some of its
objects do not: the generation would be in the log, the object not. So after
an overflow no commit is logged until the buffer was empty and one more commit
has gone by. The log then lacks those generations: a gap.

**Namespaces**: `SO_NETNS_COOKIE` (5.14) works on all targets as root.

**A netfilter socket needs the supervisor.** `iptables-nft-restore` opens
another one when it loads a match (`tcp`), and hangs in `socket()` when the
supervisor is stopped; a test that stops it lets the match load before.

**A finished session of v0.1.0-alpha.1** (no generation, no cookie), rolled
back in its namespace on hg-deb13 by this version and by the one before: the
same report, exit 0, the network as before the session, a foreign chain added
afterwards left.

**nf_tables not loaded at the start** (a fresh server without a firewall):
nobody listens until the session's first netfilter socket, so what others
committed before it is in no log. With 18b8387 a rollback took such a table
for the session's and removed it (legs 15). Now that socket's event has the
generation. (7e14a40 also logged the tables there at that moment as others'.
That widened the hole of the next paragraph, and is gone.)

**An incomplete log proves nothing about who changed the firewall.** Until
step 12's last fix, an object that only foreign commits explained was
`external` also when the log lacked a commit. Another process makes `table ip
filter` with an INPUT chain (logged); the session adds `tcp dport 22 drop`
to it, and the supervisor dies before it logs that. An unattended rollback
left the drop and ended with 0; by hand the chain was not named. Now such an
object is `unexplained` (`docs/rollback.md` -> The generation; legs 17 and 18
of `rb-net-crashed`, red before on hg-deb13, hg-sandbox and hg-u24 6.8).

**nf_tables built into the kernel**: `/sys/module/nf_tables` does not exist
then, and every snapshot said "not loaded (no rules)". `modules.builtin` of
the running kernel names it (`kernel/net/netfilter/nf_tables.ko`). None of
the test machines has it built in; legs 16 make one with a tmpfs over
`/sys/module` and a bind-mounted `modules.builtin`.

### The runs of step 12 (phase 3b)

79 scenarios, chosen for the network (`net` in the name, `trynet.sh`), a
killed supervisor, `--unattended` and exit 4, with the `src/` and `test/` of
step 12's commit, on the four targets:

| Target | Passed | Red | Skipped | Leak check |
|---|---|---|---|---|
| hg-sandbox (7.0) | 79 | 0 | 0 | clean |
| hg-u24 (6.8) | 79 | 0 | 0 | clean |
| hg-u24 (5.15) | 79 | 0 | 0 | clean |
| hg-deb13 (6.12) | 79 | 0 | 0 | clean |

Not run: the other scenarios, the crash test, the boot tests.

Red in the first pass, on an earlier state of the change:

- `rb-end-gen` (hg-deb13, seed 30145), a fault of the change: with nothing
  left running that touched the network after L, a link known at L became a
  conflict. Fixed in `src/net/end.zig`; the seed is among the fixed ones.
- `rb-left-state` (hg-sandbox) asserted the rule before step 12; adapted.

`rb-net-crashed` against the version before step 12 (hg-deb13): every leg red
except 12, a foreign commit while the end snapshot is taken. That one is red
with step 12 but without the listener's last drain: it guards the drain.

### A reset right after a session (phase 3b, step 12a)

**What the disk has.** ext4 allocates a file's blocks at writeback (up to
30 s after the write); its name, size 0 and times are in the journal at the
next commit, which any fsync on the filesystem causes, so also our log's. A
reset within that time leaves the name with size 0. The log, synced, had the
full content's hash.

**The real reset** (hg-sandbox, 7.0; `apt-get install nginx` in a session,
`echo b > /proc/sysrq-trigger` when hostgraph returns, rollback after the
boot; `test/crash/reset-session.sh`):

| Version | Rollback | Exit | Left |
|---|---|---|---|
| before step 12a | by hand | 3 (104 conflicts, 1 can be forced) | nginx, whole |
| step 12a, 3 runs | by hand | 0, 0, 0 | nothing |
| step 12a, 3 runs | `try`, by the boot units before its deadline | 0, 0, 0 | nothing |

**The same without a reset** (`rb-reset`, all targets): the image of a mounted
ext4 (`commit=300`), copied, is what a boot after a reset finds; mounting the
copy replays its journal. A session cut by the reset itself rolled back
before the change too.

**What the sync costs** (hg-sandbox, `strace -T`, 3 runs each):

| Session | Whole session | `syncfs` at its end |
|---|---|---|
| `apt-get install nginx` | 7.2-9.7 s | 0.09-0.10 s |
| 500 MB of new files | 4.9-5.0 s | 0.53-0.73 s |

**A sync that cannot finish**: a filesystem frozen beneath the session's keeps
the supervisor in `syncfs`, uninterruptible: SIGKILL ends it only afterwards.
The unattended rollback then defers with exit 5. A frozen filesystem also
blocks every other `sync` on the machine, so that leg of `rb-reset` runs last.

**`syncfs` needs a file opened for reading**: not `O_PATH`, and a file in
`/sys` that can only be written refuses. Pseudo filesystems have nothing to
sync and are left out. An error of an earlier writeback that nobody has seen
yet is reported by the next `syncfs`, also on a descriptor opened after it.

**The crash test hid it**: `test/crash/node.sh` ran `sync` after the session.
It now fsyncs its own files one by one.

### The runs of step 12a (phase 3b)

`src/` as committed with step 12a (its tree did not change during the runs).
The 94 scenarios: every one with "net" in its name, every one that kills a
supervisor or runs `--unattended`, every `try`, those that check `finished` or
the session's end, and `rb-reset`.

| Target | Passed | Failed, skipped | Leak check |
|---|---|---|---|
| hg-sandbox 7.0 | 94 | none | clean |
| hg-u24 6.8 | 94 | none | clean |
| hg-u24 5.15 | 94 | none | clean |
| hg-deb13 6.12 | 94 | none | clean |

`rb-reset` with the version before (the fixes of step 12 in it), per leg, on
all four targets:

| Leg | Before | After |
|---|---|---|
| copy after the session's end: by hand, `--unattended boot`, `rollback.sh` | exit 3, 4, 3 | 0, 0, 0 |
| copy while the session runs: the same three | 0, 0, 0 | 0, 0, 0 |
| `end_state` written by a rollback (exit 3), then the copy, `--force` | red | 0 |
| the same, `end_state` by `rollback.sh` | red; green on hg-sandbox | 0 |
| the sync fails: the end is not recorded | red (`finished`) | judged as crashed |
| the disk is frozen during an unattended rollback | red (`finished` before the files) | exit 5, then 0 |
| cut at `after-end-times`, a new tmpfs on `/tmp` | exit 4 (mtime) | 0 |

On hg-sandbox that one leg was green before: uutils' `sync FILE` is `sync()`,
so writing `end_state` durably wrote everything out.

The short crash test on hg-deb13, without the `sync` that `node.sh` had
(`after-rename`, `after-end-times`, `pkg-after-rename`, one random, one
without the binary, `try-window`, `try-dec-expired`): 7 crashes, none failed.

Not run with it: the other scenarios, the full crash test, the boot tests,
real resets on a machine other than hg-sandbox.

### The runs of step 12's last fix (phase 3b)

An incomplete log proves nothing about who changed the firewall
(`rb-net-crashed`, 18 legs). Red with step 12a's build on hg-deb13,
hg-sandbox and hg-u24 6.8: legs 5, 15m, 17, 17u, 17n, 17nu, 18, 18s; green
with the fix. Then 44 scenarios (every one with "net" in its name, every one
that kills a supervisor, and the unattended ones that touch the network) on
all four targets, 44 passed on each, leak checks clean.

### The runs of step 16a (phase 3b)

`same_restarts` compares the units a dry run names with those the run right
after it restarts. Red with the build before it, on hg-deb13 and hg-sandbox:
`rb-units` (its binary, `--no-units`, `rollback.sh`, reboot and `--to` legs,
8a to 8f), `rb-accept-instance`, `rb-pkg-upgrade` (the "running" legs) and
`rb-run-login`; green with it. Then 36 scenarios (every one with a dry run
or `--no-units`, or that restarts a unit) on all four targets, 36 passed on
each, leak checks clean.

### A database installed in a session, and its rollback (phase 3b)

Found by the demo's package tests on Ubuntu 26.04. `apt-get install
postgresql` in a session, then its rollback: exit 3, "directory holds
postmaster.opts"; with `--skip-conflicts`, `--force` or unattended the
cluster's files were deleted, and without a change after the session a plain
rollback deleted all of it, exit 0. No copy existed (application data is
record-only), so the rollback of the rollback did not help.

Cause: dpkg makes a directory it ships as `D.dpkg-new` and renames it. The
plan judges a created file by its name before the session's renames (a file
made in `/etc/app` after `mv /etc/app /var/cache/app` is an `/etc` file), so
`/var/lib/postgresql/18/main/PG_VERSION` became
`/var/lib/postgresql.dpkg-new/18/main/PG_VERSION`, class `system`. The rule
now: a name is mapped back only through a rename that the rollback undoes; a
created directory that stays (`stay` in `src/rollback/plan.zig`) maps nothing.
"Was the directory created" alone is not the question: `mkdir /etc/new; mv
/etc/app /etc/new/app; mv /etc/new /var/cache/new` moves back, with what was
made in it since. Capture has the same rule (`moveRestorable` only for an
object that is not new). Test: `rb-app-data`; with the real packages:
`test/goal/databases.sh`.

Runs. `rb-app-data`, red with the build before the fix on all four targets:
nobody writes after the session, 7 of 7 database files deleted, exit 0;
others write, by hand exit 3 and nothing goes back, with `--skip-conflicts`
or unattended 5 of 11 files gone, with `--force` 7 (after a killed supervisor
8 and 9); `rollback.sh` the same. With the fix exit 0, all files as they
were, the package gone. Then 52 scenarios (packages, renamed directories,
classes) on all four targets, 52 passed on each, leak checks clean.

Real packages, a table of 1000 rows made after the session, rollback by hand:

| | without the fix | with it |
|---|---|---|
| postgresql 18, hg-sandbox | exit 3, 9 conflicts | exit 0, no file missing, 1000 rows |
| mariadb-server 11.8, hg-sandbox | exit 3, 2 conflicts | the same |
| postgresql 17, hg-deb13 | not run | the same |
| mariadb-server 11.8, hg-deb13 | not run | the same |

A server removes files itself: MariaDB at a clean stop (`ibtmp1`, `tc.log`,
`ddl_recovery.log`), PostgreSQL at a start (`pg_internal.init`,
`pgstat.stat`). The script finds them by a stop and a start before the
rollback.

### Where database packages keep their data

Read from the packages (postinst, unit, default configuration) of Ubuntu
26.04 and 24.04 and Debian 13:

| Package | Data directory |
|---|---|
| postgresql-16, -17, -18 (postgresql-common) | `/var/lib/postgresql` |
| mysql-server 8.0 (24.04), 8.4 (26.04) | `/var/lib/mysql`, also `/var/lib/mysql-files`, `/var/lib/mysql-keyring` |
| mariadb-server 10.11 (24.04), 11.8 (Debian 13) | `/var/lib/mysql` |
| mariadb-server 11.8 (26.04) | `/var/lib/mariadb` |
| redis-server | `/var/lib/redis` |
| valkey-server (26.04, Debian 13) | `/var/lib/valkey` |
| redict-server (26.04) | `/var/lib/redict` |
| clickhouse-server (24.04) | `/var/lib/clickhouse` |
| etcd-server | `/var/lib/etcd/default` |
| influxdb | `/var/lib/influxdb` |
| prometheus | `/var/lib/prometheus/metrics2` |
| victoria-metrics | `/var/lib/victoria-metrics` |
| firebird3.0-server, firebird4.0-server | `/var/lib/firebird` |
| groonga-server-* | `/var/lib/groonga` |
| siridb-server | `/var/lib/siridb` |
| sphinxsearch | `/var/lib/sphinxsearch` |
| tarantool (24.04, Debian 13) | `/var/lib/tarantool` |
| virtuoso-opensource-7 | `/var/lib/virtuoso-opensource-7` |
| graphite-carbon | `/var/lib/graphite/whisper` |
| zookeeper | `/var/lib/zookeeper` |
| slapd | `/var/lib/ldap` |
| 389-ds-base | `/var/lib/dirsrv` |
| apacheds | `/var/lib/apacheds` |

Looked at and not in the list: ctdb (`/var/lib/ctdb`); tango-db and puppetdb
keep theirs in MySQL and PostgreSQL.

### A database moved to another disk in a session (phase 3b)

`mv` or `rsync -a` and `rm -rf` of application data to another filesystem: a
rollback removed the copy as new in the session, and the deleted originals
are never restored. The rule: `docs/rollback.md` -> Conflicts, the last copy.

| | before | now |
|---|---|---|
| moved, by hand | exit 0, both gone | exit 3, nothing changed |
| moved, `--skip-conflicts` or unattended | exit 0, both gone | exit 4, the copy whole, configuration back |
| moved, `--force` | exit 0, both gone | the same |
| `rm -rf` of the data | exit 0, no word | exit 0, a line names the directory |

The real PostgreSQL (`test/goal/moved-database.sh`: 18 on hg-sandbox, 17 on
hg-deb13): `rollback --skip-conflicts`, the data moved back by hand, the
server starts with its 1000 rows. A rule for files only is not enough: the
rollback removed the empty directories, and the server did not start ("could
not open directory "pg_notify""). A rule for directories by name alone is too
wide: `pg_dropcluster` and `pg_createcluster` in a session gave false
conflicts on `/etc/postgresql/16/main`. With the rule as it is that rollback
ends with exit 0 and `diff -r` of `/etc/postgresql` is empty, by the binary
and by `rollback.sh`.

hg-sandbox has rsync 3.5.2 since these tests (3.4.1 before): an `apt-get
install` in the test upgraded it, and the archive no longer has the old one.
The scripts install with `--no-upgrade`.

### The files of a service that still ran (phase 3b)

Found by the demo: postgresql installed in a session, its rollback exit 0,
systemd keeps `postgresql@18-main.service` as `not-found failed`. Two causes,
both in the stop before the file steps: an instance was not known as a unit
whose file goes with its template, and "not active" (`systemctl is-active`
says it also for deactivating and activating) was taken for stopped. The rule
now: `docs/rollback.md` -> Units, item 1.

PostgreSQL installed in a session with a table of 1000 rows, its rollback by
hand (`test/goal/databases.sh`; the processes looked for every 3 ms, the
first file step from the rollback's log):

| | the last process | first file step, before | first file step, now |
|---|---|---|---|
| 18, hg-sandbox | "fast shutdown request", "is shut down" | 164 ms before it | 13 ms after it |
| 16, hg-u24 | the same | 153 ms before it | 13 ms after it |
| 17, hg-deb13 | the same | 142 ms before it | 46 ms after it |

Failed units before the session and after the rollback: none on all three,
also with the build before: there the server's own stop command won the race
for its configuration, in the demo it lost it. MariaDB 11.8 (hg-sandbox,
hg-deb13), with the fix: none before, none after, exit 0, 1000 rows; its unit
is no instance.

`test/e2e/run.sh` compares `systemctl list-units --failed` around each
scenario, as it does the processes: a new failed unit fails it by name.
`rb-unattended-hang`'s instance case left one with the build before.

**A start that comes later** (reproduced on systemd 255, 257 and 259; `systemctl
show --value -p ActiveState -p Job U` prints the state, and the job's number on
a last line of its own if there is one; 249's `systemctl` prints the same
against a 255). `is-active` says "inactive" for each of these, and the service
ran on without its program and unit file, exit 0:

- its start is queued behind another unit's (`After=`, both `--no-block`): it
  starts when the rollback stops that one;
- nobody had started it when `rollback.sh` was written, somebody did later;
- its socket still listens (`Accept=no`) and clients connect: the stops went by
  name, `x.service` before `x.socket`;
- another new unit starts it: `OnSuccess=` when that one is stopped,
  `Upholds=` at once;
- an earlier rollback (`--skip-conflicts`) had left its unit file, somebody
  started it, and the next one (`--force`) took the file away.

`rb-units-down`, cases 5 to 9.

### Which file a unit runs from (phase 3b)

A step that removes a unit file was taken for the end of its unit, and only
such a step. Each of these ended with exit 0 and no word, on all four targets:

| Case | before | now |
|---|---|---|
| a full unit file in `/etc` over the package's: service, socket, an instance's own over its template's, a template over the template; in another boot too | stopped, not started again (a socket: neither port listens) | restarted from the file it had |
| the session made an alias (`ln -s`) of a running service | that service stopped, not started again | runs on |
| a template of the session, an instance with its own file from before; `rollback.sh` | both stopped | that instance runs on |
| a unit file the session moved into place, started later | the file goes back under it, `not-found active` | stopped first |
| an instance named like a socket with `Accept=no` | taken for a connection: its file goes under it | stopped first |
| a drop-in for a template, or its unit file written in place | the instance keeps the session's settings (the file: `rollback.sh` only) | restarted |
| a unit with no file on disk before, which a generator made (an init script's, or by a generator in `/etc/systemd/system-generators`); in another boot too | stopped, not started again | restarted from the file the generator makes again |
| an open connection (`Accept=yes`) after a `daemon-reload`, in the session or the rollback's own | restarted: cut | left alone, named |

**systemd forgets which socket an instance came from.** `systemctl show -p
TriggeredBy` of a running `P@I.service` names `P.socket` until the first
`daemon-reload` and nothing after it (systemd 255, 257, 259: start a socket
with `Accept=yes`, connect, `systemctl daemon-reload`, show the instance). So
the name decides, with the socket's own `Accept=` where it is loaded.

`systemctl show` of all sockets costs 110 ms on hg-sandbox (35 sockets): only
the sockets of instances are asked.

The runs: `rb-units-file`, `try-units-file` and `rb-accept-instance` red with
the build before on all four targets, green with it; then 48 scenarios (units,
unattended, boot split, checks, every one that installs, upgrades or removes a
package) on all four, 48 passed on each, leak checks clean. On hg-deb13:
`test/goal/databases.sh postgresql`, ok; a real reboot
(`test/crash/reboot-units.sh`, mode `hand`), with the binary and with
`rollback.sh`: the boot starts the service from the session's file, the
rollback puts it back on its own.

**A generated unit file is not on disk while the session's is.**
systemd-sysv-generator writes `/run/systemd/generator.late/x.service` for
`/etc/init.d/x` only if no unit directory has an `x.service`. The init script
proves nothing: a package that was removed, not purged, leaves it. What systemd
had loaded before the session does (`LoadState` in `systemd-before.txt`).
`rb-units-file` red without that on all four targets, green with it, with
`rb-units`, `rb-units-down`, `rb-units-failed`, `rb-accept-instance`,
`try-units-file`, `rb-unattended` and `rb-reboot-state`, leak checks clean.

### The scan of `blame` (phase 3b)

hg-sandbox, a release build, warm, six runs each (within 3 %):

| State dir | `blame PATH` | `list` |
|---|---|---|
| its own: 60 transactions, 178 MB of logs | 1.3 s | 1.4 s |
| 480 transactions, 266 MB (copies of the smaller ones added) | 1.9 s | 2.0 s |
| the same, page cache dropped | 3.8 s | not measured |

So 5 to 7 ms per MB of logs, hardly by their number, and the path makes no
difference. Peak memory 111 MB: one transaction at a time. The maintainer
measured 0.75 s for 477 transactions with 137 MB. On these larger logs it is
over the 1 s asked for; nothing was changed. Parsing every line is the cost, as in `list`.

What its first runs showed:

- Steps interleave: `sh -c 'mv a b; echo x >> b/f'` is step 0 (the shell's
  write) around step 1 (`mv`). The changes have to be followed back by event,
  not step by step, or the write after the rename is lost.
- `show` called a file "created" by the session when somebody outside it had
  made it just before the session wrote it (two sessions at once). Fixed: an
  `external` event says what the next event finds.
- The log has a kernel parameter's value before the session's first write and
  at its end, not between two writes.
- A file whose directory was renamed after its last change has no `final` event
  (Known gaps): "not compared".

### The review of part 3b (phase 3b, step 17)

`/code-review high` on 64181a8..e008ae9: seven findings, each tried on
machines before anything else. A test service, never the host's own; "by
alias" is `systemctl VERB x-alias` where `x-alias.service` links to
`x.service`, as `sshd` does to `ssh` on Debian and Ubuntu.

One cause, a second name of a unit taken for a unit of its own. On hg-sandbox,
hg-u24 6.8 and hg-deb13, the binary and `rollback.sh` alike, exit 0 every time:

| In the session | After the rollback | At 64181a8 (hg-deb13) |
|---|---|---|
| configuration broken, restart by alias, failed after the end | down; "reset the failed state of" the alias | failed (so by its own name too, fixed since) |
| stop by alias | down; "stopped during the session, not by the session" | the same |
| start by alias | still up; "started ..., not by the session" | the same |
| disable by alias | still disabled; "enablement changed ..., not by the session" | the same |
| a new alias with a relative link, or one in `/usr/lib/systemd/system` | the running service is stopped, not started again; "stopped" the alias | runs on |
| a new alias with an absolute link | runs on | runs on |

The same by the unit's own name: right in all four. The new-alias row is new in
part 3b (the stop for a file that goes no longer asks the snapshots); its
absolute form was fixed with the unit files (F), so this is the second finding
with that cause.

Application data moved over an older copy of it on the other disk
(`/var/lib/cassandra` as in `rb-app-move`; hg-sandbox, hg-deb13):

| | Files with an older copy | A file without | Exit |
|---|---|---|---|
| by hand | current | current | 3, nothing changed |
| `--skip-conflicts`, unattended | **the old content** | current | 4 |
| every file had an older copy, any way | **the old content** | - | 0 |

By rename (rsync) or written in place, the binary and `rollback.sh` alike
(`rollback.sh` has no unattended mode). The originals are gone, so the current
content is only in the rollback's own `undo/`; `rollback.sh` saves nothing.
At 64181a8 every form lost it with exit 0. The rule of "the last copy" looks at
steps that remove a file, not at those that put an older one in its place.

The other four are in Known gaps. Both causes are fixed, the copy as in
`docs/rollback.md` -> Conflicts, the names:

**Names, after the fix** (`rb-units-names`, `try-units-names`; red at 8c16e99,
the binary and `rollback.sh`, exit 0 each time):

| In the session | At 8c16e99 | Now |
|---|---|---|
| restart (broken configuration), stop, start, `disable --now` by an alias, by an alias of it, of a template | not as before | as before |
| a new alias, relative or in `/usr/lib` | the service stopped | runs on, the same process |
| `stop 'x*'`, `x-[ab].service`, `x-?.service` | down | up |
| `enable --now /path/x.service` | stays up and enabled | down, no link |
| `stop A`; B needs A (five kinds of dependency), C needs B | B and C down | up, also in another boot |
| A broken, fails after the end and takes B along | A up, B and C down | up |
| `try -- systemctl stop ALIAS` of the test sshd, not confirmed | no login | login |
| a package's service started by an alias fills a directory of the session | exit 3 | exit 0 |

On systemd 257 `systemctl disable --now ALIAS` disables and then fails ("Unit
... not loaded"). A check inside a session's script names units too: `systemctl
is-active B` in it names B, and a test of "B was not named" then tests nothing.

**The second review**, `/code-review high` on 8c16e99..d8e4e92 (J, K and M):
six findings, all reproduced, by the binary and by `rollback.sh` (the last one
by the binary only), d8e4e92 on hg-sandbox and 8c16e99 on hg-deb13. They are
second findings with the causes of J and K, so they were fixed by cause, with
four neighbours the maintainer found (`rb-units-names` 7 to 10, `rb-app-move` 5
and 6; red at fe02eef on all four targets, the binary and `rollback.sh`):

| | At 8c16e99 | At d8e4e92 | Now |
|---|---|---|---|
| 1. `cp db/t1 new/t1.tmp; mv new/t1.tmp new/t1; rm -rf db`, `t1.tmp` there before | **old content**, exit 0 | the same | conflict; exit 3 by hand, else 4 |
| 1, unattended: the copy's name | - | - | stays `t1`, whole |
| 2. D stopped, B with `Alias=D` enabled (dbus-broker for dbus) | D up | **D down**, "did not name it", exit 0 | D up and enabled, B gone |
| 2, D never typed | - | **D down**, exit 0 | the same as typed |
| 3. a rollback killed after it started A; B (needs A) is down; run again | B down, exit 0 | the same | B up |
| 4. a job that needs A and ended by itself, then A stopped | not run again | **run a second time**, exit 0 | not run again |
| 4, a oneshot with `RemainAfterExit=yes` | - | up again | up again |
| 5. `chown -h` of a link that has the name of a deleted one | back, exit 0 | conflict, exit 3 | back, exit 0 |
| 6. `--to 1` starts B, a person stops B, then the full rollback | B stays down | **B is started** | B stays down, named |
| 6, A's configuration changed, a person stops B after the session | B stays down | **B is started** | B stays down |

("-": not run in this form.) A name that a snapshot has only as `not-found` is
no unit. A unit that was up when the run began and that the rollback's own stop
takes along is started again: the rule "up at the end, down now" alone would
leave it down.

**The third review**, of fe02eef..427edb2, in two passes (before and after the
fix of its first finding). Each tried on hg-deb13, and at 8c16e99:

| | At 8c16e99 | Now | |
|---|---|---|---|
| 1. a file edited and renamed, then deleted by a person: `--force`, or unattended for an access file | back | back (before its fix: not back, exit 3) | fixed before the commit (`rb-app-move` 7) |
| 2. the rollback's own stop takes B along and it is killed; run again | B down | the same | gap |
| 3. after the session a person stops and starts A, B went down with it | B down | the same | gap |
| 4. B fails by itself after the session, A stays up | B failed, named | the same | gap |
| 5. a person stops B, then `--to 1`, then the full rollback | B down | B started, named | gap |
| 6. a process the session left stops and starts A | B down | B up | not reproduced |
| 7. `--to 1`, that rollback rolled back, then the full one | the plan stops the session's unit | the plan leaves it running, named (both runs stopped at a file conflict, exit 3) | gap |
| 8. a configuration file edited and moved out of `/etc`, with the name of a deleted file of application data | back | back (at 427edb2: a conflict, named) | fixed after it: the path from before the session answers first (`rb-app-move` 8) |
| 9. B on its way up at the checkpoint | B down, named | the same | gap |

### The matrix at 427edb2 (phase 3b, step 17)

2026-12-27 23:48 to 2026-12-28 03:35 UTC, 184 scenarios, `test/remote.sh all`:

| Target | Kernel | Pass | Fail | Skip | Leak check | Time |
|---|---|---|---|---|---|---|
| hg-sandbox | 7.0.0-38 | 184 | 0 | 0 | clean | 120m31s |
| hg-u24 | 6.8.0-151 | 182 | 0 | 2 (`file-setattr`, `xattrat`) | clean | 112m51s |
| hg-u24@5.15 | 5.15.227 | 181 | 0 | 3 (the same, `landlock`) | clean | 112m19s |
| hg-deb13 | 6.12.118 | 182 | 0 | 2 (the same without `landlock`) | clean | 111m44s |

The skips are system calls those kernels do not have; Landlock's ABI 1 is not
used.

### The crash test at 427edb2 (phase 3b, step 17)

2026-12-28, 03:35-05:57 UTC, `test/crash/rollback-crash.sh all 5 3 1`, the same
form as at 6d86062: per target the 13 failpoints, 5 random crashes, 3 without
the binary and step 7's 17 modes. Every crash is `sysrq b`:

| Target | Crashes | Failed | Tree identical | Finished by the binary / by `rollback.sh` | Random crash missed the rollback |
|---|---|---|---|---|---|
| hg-sandbox 7.0 | 39 | 0 | 39 | 33 / 4 | 1 |
| hg-u24 6.8 | 38 | 0 | 38 | 33 / 4 | 0 |
| hg-u24@5.15 | 38 | 0 | 38 | 33 / 4 | 0 |
| hg-deb13 6.12 | 38 | 0 | 38 | 33 / 4 | 0 |

153 crashes. The one per target that neither finished is `try-dec-confirmed`:
it has nothing to roll back. At most one reboot was asked for. Every machine
came back by itself; after the run none had anything armed or pending, nor a
failed unit. Not run: `CRASH_TO=1`, `CRASH_MAXCOPY`.

The goal scripts after it, once each, every result `ok` and no package left:
`databases.sh` with postgresql and mariadb-server on hg-deb13 and hg-u24 (6.8),
`moved-database.sh` on hg-deb13, `apache2.sh` on all four targets (its rollback
2.3 to 2.6 s, on hg-deb13 7.3 s).

### Application data as an object (phase 3b, step 18)

The rule asked for the path; a rename or a link gives the data another one. All
of it by the binary and by `rollback.sh` (`rb-app-object`; `/var/lib/cassandra`
and `couchdb`, and a new place on the same filesystem). Red at 5b1e887 on
hg-sandbox, hg-u24 6.8 and hg-deb13, exit 0 where nothing else is said:

| In the session | At 5b1e887 | Now: by hand / unattended |
|---|---|---|
| `mv db/t1 /x/t1` over an older file, also of another name, also made in the session; with and without `rm -rf db` | the older file back, the data gone | 3 / 4, whole |
| `ln -f db/t1 /x/t1` over an older file, `rm` | the same | 3 / 4, whole |
| `ln -f` alone, `cp -al` alone | as before the session | the same, 0 / 0 |
| `cp -al db /x/copy; rm -rf db` | the last links removed | 3 / 4, whole, its empty directories too |
| `ln db/t1 /x/n; rm db/t1` | the last link removed | 0 / 0, left |
| `mv db/data /x/new`, files and directories made, renamed and changed in it before or after | the new ones removed | 0 / 0, whole |
| `mv -T db /x/empty` | exit 1 in the middle, also unattended and with `--force` | 3 / 4, cannot be forced |
| the same with a directory of a cache | the same | the same |
| a file edited in `/etc` and moved out over an older file with a data file's name, `--to 1` | the older file back | 3 / 4, whole |
| `mv db/data /x/new`, a checkpoint, changes, `--to 1` | older content put back, new files removed | 0, whole |
| a file made in the database, copied out, deleted | the copy removed | 3 / 4, whole |
| a copy that got its name by `ln` (`cp db/t2 x; ln x t2; rm x db/t2`) | removed | 3 / 4, whole |
| a crashed session with several of these | not whole | 4, whole |
| `ln db/t2 a; mv a /x/o; mv db/t2 /x/t1` over two older files: `--skip-conflicts`, then again | gone in the first | 4, then 3: the last name stays |

The last row needs the host's link count. The plan alone lost the data in the
second rollback, exit 0: what the first one put back at `/x/t1` drops the `mv`
from the events (Chains), so the log still has `db/t2`, and `/x/o` did not look
like the last name. The host alone is not enough either: the dry run said exit
0, and the run stopped at the second name with exit 4.

`mv` to another filesystem first tries a rename, which fails; the event is
logged before the system call answers. It moved nothing, so it maps nothing:
else the copy that `mv` then makes counts as the data itself (`rb-app-move` 1 on
hg-u24, where coreutils tries the rename; not with uutils).

**Every kind of step against what may lie at its path.** What it takes away,
and what stops it. "Named": the line of the report about the application's
directory.

| Step | Application data itself | What may be its last copy | A file of configuration | Anything else |
|---|---|---|---|---|
| `restore` | never planned (not its content, mode or owner); named | the session's content; conflict when it differs | the session's content | the same |
| `recreate` | nothing: its name is free, else a conflict | the same | the same | the same |
| `replace`, `move` over it | the object at the name; conflict if that is its last one, a directory never by force | the copy; conflict when the content differs | the session's file. **Gap**: of data moved there the last one goes | the session's file |
| `move` (its source) | not moved back; named | conflict, held with its content | moved back | the same |
| `exchange` | nothing: both swapped back whole, or a conflict that cannot be forced | the same, then as `replace` and `remove` | the same | the same |
| `remove` | never planned; named | conflict | the session's file. **Gap**: a file made in a database that was moved into `/etc` | the session's file |
| `unlink` | the name; its last one stays, named | conflict if the content is the session's | the name | the name |
| `times` | a directory's times, no content | the same | the same | the same |
| `unflag`, `flag` | never planned; an older immutable file under it: only when that is put back | with its `restore` or `replace` | as before the session | the same |
| from the package archive | the object at the name; conflict if that is its last one | conflict | the session's file | the same |

Run with application data: every row but `times`, in `rb-app-object`,
`rb-app-move` and `rb-app-names`; the archive row as unit tests ("a package file
from a kept .deb never goes over application data"). `times` was read, not run:
it sets times and nothing else. The two last columns are what `rb-ops`,
`rb-script`, `rb-pkg-*` and `file-setattr` test.

### Application data as a property of the object (phase 3b, step 18)

Following an object's names back from where it is now was not enough: the review
of 00e2904..6d8ec6b found data whose first name was not in the application's
directory. Each case by hand, unattended and with `rollback.sh`
(`rb-app-property`; red at 6d8ec6b on hg-sandbox, green now on all four
targets):

| In the session | At 6d8ec6b | Now |
|---|---|---|
| `mkdir db.dpkg-new; mv db.dpkg-new db`, files made in it, `mv db /x/pg` (what dpkg does) | all of it removed, exit 0 | 0, whole |
| the same, a checkpoint, more rows, `--to 1`, then everything | the rows gone, then the rest | 0 and 0, whole |
| a backup unpacked in `/x/tmp`, moved into `db`, `mv db /x/pg` | removed, exit 0 | 0, whole |
| `mv db/data /x/my; mv /x/my db/data`, a new file in a new `/x/my` | the new file left, exit 0 | 0, as before |
| `mv` of an immutable file, refused; then the destination edited | exit 3 or 4; before a checkpoint, `--to 1`: the edit left, exit 0 | 0, as before |
| `mv dir /otherdisk/dir; mkdir dir`, files in it | exit 3 | 0, as before |
| `mv app/data new/data; mv app app.old; mv new app` | right | the same |
| a file or a directory from `/x`, moved into `db`, written to, also moved out again | back with its old content, exit 0 | 0, back with what was written |
| the same by `--to 1`, then everything | the same | 0, back with what was written |
| a file of `/etc`, the same | back with its old content | the same |
| `cp -a db/data /x/nd; rm -rf db` (also `mv` to another disk, `cp -al`), then new files in `/x/nd` | exit 4, the new ones gone | 3 / 4, `/x/nd` whole |
| `systemctl enable` of a unit with `Alias=` | right, but the alias named as left | right |

With PostgreSQL installed in the session, its directory moved, 1,000 more rows
written there (`test/goal/moved-installed.sh`): at 6d8ec6b on hg-sandbox by hand
and with `rollback.sh` exit 3, unattended exit 4 and the data not whole; now on
hg-deb13 exit 0 in each of the three, all 1,981 lines of names and hashes the
same.

A rollback after an earlier one of the session needs the whole log too, not only
the range: `--to 1` undoes the `mv`, so for the second one the file was never in
the application's directory, and it put the old content back, exit 0 (found
before the commit, in `rb-app-property` now).

Cost: the pass and the property make the plan of a log of 285,000 events (71 MB,
75,000 renames) 3.3 s instead of 2.2 s on hg-u24, warm (a dry run, two runs
each). `--to` and a second rollback read the log twice.

### A change directly in `/`, and two cases of data from elsewhere (phase 3b, step 18)

Found by the review of 00e2904..1aae56f and while reproducing its findings. By
hand, unattended and with `rollback.sh`; red at 1aae56f on hg-sandbox:

| In the session | At 1aae56f | Now |
|---|---|---|
| an entry of `/` made, removed or renamed, or `chmod 711 /`; a service stopped, a kernel parameter set (`rb-root`) | the binary: exit 1 at the step on `/`, on every run; the files back, the service down, the parameter the session's, the marker stays. A `try` that ran out: the same. `rollback.sh`: 0 | 0, all as before |
| a package file over `--max-copy-size` moved into `db`, written to, also moved out again; the package removed (`rb-app-property` 7) | the kept `.deb`'s version over it; the binary 1 (the row above: the package's directory in `/opt`), `rollback.sh` 0 | 4, back in its place with what was written |
| a file from elsewhere moved into `db`, written to, moved into a new directory; another new file there (`rb-app-property` 5) | 3 / 4, the directory left | 0, as before |

The causes: `openParent` had no answer for `/` (its parent is `/`, its name there
`.`); the step from the package archive did not ask whether it may write
content; a file on its way back to its place made a home of the data in the
directory it was in last. The first is in v0.1.0-alpha.1 too.

Its released binary, run on hg-deb13 (`mkdir` in `/`, `chmod 711 /`): exit 1 at
the step on `/` on every run. The session's `rollback.sh` before the binary: 0,
all back. After it, the script refuses (exit 2, the rollback did not finish) and
`rollback.sh --pending MARKER` finishes it, as do `hostgraph rollback TX` and
`hostgraph recover` of the present binary.

### The guide and the README run (phase 3b, step 18)

2026-12-28, a release build of 3629779 without test hooks, installed as the guide
says, in an empty `/var/lib/hostgraph`: every command of `docs/guide.md` once on
hg-deb13, and the same on hg-sandbox for the README's outputs. The install from
the release, the tutorial, `blame`, the table of commands, a `try` confirmed from
a second SSH login and one that ran out, uninstalling: each with the exit code
and the result the text says. One sentence was wrong (`rollback.sh` run again
after the tutorial's step 5 sets the time of `/etc`) and is right now. From
source: a fresh clone from GitHub builds and its unit tests pass. Not run again:
the `try` with `ufw`, which locks SSH out; its output is from step 8's Goal
runs.

### Decided and built: a failed step does not stop what comes after it

One file on a filesystem that went read-only, with a stopped service and a
kernel parameter in the same session: by hand, unattended and by `rollback.sh`
exit 1, the service stayed down, the parameter kept the session's value, and so
did every file planned after the failed one; a second run ended the same.
The rule now: a rollback stops only when it cannot record what it does; any other
failed step is left out with what depends on it, exit 1. The steps of one batch are
never related (`Batch.touches`), so nothing in a batch depends on a failure in
it; `blockedBy` already treats a failed step like a skipped one. Decided against:
a second pass in the same run (the rerun is one: the watcher's three tries, the
late part at boot, a person; decided otherwise since: Passes in
`docs/rollback.md` -> Batches, three runs were not enough on a full disk); an exception for ssh, network or firewall services
(after a skipped step they start today too); a reboot after a failed step (a
machine with failing I/O would boot with half of its files: R5 stays). A step
the log has as done is not done again, also with `--force`; only what a boot part
did is judged by the host again at boot (`rb_done` `via` `boot`), or a writer at
boot (R2') would win. A target that cannot be synced also fails the record of the
end (`final`): exit 1, the services and parameters go back (`rb-failed-step`,
`sync`, with strace's error injection).

### Open design question: state directories without a list (after v0.2.0)

The `app-data` list knows only the programs somebody put in it. A rule
without one: a state directory under `/var/lib` that the session created and
that somebody else has written to since is kept whole. fail2ban's
(`/var/lib/fail2ban`, exit 4 today) would then stay by rule, and so would a
database nobody has listed.

### A service the session broke, and a links directory it made (phase 3b)

Cause of the first, four cases: a failed unit was judged by when it failed
(in the session's boot, failed at the session's end), not by what it ran
with, and the restarts looked only at active services. The rule now is in
`docs/rollback.md` -> Units, items 7 and 9.

| Case | before | now |
|---|---|---|
| the service dies ~2 s after the session's restart, after its end; by hand | exit 0, configuration back, service failed, no word | up again |
| the same under `try --checks units --check-failures 1` | `rolled_back`, exit 0, service failed | up again |
| a bad file beside the configuration and a reload; failed at the next boot | exit 0, service failed | up again |
| a unit installed in the session, failed; a reboot | `not-found failed`, host `degraded` | reset, host `running` |
| failed, neither named nor affected | no word | left, named |
| stopped by hand; failed before the session | left | left |
| `systemctl enable` that makes `default.target.wants` | exit 3, cannot be forced | exit 0, directory gone |

`rollback.sh` the same. The enablement goes before the failed units now: a
unit the session masked cannot be started before it is unmasked.

At boot the links go after the file steps. Not counting them there made the
early part's `rmdir` fail (errno 39) and stopped it with nothing put back, so
there the directory waits for the second boot (`docs/rollback.md` -> Limits).

A real reboot (`test/crash/reboot-units.sh`, mode `hand`: `sysrq b`, then the
rollback by hand), with the binary and with `rollback.sh`, on hg-sandbox and
hg-deb13: the service that failed at boot is up, the removed unit is reset, no
failed unit.

Runs. `rb-units-failed` and `rb-units-wants` red with the build before, on all
four targets. With both changes 61 scenarios (packages, units, boot split,
checks) on all four, 61 passed on each, leak checks clean.

### The matrix and the crash tests of the plan from the end to the start (phase 3b, step 18)

At d370890, 2026-12-31 17:47 UTC to 2027-01-01 04:29 UTC. `test/remote.sh all`, 214
scenarios per target, leak checks clean:

| Target | Green | Red | Skipped |
|---|---|---|---|
| hg-sandbox 7.0 | 214 | 0 | 0 |
| hg-u24 6.8 | 212 | 0 | `file-setattr`, `xattrat` |
| hg-u24@5.15 | 210 | `rb-end-gen` | `file-setattr`, `xattrat`, `landlock` |
| hg-deb13 6.12 | 212 | 0 | `file-setattr`, `xattrat` |

`rb-end-gen` (seed 8715251, "exit 3 without a conflict") was the generator's fault: it
noted a conflict on `left.pid` in the binary's JSON only, not in `rollback.sh`'s text.
The conflict was right (the supervisor killed within the clock window of that write).
The sequence 25 times per version and machine: the old generator red in each run with
`left.pid` in the window (22 on 6.12, 3 on 6.8) and in no other; the repaired one green
in 23 and 4 such runs. Repaired (525b3be, no change in `src/`), green on all four.

Crash tests at d370890, every crash `sysrq b`; crashes (random ones that missed the
rollback, each followed by another):

| Target | `all 5 3 1` | `CRASH_TO=1`, `all 20 3 1` | `CRASH_MAXCOPY=1048576`, `all 5 3 1` |
|---|---|---|---|
| hg-sandbox 7.0 | 38 (0) | 37 (1) | 22 (1) |
| hg-u24 6.8 | 39 (1) | 38 (2) | 21 (0) |
| hg-u24@5.15 | 39 (1) | 42 (6) | 24 (3) |
| hg-deb13 6.12 | 38 (0) | 39 (3) | 24 (3) |

401 crashes, none failed: tree, packages, units and network objects as in the reference,
at most one reboot asked for, nothing armed or pending afterwards. Nothing was set aside:
the 15 directories without a `final` that earlier runs left out are compared too.
`CRASH_STEP7`'s modes did not run with `CRASH_MAXCOPY`, as before.

### The time of a plan with many hard links (phase 3b, step 18)

`hostgraph rollback TX --dry-run -v`, 15,000 files in `d`, one run each, 4 CPUs:

| Session | Machine | b041a70 | d370890 | names per object |
|---|---|---|---|---|
| `cp -al d d2; cp -al d d3; mv d d5; mv d3 d` | hg-sandbox 7.0 | 7.5 s, 162 MiB | 13.3 s, 163 MiB | 1.95 s, 171 MiB |
| `cp -al d d2; cp -al d d3; cp -al d d4; rm -r d` | hg-u24 6.8 | 2.0 s, 205 MiB | 7.7 s, 202 MiB | 2.0 s, 211 MiB |

The plan looked for the names of one object among those of all, once per name. Now
each object has its own (`Builder.has` in `src/rollback/plan.zig`); the printed plans
(30,016 and 45,019 lines) are the same. With links in place of copies and `from.jsonl` as a
state: 1.93 s, 175 MiB and 2.10 s, 216 MiB.

The same with two checkpoints (an @), the rollbacks run, each after the one before it, one
run each: before those two rules (a5c13ac) and with them.

| Session, machine | Rollback | Before | With them |
|---|---|---|---|
| `cp -al d d2 @ cp -al d d3 @ mv d d5; mv d3 d`, hg-sandbox 7.0 | `--to 2` | 3.7 s, 145 MiB | 3.8 s, 151 MiB |
| | `--to 1` | 10.3 s, 251 MiB | 10.3 s, 287 MiB, record 3.1 MB |
| | whole | 10.6 s, 333 MiB | 11.1 s, 391 MiB, 2.5 MB |
| `cp -al d d2; cp -al d d3 @ cp -al d d4 @ rm -r d`, hg-u24 6.8 | `--to 2` | 353 s, 261 MiB, exit 0, tree wrong | 9.1 s, 268 MiB |
| | `--to 1` | 16.9 s, 620 MiB, record 11.6 MB | 12.3 s, 526 MiB, 3.7 MB |
| | whole | 8.9 s, exit 3 | 14.0 s, 452 MiB, 3.1 MB |

### A file by its handle (phase 3b, step 18)

A file with a name that the log never mentions, changed and removed in the session
(`docs/rollback.md` -> The unknown name). `name_to_handle_at` with `AT_EMPTY_PATH` and
`open_by_handle_at` need nothing newer than 5.15; ext4, xfs and btrfs have handles
(`rb-unnamed` on 5.15, 6.8, 6.12 and 7.0).

- `linkat(fd, "", ..., AT_EMPTY_PATH)` gives the file a new ctime. So what will be written
  is logged before the link, else a killed run takes its own link for somebody's change.
- From the last event of a session to its first `final`: 182 to 226 ms; in a rollback 12 to
  40 ms. A ctime up to 1 ms after the first `final` (its `ts` is cut to milliseconds)
  counts as the session's.
- ESTALE does not prove that a file is gone. Another filesystem mounted at the place says
  it too, and the two cannot be told apart while udev has not made the link in
  `/dev/disk/by-uuid` (a moment after the device appears; reproduced with the links
  hidden: `unshare -m`, a tmpfs over the directory).

Expectations of existing scenarios that changed with it, old -> new, and why:

- `rb-chain`: `chmod 600 o; rm o`: exit 4 -> 0 by the binary, which reaches the file by its
  handle. The 4 that is repeated is tested with somebody's write to `o2`.
- `rb-names`: `echo 11 > o; rm o`: 4 -> 0 by the binary, for the same reason. `echo 1 >> x;
  ln s $K; ln -f s $L.2; rm s`: 4 -> 0, also by `rollback.sh`: the log has both names of x.
- `rb-hardlink`: `sed -i` on `sub/o`: a copy -> one file with `o2` again. The list of names
  not linked is tested with `o2` removed after the session.
- `rb-hardlink`, `rb-resume`: the rollback's `link` event had a `target` -> it has none: the
  log never mentions the file's other names.

Times, one run each, 15,000 files in `d`; the sessions with `@` as in the table above:

| Session, rollback | hg-sandbox 7.0: 94cd412 | with handles | hg-u24 6.8: 94cd412 | with handles |
|---|---|---|---|---|
| `cp -al d d2; cp -al d d3; mv d d5; mv d3 d`, dry run | 1.99 s | 2.05 s | 1.95 s | 1.96 s |
| `cp -al d d2; cp -al d d3; cp -al d d4; rm -r d`, dry run | 2.27 s | 2.25 s | 2.17 s | 2.19 s |
| `cp -al d d2 @ cp -al d d3 @ mv d d5; mv d3 d`: `--to 2` | 3.86 s | 3.88 s | 3.61 s | 3.75 s |
| `--to 1` | 9.62 s | 10.69 s | 11.48 s | 10.14 s |
| whole | 10.47 s | 10.68 s | 11.05 s | 11.17 s |
| `cp -al d d2; cp -al d d3 @ cp -al d d4 @ rm -r d`: `--to 2` | 8.12 s | 8.48 s | 8.31 s | 8.84 s |
| `--to 1` | 12.26 s | 12.24 s | 12.11 s | 12.17 s |
| whole | 13.88 s | 13.62 s | 14.16 s | 14.17 s |
| all of `d` written and removed, the second names in `h`, never mentioned: whole | 264.5 s, exit 4 | 7.0 s, exit 0 | 341.4 s, exit 4 | 7.2 s, exit 0 |

(hg-u24 before the rule that the log alone decides, which only removed work.) Memory is the
same within 2 MiB. The last row was quadratic: every file's directory was searched.

## Known gaps

Found by the full code review, decided to stay:

- **A Unix socket a session process binds is not recorded** (`bind(2)` is not
  notified). In a directory from before the session it stays, exit 0, not named; in one
  the session created it counts as made outside the session: a conflict that cannot be
  forced, exit 3, with `--force` exit 4 and the directory stays.
- **A FUSE daemon that runs inside the session can block it for ever**: we look at a
  path on its mount while the daemon waits for our answer to a call of its own (it opens
  a log for writing). Only killing the daemon releases both. A `try` is released by the
  rollback at its deadline, which stops what the session left running.
- **Deep directories cost much**: 1000 levels take 30 s to trace and 39 s to roll back,
  1900 levels are not finished after 60 s.
- **`chattr +C` (no copy-on-write, btrfs) is lost on a file put back anew**: the content
  is right, the flag is not compared, exit 0, not named.
- **Of more than 32 inherited writable files the first 32 are named** as not captured,
  the others are not.
- **After a `loss` clock that life cancelled there is no idle limit until a line is
  typed**, when the idle limit had fired meanwhile (read, not tried).
- **Kernel parameters that our own write changed are not put back**: with `ip_forward` 0
  and `conf.lo.forwarding` 1 before, a session that only sets `ip_forward` to 1 leaves
  `lo.forwarding` at 0 after the rollback, exit 0, not named (writing `ip_forward` sets
  every interface's). `conf.all.*` the same. Where the session wrote the interface's
  key itself it is a conflict, named, exit 4.
- **The first `meta.json` of a `trace` or `begin` that cannot be written** (no inode
  left): the command runs all the same, the transaction stays hidden as `tx/.<txid>`,
  `list` has nothing and there is no rollback. A `try` runs nothing then.
- **A process that leaves the session's cgroup** (`systemd-run --scope`) is not stopped
  by the rollback. Its further calls fail (ENOSYS); what it writes through files it has
  open is a conflict, exit 3 or 4, named.
- **The supervisor dies before a filesystem mounted in the session is in `meta.json`**:
  that filesystem's objects are conflicts that cannot be forced, named, exit 3 or 4.
- **More than about 6000 mounts** (`mountinfo` over 1 MiB): what is beyond is not known;
  its objects are named conflicts (read, not tried).
- **`dpkg-query` or `dpkg --audit` that cannot run after the rollback** is not named and
  the exit code stays 0 (read, not tried). The files are verified one by one all the same.
- **The watcher of a `try` whose rollback is refused (exit 2) tries without end**: three
  tries, the message that a person is needed, a new watcher, about every 23 s, on wall
  each time.
- **`rollback.sh` and a mount point with a space, tab or backslash in its name**: every
  object there is "replaced by another file", exit 3. The binary puts it back.
- **uutils (Ubuntu 26.04) and times after the year 9999**: its `touch` refuses them with
  nanoseconds, so `rollback.sh` cannot put such a file back: FAILED, named, exit 1. The
  binary does.
- **A directory with files in place of a symlink** (`rm current; mkdir current; echo x >
  current/f`): link and content are back, the link's mtime is the rollback's time: "mtime
  differs from the original", exit 4, binary and `rollback.sh` (probably the kept times of
  the removed directory: `keptTimes` compares device and inode, and the new link got its
  number). `rollback.sh` also names `current/f`, "a directory on the path is now a
  symlink", which is no difference.
- **A file linked by descriptor after its opened name was removed** (`open f; unlink f;
  linkat(fd, "", ...)`, another name left): the event's `target` is "/dir/f (deleted)", and
  the check says that this name is missing: exit 4, all real names are back.
- **A rerun after the rollback removed the network tool that the session had installed**
  (`apt-get install ipset; ipset create`, and another step failed): the kernel module is
  still loaded, so the object counts as not looked at. The binary goes on and ends with
  exit 4; `rollback.sh` stops with exit 3 and goes on only with `--skip-conflicts` (read,
  not tried).
- **A unit whose clean stop takes longer than 120 s, rolled back by hand**: systemctl is
  given up, "stop X failed", and the file steps go on while the unit still stops, exit 4.
  (Unattended it is killed first.) `rollback.sh` the same; before, it waited.
- **A kernel parameter that somebody else changed between the session's start and the
  session's first write to it** goes back to the start snapshot's value, not to
  theirs, exit 0, not named: the log does not tell it from a change that the session's own
  write to a more general key made (docs/rollback.md -> Sysctl) (read, not tried).

Others:

- **A swap on a filesystem without `RENAME_EXCHANGE`** (NFS, old vfat): the step fails
  with EINVAL and its name, exit 1, nothing is lost (read, not tried).
- **A link that leads to itself in place of a renamed directory**: `echo a > d/f; mv d e;
  ln -s d d` (also a link into somebody's FUSE mount): the session's end is not
  recorded ("is not on disk"), it is judged as a crashed one: exit 3, nothing changed.
- **`--to N`, a rollback of that rollback, then the full one**: exit 3, nothing changed
  ("replaced by another file after the session", or "another object, the same as the
  session left it"), where the second one put a file back anew: `echo 1 > x @ echo 2 >
  x`, `echo 1 > x @ rm o; mv d q; echo 5 > new`. It is right where it only moved files
  (`echo 1 > x @ mv y z`). The record of the first one (`from.jsonl`) does not know what the
  second one did; as before phase 3b. `--force` brings everything back.
- **A rollback killed right after it put back a directory that looks like the one the
  session had made there, finished by `rollback.sh`** (no binary): `rm -r e; mkdir e`,
  exit 3, "another object, the same as the session left it", a person is needed. The
  script has no log, so it does not know its own directory. Nothing is lost; the binary
  finishes it, and so does `rollback.sh --force`.
- **A `daemon-reload` puts off the backstop of a `try`**: systemd counts
  `hostgraph-try.timer`'s 30 s from the last one (a 12 s timer with a reload after 8 s ran
  after about 20 s, 7.0). Only where the watcher is gone too. In a run of the e2e suite a `try`
  scenario near the end leaves the timer active: leak check failed, nothing leaked.
- **The time of a `*.wants` directory after `--to N` enabled a unit in it again**: the
  full rollback after it calls the directory "changed after the session; its times are
  kept", exit 0: PID 1 made the link for the rollback, and the rollback's log does not have
  that. The same after a killed supervisor (`dpkg -i X; systemctl disable X; systemctl
  enable X`). The links themselves are right (`rb-units-relink`).
- **"Names of one file before the session, not all one file now"** is printed by the
  rollback that finds it, not by the next one, which has nothing to do for that file
  (`rm d/k2`, its other name in another directory and not in the log). Exit 0 both times,
  content and metadata are back.
- **A rollback whose end cannot be written to its `meta.json`** removes its marker
  all the same: exit 0, and `list` calls it crashed. What it did stands.
- **Wrong words, right deeds** (exit codes as they should be): `show` lists a rename
  that failed as a change, says "not saved" of a file that the rollback restores, and
  "same lines" of a file whose lines changed places. A `max` clock reached during a
  `loss` clock is announced with its own deadline; the earlier one holds.
- **`finished` after a sync that failed**: a session's or a rollback's `final` events
  whose last fdatasync failed are taken as on disk, exit 0 (read, not tried). A power
  loss right after can cut the log then.
- **A damaged snapshot** (units, kernel parameters, network: a wrong first line, cut
  short) counts as one that was not taken: that part is not rolled back or judged from
  the live state, exit 0 (read, not tried). One that cannot be read is refused, exit 2.
- **`rollback.sh` and the binary differ** (read, not tried): a file it is to remove
  and cannot read is "another one is there now (kept)", exit 0, where the binary has a
  conflict, exit 3; a step that depends on a refused one is skipped, exit 4, also when
  the file is already as before, where the binary says done; its `--dry-run` after a
  reboot names stops and starts that the run then leaves out (exit 0, as the run); an
  unattended dry run that leaves the packages prints a conflict without a reason.
- **After a rollback by the backstop the login's socket keeps our keepalive values**
  until it closes (30 s, 10 s, 127 probes); exit 0. The watcher, `confirm` and the
  shell's exit put them back.
- **`supervisor_killed` in a rollback's `meta.json` is missing** when the run that
  killed the supervisor was cut off and a second one ended the rollback; exit 0, the
  session is judged the same.
- **The second between two watchers** (systemd starts a new one 1 s after a failure):
  the backstop's timer firing right then says that the watcher does not start, exit 1,
  `hostgraph-try.service` stays `failed` until its next run (30 s); the new watcher
  goes on. A line typed in that second does not cancel a `loss` clock; the next does.
- **A service that names several files in lines of the same kind** (`EnvironmentFile=`
  twice, two `ExecStartPre=`): only the last line is looked at, so it is not restarted
  for a file named on an earlier one, exit 0, not named.
- **Unattended, a rollback that cannot create its transaction** (the disk is full and the
  reserve is gone too) exits 2, not 5: the watcher says that a person is needed, and tries again.
- **`daemon-reload` in a rollback that restored a file in `/etc`** (three each): 289,
  290, 311 ms on 7.0; 235, 240, 280 on 6.8; 262, 264, 274 on 5.15; 253, 283, 285 on 6.12.

- **A full disk: a session's originals over 1 MiB have no share of the reserve**,
  nor has a rollback's own copy (`docs/rollback.md` -> The reserve): an original
  that does not fit is `uncaptured`, the session's change goes on, the rollback
  names the file as left, exit 4. The same for small ones once half of the
  reserve is used. A copy a rollback cannot make is named in its report, but not
  in its `--json` (its log has the `uncaptured` event).
- **The reserve is one per state directory, used up by any record without room**:
  also by one on another filesystem, which it does not help. A `try` refused for
  want of room leaves its hidden `tx/.<txid>` directory. Hard links and symlinks
  of ours (a `try`'s decision, unit links) do not ask it: they need no block, or
  the step fails.
- **A rerun of `rollback.sh` takes its own half-written file for somebody's
  change** (a file with other names, written in place, the script stopped in the
  middle): a conflict; `--force` puts it back. The binary knows it by its log.
- **A mode or owner put back whose xattr then fails** (no room for it): exit 1, and
  a rerun takes the rollback's own half-done work for somebody's change (by hand
  exit 3, unattended 4); `--force` finishes it.
- **After `--skip-conflicts`, a file beneath a directory that was not put back goes
  into the session's directory of that name**, exit 4; then even `--force` cannot
  finish, because the directory "holds f". The session runs `rm app/f; mv app
  app.old; mkdir app`, then somebody makes a file in `app`.
- **"no copy of PATH was made" can name a file that has one**: a try found no room
  for the copy and failed, a later try of the same step made it. A rollback of
  that rollback does not use this copy: it names the file as not saved (read, not
  tried).
- **Room is asked for a copy that is already in `undo/`**: a step that failed after
  its copy was made asks for it again when it is tried again. Without that room the
  file is named as having no copy; with `--force`, over somebody else's later
  change, the step fails (exit 1). The way out: make room, then run it again with
  `--force` (read, not tried).
- **The room kept for what is still to be put back counts too much**: a file with
  several names once per name, and steps that will be skipped for a conflict. So
  a copy can be refused that would have fitted; the file is named (read, not tried).
- **Exit 4 at boot marks the late unit as failed.** By invariant 5 an exception must
  not hold back a reboot. It can only do so without the binary and with two
  rollbacks pending in the same boot, and then the message on the terminals says
  that a reboot completes it (read, not tried).
- **A copy of a file that was not saved which the rollback does not recognize**
  (which file is a copy can only be guessed; the rule: `docs/rollback.md` -> The last
  copy). It is removed as new in the session, or the older file goes back over it;
  exit 4, the report names the original. `hostgraph rollback TX --dry-run` shows
  beforehand what would be removed: move the copy away first.
  - Under another name and of another size: `tar czf b.tgz dir; rm -r dir` with such a
    file in `dir` (`rb-last-copy`).
  - After a killed supervisor, also one of the same size under another name: the log
    then has no sizes. The same without a crash for a file in a directory that the
    session renamed afterwards: `mkdir d; cp big d/c; mv d d2; rm big`.
  - An original of up to 1 MiB (over a smaller `--max-copy-size`, or no room for it).
  - A copy that has only the name a hard link gave it: `cp big t; ln t keep; rm t big`,
    also when `t` was there before the session.
  - One that a process outside the session wrote over an older file, when the session
    itself changed only that file's mode, owner or times: `chmod 600 big.old`, a service
    runs `cp big big.old`, `rm big`. The log has no write to `big.old`, so its older
    content goes back over the copy. Run on hg-deb13, by hand, unattended and with
    `rollback.sh`, the copy made by a unit the session started and by a process outside
    it: exit 4, `big` named, and the binary says that it made no copy of `big.old`.
- **A new file with the name of an unsaved file over 1 MiB, of unknown size** (the
  supervisor killed, or its directory renamed in the session: `mkdir d; echo x > d/big;
  mv d d2; echo y >> big`) is taken for its copy: named, exit 3 by hand, 4 unattended;
  `--force` removes it.
- **An unsaved file with a second name, its directory renamed, then another file put
  in its place**: `ln app/big app/big.bak; mv app app2; mv n2 app2/big`. The move back
  of `big.bak` meets the session's own `big`: "the destination exists (created after
  the session)", exit 3 by hand; unattended exit 4, the data stays at `app/big.bak`,
  the session's file at `app/big`, everything else is back. The way out:
  `--skip-conflicts`, then `mv app/big.bak app/big`. (eaae2b0 removed the data, exit 0.)
- **A directory that is `+i` since before the session, and the session writes into an
  existing file in it** without touching the flag: the log does not know the flag,
  so the rollback cannot make its temp file there. Exit 1 in every run, the file
  named as FAILED, everything else goes back (seen at eaae2b0). To get it back:
  `chattr -i` the directory, run the rollback again, set the flag again.
- **Package files from a kept `.deb` that found no room when they were unpacked
  are not unpacked again in the same run** (a rerun does it), and the room kept
  for them (`to_put`) counts them once, though they are written twice: staged in
  `members/`, then as a temp file. The rollback's own copies can take the rest.
- **After a sync that failed, a rerun in the same boot can end with exit 0 without
  proof.** The sync of a batch's finished changes fails once: the run ends with
  exit 1 and names the steps. The rerun (unattended 10 seconds later) finds the
  files as wanted and ends with exit 0; the kernel reports a write error once.
  The window is small: content is written and synced as temp files first. On an
  ext4 whose device really had no room at writeback, the first run failed at the
  sync of the temp files, the rerun wrote them again, and read from the device
  after a fresh mount they were right (run by the maintainer, eaae2b0). Only a
  file written in place (it has other names) has new content at the later sync.
- **Somebody's edit of a file that a process the session left running wrote less
  than 100 ms before L counts as the session's** (`IN_FLIGHT_NS` in
  `src/rollback/model.zig`: a call logged that shortly before L may still run) and
  is overwritten, as for a file written after L (`docs/rollback.md` -> The session's
  end). Run by the maintainer at eaae2b0 with 150 files, one written every 20 ms
  across L, all edited by somebody else afterwards, then `--skip-conflicts`: the
  edits of the 60 written more than 100 ms before L stayed (conflict), those of the 4
  written less than 100 ms before it and of the 86 written after it were overwritten,
  and a rollback of the rollback brought back all 150 edits.
- **ZFS: the reserve holds nothing** (read, not tried: no ZFS here). `fallocate`
  there makes a sparse file after a look at the free space, so `try` starts as
  if a full disk were covered. ZFS is not a tested target.
- **A step a boot part did, whose repetition then failed** (an access object the
  boot wrote over, on a disk with an error): a person's next run leaves it,
  "changed again since: left", exit 4; one more with `--force` puts it back
  (read; the case of a file that is no access object was run).
- **A sync that fails right after the temp files of a batch are written**: the
  steps fail and the temp files (`.hostgraph-rb-*`) stay beside the originals
  until the rollback is run again (`rollback.sh` removes them at once).
- **btrfs, a program that keeps filling the disk**: freed space comes back with
  btrfs's next commit, so a rollback may end with failed steps (exit 1); run
  again, once there is room, it does what is missing (`rb-full-disk-writer`
  prints what happens).

From the review of part 3b (what was run: "The review of part 3b" above):

- `systemctl isolate TARGET`: what it stops is not named by the session and
  stays down.
- An alias that the session made, used and removed again names nothing: no
  link is left that says which unit it was.
- A service that the session ended with a signal (`pkill nginx`): left and
  named.
- A job of another type than oneshot that ran before the session, needs A and
  ended by itself: started again with A.
- The session stops A, starts it again and changes no file of it: what went
  down with A stays down and is named.
- A, broken by the session, fails after its end and takes B along, and the
  rollback is killed between the start of A and that of B: the next run leaves
  B down.
- B needs A and was up at the session's end. A person stops and starts A after
  it, which takes B down, and the rollback restarts A for its configuration: B
  stays down, not named. Nothing tells this from a B that the person stopped.
- The rollback's own stop takes B along (`PartOf=X`) and it is killed before it
  starts B again: the next run takes B for one that somebody stopped, and it
  stays down, not named. An uninterrupted run starts it.
- B needs A, fails by itself after the session (it needed what the session
  changed in A) while A stays up: left and named.
- A person stops B after the session, then `--to 1`, then the full rollback: B
  is down in what the first one left, so the second starts it with A (named).
  `rollback.sh` leaves it.
- `--to 1`, a rollback of that rollback, then the full rollback: a unit the
  session started counts as "started after an earlier rollback of the session"
  and runs on, named.
- A file of `/etc` that has the name of a file of application data, overwritten
  in place with that data and then moved out of `/etc`: what it was before the
  session says that it is configuration, so its old content goes back. If the
  session deleted the data, that was its last copy.
- Application data moved or copied over a file of `/etc` (or `/usr`, `/boot`), and
  a new file in a database that was moved into `/etc`: the path says that it is
  configuration, so the older file goes back, the new one goes, and if the
  session deleted the data, that was its last copy, exit 0. The report says only
  "/var/lib/X (app-data, never restored: N paths made, changed or deleted in the
  session)". To get it back: `hostgraph rollback` of the rollback's own
  transaction (its last line names it) puts the data and the file back, tried
  for all three. `rollback.sh` keeps no copy.
- `try` and a database that the session moved and whose server it started
  itself, not through systemd: what the server writes at the new place counts as
  a change, so a login can stay older than the last change and `confirm`
  refuses; `--from-any` confirms (read in `lastChange`, not run).
- `hostgraph` without arguments does not list `confirm` in its usage text;
  `hostgraph confirm --help` and the guide do.
- A new file that the session made beside a copy of application data, in a
  directory that was there before the session, goes with the rollback, the copy
  stays (in a directory of the session's own it stays with it). So a database
  that a process of the session started on the copy may not be whole after an
  unattended rollback; by hand the conflict comes first (exit 3).
- A database copied to a new place while the original stays or is only renamed:
  the copy goes, with what was written to it, exit 0, as at 8c16e99 (run there by
  the maintainer: exit 0 by hand, unattended and with `rollback.sh`). To get it
  back: `hostgraph rollback` of the rollback's own transaction brings the copy
  back with what was written to it (not possible after `rollback.sh`, which keeps
  no copy). To avoid it: `hostgraph confirm`
  before the application writes there.
- Application data with `+i` moved over an older file: the data stays, the `+i`
  is gone after the rollback.
- Application data linked over a package file whose original was not saved
  (`ln -f /var/lib/X/t /usr/share/P/big`, GNU `ln`: a link and a rename): the
  package file is not put back from its kept `.deb`, "another object is at its
  path", exit 4 with the command that repairs it. As before part 3b.
- A package file over `--max-copy-size` that the session moved into an
  application's directory and wrote to, its package removed in the session: the
  file goes back to its place with what was written, exit 4. The report still
  advises `apt-get install --reinstall` of the package, which would write the
  package's version over the data that was kept: copy the file away first.
- A unit masked by somebody else after the session's command ended, while a
  process of it still runs: the binary names it, `rollback.sh` does not.
- A file rewritten through a temporary file in an application's directory
  (`sed -i`), and a new file of the same name elsewhere: that one is taken for
  its last copy. Named, exit 3 by hand, 4 unattended; `--force` removes it.
- Application data moved over an older file and then deleted, and a new file
  made there: the same false conflict.
- A file from elsewhere that was moved into an application's directory and then
  replaced there by a rename: a conflict, exit 3 by hand, 4 unattended. The new
  file stays; the old one does not go back to its place (it is saved; `--force`
  puts it back and takes the new one away).
- A directory of the session's that takes the place of one from before it, with
  a directory that the session made in the old one and moved over (`mkdir a/d;
  mkdir n; mv a/d n/d; mv a old; mv n a`): a conflict that cannot be forced,
  "directory holds d", nothing changed; with `--skip-conflicts` or unattended
  exit 4, everything back, an empty `n` stays. As before part 3b.
- A unit that was still on its way up at the state rolled back to (a slow
  `Type=notify`, a restart loop) is taken for a job that ended by itself: what
  took it down does not bring it back. It is named.
- A file whose path does not say what it is and that has the name of a deleted
  file of application data (`rm -rf /var/lib/docker` with an image in it, and
  `.bashrc`, `.profile`, `/var/lib/pam/*` or `/var/lib/shells.state` changed)
  is taken for its last copy: named, exit 3 by hand, 4 unattended with the rest
  back; `--force` restores it.
- A rollback that cannot sync what it left (EIO) stops before its unit steps
  and the kernel parameters: exit 1, the marker stays, services it is to start
  are down until the next run, which finishes (seen with one injected error at
  each `syncfs`). As after any other failed sync.
- A service that hit its start limit in the session, which changed its
  drop-in and never named it: the start is refused, then it is reset and
  restarted. It runs; exit 4 for the refused start. The binary and
  `rollback.sh`.
- An nf_tables commit the log lacks can count as somebody else's when the
  first `net` event of a netfilter socket has no `gen` (`Log.first` in
  `src/net/attr.zig` then takes a later one). Shown with a hand-made log only:
  with no descriptor free the session's own `nft` fails (EIO) and commits
  nothing.

**A socket whose service runs and does not require it is not restarted.**
systemd starts no socket while its service is active ("Socket service x.service
already active, refusing"). When the session changed the port of `x.socket`
(a drop-in or a full unit file) and `x.service` has no `Requires=x.socket`,
the rollback's restart fails: exit 4, "units: restart x.socket failed", the
socket is down and the service still holds the session's port (tried on
hg-deb13; the same before this change with a drop-in). Ubuntu's `ssh.service`
requires `ssh.socket`: both are restarted, open logins live on.

**A crashed session's directory that holds a daemon's files stays** (decided:
until after v0.2.0). `apt-get install nginx` in a session makes
`/var/lib/nginx`, nginx, started through PID 1, puts its directories there,
and the machine or the supervisor dies before the session's end. The walk at
the session's end would have named them as `external` events; without it no
event does, so the directory is not removed. By hand exit 3, "cannot be
forced"; with `--skip-conflicts`, `--force` or unattended exit 4: everything
else is back, the directory stays with the daemon's files, possibly under its
first name (`/var/lib/nginx.dpkg-new`). `rollback.sh`
does the same, with the same exit codes (tried on hg-deb13).

**An AppArmor profile a package loaded stays in the kernel** after the
rollback removed its file; so it does after `apt-get purge`. It confines the
next program at that path until a reboot. Seen with mariadb-server 11.8 on
hg-sandbox: installed again in the same boot, its `mariadb-install-db` was
refused by the old profile and the server did not start. `apparmor_parser -R`
or writing the name to `/sys/kernel/security/apparmor/.remove` unloads it.

**`healnet.sh disarm` can report success while the reboot stage works**: when
the heal stage hangs with the lock, the reboot stage kills it after 150 s and
goes on without taking the lock itself; a `disarm` that waits gets it and
moves the saved state away. The stage then empties the live rules, loads
none, leaves `/etc/ufw` as it is and reboots: one reboot after "disarmed",
the host as its files say. Found by reading, not by a run.

**`confirm` counts what a program writes under a temp name of its own**:
the path table knows readline's temp names of the history files
(`docs/path-classes.md` -> `shell-history`), not those of zsh, `less`, vim or
an editor, nor a `HISTFILE` outside the list. A login made before the shell's
exit is then refused, with the change named; one made after it confirms
(`docs/try.md` -> What a shell writes at its exit). A rollback removes or
puts back such a file like any other.

**"Could not look" counts as "is not there"**: gone from capture (one
rule, `docs/events.md` -> When the supervisor cannot look), from the
judging of objects (no line in `end_state` after a failed read, a conflict
in that run) and from the rollback's steps (one pass over `exec.zig`,
`live.zig`, `endstate.zig`, `from.zig`: "Looks the rollback swallowed"
below; `script.sh` has the same three answers since the repairs after the full
review, and so have the network, unit and kernel-parameter parts); open:

- A session with `final` events that left processes running (L): what
  counts as the session's although changed after its last event is not
  listed in the rollback's report ("counted as the session's, though
  changed after ..."). `plan.zig` prints that note only for a session
  without `final` events. `rollback.sh` prints it. Text only: what is
  done is the same.
- A directory's times that cannot be put back because the directory
  cannot be looked at stay changed, and nothing says so.
- `rollback.sh` with this session's `end_state` unreadable stops
  (`needs_person` at boot). It takes two faults: that file and no usable
  binary.
- A rollback a person started without a mode, interrupted after its first
  change, whose `end_state` is bad at the next boot: that boot stops at the
  first object not yet back (a conflict; a person is needed), and by hand it
  is refused until the file can be read. Two faults; nothing is overwritten
  (`rb-end-unread` stopped).
- `rollback.sh --pending` goes by `end_state` also when the binary's run of
  the same rollback went without it; if that file is bad or has no end in
  it, a person is needed (exit 2). Measured: what somebody changed since is
  skipped, not overwritten.
- `test/goal/healnet.sh`: systemd stamps a persistent timer when it fires, so
  a power cycle in the seconds a stage works uses that stage up.

- Links on the way: a symbolic link that leads to `/proc/self/...` (a log
  file linked to `/dev/stdout`) is resolved with the supervisor's own
  `/proc/self`; the direct names (`/proc/self`, `/dev/fd/N`, `/dev/stdout`)
  are not. Absolute links inside a chroot: see chroot below.
- A checkpoint's client waits while the supervisor has no descriptor to
  accept its connection.
- `show` does not list an `uncaptured` event without a path (its JSON
  counts it; the rollback's report has it).
- With try.jsonl unreadable the watcher runs no health check (the root's
  end is not known); `confirm` does. A complete line of try.jsonl that
  does not parse is skipped (older versions ended a write that was cut short with
  the next one).
- **A `/usr` that is not the host's** (a chroot or image tree) has no
  exemption from the lock names: linux-headers' directory
  `.../rcutorture/configs/lock` in it is left as runtime state, and the
  directories above it are conflicts that cannot be forced (exit 3 by
  hand). Seen in the measuring runs, which upgrade a chroot copy; on the
  host `/usr` is `system` (`docs/path-classes.md`).

Known issue of v0.1.0-alpha.1 (fixed on `main`, ships in v0.2.0, no
alpha.2): `hostgraph recover` can remove the pending marker of a
rollback that is still running (manual recover during a live rollback,
or a reused pid after a power loss during a boot-time resume); see
"`recover` removed a live rollback's marker".

`confirm`:

- **An `external` change is dated by the file's ctime now**
  (`lastChange`): a file made outside the session while it runs, then
  written by the session, is named as "step 0, external PATH" at the
  session's last write. `confirm` refuses all the same, but says "open a
  new one" instead of naming the command that writes. Seen in
  `try-confirm-running` leg 5 on hg-u24 and hg-sandbox (the test made
  the file just after the start).

Capture and correctness:

- **Single-threaded notification loop.** A slow copy (pkgcache.bin, 300 ms+)
  stalls every process in the session.
- **TOCTOU.** Paths are read from tracee memory and resolved before the
  kernel executes the syscall; a multi-threaded tracee can change the path
  buffer or swap a symlink in between. Recording may name the wrong file.
- **Events precede the syscall.** A syscall that then fails (EACCES, ENOENT,
  EEXIST) is still logged as a mutation. Rollback steps are conditional,
  so such an event's inverse finds its post-state missing and is reported
  as already done (scenario `rb-failed-syscall`).
- **Directory renames** record the directory, not the subtree. Rollback
  goes by object, not by path, so it handles them (scenario
  `rb-dirrename`); `show` still lists paths as they were named.
- **A session recorded by an older version lacks `final` events**: beneath a renamed
  directory (`echo a > d/f; mv d d2`, no line at `d2/f`), and at the first name of a file
  changed through a hard link that then went (`ln d/f o; chmod 600 o; rm o`). Its rollback
  still overwrites what somebody wrote there after the session, exit 0; the text is in
  the rollback's `undo/`.
- **chroot / per-process root**: resolution uses `/proc/<pid>/root`, but
  `pivot_root` and mount namespaces created inside the session are untested.
- **Not captured**: sysctl, netfilter and routing state (phase 2 steps
  12, 13), `ptrace`/`process_vm_writev` into processes outside the session.
  Timestamps, `chattr` flags, all xattrs and ACLs of originals, and old
  flags for `file_setattr` are captured since phase 2 step 1.
- **State changed through ioctls is recorded, not captured.** Notified:
  `FS_IOC_SETFLAGS` (0x40086602) and `FS_IOC_FSSETXATTR` (0x401c5820),
  captured as `setattr`; and the record-only list in
  `src/supervisor/syscalls.zig` (`record_only_ioctls`), recorded as
  `uncaptured` with the ioctl's name and filesystem, never rolled back:
  - btrfs: `BTRFS_IOC_SUBVOL_CREATE`, `BTRFS_IOC_SUBVOL_CREATE_V2`,
    `BTRFS_IOC_SNAP_CREATE`, `BTRFS_IOC_SNAP_CREATE_V2` (a new subvolume
    or snapshot appears with no `mkdir`), `BTRFS_IOC_SNAP_DESTROY`,
    `BTRFS_IOC_SNAP_DESTROY_V2` (a whole subvolume disappears with no
    `unlink`/`rmdir`), `BTRFS_IOC_SUBVOL_SETFLAGS` (read-only flag, `btrfs
    property set ro`), `BTRFS_IOC_DEFAULT_SUBVOL` (the subvolume mounted
    by default, which can change what boots), `BTRFS_IOC_SET_RECEIVED_SUBVOL`.
    Other btrfs properties are `btrfs.*` xattrs and are recorded as
    `setxattr`. Clone and dedupe (`FICLONE`, `FICLONERANGE`,
    `FIDEDUPERANGE`) write into a destination fd opened for writing, which
    is captured at open.
  - generic: `FS_IOC_SETFSLABEL` (same number as `BTRFS_IOC_SET_FSLABEL`),
    `FS_IOC_ENABLE_VERITY` (the file becomes read-only for good),
    `FS_IOC_SET_ENCRYPTION_POLICY`, `FS_IOC_SETVERSION` (changes the inode
    generation that identifies objects where there is no birth time).
  - ext4: `EXT4_IOC_SWAP_BOOT`, `EXT4_IOC_MOVE_EXT` (the donor fd is open
    for writing; the original is captured only if it was opened for
    writing too), `EXT4_IOC_SETFSUUID`, `EXT4_IOC_RESIZE_FS`.
  Not notified at all: every other ioctl, including other filesystems'
  own state ioctls (XFS, f2fs, bcachefs beyond the shared ones) and
  `FS_IOC32_SETFLAGS` (0x40046602), the 32-bit form of `FS_IOC_SETFLAGS`,
  which only the compat entry accepts (the filter kills compat calls;
  from the kernel source, not verified on a machine).
- **Symlink atime**: reading a symlink's target (`readlink`) updates its
  atime; there is no `O_NOATIME` for that. `before` and `final` hold the
  value from before the read. Files and directories are read with
  `O_NOATIME`.
- **`held` race**: at a checkpoint, a file held open for writing is copied
  while its holder may be writing; the saved state can contain part of a
  concurrent write (`docs/events.md` → Checkpoints).
- **Kernel state outside phase 2** (known gaps, neither recorded nor
  rolled back): kernel modules loaded or unloaded during the session
  (`modprobe`, `insmod`, `rmmod`, and modules the kernel autoloads when the
  session needs them), mounts (`mount`, `umount`, bind mounts, mount
  namespaces the session creates), tc qdiscs and filters. A rollback must
  list them as not covered when the session ran `modprobe`, `mount` or
  `tc`.
- **Daemons acting for the session**: `systemctl enable` is done by PID 1,
  `hostnamectl` by systemd-hostnamed, and so on. These writes are outside the
  process tree and are not seen.
- **Hardlinks**: the first touch of an inode records `same_inode_as` for later
  paths of the same inode. A link the session added or removed is undone
  (`rb-hardlink`). An atomic replace in the session (`sed -i`, editors,
  dpkg) breaks a hard link; rollback gives the file its name back with `link()`: of a name the plan
  knows, else of the file itself by its handle, whatever its names are, else
  of the name an earlier step put back for the same file (also for package
  files from a kept `.deb`, `rb-pkg-hardlink`). Every name the log mentions
  is one inode again, also when every name was changed, and so is a name the
  log never mentions (`rb-unnamed`).
- **A name the log never mentions, without a handle**: `rollback.sh` (a shell
  has no such call; it looks in the directories of the file's other names,
  `link_src`), a filesystem without handles (overlayfs, some network
  filesystems) or one whose handle no longer reaches the file (FUSE), a session recorded before
  there were handles. The name comes back as a copy; if the session had
  changed the file, every rollback of the session names it, exit 4. An
  unchanged one is listed apart (`links`: the report, `--json`, `meta.json`,
  `show`), exit 0. The same with a handle when a program runs from the file
  (ETXTBSY), when its original comes from a kept `.deb`, or when somebody
  changed it after the session.
- **Somebody removed the unknown name after the session**: exit 4 although nothing
  holds the change any more. The rollback cannot know it: ESTALE can also come from
  another filesystem mounted there (measured: xfs, its UUID not yet known to udev).
- **A rollback of a rollback, after somebody removed the other name**: the
  name the first one gave back is then the file's last and stays. Where another
  file must go to its place, it can end up as `.hostgraph-rb-hold-N` beside it:
  named, exit 4, nothing lost.
- **"identity event for an unknown create" under "log anomalies"** after every
  rollback of a rollback that made links: a false alarm, the rollback is right
  (for the full review).
- **nlink counts the session's own links**: dpkg links `f.dpkg-tmp` to `f`
  before the rename over `f` that records `f`'s original (seq order:
  `link` with `before: null`, then the uncaptured or captured rename), so
  that original's `nlink` is one too high per such link (hl1.bin: 4 for
  2 names). The model counts links of a pre-session object made before
  its original was recorded (`added_links`) and subtracts them.
- **The walk of open files at a checkpoint is narrower than the one at
  L.** `checkpointCapture` reads each process's own fd table; a file held
  only by a thread with a table of its own (`unshare(CLONE_FILES)`) or
  only through a shared writable mapping is not saved as `held`, and a
  write through it after the checkpoint is not undone by `--to`. The walk
  at L and before a stop (`leftovers.zig`, `jd_held`) sees both, and all
  of `/proc/PID/maps` (it once read 1 MiB); what it cannot read makes
  every object count as reachable (`rb-left`, legs m, t, xm, xt).
- **Inherited writable fds** are recorded as `uncaptured` (regular files only);
  writes through them are not seen. At a checkpoint they are saved like
  any held file, but `rollback --to` leaves them as they are (listed:
  "open for writing since before the session, never restored").
- **Directory times after `--to`** for directories the session created
  before the checkpoint: capture records `parent_before` (a directory's
  times before an entry change) only for directories that existed before
  the session, so when such a directory's entries change after the
  checkpoint, `rollback --to` cannot put its times back and it keeps the
  rollback's. Fix: record `parent_before` for every directory on its
  first entry change of a capture interval after the first one.
- **After `rollback.sh` alone, nobody plans further back.** When the
  boot unit's `rollback.sh --pending` finished a rollback the binary
  started, the binary rebuilds that rollback's end state from its plan
  and the host (`docs/rollback.md` -> Chains), so going further back
  works. Without the binary, `rollback.sh --to N` and then `rollback.sh`
  (full) is still a dead end: the full script sees the first run's
  changes as conflicts (exit 3; `--force` would put the session
  originals back over them, which is right here, but `--force` also
  overwrites anything else changed). Not cheap: the full script would
  need, per post-checkpoint step, the checkpoint state as an accepted
  "already done" (the `rollback-to-N.sh` objects' identities are those
  of copies it made, unknown when the script was written), i.e. a record
  written by the first run (identities of what it put back) that the
  second reads. Design sketch: `rollback-to-N.sh` appends `ident` lines
  (step, dev, ino, btime) to its `completed`; `rollback.sh` reads the
  latest `completed` of each `--to` and accepts those identities as the
  session's end state for that step's object.
- **Rebuilt end state and the clock.** The binary takes a path's state
  from the host only when its ctime is earlier than the `completed`
  record's `end_ns` minus the coarse-clock window (3 ticks + 1 ms, as for
  crashed sessions): the script's changes in its last milliseconds count
  as changed after it (a possible conflict, never an overwrite). A clock
  stepped backwards after the script ran makes later changes look like
  the script's; content changes are still caught then (a done step's
  check compares content), directory times and metadata are not. On a
  small plan the script ends milliseconds after its last change; the
  binary's dry run and plan still found every step done:
  `rb-checkpoint` 20/20 on hg-deb13 (13 ms window).
- **Orphans**: a process reparented to the supervisor before its first
  filtered syscall has unknown ancestry: `chain` is `[root, "?", ...]`.
- **Step labels are hooks, not enforcement**: a bash session can remove or
  fake the `PS0`/`PROMPT_COMMAND` hooks. Removing both within one line leaves
  that line open, and every later command is attributed to it.
- **Application data** (`/var/lib/postgresql` etc., `src/pathclass.zig`
  `app_data_dirs`): recorded and never restored by rollback (invariant
  6); record-only at capture since phase 2 step 9 (no copy of the
  original, so nothing to put back by hand either).
- **Record-only paths and hard links** (phase 2 step 9): a write through a
  record-only name of a file with other names is copied (nlink > 1), but
  only the logged name is in the plan: an `/etc` name of the same inode
  that the session never named is neither recorded nor restored (as
  before step 9; `classes-capture` shows it). Same fix as Hardlinks
  below.
- **Group-commit loss window** (`--fsync group`, the default): up to
  `--fsync-interval` ms (50) of exec/create/change-of-captured-path events,
  and removals/renames/xattr changes of session-created objects, can be
  lost in a power failure. Rollback may then leave leftover objects behind.
- **Identity of a created object has a window** (`docs/events.md` ->
  Object identity): a file somebody else makes and renames over a new one
  before the first look is taken for the session's; the numbers are in
  `docs/rollback.md` -> Limits. The exact answer (the inode the call made,
  from the kernel) is phase 5: eBPF, fexit on `security_inode_init_security`
  or the create paths, or `fanotify` FID events.
- **vfat**: `id` holds an inode number the kernel makes up; it changes
  when the inode leaves the cache. Not looked at further.
- **`kill -9` of the supervisor** leaves the empty cgroup directory and
  `meta.json` with `status: running`. Fail-closed holds (the session gets
  `ENOSYS`). Rollback treats it as crashed once no hostgraph process with
  its pid runs (D4). Seen again in phase 3 spike 1b (hg-deb13): systemd
  killed a rollback at its start timeout, and the rollback's supervised
  reinstall (`trace --part-of`) left its cgroup. Who removes it: the
  rollback of the crashed session (phase 3 step 3), and so step 5's
  unattended rollback after a `try` whose supervisor was killed.

Rollback (phase 2, step 3):

- **A network object left as it is ends with exit 0** when a process left
  running changed it and its end state is not known (row 11, "left, and
  said"), in the binary and `rollback.sh`. Without any end snapshot of the
  network, in the session's own boot, both end with 4
  (`rb-net-iptables`). Not decided whether the first should too.

- **Directory mtimes** (rollback_data 2, phase-2.md step 4b). Adding or
  removing an entry changes the directory's mtime and ctime, and so does
  the rollback's own atomic restore (temp file + rename) in a directory
  the session never changed: the first version restored only the
  session's directories, and with directory mtimes in `treefp` 9 of 14
  rb-* scenarios failed on exactly that. Hence the end pass over every
  directory the rollback changed. Two traps found on the way: the dry
  run's overlay hides the live directory from the "unchanged since the
  session" check (so it is decided up front, at the session-end path);
  and logging the rollback's own `utimes` made the directory "touched" in
  the rollback transaction, whose rollback then wanted a metadata restore
  with no original (a directory `utimes` is now a times record only).
  A session crash can lose the times of the directories changed last
  (group-committed events; the same crash leaves their new names behind).
  The rollback's own records are durable at no extra fsync: an original
  put back through a temp logs the temp's create (with `parent_before`)
  and the rename's WAL event, synced together, before the temp exists;
  the temp's identity follows group-committed (a resumed step judges a
  copy of the original at the path as done, and `final` has the id).
- **Write-ahead is per step.** Each step syncs its event, its file and its
  directory before the next step: about 4 fsyncs per step. Not batched;
  fine for config-sized sessions, slow for a dpkg session with thousands
  of paths (measure in step 6).
- **Crashed sessions** have no `final` events. A step then counts as a
  conflict when the object's ctime is no earlier than the session's last
  event (any op, `exec` included) minus a window of 3 coarse-clock ticks
  + 1 ms (Kernel quirks: file timestamps lag). Events precede their
  syscalls, so an object the session changed within that window before
  its last event conflicts too: its reason says the two cannot be told
  apart, and `--force` restores it (scenario `rb-crashed`). A change
  after the last event is never missed (its ctime lags by less than the
  window), unless the clock was set back in between.
- **Successors are followed only through rollbacks, and only
  replacements.** When a later rollback of another transaction replaced an
  object with a restored copy (a rename over it), the copy counts as the
  object. A copy it *recreated* (the later session had removed the name)
  is not followed: B removes A's new file, B's rollback recreates it, A's
  rollback finds another object. Such a step is a conflict, never
  skipped: a restore or move as usual; a remove, when what is there equals
  the session's end state and its directory is the one the session left
  it in, "another object, the same as the session left it (put back by
  another rollback?)", forceable. Before, a remove counted as "already
  done (kept)", left the copy and could exit 0 (found by `rb-script`). Following recreations is possible (the later session's
  `unlink` has the object's `id`, its rollback's `identity` has `rb_obj`);
  `rollback.sh` reads no other transaction and keeps the conflicts. A
  later session's other replacements (`sed -i`) are conflicts naming that
  transaction, or saying it was rolled back since.
- **Fixed: a unit failed when the rollback removed its unit file stayed
  listed as `not-found failed`** (hg-sandbox, Ubuntu 26.04; the demo
  rehearsal: nginx failed after the session's config typo). The rollback
  stopped the unit and removed its file, but systemd kept the failed
  record, so `systemctl is-system-running` said `degraded`; neither the
  fingerprint nor dpkg sees it. The rollback now runs `systemctl
  reset-failed` after the daemon-reload for the failed states the
  session left (`docs/rollback.md` -> Units, item 7; `rb-daemon-dir`
  cases 7 and 9).
- **Fixed: kept directories stayed under dpkg's temporary name.** A
  directory dpkg made (`/var/log/nginx.dpkg-new`, renamed to
  `/var/log/nginx`) was moved back by the rollback's undo of the rename,
  then kept: by class (logs, invariant 10) or because its removal was
  skipped (`--skip-conflicts` left `/var/lib/nginx.dpkg-new` on
  hg-sandbox). That name is worse than useless: dpkg 1.23.7 (hg-sandbox,
  Ubuntu 26.04), unpacking a package whose directory `<path>` is new,
  finds an existing `<path>.dpkg-new`, its `rmdir` fails with ENOTEMPTY,
  and a child it forks then removes the whole tree (`unlinkat` of every
  entry, files included) before its own `mkdir <path>.dpkg-new`
  (reproduced with `hostgraph-testpkgd` and `strace -f`: a file and a
  subdirectory planted in `/var/lib/hostgraph-testpkgd.dpkg-new` were
  deleted by `dpkg -i`). So a reinstall would have deleted the logs the
  rollback kept. Now a directory the session created stays at its final
  name unless a pre-session object needs one of its names or it held one
  (`docs/rollback.md` -> The plan, Order); kept, it is `/var/log/nginx`.

Rollback resume (phase 2, step 4):

- **A WAL event is intent, not fact.** A crash between a step's synced
  `rename` event and the `renameat2` leaves the temp file and the old
  object in place. The first resume took the temp's `identity` event as
  the object's new identity and called the old object "replaced by
  another file after the session" (exit 3, found by `rb-resume`,
  `after-wal` at a restore step). Identities from earlier runs now count
  only when the rename was logged, the temp is gone and no resume removed
  it. Any other "learned from the log" state needs the same check.
- **In-place `mkdir` had a crash window** between `mkdir` and its
  `identity` event: a directory nobody could identify, a conflict on
  resume. Recreated directories now go through a temp name like files.
- **Markers outlive state dirs.** A test that fails mid-rollback leaves
  `/var/lib/hostgraph/pending/<rid>` pointing at a state dir the runner
  deletes. `recover` removes a marker whose rollback transaction is gone
  but keeps (and reports, exit 1) one whose state dir is missing, since
  that may be an unmounted filesystem; such a marker makes the boot unit
  fail every boot until removed. `rb-resume` removes its own markers on
  exit, and the leak check lists the pending dir.

Security (must be closed before sessions are a trust boundary, phase 5):

- **A root session can attack the supervisor**: `pidfd_getfd` the listener fd,
  `ptrace` or `process_vm_writev` the supervisor, and steal or answer
  notifications itself. Phase 5 must deny these with seccomp errno (no
  CONTINUE).
- Root can also `kill` the supervisor; fail-closed makes the session's
  filtered syscalls fail, which is safe but disruptive.
- The state-dir guard is TOCTOU-bypassable (see the Landlock spike).
