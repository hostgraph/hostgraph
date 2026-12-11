# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1–7 are done; step 8 (docs, `list`/
`show` polish, hardlinks) is next.

## Works

`test/remote.sh all` on the step 7 build passed with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 66 pass; hg-u24 (Ubuntu 24.04) 64 pass on
6.8 and 63 on 5.15 mainline; hg-deb13 (Debian 13, 6.12) 64 pass. Skips
are kernel features missing there (`file_setattr`, `setxattrat`,
Landlock ABI 1). `zig build test` passes on the Mac.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show`, path classes for display, invariant 1 with group commit, fail
  closed, SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Steps 1–4b: rollback data in the events (`id`, `identity`, `final`,
  full metadata, `parent_before`, `held`); `src/rollback/model.zig`,
  `plan.zig` (pure, golden tests): conditional steps; `hostgraph rollback
  TX` as a transaction whose log is the WAL; resume (`hostgraph
  recover`, the boot unit, `rollback TX` again); directory times.
- Step 5: every session leaves `rollback.sh` (POSIX sh, coreutils);
  `--pending MARKER` is the boot unit's fallback without the binary.
- Step 6: batched write-ahead (3373 steps in 2.5–3.3 s), boot unit before
  `sysinit.target`, fast `rollback.sh` (140–228 s for 3373 steps), crash
  test met "Done when" on every target (`docs/notes.md` → Rollback crash
  test).
- Step 7 (phase-2.md step 7 → "As built"; operators: `docs/rollback.md`
  → Back to a checkpoint):
  - `rollback TX --to N|LABEL` undoes only what came after checkpoint
    N, from the state saved there (first `before` after it, or `held`;
    restores from `held` are marked). A state the checkpoint did not save
    is a conflict `--force` does not override. Files inherited open for
    writing are left alone.
  - Chains: after `--to N`, a rollback further back plans from the state
    the earlier one left (its `final` events). Refused (exit 2): going
    forward, an unfinished or running rollback of the session, further
    back than a rollback `rollback.sh` finished, further back than an
    incomplete one.
  - Scripts: `rollback-to-N.sh` per checkpoint; `rollback.sh --to N|LABEL`
    runs it. A binary rollback whose plan is not the session's writes its
    own `rollback.sh` (marker `rollback_sh=`, `to=`).
  - `list`/`show`/meta/JSON name the checkpoint (`to_checkpoint`).
  - Scenario `rb-checkpoint`; unit tests for checkpoint lookup and chain
    rules.
  - Crash test with `--to` (`CRASH_TO=1`): on every target 5 failpoints,
    20 recovered random crashes and 3 without the binary, all identical to
    the checkpoint state, each followed by a full rollback that restored
    the state before the session (refused, as designed, after
    `rollback.sh` finished the `--to`). `docs/notes.md` → Rollback crash
    test with `--to`.
  - Fixed on the way (both older than step 7): `rollback.sh --pending`
    now puts back the directory times the interrupted binary recorded;
    a resumed rollback records `final` for every directory whose times it
    kept (failpoint `after-end-times`).

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- `rollback.sh` leaves no record a later rollback can plan from: after
  `rollback.sh --to N`, the binary refuses to go further back and a
  script further back reports the first run's changes as conflicts.
- A directory the session created before a checkpoint and changed after
  it keeps the rollback's times after `--to` (no `parent_before` for
  directories created in the session).
- `syncfs` barriers flush whole filesystems: slow on a host with heavy
  unrelated writes; concurrent per-file fsyncs are deferred (D10).
- `rollback.sh`'s pass 1 still reads one path per program (38–75 s of
  the 3373-step run). It exchanges non-atomically without `exch`.
- A directory moved by an ancestor's rename has no `final` and keeps its
  times on rollback (15 in the crash workload). Copies another rollback
  recreated are not followed (conflicts). Hard links broken by an atomic
  replace come back as copies.
- No late unit for steps that need a running system (2b). A marker whose
  state dir is gone for good makes the boot unit fail every boot.
- Path classes do not drive capture yet (step 9). Packages, systemd,
  sysctl, network: 2b. Only ext4 measured.

## Half-done

Nothing.

## Next

1. Step 8: `docs/rollback.md` complete (plans, conflicts, step table,
   failpoints), `list`/`show` polish for rollback transactions, hardlink
   `link()`, possibly `final` for directories moved by an ancestor.
2. Part 2b. Firewall scenarios run on hg-deb13 first, and only after
   telling the maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-checkpoint rb-script   # selected scenarios
test/remote.sh all            # whole matrix, summary table
CRASH_TO=1 test/crash/rollback-crash.sh hg-deb13 2 1   # crash test with --to (crashes the machine)
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph list
hostgraph show abc123 --tree  # checkpoints between the steps
hostgraph rollback abc123 --to LABEL --dry-run
hostgraph rollback abc123 --to LABEL   # exit 0 done, 1 error (resumable), 2 refused, 3 conflicts, 4 exceptions
hostgraph rollback abc123     # then the rest, from the state --to left
hostgraph recover             # resume interrupted rollbacks (the boot unit does this)
sh /var/lib/hostgraph/tx/<txid>/rollback.sh --to LABEL --dry-run   # without the binary
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
