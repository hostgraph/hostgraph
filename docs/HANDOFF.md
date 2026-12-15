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
- Steps 9–13: path classes (`docs/path-classes.md`), packages with the
  supervised reinstall (`src/pkg/`), units (`src/units/`), kernel
  parameters (`src/sysctl/`), network (`src/net/`; `rb-net-ufw` behind
  the safety net). Details: `docs/rollback.md`.
- Units: after the daemon-reload the rollback resets the failed state
  the session left (`systemctl reset-failed`: a unit the session named
  that was failed at its end, or whose unit file the rollback removes;
  not failed in the state rolled back to; same boot; binary and
  `rollback.sh`; `docs/rollback.md` -> Units, item 6). `rb-daemon-dir`
  cases 7 and 9.
- Step 14: risk zone (`src/risk/zone.zig`; `docs/events.md` -> Risk
  zone). `/etc` by default is pre-copied at start (pax tar + manifest)
  and rescanned at the first touch of a path, at checkpoints and at the
  end; what no session event explains is an `external` event (original
  copied to `undo/`), rolled back when attributed, else reported.
  `rb-external`; every scenario fails on a stray outside record of its
  own files in `/etc` or its scratch dir (`hgcheck.py stray-externals`).
- Directories the session created are walked at checkpoints and at the
  end: what a daemon the session started made there is `external`
  `created`, attributed by birth time and removed by the rollback;
  anything else keeps the directory, with a conflict that says why
  (`docs/events.md` -> Directories the session created; `rb-daemon-dir`;
  the nginx repro; cost in `docs/notes.md`).
- A directory the session created is removed, or kept, at its name at
  the session's end (dpkg's `x.dpkg-new -> x`: as `x`); it is moved back
  along its renames only when an original needs one of its names or it
  held one, or when in doubt (no identity, no `final`, an exchange, a
  rename over another object); the plan is built again for each such
  directory (`src/rollback/plan.zig`, `docs/rollback.md` -> The plan).
  A kept log directory is `/var/log/nginx`, not `.dpkg-new` (dpkg's next
  unpack deletes that tree). `plan.zig` tests, `rb-ops`/`rb-dirrename`
  cases (also `rollback.sh`), `rb-daemon-dir` case 4; nginx: 129 steps.
- Step 15: the full crash test passes on all four targets
  (`docs/notes.md` -> Rollback crash test); after the directory rule it
  ran on hg-sandbox only: the full run (13 failpoints, 20 random, 3
  without the binary) and `CRASH_TO=1` (13, 5, 1), every recovery
  identical to the reference.
- The 2b Goal (`test/goal/apache2.sh`) and the lockout Goal
  (`test/goal/lockout.sh`) pass on all four targets. The lockout script's
  outside-table check is rehearsed on hg-deb13, not yet run with SSH cut.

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
- Daemon entries in created directories: transactions recorded before
  the walks, crashed sessions (no end walk) and entries made after the
  session's end still conflict.
- A rollback begun by a binary before the directory rule and resumed by
  a later one leaves such a directory at its create-time name; a rollback
  of a rollback does not bring a reset failed state back (both
  documented limits).
- `syncfs` barriers flush whole filesystems (D10). `rollback.sh` is slow
  on big plans (70–165 s for the crash workload).
- The boot unit follows the binary that last ran a rollback.

## Half-done

The demo video (`demo/`, not a roadmap phase; nothing in `src/`). Its
blocker, the nginx rollback conflict, is fixed; the story can be
rehearsed again. The maintainer has not yet approved the tape and story.

- Written: `demo/tools.sh` (pinned VHS 2, ffmpeg, font, user-local),
  `demo/node.sh` (prepare/finish on the machine), the draft tape
  `demo/hostgraph.tape`. Findings: `docs/notes.md` -> Demo video.
- Not written: `demo/make.sh`, `demo/out/` in `.gitignore`, `/demo-video`.
- hg-sandbox is clean (no demo session or leftover on it).

## Next

1. The demo: rehearse the tape again, write `make.sh` and
   `/demo-video` after the maintainer's OK on the tape and story.
2. Phase 3, from the maintainer's plan (`try --confirm`, health checks,
   `blame`; `docs/phases/` gets its task file).
3. Deferred from phase 2 to phase 3 (`docs/notes.md` -> Deferred to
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
4. The next lockout run with SSH cut shows the outside table surviving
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
CRASH_TO=1 test/crash/rollback-crash.sh hg-sandbox 5 1   # --to 1, then full; fewer crashes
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
CHECKPOINT=1 test/bench/apt-install.sh linux-headers-7.0.0-48 3   # with a checkpoint: rescan costs
```
