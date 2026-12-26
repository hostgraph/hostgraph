# Path classes

Every changed path belongs to exactly one class. The class decides how
`hostgraph show` presents the change and what rollback (phase 2) does with
it. The table lives in one place in code, `src/pathclass.zig`; change it and
this file together.

The class is derived from the path when the log is read (`show`,
rollback) and when it is written (capture). Since phase 2 step 9 the
classes rollback never restores are **record-only** at capture: their
events keep metadata and identity, but no content is copied, and they
say so with `record_only` (`docs/events.md` -> Record-only paths). The log
still records what happened, whatever the class.

## Classes

| Class | Paths | `show` | Rollback, capture |
|---|---|---|---|
| `system` | everything not matched below: `/etc`, `/usr`, `/boot`, `/opt`, `/var/lib/<other>`, ...; also project dependency lock files anywhere outside the trees below (`Cargo.lock`, `Gemfile.lock`, `composer.lock`, `poetry.lock`, `yarn.lock`, `flake.lock`, `Pipfile.lock`, `mix.lock`, `pubspec.lock`, `Podfile.lock`, `uv.lock`, `pdm.lock`, `bun.lock`, `deno.lock`, `conan.lock`) | one line per path | restored; originals copied |
| `dpkg-db` | `/var/lib/dpkg/**`, and package state elsewhere (D5): `/var/cache/debconf/**` (the debconf database), `/var/lib/apt/extended_states`, `/var/lib/ucf/**` (ucf's registry and conffile hashes), `/var/lib/systemd/deb-systemd-helper-enabled/**` and `-masked/**` (what maintainer scripts enabled and masked) | collapsed: one line per step (and one in the flat list) when more than one path | restored together with the packages, never file by file; originals copied |
| `run-config` | configuration in `/run`, an allow-list (below): now `/run/systemd/system/**`, `/run/sysctl.d/**`, `/run/systemd/network/**`, and what a login reads: `/run/nologin`, `/run/sshd/**` | one line per path, marked `[run-config]` | restored only in the session's boot (after a reboot the boot rebuilt `/run`: its steps count as done); originals copied |
| `log` | `/var/log/**` | collapsed like `dpkg-db` | never restored; record-only |
| `runtime` | `/run/**`, `/var/run/**`, `/var/lock/**`, `/dev/shm/**`; lock files outside those trees, the cache and log trees and `/usr` (`lock`, `Lock`, `lock-frontend`, `*.lock`, `*.lck`) | hidden | never restored; record-only |
| `shell-history` | in a home directory (`/root/`, `/home/<user>/`): `.bash_history`, `.lesshst`, `.viminfo`, `.python_history`, `.mysql_history`, `.psql_history`, `.sqlite_history`, `.zsh_history`, `.node_repl_history`, `.rediscli_history`, `.wget-hsts`, `.local/share/fish/fish_history`; and readline's temp name of each (bash, python, psql: how a history at its limit is written): the file's name, `-`, exactly five digits, `.tmp`, in the same directory (`.bash_history-78658.tmp`) | hidden | never restored; record-only |
| `cache` | `/var/cache/**` (but debconf), `/var/lib/apt/lists/**`, `~/.cache/**`, any `pkgcache.bin` or `srcpkgcache.bin` | hidden | never restored; record-only |
| `app-data` | invariant 6: `/var/lib/{postgresql,mysql,mongodb,redis,docker,containerd,elasticsearch,opensearch,influxdb,rabbitmq,etcd,clickhouse,cassandra,couchdb,prometheus,grafana,mariadb,mysql-files,mysql-keyring,valkey,redict,firebird,groonga,siridb,sphinxsearch,tarantool,victoria-metrics,virtuoso-opensource-7,ldap,dirsrv,apacheds,zookeeper,graphite}/**`, `/var/lib/libvirt/images/**`, `/var/mail/**` | one line per path, marked `[app-data: never restored]` | never restored; record-only (invariant 6: recorded, not captured) |
| `hostgraph` | `/var/lib/hostgraph/**`, Hostgraph's own fixed directory (pending markers, the boot unit's binary `bin/hostgraph`, the default state dir), whatever `--state-dir` is (spike 1d, invariant 10) | one line per path, marked `[hostgraph: never restored]` | never restored; record-only. Capture also refuses mutations there (the guard, Capture), so only what slips past it (a rename of `/var/lib`) is recorded |

Rules are tried in this order and the first match wins:

0. `hostgraph` (`/var/lib/hostgraph/**`: `rollback.lock` there is not
   `runtime`),
1. `app-data` (so a lock file inside a database directory is still
   application data),
2. the `run-config` directories, then the `runtime` trees,
3. package state in other trees (`dpkg-db`: debconf before `/var/cache`),
4. the `cache` trees, then `log`,
5. project dependency lock files (`system`), then `/usr/**` (`system`:
   read-only shared data, no lock files; packages ship a directory named
   `lock` in `linux-headers-*`),
6. lock-file names (`runtime`), `pkgcache.bin` and `srcpkgcache.bin`
   (`cache`),
7. `dpkg-db` (`/var/lib/dpkg`, after the lock names, so
   `/var/lib/dpkg/lock` is `runtime`),
8. `shell-history`,
9. `system` (the default).

Trees come before names: a lock file in a cache or log tree takes the
tree's class (never restored either way), and no name rule decides a path
inside a never-restored tree.

Paths are matched as the canonical absolute paths in the event log. A
renamed path takes the class of its final name.

Rollback judges a name by what it was before the session's renames, but
only through renames it undoes: `mv /etc/app /var/cache/app` is moved
back, so a file made in it since is an `/etc` file. A directory the
session created and that stays where the session left it (dpkg makes
`/var/lib/postgresql` as `postgresql.dpkg-new` and renames it) has no
earlier name: what is in it has the class of the place where it is.

The `app-data` list is a list. The state of a program that is not in it
is treated as ordinary files, also when others have written to it since
(`docs/rollback.md` -> Limits). Where the database servers of the
supported releases keep their data: `docs/notes.md` -> Where database
packages keep their data.

## Why "never restored"

Invariant 10: rollback never destroys evidence. Logs record what happened,
including what went wrong; rolling them back would erase exactly what an
operator needs after a failed change. Hostgraph's own journal (the state
dir) is never rolled back either. Runtime state belongs to running
processes, shell history to the user, caches are regenerated by their
owners, and application data is not ours (invariant 6).

## Capture

The supervisor refuses mutations beneath the session's state dir and
beneath `/var/lib/hostgraph` (whatever the state dir) with `EACCES` and
a `denied` event: a safety guard, not enforcement (invariant 7).

Record-only means: the event is written with `before` metadata and the
object's identity, no content is copied, and the event says
`record_only`. Exceptions, copied as restorable paths are: a file with
more than one name, a directory whose subtree a restorable rule could
reach (`/var/cache` holds debconf), both ends of a rename between classes,
and anything moved from a restorable path to a record-only one in the
same session (`docs/events.md` -> Record-only paths). `final` events of
record-only paths (by the path at session end) have stat fields only,
except for those same objects, which get the full state with the hash.

## In `show`

- Without an option `show` counts the paths per class and top directory
  (`docs/events.md` -> Derived views); the lines below are those of
  `--files` and `--tree`.
- Hidden classes, and files whose current content equals the original
  ("unchanged now"), are left out unless `--all`; a footer counts what was
  left out per class.
- The flat list is grouped by class (`system`, `run-config`, `app-data`,
  `dpkg-db`, `log`, `runtime`, `shell-history`, `cache`, `hostgraph`),
  sorted by path within a group. Every group but `system` has a heading
  with its rollback note. (Before phase 3, `run-config` paths were missing
  from the flat list; a compile-time check now keeps every class in it.)
  A `denied` event changed nothing: it is listed with `system`, untagged.
- In `--tree`, collapsed classes become one line per step and process
  (`12 files in /var/lib/dpkg/info (...)`); other changes are listed one by
  one, or grouped per top directory when a process changed more than five
  paths of the same class there.
- `--all` shows every path on its own line and every hidden class.
- A record-only file has no saved content to count lines against: its
  change shows the size before and after (`changed, 3B → 5B (content not
  copied)`) and it does not count as an original saved.
- `--json` always contains everything; each change carries `class`,
  `hidden_by_default` and `unchanged_now` (see `docs/events.md` → Derived
  views).

## Access objects

A flag next to the class (phase 3 step 4, D17; `pathclass.isAccess`):
what decides whether anyone can still log in. The class still decides
whether a path is restored; the flag only changes what an unattended
rollback (`rollback --unattended`, `docs/rollback.md` -> Unattended
rollback) does with a conflict there: it forces it instead of skipping
it, even when the step belongs to a package whose database changed
after the session (access before package).

| Access object | Paths |
|---|---|
| sshd | `/etc/ssh/**`, `/etc/default/ssh` (ssh.service's environment file: it takes effect when sshd starts, not with the ssh reload), `/run/sshd/**` (its privilege separation directory: without it every new connection fails; `run-config`) |
| authorized keys | `/root/.ssh/authorized_keys*`, `/home/*/.ssh/authorized_keys*` |
| PAM | `/etc/pam.d/**`, `/etc/security/**` |
| accounts | `/etc/passwd`, `/etc/shadow`, `/etc/group`, `/etc/gshadow` |
| sudo | `/etc/sudoers`, `/etc/sudoers.d/**` |
| login control | `/etc/nologin`, `/run/nologin` (pam_nologin reads both; `run-config`), `/etc/hosts.allow`, `/etc/hosts.deny`, `/etc/nsswitch.conf` |
| network configuration | `/etc/netplan/**`, `/etc/network/interfaces`, `/etc/network/interfaces.d/**`, `/etc/systemd/network/**`, `/etc/systemd/networkd.conf` |
| the firewall's own configuration | `/etc/ufw/**`, `/etc/default/ufw`, `/etc/nftables.conf`, `/etc/nftables.d/**`, `/etc/iptables/**` |
| scripts run when a link comes up | `/etc/network/if-pre-up.d/**`, `/etc/network/if-up.d/**`, `/etc/networkd-dispatcher/**` |
| kernel parameters at boot | `/etc/sysctl.conf`, `/etc/sysctl.d/**` |
| mounts and encrypted disks at boot | `/etc/fstab`, `/etc/crypttab` (a boot-time rollback reboots only when the boot can come back by itself: `docs/rollback.md` -> The boot split) |
| units | `ssh.service`, `ssh.socket`, `sshd.service`, `ssh@.service`, `ufw.service`, `nftables.service`, `netfilter-persistent.service`: the unit file, its drop-ins (`<unit>.d/*`) and its links (`*.wants/<unit>`, `*.requires/<unit>`, `*.upholds/<unit>`) in `/etc/systemd/system`, `/run/systemd/system`, `/usr/lib/systemd/system`, `/lib/systemd/system` |

Not files, also forced unattended: every network object the session
changed (firewall, ipset, links, addresses, routes, rules) and its
`net.*` kernel parameters.

Limits: an `AuthorizedKeysFile` elsewhere (from the effective sshd
configuration) is not on the table; `/etc/cloud/cloud.cfg.d/**` is not
(decided at the step 1 review: cloud-init renders into netplan or
`/etc/network`, which are). The account files' backups (`passwd-`,
`shadow-`, ...) and `/etc/subuid`, `/etc/subgid` are not access objects.
`/run/faillock` (pam_faillock's tally directory by default) decides, on
a host that uses pam_faillock, whether an account is locked: it is
`runtime`, so a lock a session caused there (failed logins, `faillock`)
is recorded and never put back, by a person's rollback or an unattended
one (`faillock --user NAME --reset` clears it; a reboot does too). None
of the three tested images configures pam_faillock.
The table is complete within its categories, not for everything a boot
reads before sshd: those files and what a conflict there means for an
unattended rollback are in `docs/try.md` -> Limits.

## `run-config`: configuration in `/run`

`/run` is emptied at every boot, so most of it is daemon state (pid
files, sockets, generated units) that rollback must leave alone. A few
directories there hold configuration that an administrator (or
`systemctl --runtime`) writes for the current boot only and that a
daemon reads like the copy in `/etc`. Rollback restores those within the
session's boot (`meta.json` `host.boot_id`); after a reboot they are
gone anyway, and their steps count as done. Only paths in this list;
never daemon state:

| Directory | What | Step |
|---|---|---|
| `/run/systemd/system` | runtime unit files and drop-ins (`systemctl edit --runtime`, `systemctl set-property --runtime`) | 11 (in the list) |
| `/run/sysctl.d` | sysctl settings (systemd-sysctl reads them) | 12 (in the list) |
| `/run/systemd/network` | networkd configuration (`.network`, `.netdev`, `.link`) | 13 (in the list) |
| `/run/nologin` | blocks every non-root login while it exists (pam_nologin; logind writes it before a scheduled shutdown); an access object | phase 3 step 7 (in the list) |
| `/run/sshd` | sshd's privilege separation directory: without it every new connection fails; an access object | phase 3 step 7 (in the list) |
| `/run/tmpfiles.d` | tmpfiles.d entries | with the step that needs it |
| `/run/udev/rules.d` | udev rules | with the step that needs it |

Not configuration, stays `runtime`: `/run/systemd/transient` (units
created by `systemd-run`, gone when they stop), `/run/systemd/generator*`
(written by generators at every `daemon-reload`), everything else in
`/run`. Links PID 1 makes in `/run/systemd/system` (`systemctl enable
--runtime`) are not seen at capture; they go back with the units
(`docs/rollback.md` -> Units).

`run-config` is not record-only: originals are copied and events synced
like `system` paths. Before step 11 `/run/systemd/system` was `runtime`.

## Paths that changed class in step 11

| Path | Before | Now |
|---|---|---|
| `/run/systemd/system/**` | `runtime` (record-only, never restored) | `run-config` (copied, restored in the same boot) |
| `/var/lib/ucf/**` | `system` | `dpkg-db` |
| `/var/lib/systemd/deb-systemd-helper-enabled/**`, `-masked/**` | `system` | `dpkg-db` |

Later: `/run/sysctl.d/**` (step 12) and `/run/systemd/network/**` (step
13) moved from `runtime` to `run-config` the same way, and `/run/nologin`,
`/run/sshd/**` in phase 3 step 7 (also as `/var/run/...`), with the
access flag.

Other paths in `/run` that sshd, PAM or login touch, all `runtime`
(never restored), none of them a gate on the three tested images
(phase 3 step 7, from `/etc/pam.d` and `sshd -T` there): `/run/sshd.pid`
(sshd's pid file), `/run/utmp` (login records), `/run/motd.dynamic`
(pam_motd's output), `/run/user/**` and logind's state under
`/run/systemd` (pam_systemd, `optional` in the session stack).
pam_faillock's `/run/faillock` is a limit: Access objects -> Limits.

The `dpkg-db` moves (maintainer scripts write these with the package
database): such a path is no longer restored file by file but with the
packages. A conflict on it is a database conflict: it stops the rollback
in every mode, and `--skip-conflicts` or `--force` cannot split it from
the packages. A rollback whose plan touches it takes dpkg's locks and
refuses while dpkg or apt runs, as for `/var/lib/dpkg`. `show`
collapses these paths with the package database.

## Paths that changed class in step 9

Besides the D5 moves (`/var/cache/debconf/**`, `/var/lib/apt/extended_states`:
`cache` -> `dpkg-db`), two rule changes moved paths: project lock files are
`system`, and tree rules come before name rules. Found by running the old and
the new `classify` over every path of the root filesystem, `/run` and
`/dev/shm` on hg-sandbox (Ubuntu 26.04), hg-u24 (24.04) and hg-deb13
(Debian 13):

| Path | Before | Now | Rule | Machines |
|---|---|---|---|---|
| `/var/cache/apt/archives/lock` | `runtime` | `cache` | trees before names | all three |
| `/var/lib/apt/lists/lock` | `runtime` | `cache` | trees before names | all three |
| `/usr/share/doc/3cpio/Cargo.lock` | `runtime` | `system` | project lock files | hg-sandbox |
| `/usr/share/doc/git/contrib/libgit-rs/Cargo.lock` | `runtime` | `system` | project lock files | hg-sandbox |
| `/usr/share/doc/git/contrib/libgit-sys/Cargo.lock` | `runtime` | `system` | project lock files | hg-sandbox |
| `/usr/share/doc/sudo-rs/Cargo.lock` | `runtime` | `system` | project lock files | hg-sandbox |

The two apt locks stay never restored and hidden (`runtime` and `cache` have
the same policy). The `Cargo.lock` files are package-owned documentation,
now restored like the rest of `/usr`. On other hosts the same rules move
project lock files in application trees (`/srv`, `/opt`, home directories:
`runtime` -> `system`, restored) and lock names inside `/var/log` or a
`.cache` directory (`runtime` -> `log` or `cache`, same policy).

## Paths that changed class in step 10

One rule: `/usr/**` is `system` before the lock-file names. Found by
classifying every path the installed packages list (`/var/lib/dpkg/info/*.list`)
on hg-sandbox (688 packages, 99 102 paths), hg-u24 (680, 121 407) and
hg-deb13 (338, 26 888): package-owned paths in a never-restored class
are directories only (`/var/log`, `/var/log/apt`, `/var/cache/*`,
`/var/lib/apt/lists`, `/run`, `/var/run`, `/var/lock`), which dpkg
creates and a package rollback leaves as they are, plus one directory
caught by a name rule:

| Path | Before | Now | Machines |
|---|---|---|---|
| `/usr/src/linux-headers-<version>/tools/testing/selftests/rcutorture/configs/lock` | `runtime` | `system` | hg-sandbox, hg-u24 (not installed on hg-deb13) |

## Audit of `cache` and `runtime` (phase 2, step 9)

Before `cache` and `runtime` stopped being copied, every path they held
was checked for state that rollback should put back (on hg-sandbox,
hg-u24 and hg-deb13, and from the packages' documentation). Verdicts:

| Path | Was | Verdict |
|---|---|---|
| `/var/cache/debconf/**`: `config.dat`, `templates.dat`, `passwords.dat`, their `-old` copies, `tmp.ci/` | `cache` | **`dpkg-db`** (D5). The answers maintainer scripts read; must match the packages. |
| `/var/lib/apt/extended_states` | `system` | **`dpkg-db`** (D5). apt's automatically-installed marks; must match the package set. |
| `/var/cache/apt/archives/**` | `cache` | `cache`. Downloaded `.deb` files, downloadable again. Session end copies the old `.deb` of each changed package whose files were not all saved into the transaction (`debs/`); one the session deleted itself (`apt-get clean`, `apt` with `Keep-Downloaded-Packages` false) is gone by then, and session end falls back to `apt-get download`. |
| `/var/cache/apt/*.bin`, `/var/lib/apt/lists/**` | `cache` | `cache`. apt regenerates them. |
| `/var/cache/{man,ldconfig,apparmor,fontconfig,PackageKit,fwupd,fwupdmgr,snapd,app-info,swcatalog,motd-news,pollinate,adduser,private}` | `cache` | `cache`. Regenerated by their owners (`adduser` is empty; `private` holds `CacheDirectory=` of `DynamicUser=` services). |
| `/var/cache/bind` (Debian's `named` working directory; not on the test machines) | `cache` | `cache`. Secondary zones and dynamic-zone journals are a DNS server's data: never restored, which is also what `app-data` would do. |
| `~/.cache/**` | `cache` | `cache` (XDG). |
| `/run/**`, `/var/run`, `/var/lock`, `/dev/shm` | `runtime` | `runtime`. Gone at reboot. |
| runtime configuration in `/run`: `/run/systemd/system`, `/run/systemd/network` (`netplan generate` writes both), `/run/modprobe.d`, `/run/tmpfiles.d`, `/run/sysctl.d`, `/run/udev/rules.d` | `runtime` | `run-config` for `/run/systemd/system` (step 11) and `/run/sysctl.d` (step 12), restored only while the boot is the same (`boot_id`); the rest `runtime` for now (`/run/systemd/network` with step 13). Mostly regenerated from `/etc` (netplan, systemd generators), so restoring `/etc` is the fix; after a reboot a restorable `/run` file would be a regenerated one and every rollback would stop on conflicts there. |
| lock names: `lock`, `Lock`, `lock-frontend`, `*.lock`, `*.lck` (`/etc/.pwd.lock`, `/var/lib/dpkg/lock*`, `/var/lib/snapd/state.lock`, ...) | `runtime` | `runtime`, but **project dependency lock files are `system`** (`Cargo.lock`, `composer.lock`, ...: content, not locks). A lock name inside a cache or log tree now takes the tree's class. |
| `/var/lib/dpkg/alternatives/**`; `/etc/alternatives/**` | `dpkg-db`; `system` | unchanged: both restored. |
| `/var/lib/ucf/**` (`hashfile`, `registry`: checksums of conffiles that ucf manages) | `system` | `system` (restored file by file). Package state: proposed to join `dpkg-db` with step 10, so it comes back with the conffiles it describes or not at all. |
| `/var/lib/systemd/deb-systemd-helper-enabled/**`, `deb-systemd-helper-masked/**` | `system` | `system`. The packages' record of unit enablement: proposed for `dpkg-db` with steps 10 and 11. Other `/var/lib/systemd` paths (timer stamps, catalog, `random-seed`, `linger`, `coredump`) stay `system`; `random-seed` is written by `systemd-random-seed.service`, outside sessions. |
| `/var/lib/apt/{periodic,daily_lock,mirrors,listchanges*}` | `system` | `system`: stamps and apt-listchanges' database, harmless to restore. |
