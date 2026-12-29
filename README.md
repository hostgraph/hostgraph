<p align="center">
  <img src="docs/assets/hostgraph-logo.svg#gh-light-mode-only" alt="hostgraph" width="320">
  <img src="docs/assets/hostgraph-logo-white-accent.svg#gh-dark-mode-only" alt="hostgraph" width="320">
</p>

<h3 align="center">Undo for Linux servers</h3>

<p align="center">
  Every change recorded. Rolled back in one command.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-blue"></a>
  <img alt="Status: alpha" src="https://img.shields.io/badge/status-alpha-orange">
  <img alt="Linux x86_64, kernel 5.15+" src="https://img.shields.io/badge/linux-x86__64%20%C2%B7%20kernel%205.15%2B-lightgrey">
  <img alt="Written in Zig" src="https://img.shields.io/badge/zig-0.17.1-f7a41d">
</p>

---

<p align="center">
  <img src="docs/assets/hostgraph-demo.gif" alt="hostgraph demo: install nginx, break it, roll everything back" width="720">
  <br>
  <sub>Recorded live on an Ubuntu 26.04 test machine; apt's output sped up 3times.</sub>
</p>

## What it is

hostgraph runs a shell session or one command under supervision. It
records every file change with the command that made it, saves the
original **before** it is overwritten, and records packages, systemd
units, kernel parameters and the firewall too. Unlike a disk snapshot, a rollback undoes **only
what the session did**, and stops instead of guessing when something
changed after it.

```sh
sudo hgr begin                   # a supervised root shell: [hgr 036a79] before your prompt
apt-get install -y nginx         # work as usual inside it
sed -i ... /etc/nginx/nginx.conf
exit
sudo hostgraph show 036a79       # what changed (--tree: by command)
sudo hostgraph rollback 036a79   # put it all back
```

## Status

**Alpha**, tested on Ubuntu 24.04, 26.04 and Debian 13 (kernels 5.15 to
7.0). Try it on a machine you can recreate first.

Two faults of v0.1.0-alpha.1, fixed in the source and in the next release:

- **Do not use it to roll back a session that installed or moved a
  database**: the rollback can delete the data, also what was added since.
- A session that changed something directly in `/` (`mkdir /data`) is rolled
  back only in part: services and kernel parameters stay as the session left
  them. What finishes it: [release notes](docs/releases/v0.2.0.md#fixed).

### Works today (v0.1.0-alpha.1)

- [x] Recording: a supervised shell or one command, with checkpoints
- [x] Every exec and file change tied to its command, originals saved first
- [x] Rollback of files: content, mode, owner, xattrs, ACLs, flags
- [x] Packages: install, upgrade, removal, with the dpkg database
- [x] systemd units, sysctl, firewall, links, addresses and routes
- [x] Dry run; by default, conflicts stop rollback before anything changes
- [x] Survives power loss; a plain shell script works without hostgraph
- [x] Logs, shell history, caches and app data are never rolled back

### In main, in the next release

- [x] [Automatic rollback](docs/guide.md#try-rolled-back-unless-you-confirm)
      unless you confirm in time, even after SSH is lost or a reboot
- [x] Confirmation from a new SSH login: only a connection from outside
      proves that the firewall still lets you in, the host cannot test that
      itself
- [x] Health checks after a change: sshd, systemd units, your own commands
- [x] Rollback stops processes the session left running, not only units
- [x] Blame: which session and command changed a file
- [x] `show` as a summary on one screen, and `last` for the newest session
- [x] A database that a session installed or moved keeps its data

### Later

- [ ] Preview a change in an overlay before it touches the host
- [ ] Sessions for AI agents: policies, a review screen, an MCP server
- [ ] Kernel and driver changes via a one-shot boot with automatic fallback
- [ ] Host-wide recording: cron, daemons and SSH sessions outside hostgraph
- [ ] Kernel modules, mounts and tc qdiscs, recorded and rolled back

## Limits

- Changes made outside a session: cron, other users, another SSH session
- The outside world: HTTP requests, emails, remote databases and APIs
- Database contents, and containers that dockerd starts
- Kernel modules, mounts and tc qdiscs, for now
- Network state and sysctl go back only in the boot the session ran in
- Only x86_64, Debian and Ubuntu, and root sessions
- 64 MiB of disk stay reserved in `/var/lib/hostgraph`, so that a rollback also works on a full disk

Full list: [docs/rollback.md in Limits](docs/rollback.md#limits).

## Install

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

Building from source and uninstalling: [docs/guide.md](docs/guide.md#install).

## Quick start

```sh
sudo hgr begin                        # supervised shell; work as usual, then exit
sudo hostgraph list                   # sessions, newest first
sudo hostgraph show last              # the newest session on one screen (next release)
sudo hostgraph show ID --tree         # changes by command
sudo hostgraph blame /etc/hosts       # who changed this file (next release)
sudo hostgraph rollback ID --dry-run  # the plan; nothing changes
sudo hostgraph rollback ID            # put it back
sudo hostgraph trace -- ./deploy.sh   # one command instead of a shell
```

`show last` after installing nginx, tuning a kernel parameter and breaking
`nginx.conf` with a typo (next release):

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

`blame` after an edit in a second session that was rolled back (next release):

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

## More

Docs: [guide](docs/guide.md) · [try](docs/try.md) · [rollback](docs/rollback.md) · [event log format](docs/events.md)

Security: see [SECURITY.md](SECURITY.md).

License: [Apache-2.0](LICENSE). Copyright 2026 Adilet Sarsembayev.
