# hostgraph guide

Everything the [README](../README.md) leaves out: the exact scope of what
works, the limits, installing from source, uninstalling, a tutorial, the
commands, how it works, overhead and the FAQ.

It describes the source in this repository. What the released
v0.1.0-alpha.1 does not have yet is marked **(next release)**.

## The demo

The README's video: someone installs nginx on a server, pastes a sysctl
"tuning" from a blog post and makes a typo in the config. The site is
down. Instead of working out what broke, they put the host back exactly
as it was.

It runs 39 s, recorded live on an Ubuntu 26.04 test machine; every command
runs on it as you see it. apt's output runs 3× faster, marked on screen;
nginx was downloaded into apt's cache beforehand. The last command
compares a fingerprint of `/etc`, installed packages, enabled units,
sysctl and network state with one taken before the session.

## What it is

hostgraph runs a shell session (or one command) under supervision. Every
file the session's processes change is recorded together with the command
that changed it, and the original is saved **before** it is overwritten.
Packages, systemd units, kernel parameters and the firewall are recorded
too. Later you can see exactly what changed, and put it back:

```sh
sudo hgr begin                   # a supervised root shell: [hgr 036a79] before your prompt
apt-get install -y nginx         # work as usual inside it
sed -i ... /etc/nginx/nginx.conf
exit
sudo hostgraph show 036a79       # what changed (--tree: by command)
sudo hostgraph rollback 036a79   # put it all back
```

It is not a VM or disk snapshot. A snapshot rolls back the whole disk,
including logs, databases and everything other people changed in the
meantime. hostgraph rolls back **only what this session did**, tells you
which command did it, and stops instead of guessing when something changed
after the session.

## Status in detail

**Alpha.** It works and is tested on a kernel matrix, but it is new
software that changes your system as root. Try it on a test machine or a VM
you can recreate first.

Tested on Ubuntu 24.04 (kernel 6.8, and 5.15 mainline as the floor),
Ubuntu 26.04 (7.0) and Debian 13 (6.12): real VMs, no containers. The
last full run of the end-to-end suite (184 scenarios; on the older kernels
2 or 3 skip a syscall or Landlock ABI the kernel lacks) passed on all
four, each with a leak check that fails the run if anything on the host
differs afterwards.

### What works today, exactly

Recording:

- `hostgraph begin` / `hgr begin` starts a supervised shell; each typed command line is a step. `hostgraph trace -- CMD` supervises a single command (a script, a configuration run, ...). `hostgraph checkpoint LABEL` works inside a session.
- `hostgraph list` and `hostgraph show TX [--files] [--tree] [--json]` show every change with the command and the process chain behind it.
- Originals are saved durably before they change (write-ahead). If the supervisor dies, the session's supervised syscalls fail instead of running unrecorded.

Rollback (`hostgraph rollback TX`):

- Files and directories: content, type, mode, owner, symlinks, all xattrs including ACLs, `chattr` flags, timestamps (not ctime).
- Changes daemons make on the session's behalf in `/etc` and in directories the session created are rolled back too (e.g. nginx creating `/var/lib/nginx/body` when the session starts it).
- Packages: `apt install`, upgrades and removals are rolled back as files, together with the dpkg database. No maintainer script runs. A package whose files were not all saved is reinstalled from the `.deb` kept for it.
- systemd units: the enabled/disabled/masked state goes back; units the session started (or whose unit file goes) are stopped, and a failed state it left is reset.
- sysctl: the values the session set, and those a service it started or reloaded changed.
- Firewall (nftables, iptables-nft and iptables-legacy, ufw, ipset), links, addresses, routes and rules, in the boot the session ran in. Rules other processes add to other chains, during or after the session, are left alone.
- `--dry-run` shows the plan. Conflicts stop the rollback before it changes anything; `--skip-conflicts` and `--force` override that.
- `rollback TX --to LABEL` (or its number) rolls back to a checkpoint; another rollback goes further back.
- A rollback is itself a transaction, so it can be rolled back: its files, packages and units, not its network changes.
- A rollback interrupted by power loss finishes at boot (`hostgraph-recover.service`, or `hostgraph recover`); tested by crashing the test machines in the middle of rollbacks.
- Every finished session's directory has a plain POSIX `rollback.sh` that works even if hostgraph itself is gone.
- Logs, shell history, caches and application data (`/var/lib/postgresql`, `/var/lib/mysql`, ...) are never rolled back. That includes a database the session itself installed: its data stays, without its package and its user, so its files show numeric owners. A database the session moved stays where it is now, with what was added to it since; where the rollback would have to remove or overwrite its last copy, it stops and says so (`--skip-conflicts` rolls back the rest) **(next release)**.

### In main, in the next release

- `hostgraph try --confirm 5m -- CMD` rolls everything back if you don't confirm in time from a new SSH login, including when your SSH connection is gone or the host reboots, and sooner when a health check fails ([`try`](#try-rolled-back-unless-you-confirm)).
- `hostgraph blame /etc/nginx/nginx.conf` says which session and command changed the file ([`blame`](#blame-who-changed-this-file)).
- `hostgraph show` starts with a summary on one screen; `last` names the newest session.
- A rollback stops the processes the session left running, and puts back the network of a session whose supervisor died.

What else changed: [`releases/v0.2.0.md`](releases/v0.2.0.md).

### Later

- Preview (dry run) shows plan vs. reality, with config validators (`nginx -t`, `sshd -t`, ...).
- The agents' MCP server offers `begin / exec / checkpoint / commit / rollback`.
- Host-wide recording is `hostgraph record on`.

### Not covered

Honest limits, by design or not yet:

- Changes made **outside** a session (cron, other users, another SSH session) are not recorded as the session's. Those in `/etc` while a session runs are noticed and listed as changed outside the session, and left as they are. When one touches something the session changed, the rollback reports a conflict instead of overwriting it. Host-wide recording is on the roadmap.
- The outside world: HTTP requests, emails, writes to remote databases and APIs.
- The contents of running databases. Their files are application data and are never restored.
- Kernel modules, mounts and tc qdiscs, for now. A rollback lists them as not covered when the session ran `modprobe`, `insmod`, `rmmod`, `mount`, `umount` or `tc`.
- Background processes the session started (`nohup foo &`) keep its session open (still supervised) until they exit. A rollback stops them first and undoes what they changed **(next release)**; v0.1.0-alpha.1 refuses until they have exited.
- Containers: dockerd creates them, outside the session, so they are not rolled back. A rollback and `show` list them as not covered when the session ran `docker run`, `docker create` or `docker compose up` (`podman` the same).
- Network state and kernel parameters go back only in the boot the session ran in; after a reboot the restored files take effect when they are next loaded.
- 64 MiB in `/var/lib/hostgraph/reserve` stay taken from the first session on **(next release)**: room for a rollback's own records on a full disk. `hostgraph try` refuses to start without room for it; `trace` and `begin` say so and go on. On a full disk the copies a rollback makes of what it overwrites may not fit: it goes on and names those files, and a rollback of that rollback cannot bring them back.
- Only x86_64, only dpkg-based distributions (Debian, Ubuntu). Ubuntu 22.04 and Debian 12 are expected to work but are not in the test matrix.
- Sessions run as root. Non-root sessions come with the agent work.

More, per area: [`rollback.md`](rollback.md) → Limits.

## Install

Requirements: Linux x86_64, kernel 5.15 or newer with cgroup v2 (default on
Ubuntu 22.04+ and Debian 12+), root. Run `sudo hostgraph probe` to check a
machine (without root it cannot test everything).

### From a release

```sh
VERSION=v0.1.0-alpha.1
BASE=https://github.com/hostgraph/hostgraph/releases/download/$VERSION
curl -fLO "$BASE/hostgraph-$VERSION-x86_64-linux.tar.gz"
curl -fLO "$BASE/SHA256SUMS"
sha256sum -c --ignore-missing SHA256SUMS

tar xzf "hostgraph-$VERSION-x86_64-linux.tar.gz"
sudo install -m 0755 "hostgraph-$VERSION-x86_64-linux/hostgraph" /usr/local/bin/hostgraph
sudo ln -sf hostgraph /usr/local/bin/hgr
sudo hostgraph probe
```

One static binary, no dependencies. It shells out to `dpkg`, `apt-get`,
`systemctl`, `nft`/`iptables`, `ipset` and `ip` where they exist.

**The boot units.** The first `hostgraph rollback` (or `try`) on a machine
installs `hostgraph-recover.service` and, **(next release)**,
`hostgraph-recover-late.service` (`/etc/systemd/system`; `sudo hostgraph
recover --install-unit` does it ahead of time). At boot they finish
interrupted rollbacks, if there are any, and roll back a `try` nobody
confirmed: the files before anything else starts, the rest late in the boot,
with a reboot in between when files changed. They run their own copy of the
binary, `/var/lib/hostgraph/bin/hostgraph`; if no binary runs, each
interrupted rollback's `rollback.sh` instead. v0.1.0-alpha.1 has the first
unit only; it does everything, with the binary at the path that last ran a
rollback. `try` also installs `hostgraph-try.timer` and
`hostgraph-try.service`, active only while a `try` waits.

### From source

You need [Zig 0.17.1](https://ziglang.org/download/) exactly (pinned in
`.zig-version`; other versions are not supported). The build always
produces the x86_64 Linux binary, cross-compiled when you build
elsewhere.

```sh
git clone https://github.com/hostgraph/hostgraph
cd hostgraph
zig build -Drelease            # zig-out/bin/hostgraph and hgr
zig build test                 # unit tests, no root needed

sudo install -m 0755 zig-out/bin/hostgraph /usr/local/bin/hostgraph
sudo ln -sf hostgraph /usr/local/bin/hgr
```

### Uninstall

```sh
sudo systemctl disable --now hostgraph-recover.service hostgraph-recover-late.service 2>/dev/null
sudo systemctl stop hostgraph-try.timer 2>/dev/null
sudo rm -f /etc/systemd/system/hostgraph-recover.service /etc/systemd/system/hostgraph-recover-late.service
sudo rm -f /etc/systemd/system/hostgraph-try.timer /etc/systemd/system/hostgraph-try.service
sudo systemctl daemon-reload
sudo rm -f /usr/local/bin/hostgraph /usr/local/bin/hgr
sudo rm -rf /var/lib/hostgraph      # all recorded sessions and saved originals
sudo rmdir /sys/fs/cgroup/hostgraph 2>/dev/null   # an empty control group; gone at reboot anyway
```

Before that, `hostgraph list` should show no interrupted rollback (finish
it with `sudo hostgraph recover`) and no `try` that is `(waiting)`: once
these files are gone, nothing resumes the one or rolls back the other. Sessions recorded with `--state-dir DIR` live in `DIR`.

## Tutorial: your first rollback

Use a test VM. Everything below runs as root (`sudo -i`). The output is
from a real run on Ubuntu 26.04, shortened where it says `...`.

**1. Start a session.** The prompt marker shows you are inside one:

```console
# hgr begin
hostgraph: session 20261228T230148.150Z-d88c40 started (short id d88c40).
hostgraph: 'exit' or 'hostgraph end' finishes it.
[hgr d88c40] root@...:~#
```

**2. Change things**, the way you normally would:

```sh
apt-get install -y nginx
curl -sI localhost | head -1                    # HTTP/1.1 200 OK

hostgraph checkpoint "nginx installed"

printf 'net.core.somaxconn = 65535\n' > /etc/sysctl.d/99-tuning.conf
sysctl -q --system
sed -i 's/768;/65535/' /etc/nginx/nginx.conf    # oops: the ';' is gone
systemctl restart nginx                         # Job for nginx.service failed
exit
```

```console
hostgraph: session d88c40 ended: 5 steps with changes, 44 originals saved.
hostgraph: see 'hostgraph show d88c40 --tree'.
```

(v0.1.0-alpha.1 says 11: it leaves out the kernel parameters `sysctl
--system` wrote.)

**3. See what happened.**

```sh
hostgraph list
hostgraph show last              # the newest session on one screen (or its id)
hostgraph show d88c40 --files    # every path
hostgraph show d88c40 --tree     # by step (the command line you typed) -> processes -> changes
```

`hostgraph show last` **(next release; v0.1.0-alpha.1 prints the list of
`--files`)**. What it does not list it counts, with the option that lists it:

```console
session  20261228T230148.150Z-d88c40  shell, finished (exit), status 1
user     root
host     ..., Ubuntu 26.04.1 LTS, kernel 7.0.0-38-generic
command  bash --rcfile …/shellrc -i
started  2026-12-28 23:01:48 UTC, ran 6.2s
changes  168 paths in 5 steps, 44 originals saved, 1 checkpoint
packages 2 installed (nginx 1.28.3-2ubuntu1.16, nginx-common 1.28.3-2ubuntu1.16)
units    nginx.service failed enabled
sysctl   kernel.core_pattern "|/usr/share/ap…s -c%c -d%d -P%P -u%u -..." → core,
         net.core.somaxconn 4096 → 65535
         32 keys written with their current value (--all)
  M  /var/lib/update-notifier/updates-available  same lines
  +  /etc/nginx/nginx.conf  new, 84 lines
  +  /etc/sysctl.d/99-tuning.conf  new, 1 line
  +  /var/lib/nginx/body  new dir
  +  /var/lib/nginx/fastcgi  new dir
  +  /var/lib/nginx/proxy  new dir
  +  /var/lib/nginx/scgi  new dir
  +  /var/lib/nginx/uwsgi  new dir
files    62 new, 2 changed: 34 in /etc, 22 in /usr, 8 in /var
others   dpkg-db 25 in /var, log 7 in /var, runtime 5 (3 in /var; 2 in /run),
         shell-history 1 in /root, cache 32 in /var
hostgraph show d88c40 --files: every path, --tree: by command, --all: all
```

The end of `show --tree`:

```console
...
── checkpoint 1: nginx installed ──
step 4  printf 'net.core.somaxconn = 65535\\n' > …/99-tuning.conf           0.0s
  └─ /etc/sysctl.d/99-tuning.conf  new, 1 line
step 5  sysctl -q --system                                                  0.0s
  └─ 34 files in /proc/sys  (34 changed)
step 6  sed -i 's/768;/65535/' …/nginx.conf    # oops: the ';' is gone      0.0s
  └─ /etc/nginx/nginx.conf  changed
step 7  systemctl restart nginx          …  # Job for nginx.service failed  0.0s
  └─ systemctl restart nginx  (executed by systemd)
...
```

**4. Roll back.** Look at the plan first, then do it:

```sh
hostgraph rollback d88c40 --to "nginx installed" --dry-run
hostgraph rollback d88c40 --to "nginx installed"   # nginx stays, the tuning and the typo go
```

The plan also names every service the rollback will stop, start or restart
because of a file it puts back, with the reason ("units: restart ssh.service
(/etc/default/ssh put back (EnvironmentFiles))"). `--no-units` leaves them
alone and lists them.

```console
rolling back d88c40 (shell, root, started 2026-12-28 23:01:48 UTC) to checkpoint 1 "nginx installed": 37 actions
  units: reset-failed nginx.service (failed during the session)
  units: start nginx.service (active at the checkpoint)
hostgraph: copied this binary (0.1.0-alpha.1-dev) to /var/lib/hostgraph/bin/hostgraph for the boot unit
hostgraph: installed hostgraph-recover.service and hostgraph-recover-late.service (resume interrupted rollbacks at boot)
units: reset the failed state of nginx.service (failed during the session)
units: started nginx.service (active at the checkpoint)
sysctl: set net.core.somaxconn back to 4096 (set by the session)
sysctl: set kernel.core_pattern back to "|/usr/share/apport/apport -p%p -s%s -c%c -d%d -P%P -u%u -..." (set by the session)
rolled back d88c40 to checkpoint 1: 3 steps done, 0 already done, 0 skipped, 0 failed; 3 paths verified
rollback transaction 20261228T230155.437Z-ef8753 (hostgraph show ef8753)
```

nginx answers again (`HTTP/1.1 200 OK`), `/etc/sysctl.d/99-tuning.conf` is
gone. Now the rest:

```sh
hostgraph rollback d88c40                          # nginx goes too
```

```console
rolling back d88c40 (shell, root, started 2026-12-28 23:01:48 UTC): 161 actions
  packages: 2 installed (nginx 1.28.3-2ubuntu1.16, nginx-common 1.28.3-2ubuntu1.16): back as before the session
  units: stop nginx.service (its unit file goes)
  units: daemon-reload after the files (unit files change)
packages: dpkg-query -W: as before the session
units: stopped nginx.service (its unit file goes)
units: daemon-reload done (unit files changed)
rolled back d88c40: 125 steps done, 2 already done, 0 skipped, 0 failed; 124 paths verified
rollback transaction 20261228T230156.789Z-2a11e8 (hostgraph show 2a11e8)
```

`curl localhost` cannot connect, `dpkg -l nginx` finds no package,
`sysctl net.core.somaxconn` is back to its old value, `/etc/nginx` and
`/var/lib/nginx` are gone. What stays: the logs (`/var/log/nginx`, apt's
and dpkg's), the `.deb`s in apt's cache, and services the session did not
start itself (packagekit, say, which apt wakes up), which are reported.

**5. When something changed after the session.** Rollback does not
overwrite a later change. Here a session writes two files, and one of them
is edited after it ended:

```sh
mkdir -p /etc/hostgraph-tut
printf 'one\n' > /etc/hostgraph-tut/one.conf; printf 'two\n' > /etc/hostgraph-tut/two.conf
hostgraph trace -- sh -c 'echo ONE > /etc/hostgraph-tut/one.conf; echo TWO > /etc/hostgraph-tut/two.conf'
echo edited-after >> /etc/hostgraph-tut/one.conf
hostgraph list | head -2         # the trace's short id: d20a7d
```

```console
# hostgraph rollback d20a7d
rolling back d20a7d (trace, root, started 2026-12-28 23:01:58 UTC): 2 actions
  restore   /etc/hostgraph-tut/one.conf  (changed in step 0)  [CONFLICT: content changed after the session (ctime 2026-12-28 23:01:58 UTC)]
stopped before changing anything: 1 conflict, it can be forced.
  --skip-conflicts runs every step that does not depend on a conflict; --force also overwrites the one that can be forced
```

Nothing was changed, exit code 3. `--skip-conflicts` rolls back everything else (exit
4); `--force` also overwrites the conflicts (here: both files are `one`
and `two` again; then `rm -r /etc/hostgraph-tut`).

**6. Without hostgraph.** Every finished session's directory has a readable
shell script that does the same rollback with POSIX sh and coreutils (plus
dpkg, systemctl and the network tools, for the parts the session changed):

```sh
less /var/lib/hostgraph/tx/<txid>/rollback.sh
sh   /var/lib/hostgraph/tx/<txid>/rollback.sh
```

It takes the same options (`--to`, `--dry-run`, `--skip-conflicts`,
`--force`) and exit codes. Run again after a rollback, it finds the steps
"already done"; only the time of a directory that changed since (here `/etc`,
by step 5) is set once more.

Supervising one command instead of a shell:

```sh
hostgraph trace -- ./deploy.sh
```

## `try`: rolled back unless you confirm

**(next release)** For a change that may lock you out. `hostgraph try` is a
session with a deadline: confirm from a new SSH login in time, or everything
goes back by itself. It needs 64 MiB free the first time (a reserve for a full
disk) and refuses without. This is a real run on Ubuntu 26.04, over SSH; the
mistake is the missing rule for SSH:

```console
# hostgraph try --confirm 3m
hostgraph: checks before the session: ssh, units: passed.
hostgraph: try 5844fc: rolled back unless confirmed within 3m of the shell's exit or a lost connection (hostgraph confirm 5844fc, from a new SSH login)
hostgraph: try: a lost connection is seen by keepalive probes on the login socket (... port 37286) and by unacked output
hostgraph: try: idle limit 30m at the prompt
hostgraph: session 20261224T154546.996Z-5844fc started (short id 5844fc).
hostgraph: 'exit' or 'hostgraph end' finishes it.
[hgr 5844fc] root@...:~# ufw delete allow 22/tcp && ufw default deny incoming && ufw --force enable
...
Firewall is active and enabled on system startup
[hgr 5844fc] root@...:~# exit
hostgraph: try 5844fc: confirm within 3m from a new SSH login (hostgraph confirm 5844fc), or it is rolled back
```

From now on every new connection timed out. Nobody did anything:

```console
hostgraph: 5844fc is not confirmed: it rolls back in 59s (hostgraph confirm 5844fc, from a new SSH login)
```

Three minutes after the exit the firewall went back, 0.2 s after the
deadline, and the next login worked:

```console
# hostgraph list
ID      STARTED               USER  KIND     STATUS                STEPS CHANGES
47ca93  2026-12-24 15:48 UTC  root  rollback finished                  7      12  rollback 5844fc
5844fc  2026-12-24 15:45 UTC  root  try      rolled back (expired)     2      17
```

The same with a rule for SSH, confirmed from a second terminal:

```console
$ ssh HOST hostgraph confirm e47d5b
hostgraph: checks: ssh, units: passed.
hostgraph: confirmed e47d5b (from ..., sshd-session pid 431428, newer than the last change: step 1, net at 15:49:05 UTC): it will not be rolled back
```

- **Why a new login.** The connection you already have stays open under a
  deny rule, and the host cannot test its own firewall: a connection to
  itself never crosses it. Only a login from outside, made after the last
  change, shows that you can still get in.
- **A lost connection starts the clock too.** A silent cut is noticed after
  40 to 95 seconds (in tmux or screen only by the idle limit); if the
  connection comes back in time, the clock stops and your command goes on.
- **A reboot does not help it survive.** A `try` nobody confirmed is rolled
  back at the next boot, before sshd starts.
- **Checks.** `ssh` and `units` run by themselves; add your own with
  `--check 'curl -fsS localhost/health'`. Three failures in a row after the
  exit roll back before the deadline.
- `hostgraph try --confirm 5m -- ./deploy.sh` does the same for one command.

Everything else, limits included: [`try.md`](try.md).

## `blame`: who changed this file

**(next release)** `hostgraph blame PATH` lists every recorded change of one
path, over all sessions and rollbacks, newest first. nginx installed in one
session, its configuration edited in a second, the second rolled back:

```console
# hostgraph blame /etc/nginx/nginx.conf
/etc/nginx/nginx.conf
2026-12-27 06:25 UTC  ca576c  root  changed
    rollback b06dff
2026-12-27 06:25 UTC  b06dff  root  changed by sed
    step 1: sed -i 's/worker_connections 768/worker_connections 65535/' /etc/nginx/nginx.conf
2026-12-27 06:25 UTC  46cd6a  root  created by dpkg
    step 1: apt-get install -y nginx
now: as left by ca576c
```

(From hg-sandbox; older rows, of other sessions there, are left out.)

The last line says whether the file is still as the newest of these left it.
"not as left by" gives no reason: somebody changed it without hostgraph, with
`rollback.sh`, or through another name of the same file (a hard link).

- The name follows renames back, also of a directory above the file.
- A kernel parameter is a path too: `hostgraph blame
  /proc/sys/net/core/somaxconn` shows the values.
- A change outside a session has a row when a session noticed it.
- "no recorded change in 40 transactions" is said only when all 40 were read.
  One that cannot be read is named, and the exit code is 1.

What it cannot see: [`events.md`](events.md) → Derived views.

## Commands

| Command | What it does |
|---|---|
| `hostgraph begin [OPTIONS]` / `hgr begin` | Supervised `$SHELL`; `exit` or `hostgraph end` ends it |
| `hostgraph trace [OPTIONS] -- CMD...` | Supervise one command |
| `hostgraph try --confirm DUR [OPTIONS] [--idle DUR] [--max-duration DUR] [--no-keepalive] [--check CMD]... [--checks ssh,units\|none] [--check-failures N] [-- CMD...]` | A session that is rolled back unless confirmed within DUR **(next release)** |
| `hostgraph confirm [TX] [--wait \| --end] [--from-any]` | From a new SSH login: keep what a `try` changed **(next release)** |
| `hostgraph checkpoint LABEL` | Inside a session: a numbered checkpoint to roll back to |
| `hostgraph end` | Inside a shell session: end it (from any process in it) |
| `hostgraph list [--json]` | Sessions and rollbacks, newest first |
| `hostgraph show TX [--files] [--tree] [--all] [--json]` | What a session changed: a summary, with `--files` every path, with `--tree` by command, with `--all` nothing left out (steps without changes, logs and caches, values written again). `TX` is the full id, the short id, a unique prefix, or, as for `rollback` and `confirm`, `last`: the newest session, never a rollback **(the summary, `--files` and `last`: next release)** |
| `hostgraph blame PATH` | Who changed a file, a directory or a kernel parameter, over all sessions and rollbacks. Exit 1: not every transaction could be read **(next release)** |
| `hostgraph rollback TX [--to N\|LABEL] [--dry-run] [-v] [--skip-conflicts \| --force] [--no-units] [--json]` | Put the host back. Exit 3: conflicts, nothing changed; 4: done with exceptions |
| `hostgraph rollback TX --script` | Write `TX`'s `rollback.sh` again (e.g. for a session that crashed) |
| `hostgraph recover [--boot \| --late] [--install-unit]` | Finish interrupted rollbacks (`--boot` and `--late`: the two parts the boot units run); install these units (and `try`'s) |
| `hostgraph probe [--json]` | What this kernel supports |
| `hostgraph --version` | Version, target and Zig version |

`OPTIONS` of `begin`, `trace` and `try`: `--state-dir DIR` (default
`/var/lib/hostgraph`; `list`, `show`, `blame`, `rollback` and `confirm` take it too),
`--max-copy-size N[K|M|G]` (default 256M; larger originals are recorded
as not saved), `--fsync group|all`, `--fsync-interval MS`,
`--risk-zone DIR|none` (default `/etc`), `--landlock` (experimental).

## How it works

- **seccomp user notification.** The session runs in its own process tree
  and cgroup with a seccomp filter that hands every syscall that changes
  files (and every exec) to the supervisor first. The supervisor resolves
  the path from the process's point of view, copies the original into a
  content-addressed undo store, fsyncs it, logs the event, and only then
  lets the syscall continue. No kernel module, no eBPF, no ptrace.
- **Fail closed.** If the supervisor dies, the kernel fails the session's
  supervised syscalls. A session never silently runs unrecorded.
- **An append-only event log** (`events.jsonl`, documented in
  [`events.md`](events.md)) is the single source of truth.
  `show`, rollback and everything else read it.
- **Rollback goes from the end to the start, by object.** The log says where
  each object was when the session started; it goes there from where it is now.
  Each step runs only if the host is in the state the log says the session left it in.
  Otherwise it is a conflict, reported before anything changes. The
  rollback's own log is a write-ahead log, so a power cut mid-rollback is
  finished at the next boot.
- **What is not a file change** (systemd units started or enabled
  through PID 1, kernel parameters set by others, firewall and routes) is
  snapshotted at session start, checkpoints and end, and the differences
  are attributed to the session's own processes, so rules added by others
  at the same time are left alone. Package changes come from the dpkg
  database the session changed.

Details: [`rollback.md`](rollback.md),
[`path-classes.md`](path-classes.md), [`try.md`](try.md). The design and its
invariants are in [`CLAUDE.md`](../CLAUDE.md), which is also what the AI
coding agents working on this repo read first.

## Overhead

`apt-get install apache2` (10 packages, about 845 paths) took 16% longer
inside a session on Ubuntu 24.04 (kernel 6.8) and 17–21% on Ubuntu 26.04
(7.0), with the default `--fsync group` and the state dir on ext4 (median
of 3–5 runs). Rolling that install back took 2.6–3.0 s on Ubuntu, and 10.9 s on Debian 13, where
apache2 pulls in 14 packages and the rollback waits on one filesystem
barrier per removed directory (to be batched).

`try` adds 0.2–0.3 s at the start, whatever the command does, and its
watcher uses 0.2% of one CPU and about 0.5 MB while it waits **(next
release)**.

## FAQ

**I have btrfs/ZFS/LVM snapshots.** Keep them. A snapshot rolls back the
whole volume, including logs and other people's changes, and does not
touch sysctl, the firewall or running units. hostgraph undoes one session
precisely. They complement each other.

**Is it safe to run on production?** Not yet: it's an alpha. Start on
machines you can recreate. Rollback is designed to stop and explain rather
than guess, and `--dry-run` shows the plan.

**Does it work in containers?** It's built for hosts and VMs. It is not
tested inside Docker, which adds its own seccomp profile and shares the
kernel with the host.

## Contributing

Issues and bug reports are very welcome, especially a session that did not
roll back cleanly: the bug report template asks for `hostgraph show TX
--json` and the output of `hostgraph rollback TX --dry-run` (review them
first: they contain paths, command lines and the host name). Security
issues: see [SECURITY.md](../SECURITY.md).
