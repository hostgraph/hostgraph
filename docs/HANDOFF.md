# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted by the maintainer (`docs/phases/phase-2.md` → Report (part
2a)). Part 2b (steps 9–15) is next, starting with step 9; nothing of it
exists yet.

## Works

`test/remote.sh all` passes with clean leak checks: hg-sandbox (Ubuntu
26.04, 7.0) 66 pass; hg-u24 (Ubuntu 24.04) 64 pass on 6.8 and 63 on
5.15 mainline; hg-deb13 (Debian 13, 6.12) 64 pass. Skips are kernel
features missing there (`file_setattr`, `setxattrat`, Landlock ABI 1).
`zig build test` passes. Table: `docs/notes.md` → hg-sandbox → "End
of phase 2a".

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
    the WAL, batched (3373 steps in 2.6–3.0 s); resume by `hostgraph
    recover`, the boot unit (before `sysinit.target`), or the same
    command; directory times.
  - `rollback.sh` / `rollback-to-N.sh` per session (POSIX sh,
    coreutils), same result as the binary in every `rb-script` case;
    `--pending MARKER` is the boot unit's fallback without the binary.
  - Chains: after `--to N`, a rollback further back plans from the state
    the earlier one left, also when `rollback.sh --pending` finished it
    (rebuilt from its plan and the host; a path changed within the
    coarse-clock window before the script's `end_ns` counts as changed
    after it: `docs/rollback.md` → Chains).
  - Hard links broken by a rename-over come back as one inode when an
    unchanged name in the same directory holds the original (`link`),
    binary and script (`rb-hardlink`, `rb-script`; crashed at every
    step in `rb-resume`).
  - `list` / `show` of rollback transactions; `--dry-run` prints the
    general limits.
- The 2a Goal runs end to end with real output: `test/e2e/goal-2a.py`
  (on a test machine, as root; default state dir; `setfacl` from the
  `acl` package, which `provision.sh` installs). Last run on hg-sandbox:
  all checks passed.
- Crash tests (`test/crash/rollback-crash.sh`, sysrq b): on the final
  2a code, every target recovered at boot and was identical after the
  6 failpoints, 20 random crashes and 3 crashes without the binary; with
  `CRASH_TO=1`, the no-binary `--to` iterations and the chained full
  rollback after them. Each run writes its own log directory
  (`test/crash/logs/<run>/`, `run.txt` names the commit). Tables:
  `docs/notes.md` → Rollback crash test at the end of phase 2a, and the
  step 6 and 7 sections.

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Without the binary, `rollback.sh --to N` then a full `rollback.sh` is
  a dead end (conflicts): the script keeps no record of what it put
  back. Design sketch in notes.md; not built.
- The rebuilt state after a `rollback.sh` finish trusts the clock: a
  clock stepped backwards after the script ran makes later metadata and
  directory-time changes look like the script's (content changes are
  still caught).
- A hard link whose other name is in another directory (or changed too)
  comes back as a separate copy.
- A directory moved by an ancestor's rename has no `final` and keeps the
  rollback's times (15 in the crash workload).
- A directory the session created before a checkpoint and changed after
  it keeps the rollback's times after `--to`.
- `syncfs` barriers flush whole filesystems: slow on a host with heavy
  unrelated writes; concurrent per-file fsyncs are deferred (D10).
- `rollback.sh` is slow on big plans (pass 1 reads one path per
  program): 70–138 s to finish the crash workload after a crash, 140–228
  s uninterrupted. It exchanges non-atomically without `exch`.
- Copies another rollback recreated are not followed (conflicts).
- No late unit for steps that need a running system (2b). A marker whose
  state dir is gone for good makes the boot unit fail every boot.
- The boot unit points at the binary that last ran a rollback; if that
  copy is deleted later, recovery falls back to `rollback.sh`
  (`recover --install-unit` points it back). Backlog: the unit owns a
  copy (`docs/notes.md` → For phase 2).
- Dependent conflicts say "cannot be forced" though `--force` runs them
  once their root is forced. Backlog: "follows the conflict at …".
- Path classes do not drive capture yet (step 9): caches and app data
  are copied, only not restored. Packages, systemd, sysctl, network:
  2b. Only ext4 measured.

## Half-done

Nothing.

## Next

1. Step 9: path classes drive capture; then invariant 1's wording per D8
   in `CLAUDE.md`.
2. Steps 10–15 (packages, systemd, sysctl, network, risk zone, crash
   tests part 2). Firewall scenarios run on hg-deb13 first, and only
   after telling the maintainer. The roadmap row gets network state
   with step 13.
3. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh` so a full `rollback.sh` can follow it;
   the two backlog items from the 2a review (boot unit's own binary copy,
   "follows the conflict at …"), `docs/notes.md` → For phase 2.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-checkpoint rb-hardlink   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test, defaults (crashes the machines, ~3 h)
CRASH_TO=1 test/crash/rollback-crash.sh all 0 3 0     # only the no-binary --to iterations
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph list
hostgraph show abc123 --tree  # checkpoints between the steps
hostgraph rollback abc123 --to LABEL --dry-run
hostgraph rollback abc123 --to LABEL   # exit 0 done, 1 error (resumable), 2 refused, 3 conflicts, 4 exceptions
hostgraph rollback abc123     # then the rest, from the state --to left
hostgraph show <rollback id> --tree    # what the rollback did, by session step
hostgraph recover             # resume interrupted rollbacks (the boot unit does this)
sh /var/lib/hostgraph/tx/<txid>/rollback.sh --to LABEL --dry-run   # without the binary
chattr -R -i /etc/hostgraph-test; rm -rf /var/lib/hostgraph/tx /var/tmp/hg-goal /etc/hostgraph-test   # after the demo
```
