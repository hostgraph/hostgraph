# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b (steps 9–15 and the supervised reinstall) is done and
accepted, and with it phase 2. Phase 3 waits for the maintainer's plan;
what phase 2 deferred to it is listed under Next.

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
  itself; running it by hand finishes it (`rb-pkg-upgrade`).
- Step 11: units (`src/units/`, `docs/rollback.md` -> Units). A unit
  whose file the rollback removes is stopped in any boot (not when
  systemd has no file for it).
- Step 12: kernel parameters (`src/sysctl/`).
- Step 13: network (`src/net/`; `rb-net*`, `net-state`, `net-events`,
  `rb-net-ufw` behind the safety net).
- Step 14: risk zone (`src/risk/zone.zig`; `docs/events.md` -> Risk
  zone; `docs/rollback.md` -> Changes outside the session).
  - `/etc` by default (`--risk-zone DIR|none`) is pre-copied at start
    into a pax tar and a manifest, synced before the command starts. A
    forked child does this while the other start snapshots are taken.
  - It is rescanned at the session's first touch of a path, at each
    checkpoint and at the end. What no session event explains becomes an
    `external` event, its original first copied from the tar into
    `undo/` (synced). The events' durability is in invariant 1.
  - Attributed to a daemon client's run, it rolls back as its op.
    Everything else is reported: removals, unit links, paths another
    transaction logged, and files over the 1 MiB / 64 MiB caps
    (`uncaptured`). A crashed session's differences are reported only.
  - Verified by `rb-external` (drop-ins from `set-property`, replace,
    `--to`, a concurrent transaction, a crashed session); every
    scenario's cleanup fails on a stray risk-zone record of its own
    files (`hgcheck.py stray-externals`).
  - Cost: `trace -- true` +40–90 ms warm; apache2 install +16% with
    `--fsync group` (`docs/notes.md` -> Risk-zone pre-copy, The 2b Goal).
- Step 15: the full crash test (13 failpoints, 21–23 random, 3 without
  the binary per target) passes on all four targets: every recovery
  identical to the reference (`docs/notes.md` -> Rollback crash test,
  step 15, with the four bugs earlier runs found).
- The 2b Goal (`test/goal/apache2.sh`) passes on all four targets:
  fingerprint equal, no apache2 process, port 80 free; rollback
  2.6–3.0 s on Ubuntu, 10.9 s on Debian.
- The `hostgraph-testpkg` 1.0 → 2.0 upgrade rolls back to 1.0 on all
  targets (`rb-pkg-upgrade`).
- The lockout Goal (`test/goal/lockout.sh`) passes on all four targets:
  SSH cut by ufw in a session, a new connection works after the rollback
  (`docs/notes.md` -> The 2b lockout Goal). The script now also has a
  process outside the session add a test table (`inet
  hg_lockout_outside`) during it and checks that the rollback leaves it;
  rehearsed on hg-deb13 (passes), not yet run with SSH cut.

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Risk zone: changes a daemon makes outside the zone (default `/etc`)
  have no original. A crash before the session's first rescan leaves its
  `external` events unrecorded (the rollback reports the zone's
  differences). The first session after a boot pays about 0.5 s (cold
  cache).
- Network: physical links, multipath, encap and nhid routes, and
  redefined ipset sets are reported, not put back. A crashed session's
  network changes are not known, and nothing is done after a reboot.
- Supervised reinstall: `rollback.sh` runs the reinstall unsupervised.
  A rollback of a rollback interrupted between its parts and itself is
  not resumed at boot (`recover` prints the command; documented limit).
- `rollback.sh` cannot hold dpkg's locks. A hard link's other names that
  the session never named are not restored. `rollback.sh --to N`
  followed by a full `rollback.sh` is a dead end without the binary.
- A daemon the session started (via PID 1) filling a directory the
  session created, outside the risk zone, blocks the whole rollback (a
  conflict that cannot be forced): nginx fills `/var/lib/nginx`. Open
  (`docs/notes.md` -> Known gaps -> Rollback).
- `syncfs` barriers flush whole filesystems (D10). `rollback.sh` is slow
  on big plans (70–165 s for the crash workload).
- The boot unit follows the binary that last ran a rollback.

## Half-done

The demo video (`demo/`, not a roadmap phase; nothing in `src/`). It is
blocked on the nginx rollback conflict above: the story rolls back an
nginx install.

- Written: `demo/tools.sh` (pinned VHS 2, ffmpeg, font, user-local),
  `demo/node.sh` (prepare/finish on the machine), the draft tape
  `demo/hostgraph.tape`. A rehearsal ran it on hg-sandbox (58.6 s); its
  rollback stopped at that conflict. Findings: `docs/notes.md` -> Demo video.
- Not written: `demo/make.sh`, `demo/out/` in `.gitignore`, `/demo-video`.
- hg-sandbox is dirty: the rehearsal's session `903282` is not rolled
  back (nginx installed and failed, `/etc/sysctl.d/99-tuning.conf`,
  somaxconn, tcp_tw_reuse, `kernel.core_pattern` = `core`,
  `/var/tmp/hg-demo`). Clean it before any e2e run there.

## Next

1. Phase 3, from the maintainer's plan (`try --confirm`, health checks,
   `blame`; `docs/phases/` gets its task file).
2. Deferred from phase 2 to phase 3 (`docs/notes.md` -> Deferred to
   phase 3, with the details and measurements):
   - unattended rollback after lost SSH: skip conflicts, restore access
     first;
   - network rollback of a crashed session (no end snapshot today);
   - the session's snapshots in parallel (`trace -- true` 150–230 ms);
   - one `syncfs` barrier per removed tree, not per removed directory
     (9.3 s of the 10.1 s apache2 rollback on hg-deb13);
   - the boot unit's own copy of the binary;
   - conflict wording for dependent steps ("follows the conflict at");
   - `final` for directories whose ancestor was renamed.
3. The next lockout run with SSH cut shows the outside table surviving
   on a real host (agreed window only).

## Questions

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
test/bench/apt-install.sh apache2 3   # overhead; traced installs undone by rollback (changes the host)
```
