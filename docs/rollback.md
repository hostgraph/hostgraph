# Rollback

How `hostgraph rollback` and `rollback.sh` undo a transaction, and how an
interrupted rollback is finished. The event formats are in
`docs/events.md`; the design and its history in `docs/phases/phase-2.md`.

This document is started in phase 2 step 6 with the parts below; the
full user documentation (plans, conflicts, `--skip-conflicts` and
`--force`, `rollback.sh`, failpoints) follows in step 8.

## Recovery at boot

A rollback that is interrupted (power loss, crash, kill) leaves its pending
marker `/var/lib/hostgraph/pending/<rollback txid>`. The first rollback on
a machine installs `hostgraph-recover.service`
(`/etc/systemd/system`, enabled for `sysinit.target`), which finishes every
pending rollback at the next boot:

- It runs after the local filesystems are mounted and **before
  `sysinit.target`**, so before networking, sshd and every service. Boot
  waits for it with no time limit (`TimeoutStartSec=infinity`): a service
  that starts while recovery runs would read a half-restored `/etc`.
- It runs `hostgraph recover --boot`. If the binary is gone, it runs each
  pending rollback's `rollback.sh --pending MARKER` instead (invariant 4).
- Its output goes to the journal and the **console**. Both print
  `step N/M` about every 5 seconds while they work, so a long recovery
  is visible on the console.
- Nothing pending: the unit does not run (`ConditionDirectoryNotEmpty`).

### Skipping recovery for one boot

If recovery must not run at this boot (it fails, or the machine is needed
first), add `hostgraph.norecover` to the kernel command line for one boot:
in the GRUB menu, select the entry, press `e`, append ` hostgraph.norecover`
to the line that starts with `linux`, and boot with Ctrl-X (or F10). The
unit is skipped (`ConditionKernelCommandLine=!hostgraph.norecover`), the
marker stays, and nothing is rolled back. The system then runs as the
interrupted rollback left it: partly rolled back. Finish it later with:

```
hostgraph recover
```

or, without the binary, `sh SCRIPT --pending
/var/lib/hostgraph/pending/<rollback txid>`, where SCRIPT is the marker's
`rollback_sh=` line (the session's `rollback.sh` for a full rollback,
`rollback-to-N.sh` for `--to N`, the rollback's own `rollback.sh` for a
full rollback after a `--to`). `hostgraph list` shows the rollback as
interrupted until then.

## Back to a checkpoint (`--to`)

`hostgraph checkpoint LABEL` inside a session numbers a point (1, 2, ...)
and saves, from then on, the state of each path again at its first
change, and of every file a session process holds open for writing.

```
hostgraph rollback TX --to N|LABEL [--dry-run] [-v] [--skip-conflicts|--force]
sh <state dir>/tx/TX/rollback.sh --to N|LABEL [...]      # without the binary
```

undoes only what the session did after checkpoint N; digits are a
checkpoint number, anything else a label that exactly one checkpoint
has. `hostgraph show TX --tree` shows where each checkpoint falls.

- **Then further back.** After `--to 2`, `--to 1` or a full rollback
  undoes the rest. It starts from the state the first rollback left (its
  `final` events), so it only finds conflicts where something changed
  since then.
- **Never forward.** A rollback to a later point than an earlier
  rollback of the session reached is refused: rollback does not redo
  changes. So is any rollback while one of the session's rollbacks is
  running or did not finish (resume it first: `hostgraph recover`, or
  the same command again), and one further back while the latest
  rollback to a later point is incomplete.
- **Not saved at the checkpoint.** A path whose state at the checkpoint
  could not be saved (larger than `--max-copy-size`, unreadable) is a
  conflict that cannot be forced: `--to` never guesses it from an
  earlier state. `--skip-conflicts` rolls back the rest (exit 4).
- **Files held open across the checkpoint** are restored from the copy
  made at the checkpoint. A process writing at that moment can have left
  part of a write in it; such steps say "saved while held open for
  writing". A file the session inherited open for writing (a redirect
  of the command that started it) is left as it is.
- **`rollback.sh` knows only the session.** `rollback.sh --to N` gives
  the same result as the binary, but leaves no record of what it did. A
  later rollback by the binary further back than it is refused; a later
  `rollback.sh` further back finds the first one's changes as changed
  after the session (conflicts).
- **Directories created before the checkpoint**: if the session changed
  their entries after it, `--to` leaves them the rollback's times.

## Batches

The binary runs a rollback's steps in batches of up to 256, so that a
large rollback does not pay several fsyncs per step. Write-ahead
(invariant 1) holds per batch: every step's events and saved originals
are durable before the batch's first action. Per batch:

1. each step is decided and its events are written to memory; the
   originals it overwrites are saved without fsync;
2. the state directory's filesystem is synced (`syncfs`), then the
   events are written and synced together;
3. the temp files of originals to put back are written, then their
   filesystems synced;
4. the actions run (renames, removes, metadata), then their filesystems
   are synced again;
5. each step gets its `rb_done`.

**Which steps share a batch.** A batch holds consecutive steps that are
ready (or forced) and **unrelated**. Two steps are related when:

- a path of one (`path`, or a move's or exchange's `from`) is a path of
  the other;
- a path of one is an ancestor or a descendant of a path of the other (a
  directory rename and a step on something beneath that directory);
- they act on the same object (`obj`, `displaces`, `other`): objects are
  identities (dev, inode, birth time), so two hard links of one inode are
  one object;
- the live inode at a path of one (not a directory) is the live inode at a
  path of the other (a hard link made after the session, which the
  session's log does not know).

A step related to a step of the current batch ends the batch: the batch
runs, then the step is evaluated against the host the batch left. So is a
`flag` step that needs directory times restored first, and a full batch.
Unrelated steps do not see each other's effects, so evaluating them all
before any acts gives the same verdicts as one at a time, and their
actions commute.

**rollback.sh** batches too, with the same relation rule, but only the
originals it puts back through temp files (up to 64 steps): each temp
is written, then all their owners, modes, xattrs, times and flags are
set with one program per distinct value, their contents synced with one
`sync`, they are renamed into place in step order, and their directories
synced with one `sync`. Every other action runs alone, after the batch.
It has no log: a rerun is the resume (temps left behind are removed,
every step decided again).

**Why `syncfs` and not fsync of the batch's files.** A barrier has to
cover everything the batch wrote: each saved original, its `undo/xx/`
directory when new, the log, each temp file, and each directory whose
entries changed, on the state directory's filesystem and on every
filesystem with a restored path. `syncfs` covers all of that with one
call per filesystem and nothing to list, so the barrier is easy to show
correct, and it made the batched rollback 8-13x faster than syncing per
step (`docs/notes.md` → Rollback timing (phase 2, step 6)). The cost is real, though:
`syncfs` writes back every dirty page of the filesystem, other processes'
too, so on a busy host (a database on the root filesystem) one barrier
can take seconds, twice per batch, on each filesystem involved. The
alternative is fsync of exactly the files and directories the batch
wrote, issued concurrently so they share journal commits (measured:
~1.4 commits instead of ~3 for three syncs, `docs/notes.md` → Fsync
cost per capture). Its cost is bounded by the batch's own data. It is
the better choice for a busy host; it is deferred with the other
concurrent syncs (phase 2 D10). Until then a rollback on a host with heavy unrelated writes is slower
than these numbers suggest, never less durable. `rollback.sh` has the
same trade-off at its end: it syncs each temp file before its rename,
then runs one `sync` of everything before verifying.

A step that fails stops the rollback after the steps before it in the
batch have finished; the steps after it are logged but not acted on, and
`hostgraph recover` (or `rollback TX` again) redoes them. A failed `syncfs`
stops it without any `rb_done` for the batch.
