# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9 (path classes drive capture) and 10
(packages) are accepted; step 11 (units) is implemented and reported,
waiting for the maintainer's review; 12–15 not started.

## Works

`test/remote.sh all` passes with clean leak checks (hg-sandbox 74 pass, hg-u24 72 with 2 skips, 5.15 71 with 3, hg-deb13 72 with 2); skips are kernel features missing there
(`file_setattr`, `setxattrat`, Landlock ABI 1). `zig build test` passes.
The rollback crash test (`test/crash/rollback-crash.sh all`) passed with
the package workload before step 11 (`docs/notes.md` → Rollback crash
test with packages); not yet rerun since recovery also does units.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show`, invariant 1 with group commit, fail closed, SIGHUP survival,
  leftovers. Formats: `docs/events.md`.
- Part 2a, file rollback: `docs/rollback.md` (model, plan, conflicts,
  WAL, boot recovery, `--to` and chains, `rollback.sh`, batches,
  failpoints, limits); as-built notes and the 2a report in
  `docs/phases/phase-2.md`.
- Step 9: path classes drive capture (record-only `log`, `runtime`,
  `shell-history`, `cache`, `app-data`; D8 group commit);
  `docs/path-classes.md`, `docs/events.md` -> Record-only paths.
- Step 10, packages (`src/pkg/`, `docs/rollback.md` -> Packages):
  session end saves the end of `/var/lib/dpkg/status`, the package diff
  (`meta.json` `packages`) and the old `.deb` of packages whose files
  were not all saved (`debs/`); `show` has `packages` lines. Rollback
  puts package files, the database, debconf and maintainer-script writes
  back as files (no maintainer script runs), reinstalls from `debs/`
  where a file was not saved (not at boot), checks `dpkg-query -W`,
  `--audit`, `--verify`, reports app-data writes and processes using
  removed files, holds dpkg's locks; a database conflict stops it in
  every mode; skipped package files get the repair command.
  `rollback.sh` does the same. Linked files are captured lazily (a
  change through another name of a pre-session inode carries `before`).
  Scenarios `rb-pkg-install`, `-upgrade`, `-remove`, `-nodeb`,
  `-conflict` with `hostgraph-testpkg` 1.0/2.0; apache2 install rolled
  back on the three machines with identical fingerprints
  (`docs/notes.md` -> Packages).
- Step 11, units (`src/units/`, `docs/rollback.md` -> Units):
  - Sessions save the units' state (`systemctl list-units --all` and the
    unit links in `/etc/systemd/system`, `/run/systemd/system`) at start,
    end and each checkpoint: `systemd-*.txt`, 10–20 ms each.
  - Rollback, around the file steps: stop what the session started (or
    whose unit file goes), disable what it enabled; after the files and
    packages: stop again what a reinstall started, `daemon-reload`, the
    rest of the enablement (checked against the live links), start what
    it stopped, restart active services tied to a restored file (unit
    file, drop-in, `ExecStart*`, `EnvironmentFiles`, `*Directory`, the
    package's files). Only units the session named in a `systemctl`
    argv or whose files change are started or stopped (D6); others are
    reported. Active states only in the session's boot; after a reboot
    only enablement (and the unit follows it). At boot `--no-block`, no
    restarts. `--no-units` lists instead. The rollback logs each
    `systemctl` as an `exec` event and takes its own snapshots.
  - `rollback.sh` does the same with data decided at session end
    (actions, expected links, restart candidates, boot id).
  - Path classes: `run-config` (`/run/systemd/system`, restored only in
    the same boot; the allow-list for later steps is in
    `docs/path-classes.md`); ucf and deb-systemd-helper state are
    `dpkg-db`.
  - Scenario `rb-units` (binary, `--no-units`, `rollback.sh`, `recover
    --boot`); the `rb-pkg-*` scenarios no longer stop the test service by
    hand. apache2 install rolled back on the three machines without a
    manual stop: both units stopped, no process left, port 80 free,
    fingerprints identical.

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Units: a chain (`--to` then full) judges units by their state now;
  units reached only through `Also=` or as dependencies count as not
  named; user units, `isolate`, the default target and `daemon-reexec`
  are not rolled back.
- The fallback `dpkg -i` runs maintainer scripts outside a session: not
  recorded, not undone by a rollback of the rollback; never at boot.
- `rollback.sh` cannot hold dpkg's locks: a dpkg run that starts between
  its check and its end is not excluded.
- A conflict on one package file with `--skip-conflicts` leaves the file;
  the package is not reinstalled over it (`dpkg --verify` lists it).
- `.deb`s are kept only for packages with files not saved; a size check
  is impossible (the status file has no `.deb` size).
- A file's other names that the session never named are neither
  recorded nor restored; a hard link whose other name is in another
  directory comes back as a copy.
- Without the binary, `rollback.sh --to N` then a full `rollback.sh` is a
  dead end (conflicts). The rebuilt state after a `rollback.sh` finish
  trusts the clock.
- A directory moved by an ancestor's rename has no `final` and keeps the
  rollback's times; same for directories created before a checkpoint
  and changed after it, after `--to`.
- `syncfs` barriers flush whole filesystems (D10); `rollback.sh` is slow
  on big plans (242 s for the crash workload on hg-sandbox).
- sysctl, network: steps 12–13. Configuration in `/run` outside
  `/run/systemd/system` is recorded, never restored.
- The boot unit follows the binary that last ran a rollback; a marker
  whose state dir is gone for good fails the unit every boot.

## Half-done

Nothing.

## Next

1. Step 12 (sysctl; `/run/sysctl.d` to `run-config`), 13 (network: hg-deb13 first, only at a time agreed with the
   maintainer, who must be at the provider's console; `SIOCADDRT`,
   `SIOCDELRT`, `SIOCSIF*` as `net` events with `via: "ioctl"`;
   `/run/systemd/network`), 14 (risk zone: measure and propose only), 15
   (crash tests part 2).
2. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; boot unit's own binary copy; rollback
   batches that end at every removed directory (`docs/notes.md` → For
   phase 2).

## Questions

- The reinstall from a kept `.deb` inside a supervised transaction that
  belongs to the rollback (approved in principle): its cost (about a
  day: a `trace --part-of` child, a rollback of the rollback rolls back
  its parts first) is with the maintainer; not built.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-pkg-install rb-pkg-upgrade   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test (crashes the machines, ~3 h)
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # with a `packages:` line per step that changed packages
hostgraph rollback abc123 [--to LABEL] [--dry-run]
hostgraph recover             # resume interrupted rollbacks
test/bench/apt-install.sh apache2 3                    # overhead (changes the host)
```
