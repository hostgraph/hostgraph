# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9 (path classes drive capture) and 10
(packages) are accepted; step 11 (units) is accepted; step 12 (sysctl) is
done and waiting for review; 13–15 not started.

## Works

`test/remote.sh all` passes with clean leak checks (hg-sandbox 75 pass,
hg-u24 73 with 2 skips, 5.15 72 with 3, hg-deb13 73 with 2); skips are
kernel features missing there (`file_setattr`, `setxattrat`, Landlock
ABI 1). `zig build test` passes. The rollback crash test passed on every
target (full run on step 11, shorter ones on its follow-ups and on step
12: `docs/notes.md` -> Rollback crash test with units).

- Phase 1 (`trace`, `begin`/`end`/`checkpoint`, `list`, `show`;
  `docs/events.md`) and part 2a, file rollback (`docs/rollback.md`; the
  2a report in `docs/phases/phase-2.md`).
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
- Step 11, units (`src/units/`, `docs/rollback.md` -> Units): unit
  snapshots `systemd-*.txt` at start, end, checkpoints; rollback stops
  and disables before the files, then `daemon-reload`, enablement,
  starts and restarts of services tied to restored files; only units
  the session named or whose files change (D6); active states only in
  the session's boot; at boot `--no-block`, no restarts. `rollback.sh`
  does the same with data decided at session end (fewer restarts).
  `run-config` class; ucf and deb-systemd-helper state are `dpkg-db`.
  Verified by `rb-units`, `rb-pkg-*`, real reboots
  (`test/crash/reboot-units.sh`), apache2 install rolled back on the
  three machines.
- Step 12, kernel parameters (`src/sysctl/`, `docs/rollback.md` ->
  Sysctl):
  - Capture: a `/proc/sys` file opened for writing is op `sysctl` (`key`,
    `value_before`, synced); write-only keys, values over 4 KiB and a
    per-namespace key written from another namespace are `uncaptured`;
    `final` has `key`/`value`. Snapshots `sysctl-before/after/cp-N.txt`
    (7–15 ms each, ~1000 keys).
  - Rollback, last (after units): a key goes back when its live value is
    the one the session left, else a conflict (exit 3, `--skip-conflicts`,
    `--force`; a crashed session's value is unknown: a conflict); keys
    changed outside the tree go back only if a step started or reloaded a
    service, else they are reported. Each write logged (synced), then
    read back. After a reboot nothing is written; keys still at the
    session's value are listed. The boot unit is ordered before
    `systemd-sysctl.service`. `/run/sysctl.d` is `run-config`. `show`
    renders `sysctl KEY: A → B`. `rollback.sh` does the same.
  - Verified by `rb-sysctl` (12 cases, binary and script: conflicts in
    all modes, `/etc/sysctl.d` via `sysctl -p` and via systemd-sysctl,
    namespaces, write-only keys, `--to`, faked reboot, crashed session,
    resume after the `before-sysctl` failpoint), `pseudo-fs`; real
    reboots (`reboot-units.sh` bin late and nobin late on the three
    machines, with an `/etc/sysctl.d` file, no ordering cycle, recovery
    done before systemd-sysctl); no key drifted in a minute.

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- A session pays four snapshots (units and sysctl, `trace -- true`
  72–131 ms). Unit limits (restart check cost, rollback.sh's fewer
  restarts, chains, `Also=`, user units): `docs/rollback.md` -> Units.
- The fallback `dpkg -i` runs maintainer scripts outside a session: not
  recorded, not undone by a rollback of the rollback; never at boot.
- `rollback.sh` cannot hold dpkg's locks: a dpkg run that starts between
  its check and its end is not excluded.
- A conflict on one package file with `--skip-conflicts` leaves the file;
  the package is not reinstalled over it (`dpkg --verify` lists it).
- A hard link's other names the session never named are not restored;
  one in another directory comes back as a copy.
- Without the binary, `rollback.sh --to N` then a full `rollback.sh` is a
  dead end (conflicts). Directory times: gaps listed in `docs/rollback.md`
  -> Limits.
- `syncfs` barriers flush whole filesystems (D10); `rollback.sh` is slow
  on big plans (minutes for the crash workload).
- Sysctl: systemd-sysctl now waits for `local-fs.target` on every boot
  (the boot unit's ordering). Net keys from another network namespace,
  write-only keys, keys set by netlink/ioctl are not covered; after a
  manual rollback following a reboot, values come back only at the next
  boot (`docs/rollback.md` -> Sysctl).
- Network: step 13. Configuration in `/run` outside `/run/systemd/system`
  and `/run/sysctl.d` is recorded, never restored.
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing.

## Next

1. Maintainer review of step 12.
2. Step 13 (network): hg-deb13 first, only at a time agreed with the
   maintainer, who must be at the provider's console; `SIOCADDRT`,
   `SIOCDELRT`, `SIOCSIF*` as `net` events with `via: "ioctl"`;
   `/run/systemd/network` to `run-config`.
3. Must be done before 2b is done, after step 13 (approved, about a
   day): the fallback reinstall from `debs/` runs inside a supervised
   transaction that belongs to the rollback (a `trace --part-of` child;
   a rollback of the rollback undoes its maintainer scripts, D3).
   `rollback.sh` cannot do this: a documented limit.
4. Step 14 (risk zone: measure and propose only), 15 (crash tests
   part 2).
5. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; boot unit's own binary copy; one
   batch barrier per removed tree (`docs/notes.md` → For phase 2).

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
- Step 12: sysctl values are synced as captured originals under the
  existing invariant 1 wording (not reworded); and the boot unit's
  `Before=systemd-sysctl.service` (systemd-sysctl waits for local
  filesystems on every boot). Both in the step 12 report.
- Step 13: a time for the first firewall/route run on hg-deb13.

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
