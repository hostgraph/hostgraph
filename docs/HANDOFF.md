# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1–8 are done; 2a's "Done when" is
met except as noted under Does not work. Part 2b (step 9, path classes
drive capture) is next.

## Works

`test/remote.sh all` on the step 8 build passed with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 66 pass; hg-u24 (Ubuntu 24.04) 64 pass on
6.8 and 63 on 5.15 mainline; hg-deb13 (Debian 13, 6.12) 64 pass. Skips
are kernel features missing there (`file_setattr`, `setxattrat`,
Landlock ABI 1). `zig build test` passes.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show`, path classes for display, invariant 1 with group commit, fail
  closed, SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Rollback, as operators see it: `docs/rollback.md` (model, plan and
  step table, conflicts, WAL, recovery at boot, `--to` and chains,
  `rollback.sh`, batches, failpoints, limits). Design and as-built notes
  per step: `docs/phases/phase-2.md`.
  - Rollback data in the events (`id`, `identity`, `final`, full
    metadata, `parent_before`, `held`); `src/rollback/model.zig` and
    `plan.zig` (pure): conditional steps from a reverse replay.
  - `hostgraph rollback TX [--to N|LABEL]` as a transaction whose log is
    the WAL, batched (3373 steps in 2.5–3.3 s); resume by `hostgraph
    recover`, the boot unit (before `sysinit.target`), or the same
    command; directory times.
  - `rollback.sh` / `rollback-to-N.sh` per session (POSIX sh,
    coreutils), same result as the binary in every `rb-script` case;
    `--pending MARKER` is the boot unit's fallback without the binary.
  - Chains: after `--to N`, a rollback further back plans from the state
    the earlier one left, also when `rollback.sh --pending` finished it
    (rebuilt from its plan and the host, `docs/rollback.md` → Chains).
  - Hard links broken by a rename-over come back as one inode when an
    unchanged name in the same directory holds the original (`link`),
    binary and script (`rb-hardlink`, `rb-script`).
  - `list` / `show` of rollback transactions: action count, full
    command, moves shown as "moved back", `--tree` groups by the session
    step undone. `--dry-run` prints the general limits.
- Crash tests: step 6 (full rollback) and step 7 (`--to`) met "Done
  when" on every target; step 8 reran the no-binary iterations of the
  `--to` test, now followed by a successful chained full rollback
  (`docs/notes.md` → Rollback crash test with `--to`).

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Without the binary, `rollback.sh --to N` then a full `rollback.sh` is
  a dead end (conflicts): the script keeps no record of what it put
  back. Design sketch in notes.md; not built.
- The rebuilt state after a `rollback.sh` finish trusts paths changed in
  the same second as the script's end (directory times, metadata).
- A hard link whose other name is in another directory (or changed too)
  comes back as a separate copy.
- A directory moved by an ancestor's rename has no `final` and keeps the
  rollback's times (15 in the crash workload). Deferred from step 8: it
  changes the supervisor's session end and the crash workload's counts.
- A directory the session created before a checkpoint and changed after
  it keeps the rollback's times after `--to`.
- `syncfs` barriers flush whole filesystems: slow on a host with heavy
  unrelated writes; concurrent per-file fsyncs are deferred (D10).
- `rollback.sh`'s pass 1 still reads one path per program (38–75 s of
  the 3373-step run). It exchanges non-atomically without `exch`.
- Copies another rollback recreated are not followed (conflicts).
- No late unit for steps that need a running system (2b). A marker whose
  state dir is gone for good makes the boot unit fail every boot.
- Path classes do not drive capture yet (step 9). Packages, systemd,
  sysctl, network: 2b. Only ext4 measured.

## Half-done

Nothing.

## Next

1. Review of part 2a by the maintainer (phase-2.md → Report back).
2. Step 9: path classes drive capture; then invariant 1's wording per D8
   in `CLAUDE.md`.
3. Steps 10–15 (packages, systemd, sysctl, network, risk zone, crash
   tests part 2). Firewall scenarios run on hg-deb13 first, and only
   after telling the maintainer.
4. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh` so a full `rollback.sh` can follow it.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-checkpoint rb-hardlink   # selected scenarios
test/remote.sh all            # whole matrix, summary table
CRASH_TO=1 test/crash/rollback-crash.sh all 0 3 0     # only the no-binary iterations (crashes the machines)
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph list
hostgraph show abc123 --tree  # checkpoints between the steps
hostgraph rollback abc123 --to LABEL --dry-run
hostgraph rollback abc123 --to LABEL   # exit 0 done, 1 error (resumable), 2 refused, 3 conflicts, 4 exceptions
hostgraph rollback abc123     # then the rest, from the state --to left
hostgraph show <rollback id> --tree    # what the rollback did, by session step
hostgraph recover             # resume interrupted rollbacks (the boot unit does this)
sh /var/lib/hostgraph/tx/<txid>/rollback.sh --to LABEL --dry-run   # without the binary
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
