# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: step 9 (path classes drive capture) is accepted; step
10 (packages) is implemented and reported, waiting for the maintainer's
review; 11–15 not started.

## Works

`test/remote.sh all` passes with clean leak checks (step 10 report:
numbers per target); skips are kernel features missing there
(`file_setattr`, `setxattrat`, Landlock ABI 1). `zig build test` passes.
The rollback crash test (`test/crash/rollback-crash.sh all`) passes with
the package workload: 9 failpoints, 21–25 random crashes and 3 without
the binary per target, all recovered at boot and identical
(`docs/notes.md` → Rollback crash test with packages).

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
  - Session end: the end content of `/var/lib/dpkg/status` is saved;
    `meta.json` `packages` has the diff (installed, upgraded, downgraded,
    removed, purged, state) and, for packages whose files were not all
    saved, the old `.deb` kept in `debs/` (apt's archive cache, else
    `apt-get download`, 60 s).
  - `show`: `packages` line in the header and per step (`--tree`).
  - Rollback puts package files, the database, debconf and what
    maintainer scripts wrote (`/etc/passwd`, unit links) back as files,
    no maintainer script runs. Then reinstall from `debs/` where a file
    was not saved (not at boot: the next rollback does it), `dpkg-query
    -W`, `dpkg --audit`, `dpkg --verify` checks; reports app-data writes
    of maintainer scripts and processes still using removed files (by
    dev and inode). dpkg's locks are held for the whole run; refused
    (exit 2) while dpkg or apt runs. A database conflict stops the whole
    rollback in every mode (exit 3); a skipped package file
    (`--skip-conflicts`) stays, with the repair command per package.
    `rollback.sh` does the same (`/proc/locks`, reinstall with sha256
    check, skipped files by `info/*.list`).
  - Linked files are captured lazily: the first change through a linked
    name of a pre-session inode carries `before` (closes a 2a hole:
    `ln f g; echo x >> g` lost f's original).
  - dpkg's status/debconf rotations roll back (`replace` displacing the
    session's file; several copies of one original recognised).
  - Scenarios `rb-pkg-install` (with `--to`, lock refusal, reports),
    `rb-pkg-upgrade` (archive `.deb`, binary, `rollback.sh`, boot),
    `rb-pkg-remove`, `rb-pkg-nodeb`, `rb-pkg-conflict`; test package
    `hostgraph-testpkg` 1.0/2.0 (conffile, service, system user,
    app-data, 2 MiB file). apache2 install rolled back on the three
    machines with identical fingerprints (`docs/notes.md` -> Packages).
  - `/usr/**` is `system` ahead of the lock-file names
    (`docs/path-classes.md`).

## Does not work

Full list in `docs/notes.md` → Known gaps, Rollback, Rollback resume.
Relevant now:

- Services started by a postinst keep running after the rollback
  (apache2): step 11. The rollback names the processes.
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
- systemd, sysctl, network: steps 11–13. Runtime configuration in `/run`
  is recorded, never restored.
- The boot unit follows the binary that last ran a rollback; a marker
  whose state dir is gone for good fails the unit every boot.

## Half-done

Nothing.

## Next

1. Step 11 (units: stop what the session started, enablement; with it
   ucf and `deb-systemd-helper-*` to `dpkg-db` and `/run/systemd/system`
   restored while `boot_id` is unchanged), 12 (sysctl; `/run/sysctl.d`),
   13 (network: hg-deb13 first, only at a time agreed with the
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
