# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9 (path classes drive capture) and 10
(packages) are accepted; step 11 (units) is implemented and reported,
waiting for the maintainer's review (and a decision on its session-end
cost, Questions); 12–15 not started.

## Works

`test/remote.sh all` passes with clean leak checks (hg-sandbox 74 pass,
hg-u24 72 with 2 skips, 5.15 71 with 3, hg-deb13 72 with 2); skips are
kernel features missing there (`file_setattr`, `setxattrat`, Landlock
ABI 1). `zig build test` passes. The rollback crash test passed on every
target with the step 11 code before its follow-ups (`docs/notes.md` ->
Rollback crash test with units); a shorter rerun on the current code
is next.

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
  package files, the database, debconf and maintainer-script writes go
  back as files; reinstall from `debs/` where a file was not saved (not
  at boot); `dpkg-query -W`, `--audit`, `--verify` checks; dpkg's locks
  held; a database conflict stops the rollback in every mode; skipped
  package files get the repair command. `rollback.sh` does the same.
  Scenarios `rb-pkg-*` with `hostgraph-testpkg` 1.0/2.0.
- Step 11, units (`src/units/`, `docs/rollback.md` -> Units):
  - Sessions save the units' state (`list-units --all` plus the unit
    links in `/etc/systemd/system`, `/run/systemd/system`) at start, end
    and each checkpoint: `systemd-*.txt`, 25–29 ms each.
  - Rollback, around the file steps: stop what the session started (or
    whose unit file goes), disable what it enabled; after the files and
    packages: stop again what a reinstall started (the session's units,
    and units of a reinstalled package that were inactive before),
    `daemon-reload`, the rest of the enablement (checked against the
    live links), start what it stopped, restart active services tied to
    a file this run put back. Only units the session named in a
    `systemctl` argv or whose files change are started or stopped (D6).
    A rerun after a finished rollback leaves units changed since then
    (binary only). Active states only in the session's boot; after a
    reboot only enablement, the unit follows it, `/run` configuration
    counts as gone. At boot `--no-block`, no restarts, and a unit whose
    enablement goes off is stopped even while inactive (cancels the
    boot's start job). `--no-units` lists instead. The rollback logs
    each `systemctl` as an `exec` event and takes its own snapshots.
  - `rollback.sh` does the same with data decided at session end.
  - Path classes: `run-config` (`/run/systemd/system`, restored only in
    the same boot; the allow-list for later steps is in
    `docs/path-classes.md`); ucf and deb-systemd-helper state are
    `dpkg-db`.
  - Verified by: scenario `rb-units` (binary with exact report lines,
    `--no-units`, `rollback.sh` and its rerun, `recover --boot` after a
    kill, a faked other boot for binary and script, `--to`, a rerun after
    a finished rollback), `rb-pkg-*` without manual stops;
    `test/crash/reboot-units.sh` with real reboots on the three machines
    (crash before any unit action and late, binary and `rollback.sh`);
    apache2 install rolled back on the three machines without a manual
    stop (both units stopped, port 80 free, fingerprints identical).

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Units: each session that changes files pays 0.2–0.35 s at its end for
  rollback.sh's restart list (`systemctl show` of every active service,
  ~4 ms each; `docs/notes.md` -> Units); a rollback pays the same.
  A chain (`--to` then full) judges units by their state now; units
  reached only through `Also=` or as dependencies count as not named;
  user units, `isolate`, the default target and `daemon-reexec` are not
  rolled back; a reinstall's stop covers only the package's own units;
  a `rollback.sh` rerun acts on units changed after it again.
- The fallback `dpkg -i` runs maintainer scripts outside a session: not
  recorded, not undone by a rollback of the rollback; never at boot.
- `rollback.sh` cannot hold dpkg's locks: a dpkg run that starts between
  its check and its end is not excluded.
- A conflict on one package file with `--skip-conflicts` leaves the file;
  the package is not reinstalled over it (`dpkg --verify` lists it).
- `.deb`s are kept only for packages with files not saved.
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
  on big plans (minutes for the crash workload).
- sysctl, network: steps 12–13. Configuration in `/run` outside
  `/run/systemd/system` is recorded, never restored.
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing.

## Next

1. The maintainer's answer on the session-end cost (Questions), then
   that change with before/after numbers.
2. Step 12 (sysctl; `/run/sysctl.d` to `run-config`), 13 (network:
   hg-deb13 first, only at a time agreed with the maintainer, who must
   be at the provider's console; `SIOCADDRT`, `SIOCDELRT`, `SIOCSIF*` as
   `net` events with `via: "ioctl"`; `/run/systemd/network`), 14 (risk
   zone: measure and propose only), 15 (crash tests part 2).
3. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; boot unit's own binary copy; rollback
   batches that end at every removed directory (`docs/notes.md` → For
   phase 2).

## Questions

- Session-end cost of step 11 (`docs/notes.md` -> Units): `trace --
  true` 25–30 -> 82–99 ms (two snapshots), a session writing one file
  44–55 -> 317–470 ms, nearly all of it rollback.sh's restart list. Options:
  (a) keep it; (b) rollback.sh restarts only units whose own files or
  package files it puts back (no `systemctl show` at session end), the
  binary keeps the full check; (c) rollback.sh decides restarts when it
  runs (`systemctl show` in sh).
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
test/remote.sh hg-sandbox rb-units rb-pkg-upgrade   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test (crashes the machines, ~3 h)
ssh hg-u24 bash /root/hostgraph/test/crash/reboot-units.sh arm bin early   # units over a reboot; then `check`, `cleanup`
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # with a `packages:` line per step that changed packages
hostgraph rollback abc123 [--to LABEL] [--dry-run] [--no-units]
hostgraph recover             # resume interrupted rollbacks
test/bench/apt-install.sh apache2 3                    # overhead (changes the host)
```
