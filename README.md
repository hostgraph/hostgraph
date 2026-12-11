<p align="center">
  <img src="hostgraph-logo.svg#gh-light-mode-only" alt="Hostgraph" width="320">
  <img src="hostgraph-logo-white-accent.svg#gh-dark-mode-only" alt="Hostgraph" width="320">
</p>

<p align="center"><b>Undo for Linux servers.</b></p>

Run your changes inside Hostgraph. It records every file it changes, saves the
original first, and can put everything back.

```sh
sudo hostgraph begin                  # start a recorded shell
[hgr a1b2c3] # vim /etc/nginx/nginx.conf
[hgr a1b2c3] # systemctl reload nginx
[hgr a1b2c3] # exit

sudo hostgraph show a1b2c3            # what changed, and which command changed it
sudo hostgraph rollback a1b2c3        # put it all back
```

## Commands

```sh
hostgraph trace -- CMD                # record one command
hostgraph begin                       # record a shell session, `exit` to end it
hostgraph checkpoint LABEL            # inside a session: mark a point to return to
hostgraph list                        # recorded sessions, newest first
hostgraph show TX [--tree]            # what a session changed
hostgraph rollback TX [--dry-run]     # undo a session
hostgraph rollback TX --to LABEL      # undo only what came after a checkpoint
hostgraph recover                     # finish a rollback cut short by a crash or reboot
```

No Hostgraph binary? Every session also leaves a plain shell script that does
the same rollback:

```sh
sh /var/lib/hostgraph/tx/TX/rollback.sh
```

### Coming later (not implemented yet)

```sh
hostgraph try --confirm 5m -- CMD     # roll back automatically unless you confirm
hostgraph blame /etc/some.conf        # which session and command changed this file
hostgraph dry -- CMD                  # preview changes without touching the system
hostgraph session -- AGENT            # run an AI agent under a policy
hostgraph record on|off               # record the whole host
```

## Limitations

- **Application data is not restored.** Databases and other app data
  (`/var/lib/postgresql`, `/var/lib/mysql`, ...) and logs are recorded but never
  rolled back. Back them up yourself.
- Early development, no release yet. Linux x86_64, kernel 5.15+, run as root.
  Tested on Ubuntu 24.04, 26.04 and Debian 13.

## Build

Needs [Zig 0.17.1](https://ziglang.org/download/).

```sh
zig build -Drelease                   # -> zig-out/bin/hostgraph
```

## License

[Apache-2.0](LICENSE)
