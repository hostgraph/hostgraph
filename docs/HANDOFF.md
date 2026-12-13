# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9–13 and the supervised reinstall are accepted.
Step 14 (risk zone) is implemented as approved, with one change. Step 15
(crash tests part 2) passes on all four targets. What remains for "Done
when (2b)": the lockout Goal on hg-sandbox and hg-u24 at a time the
maintainer sets, and the maintainer's acceptance.

## Works

`test/remote.sh all` passes with clean leak checks on all four targets.
The skips are kernel features the target lacks (`file_setattr`,
`setxattrat`, Landlock ABI 1). `zig build test` passes.

- Phase 1 (`trace`, `begin`/`end`/`checkpoint`, `list`, `show`;
  `docs/events.md`) and part 2a, file rollback (`docs/rollback.md`).
- Step 9: path classes drive capture (`docs/path-classes.md`).
- Step 10: packages (`src/pkg/`, `docs/rollback.md` -> Packages). The
  supervised reinstall runs the fallback `dpkg -i` as a part of the
  rollback (`trace --part-of`). `recover` prints the command that
  finishes a rollback of a rollback interrupted between its parts and
  itself; running that command by hand finishes it (`rb-pkg-upgrade`).
- Step 11: units (`src/units/`, `docs/rollback.md` -> Units). A unit
  whose file the rollback removes is stopped in any boot (not when
  systemd has no file for it).
- Step 12: kernel parameters (`src/sysctl/`).
- Step 13: network (`src/net/`; `rb-net*`, `net-state`, `net-events`,
  `rb-net-ufw` behind the safety net).
- Step 14: risk zone (`src/risk/zone.zig`; `docs/events.md` -> Risk
  zone; `docs/rollback.md` -> Changes outside the session).
  - `/etc` by default (`--risk-zone DIR|none`) is pre-copied at start
    into a durable pax tar and a manifest. A forked child does this
    while the other start snapshots are taken.
  - It is rescanned at the session's first touch of a path, at each
    checkpoint and at the end. What no session event explains becomes an
    `external` event, its original first copied from the tar into
    `undo/`.
  - Attributed to a daemon client's run, it rolls back as its op.
    Everything else is reported: removals, unit links, paths another
    transaction logged, and files over the 1 MiB / 64 MiB caps
    (`uncaptured`).
  - A crashed session's differences are reported only.
  - Verified by `rb-external`: drop-ins from `set-property`, replace,
    checkpoint with `--to`, a concurrent transaction, the crashed
    session, the tar extraction.
  - Every scenario's cleanup fails if its own files get a risk-zone
    record (`hgcheck.py stray-externals`).
  - Cost: `trace -- true` +40–90 ms warm (`docs/notes.md` -> Risk-zone
    pre-copy).
- The 2b Goal (`test/goal/apache2.sh`) passed on hg-sandbox, hg-u24 6.8,
  hg-u24 5.15 and hg-deb13: fingerprint equal, no apache2 process, port
  80 free. Rollback took 2.6–3.0 s on Ubuntu and 10.9 s on Debian
  (`docs/notes.md` -> The 2b Goal). The sessions had no `external`
  events.
- The `hostgraph-testpkg` 1.0 → 2.0 upgrade rolls back to 1.0 on all
  targets (`rb-pkg-upgrade` in the matrix).
- The lockout Goal (`test/goal/lockout.sh`) passed on hg-deb13. On
  hg-sandbox and hg-u24 only rehearsals have run.
- Crash test with the step 15 workload (testpkg install and upgrade, its
  unit, nft table and routes in test tables, 13 failpoints):
  - The first run, on the pre-step-14 binary, found three causes. All
    are fixed (`docs/notes.md` -> Rollback crash test, step 15).
  - A smoke run of the fixed code found a fourth (boot-time stop of an
    unloaded unit), now fixed; the smoke run then passed.
  - The full run on the current code passes on all four targets: 13
    failpoints, 21-23 random, 3 nobin each, every recovery identical to
    the reference, no failures (`docs/notes.md` -> Rollback crash test,
    step 15).

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Risk zone:
  - Changes a daemon makes outside the zone (default `/etc`) have no
    original.
  - A crash before the session's first rescan leaves its `external`
    events unrecorded; the rollback then reports the zone's differences.
  - The pre-copy costs about 0.5 s with a cold cache (the first session
    after a boot).
- Network: physical links, multipath, encap and nhid routes, and
  redefined ipset sets are reported, not put back. A crashed session's
  network changes are not known, and nothing is done after a reboot.
- Supervised reinstall: `rollback.sh` runs the reinstall unsupervised.
  A rollback of a rollback interrupted between its parts and itself is
  not resumed at boot (`recover` prints the command; documented limit).
- Every session pays six snapshots (units, sysctl, network, at start and
  end) and the risk zone.
- `rollback.sh` cannot hold dpkg's locks. A hard link's other names that
  the session never named are not restored. `rollback.sh --to N`
  followed by a full `rollback.sh` is a dead end without the binary.
- `syncfs` barriers flush whole filesystems (D10). `rollback.sh` is slow
  on big plans.
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing.

## Next

1. The lockout Goal on hg-sandbox, hg-u24 6.8 and hg-u24 5.15, at a time
   the maintainer sets (it cuts SSH; safety net armed).
2. Run `test/bench/apt-install.sh apache2 3` once: its cleanup now uses
   `hostgraph rollback`.
3. Phase 2 report ("Report back" in `docs/phases/phase-2.md`) and the
   maintainer's acceptance of 2b.
4. When convenient: sync the pre-copy in the background (saves 10–40
   ms; needs the maintainer, durability at start was approved); `final`
   for directories moved by an ancestor; a copy of the binary for the
   boot unit (`docs/notes.md` → For phase 2).

## Questions

- Invariant 1: `external` events answer no syscall, so the invariant as
  worded does not cover them. Proposed addition (not applied): "`external`
  events (risk zone) answer no syscall: they become durable with the
  next synced event, the checkpoint that found them, or the session end;
  a crash before then leaves them unrecorded, and rollback of a crashed
  session reports the zone's differences instead."
- Pre-copy: sync the tar in the background to save 10–40 ms per session
  (a crash before the first rescan then loses the pre-copy)?
- A time for the lockout Goal on hg-sandbox and hg-u24.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-deb13 rb-external rb-pkg-upgrade   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all       # crash test (crashes the machines, ~3 h)
REHEARSAL=1 test/goal/lockout.sh hg-deb13   # the lockout Goal's script, nothing cut; without REHEARSAL only at an agreed time
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
bash /root/hostgraph/test/goal/apache2.sh   # the 2b Goal: apache2 install + rollback, checked
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # files, packages, units, sysctl, network, outside changes
hostgraph rollback abc123 [--to LABEL] [--dry-run] [--no-units]
hostgraph recover             # resume interrupted rollbacks
test/bench/risk-zone.sh 5     # risk-zone pre-copy cost
test/bench/apt-install.sh apache2 3   # overhead (changes the host)
```
