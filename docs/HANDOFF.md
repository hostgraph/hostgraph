# Handoff

## Phase

Phase 2 (rollback), part 2a. The task file is `docs/phases/phase-2.md`
(approved, decisions D1–D11). Steps 1–6 are done; step 7 (`--to`) is
next.

## Works

`test/remote.sh all` on the step 6 build passed with clean leak checks:
hg-sandbox (Ubuntu 26.04, 7.0) 65 pass; hg-u24 (Ubuntu 24.04) 63 pass on
6.8 and 62 on 5.15 mainline; hg-deb13 (Debian 13, 6.12) 63 pass. Skips
are kernel features missing there (`file_setattr`, `setxattrat`,
Landlock ABI 1). `zig build test` passes on the Mac.

- Phase 1 as reviewed: `trace`, `begin`/`end`/`checkpoint`, `list`,
  `show`, path classes for display, invariant 1 with group commit, fail
  closed, SIGHUP survival, leftovers. Formats: `docs/events.md`.
- Steps 1–4b: rollback data in the events (`id`, `identity`, `final`,
  full metadata, `parent_before`); `src/rollback/model.zig`, `plan.zig`
  (pure, golden tests): conditional steps; `hostgraph rollback TX
  [--dry-run] [-v] [--skip-conflicts|--force] [--json]` as a
  transaction whose log is the WAL; resume (`hostgraph recover`, the
  boot unit, `rollback TX` again); directory times.
- Step 5: every session leaves `rollback.sh` (POSIX sh, coreutils), the
  binary's evaluate/act/verify without a WAL (a rerun is the resume);
  `--pending MARKER` is the boot unit's fallback without the binary.
- Step 6 (phase-2.md step 6 → "As built"; operators: `docs/rollback.md`):
  - The binary writes ahead per batch (up to 256 unrelated steps,
    `syncfs` barriers; why `syncfs`: `docs/rollback.md`): the 3373-step
    crash workload rolls back in 2.5–3.3 s. `dir_times` carries the
    directory-times decision to a resume and to `rollback.sh --pending`.
  - Boot unit: before `sysinit.target`, no timeout, progress on the
    console, skipped for one boot with `hostgraph.norecover`.
  - `rollback.sh`: plan data as shell functions (dash pitfall in
    `CLAUDE.md`), pass 2 on pass 1's verdict after one `stat`, verify and
    originals read in groups of 100, each group's output used only if
    the tool succeeded and every record is well formed (else per path),
    originals put back in batches of 64 with grouped metadata and syncs.
    Non-UTF-8 names work with uutils' `sync`/`mkfifo` (cd + plain name).
    3373 steps: 228 s on hg-sandbox (uutils), 140–152 s elsewhere
    (`docs/notes.md` → Rollback timing). rb-script covers odd names in
    groups (newline, backslash, leading dash, non-UTF-8) and a file
    removed while a group is read.
  - Crash test met "Done when" on every target (`docs/notes.md` →
    Rollback crash test): every failpoint twice, 20–22 random crashes
    recovered at boot, 3 without the binary (`rollback.sh --pending`),
    all identical to the uninterrupted rollback.

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- No `--to` (step 7; refused with exit 2, also in `rollback.sh`).
- `syncfs` barriers flush whole filesystems: slow on a host with heavy
  unrelated writes; concurrent per-file fsyncs are deferred (D10).
- `rollback.sh`'s pass 1 still reads one path per program (38–75 s of
  the 3373-step run).
- `rollback.sh` on its own leaves no record in the state dir (only
  `completed` with `--pending`) and exchanges non-atomically without
  `exch` (hg-u24 has none).
- A directory moved by an ancestor's rename has no `final` and keeps its
  times on rollback (15 in the crash workload; fix planned for step 8 or
  later: replay the ancestors' renames to find its end path). Copies
  another rollback recreated are not followed (conflicts). Hard links
  broken by an atomic replace come back as copies (step 8).
- No late unit for steps that need a running system (2b). A marker whose
  state dir is gone for good makes the boot unit fail every boot.
- `list`/`show` of rollback transactions (step 8). Path classes do not
  drive capture yet (step 9). Packages, systemd, sysctl, network: 2b.
  Only ext4 measured.

## Half-done

Nothing.

## Next

1. Step 7: `--to N|LABEL`, in the binary and `rollback.sh`.
2. Step 8: docs, `list`/`show` for rollback transactions, hardlink
   `link()`, possibly `final` for directories moved by an ancestor.
3. Part 2b. Firewall scenarios run on hg-deb13 first, and only after
   telling the maintainer.

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (Mac or Linux, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-sandbox rb-script rb-goal   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh hg-deb13 2 1     # crash test (crashes the machine)
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
hostgraph begin               # [hgr abc123] prompt; run commands; exit
hostgraph list
hostgraph show abc123 --tree
hostgraph rollback abc123 --dry-run
hostgraph rollback abc123     # exit 0 done, 1 error (resumable), 3 conflicts, 4 exceptions
hostgraph recover             # resume interrupted rollbacks (the boot unit does this)
sh /var/lib/hostgraph/tx/<txid>/rollback.sh --dry-run   # the same without the binary
bash /root/hostgraph/test/crash/node.sh reference   # then `node.sh script`: time rollback.sh
rm -rf /var/lib/hostgraph     # state dir of the demo, when done
```
