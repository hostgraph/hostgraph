# Hostgraph

Hostgraph makes changes to a live Linux host reversible. Anything that changes a
server (a human in a shell, an Ansible run, a script, an AI agent) runs inside a
Hostgraph session. Every change is recorded with the command that caused it, the
original state is saved before it is overwritten, and the whole session can be
committed or rolled back, automatically if health checks fail or nobody confirms.

Project name: **Hostgraph**. Binary: `hostgraph`, with an `hgr` symlink for
interactive use. Never abbreviate the project to "HG" in docs or code (`hg` is
Mercurial, and Hosted Graphite already uses "HG").

Open source (Apache-2.0). Single maintainer for now. Correctness and the user's
ability to trust the tool matter more than features.

## Roadmap

The current phase and project state live in `docs/HANDOFF.md`, not here.

| Phase | Deliverable |
|---|---|
| 0 | Supervisor spike: fork, seccomp user notification, exec; capture writes and execs; copy originals before write. De-risks the core. |
| 1 | Event model + session commands: `hostgraph trace -- <cmd>`, `hostgraph show --tree`. Shell sessions: `hostgraph begin` / `end` (a supervised `$SHELL` with a prompt marker), `hostgraph checkpoint <label>` from inside the session. Kernel matrix runner on separate VMs (see Testing). |
| 2 | Rollback (see "Phase 2 direction"): risk-zone pre-copy, dpkg snapshot + .deb cache, systemd, sysctl and network state, rollback WAL, generated `rollback.sh`, boot-time recovery unit. |
| 3 | `hostgraph try --confirm <dur>`: rolled back unless confirmed from a new, non-local SSH login (that login is the check from outside, D15), health checks, unattended rollback; `hostgraph blame`. Release v0.2.0. |
| 4 | `dry` mode: overlayfs + mount ns, service/sysctl/module stubs, config validators (`nginx -t`, `sshd -t`, ...), plan vs reality. |
| 5 | Agents: `hostgraph session -- <agent>`, policies (seccomp deny, Landlock, BPF LSM where enabled), review screen, MCP server. |
| 6 | Kernel and driver changes via one-shot boot (`grub-reboot`) with automatic fallback; GPU checks. |
| 7 | Host-wide recording: `hostgraph record on` / `off`. Observes every process (cron, daemons, SSH sessions outside Hostgraph) via fanotify, later eBPF. Risk-zone, dpkg, systemd and sysctl snapshots at `record on`; full undo only on btrfs/ZFS/LVM thin. Path exclusions for noise, conflict checks between overlapping transactions, drift detection. |

Do not build ahead of the current phase. If something from a later phase looks
necessary, write it down in `docs/notes.md` and ask.

## Architecture

### One supervisor, three modes

A single supervisor launches the target command in a new process tree with a
seccomp filter that sends selected syscalls to the supervisor (seccomp user
notification). The modes differ only in where writes go:

| Mode | Writes go to | Side effects | Used by |
|---|---|---|---|
| `transact` | real filesystem, original copied to undo store first | allowed | every supervised entry point (`trace`, `try`, `begin`, `session`, MCP) |
| `dry` | overlayfs upper layer | intercepted and recorded as intents | preview (phase 4) |
| `observe` | real filesystem, nothing copied | allowed | host-wide recording only (phase 7) |

There is no observe-only supervised session: whenever Hostgraph supervises a
process tree it saves originals, because that is what makes the record
useful. `meta.json` `mode` is `transact` for every supervised session.

### Entry points

How a change gets into a transaction. All of them produce the same events.

| Entry point | How | Phase | Capture before write |
|---|---|---|---|
| One command | `hostgraph trace -- <cmd>`, `hostgraph try -- <cmd>` | 1, 3 | yes (seccomp) |
| Shell session | `hostgraph begin` ... `exit` / `hostgraph end` | 1 | yes (seccomp) |
| Per user | `ForceCommand hostgraph session` in `sshd_config` | 5 | yes (seccomp) |
| Agent | MCP `begin / exec / checkpoint / commit / rollback` | 5 | yes (seccomp) |
| Whole host | `hostgraph record on` / `off` | 7 | no: observation only, plus snapshots taken at `record on` |

Constraint behind this table: a seccomp filter can only be installed by a
process on itself and is inherited by its children. Hostgraph cannot attach to a
process that is already running (an existing shell, systemd, cron). "Start
recording" therefore always means "start a new supervised process tree", except
for host-wide mode, which trades capture-before-write for coverage.

Host-wide mode must say so honestly: on ext4/XFS, files outside the risk zone
that are changed by unsupervised processes are recorded as `uncaptured`, never
silently treated as reversible.

### Event model

Everything is an event appended to `events.jsonl` in the transaction directory.
One JSON object per line, schema versioned (`"v":1`). Minimum fields:

```json
{"v":1,"seq":41,"ts":"2026-12-08T18:40:12.345Z","step":7,"pid":2231,
 "ppid":2230,"chain":["claude","bash","sed"],"op":"write",
 "path":"/etc/nginx/sites-enabled/default",
 "before":{"sha256":"ab3f...","mode":420,"uid":0,"gid":0},
 "after":null}
```

- `step`: a top-level command of the session: a command line as typed in a
  bash session (labeled by `PS0`/`PROMPT_COMMAND` hooks, a labeling aid, not
  security), otherwise a direct child of the session root; later an MCP
  `exec` call or an Ansible task. Rules in `docs/events.md` → Steps.
- `chain`: process ancestry from the session root, built from execve events.
- `op`: `exec`, `create`, `write`, `truncate`, `unlink`, `rename`, `mkdir`,
  `rmdir`, `chmod`, `chown`, `link`, `symlink`, `setxattr`, `setattr`,
  `utimes`, `sysctl` (a kernel parameter under `/proc/sys`, with `key`
  and `value_before`), `net` (attribution of network state changes:
  a netlink socket, a legacy iptables replace, a SIOC* ioctl, or an
  nf_tables commit by its process; `via`), `netstate` (at session end,
  a network object that changed, with its attribution), `external` (a change
  no session event made, in the risk zone or beneath a directory the
  session created: `change`, `for`, `found`, `attributed` to a daemon
  client's step or `reason`, `under`; 2b step 14),
  `denied` (refused: the state-dir guard, or we could not look at it),
  `uncaptured` (we saw it but could not
  save the original, with a reason); session markers `checkpoint`, `step` (with the
  typed line), `step_end`; rollback data `identity` (a created object's
  identity, learned after the create), `held` (a file open for writing
  across a checkpoint, saved then), `left` (L: the session's command has
  ended, these processes of it have not, and what they hold open for
  writing), `final` (per touched path, its state at
  session end); in rollback transactions `rb_done` / `rb_skipped` (a plan
  step's outcome), with `rb_step`, `rb_of` on every event of a step (a
  rollback logs its own mutations in the session ops: a temp `create` or
  `link`, `rename` into place, `unlink`, `rmdir`, `setattr`, `utimes`).
- `id`: the object an event touches, as (dev, ino, btime or inode
  generation); `meta.json` `filesystems` maps each dev to a mount point and
  UUID so identities survive a reboot.
- `before` is recorded on the first touch of a path per capture interval;
  later events on the same path carry `prior` (the seq of that first
  event). A checkpoint starts a new interval, so without checkpoints each
  path's original state is in exactly one event. `before` carries full
  metadata: times, every xattr (incl. `security.*`, ACLs), inode flags;
  of a file with several names also its `handle`.
- `parent_before` / `to_parent_before`: on the first entry change of a
  directory per capture interval, its identity and times, so rollback
  puts directory times back (`meta.json` `rollback_data: 2`, which also
  records `clock.coarse_res_ns` for the crashed-session ctime window).
- `after` stays `null`: the log is append-only, the end state is in the
  `final` events (phase 2, D1).
- `record_only`: every path of the event is in a never-restored class;
  `before` has metadata and identity, no content was copied (2b step 9).

The full schema (all fields, escaping of non-UTF-8 paths, fsync policies) is in
`docs/events.md`. Change it there and here together.

Every other feature (show, blame, rollback, plan vs reality, MCP `changes`)
reads events. Never add a feature that bypasses the event log.

### Transaction directory

```
/var/lib/hostgraph/tx/<txid>/
  meta.json          # txid, start/end, mode, kind, command, host info, kernel, filesystems;
                     #   the dir appears with it (made as tx/.<txid>); a `try`'s says `arming` first
  events.jsonl       # append-only; synced per invariant 1 (originals before the mutation,
                     #   the rest group-committed); ends with `final` events (end state per path)
  undo/ab/ab3f...    # original file contents, content-addressed by sha256
                     #   (+ the end content of /var/lib/dpkg/status)
  debs/              # .debs (version before the session) of packages whose files were not all saved;
                     #   meta.json `packages.debs[].members`: per unsaved path its member (sha256,
                     #   size, mtime), what a rollback takes from the .deb (D24)
  members/<sha256>   # a rollback's staging of those members (dpkg-deb --fsys-tarfile, checked, synced)
  systemd-before.txt # units' state (list-units + unit links) at start; -after.txt at end,
                     #   systemd-cp-N.txt at checkpoint N (rollback of units, 2b step 11); -left.txt at L, when
                     #   the session's command leaves processes (also sysctl-, net/left.txt): what
                     #   nothing of it changed since is judged by it (docs/rollback.md, rows 10-12)
  sysctl-before.txt  # /proc/sys values at start; -after.txt at end, sysctl-cp-N.txt at
                     #   checkpoint N (changes outside the tree, 2b step 12)
  risk/              # risk-zone pre-copy (2b step 14): n.manifest.jsonl, n.tar (pax; deleted at
                     #   session end, kept by a crashed one), n.done; one set per --risk-zone
  net/before.txt     # network state (nft, iptables, ipset, ip -j link/addr/rule/route) at
                     #   start; after.txt at end, cp-N.txt at checkpoint N (2b step 13);
                     #   net/rollback.sh-N.txt: inputs of rollback.sh's network actions
  rollback.sh        # POSIX sh, coreutils, sed, grep, flock (+ dpkg, systemctl, nft/iptables/ipset/ip in 2b);
                     #   written at session end
  rollback-to-N.sh   # one per checkpoint N: the plan of `rollback --to N`
  end_state          # what is known about the session's end: E (without `final` events), per object of the
                     #   log what the session left or that a change is not its own, directory times;
                     #   one file per session, added to only (flock, synced; the first line of an object
                     #   stands), by the supervisor, a rollback, rollback.sh; steps judge by it, never
                     #   by time (docs/rollback.md -> The session's end)
  stopped            # a rollback stopped what the session left running (its txid): end_reason
                     #   leftovers_stopped (phase 3 step 3)
  rollback-started   # a rollback of the session started while its supervisor was still in session
                     #   end: cancels session end's .deb downloads (never delays the rollback)
  try.jsonl          # a `try`: its record (armed, watcher, clock, check, notice, confirmed, expired, rolled_back, ...)
  checks             # a `try`: its health checks (ssh, units, cmd=..., failures, the ssh ports at the start);
                     #   written before the marker, read by the watcher and confirm (docs/try.md -> Health checks)
  deferred           # a `try`: why its unattended rollback waits (exit 5), for the wall lines; a message
  end_snapshots      # a session whose supervisor died: who took the end snapshots (taken_by watcher|rollback,
                     #   at, late, parts, cgroup_empty; a rollback that emptied the cgroup retakes a
                     #   watcher's taken while processes ran: replaced, after); the -after files are then
                     #   theirs (whoever establishes E takes them at E, docs/try.md -> The supervisor killed)
  decision           # a `try`: confirmed | expired | requested (a person's rollback before the deadline)
                     #   | check_failed (a health check failed N times in a row),
                     #   made once (synced temp, link, directory synced)
                     #   before anything acts on it; the arbiter between confirm and the deadline
                     #   (docs/try.md -> The decision)
/var/lib/hostgraph/tx/<rollback txid>/       # a rollback is a transaction too (kind "rollback", rolls_back):
  meta.json, events.jsonl, undo/             #   its log is the WAL, undo/ holds what it overwrote
  debs/              # .debs of the versions it took away whose files it could not save (its end, D24)
  keeping            # its end keeps those .debs after releasing its locks (its pid); a rollback of it
                     #   waits for that as for a session end, `--script` refuses
  rollback.sh        # every rollback's own, from its plan, before the marker names it; BLOBS=../<session txid>
  from.jsonl         # a rollback after another one of the session: a state, one line per object of the log
                     #   (the file it is now, its names now, what of it is back), decided from the host
                     #   once, before the marker (docs/rollback.md -> Chains)
  completed          # written by `rollback.sh --pending` when the script finished it (no binary)
  needs_person       # a pending run (rollback.sh --pending, recover --boot/--late) stopped (reason:
                     #   failed, limit; reboot: the marker stays): `list` shows needs_person,
                     #   `hostgraph rollback TX` continues it (docs/rollback.md -> A pending run that stops)
  early, files_done  # the boot split (phase 3 step 5): the early part's attempt (boot, starts,
                     #   outcome) and its end (boot, CLOCK_MONOTONIC)
  stepped, rebooted  # the last boot in which the rollback changed something; the boots its reboots
                     #   were requested in (at most 2, R2'), durable before each request
/var/lib/hostgraph/bin/hostgraph             # the boot unit's own copy of the binary (written durably by every
                                             # rollback and `recover --install-unit`; a newer copy is kept)
/var/lib/hostgraph/armed/<txid>              # a `try` that waits for its confirmation, durable before its command starts;
                                             # rolled back by its watcher, the backstop or the boot units (docs/try.md)
/var/lib/hostgraph/pending/<rollback txid>   # marker of a running rollback, whatever --state-dir is;
                                             # resumed by `hostgraph recover` / hostgraph-recover.service
<state dir>/rollback.lock                     # one rollback at a time per state dir
<state dir>/reserve                           # 64 MiB, made when a session starts: room for our own records on a
                                              #   full disk, 4 MiB at a time (docs/rollback.md -> The reserve)
```

Formats: `docs/events.md` (log, meta.json, rollback transactions,
`completed`); how rollback uses them: `docs/rollback.md`.

State dir is configurable (`--state-dir`) so tests can use a temp dir.

## Invariants (never break these)

1. **Write-ahead.** An event must be durable before the syscall continues
   if losing it could make rollback lose, overwrite or misplace anything
   that existed before the session and that rollback restores: captured
   originals, and unlink/rename/rmdir/setxattr/setattr (inode flags) whose
   source or destination existed before the session. Events that only
   touch objects created during the session (e.g. foo.dpkg-new -> foo when
   foo did not exist; unlink of a file created in the session) are
   group-committed; losing them can only leave leftover objects after
   rollback. So are events whose paths are all record-only (log, runtime,
   shell-history, cache, app-data: never restored, no original copied):
   losing one loses only the record of a change rollback leaves as it is.
   An event that also involves a restorable object (a rename between
   classes, a file with another name, a directory whose subtree may hold
   restorable paths) is synced, and its capture follows the restorable end.
   - A captured original's undo blob (and its directory) is fsynced before
     its event is written.
   - "Existed before the session" follows the object, not the path:
     identity is (dev, ino, birth time), or the inode generation where the
     filesystem has no birth time; an object without either, or born
     before the session started, counts as pre-session. A directory created
     in the session counts as pre-session once a pre-session object is
     moved or linked beneath it. When in doubt, sync
     (`src/capture/objset.zig`). "Created in the session" needs proof:
     born between the reply to the create and the call's known return
     (`docs/events.md` → Object identity); no proof means not the
     session's, for rollback too.
   - Group-committed events (also `exec`, creates, `identity`, `final`,
     changes to paths whose original is already saved, events of
     record-only paths): one fdatasync at most every
     `--fsync-interval` ms (default 50) and at session end. `--fsync all`
     syncs every event before its syscall continues. After a crash the log
     is always a prefix.
   - `external` events (risk zone, directories the session created)
     answer no syscall: they become durable with the next synced event,
     the checkpoint that found them, or the session end; a crash before
     then leaves them unrecorded, and rollback of a crashed session
     reports the zone's differences instead (a created directory holding
     such an entry then conflicts).
   - `finished` says that the `final` events AND the content they describe
     are on disk; so for every record of what a session or a rollback left
     (`onDisk` in `src/tx/fsmap.zig`, `docs/rollback.md` -> On disk first).
     If that fails, the end is not recorded: judged as a crashed session's.
   - The armed marker of a `try` is durable before the session's first
     change, and the command starts only after the watcher has answered;
     otherwise nothing is run.
   - Rollback transactions follow the same rule (D3): a step's mutation of
     a name that existed when the rollback started is durable, with what
     it overwrites saved in the rollback's `undo/`, before the action;
     creates of temp names, `rb_done` and `final` are group-committed.
     Batches make a batch's events durable together, before its first
     action (`docs/rollback.md` → Batches).
2. **Fail closed.** If the supervisor dies, filtered syscalls in the session must
   fail (the kernel returns ENOSYS when the listener is gone). Never "fall back"
   to letting the session run unsupervised.
3. **Never silently lose an original.** If we cannot save it (too large,
   unreadable, special file, race), emit an `uncaptured` event with the reason.
   "Could not look" is never "is not there": where the supervisor failed
   (no descriptor, no memory, an I/O error, a limit of ours) the call fails
   with EIO; where it is not permitted to look (a user's FUSE mount) the
   call goes on as `uncaptured`. One function decides (`Call.answer`,
   `docs/events.md` → When the supervisor cannot look).
   Record-only paths are not saved by design; their events say so
   (`record_only`).
   A rollback that cannot copy what it overwrites or removes goes on and
   names the file; by hand, over somebody else's later change, the step
   fails instead for lack of room. Putting back comes before copying: a
   copy gets only room that what is still to be put back does not need.
   What may be the only copy left of data that was not saved (its last name,
   or a file of its size, or one packed or put aside under its name) is
   moved back, or kept and named; only `--force` takes such a file.
4. **Rollback must not depend on Hostgraph working.** Plain files, documented
   formats, and (from phase 2) a generated `rollback.sh` a human can read and run
   (POSIX sh, coreutils, sed, grep, util-linux's `flock`).
5. **Rollback steps are idempotent** and recorded in a WAL so an interrupted
   rollback (power loss) resumes after reboot. The WAL is the rollback
   transaction's own `events.jsonl` (D3); every step is conditional (runs
   only if the host is as the session left it, counts as done if it is
   already as the rollback wants it), so a rerun finds what is done.
   Done is said of a name, not of an object: exit 0 means that every name an
   object had before the session is as it was then, except what the rollback
   leaves by design. A
   pending marker (`/var/lib/hostgraph/pending/`) is durable before the
   first action; `hostgraph recover` resumes it, at boot through the boot
   units, two parts of the same rollback: `hostgraph-recover.service`
   (before `sysinit.target`: the file plan without the package files
   taken from kept .debs, enablement links as files; its only call to
   systemd is the reboot request) and `hostgraph-recover-late.service`
   (after `basic.target`, nothing waits for it: the rest, those package
   files and their directories' times first, counted as changes), which
   runs `rollback.sh --pending` when the binary is gone. A rollback at
   boot ends only in a clean boot, one in which it changed no file, link
   or package; a boot in which it changed something ends in a full
   reboot, at most two per rollback (after the second, a boot that is
   not clean either ends the rollback: a person is needed). Only a step
   that failed (an error the machine returned to the rollback's own
   calls, the read of a kept .deb included) or a disk waiting for a
   typed passphrase blocks the reboot; a skipped conflict, or a package
   file that cannot be taken from its .deb (missing or wrong material,
   the path untouched), does not. A
   recovery that hangs delays the boot and never blocks it. An armed
   `try` that is not confirmed is rolled back at boot by the same two
   parts. A pending run that stops would stop at every boot: it records
   that a person is needed and removes the marker, unless a reboot by a
   person alone can finish it (a disk passphrase).
   `rollback.sh` itself keeps no log: idempotence alone. It may write
   judgments made once before its first change (the session's
   `end_state`), never a log of its steps; a state dir it cannot write
   them to: it does not start.
   A rollback stops only when it cannot record what it does. A step that
   fails holds back every later step related to it (the same object or
   path, above or beneath it). They are tried again in the plan's order
   while the run gets further, unless a sync failed: reading back does
   not prove that it is on disk. If something is still missing the run
   ends with exit 1, and a rerun does it.
6. **Application data is not ours.** `/var/lib/postgresql`, `/var/lib/mysql`,
   etc. are excluded by default; changes there are recorded, never restored.
   It is a property of the object, not of its path: what was in such a
   directory before the session, what the session made there or gave a name
   there, and what it wrote there into a file from elsewhere. It stays
   application data wherever the session moves it, and so does what is made
   beneath such a directory. A rollback does not remove it nor its last name,
   and puts nothing else in its place, unless `--force`; a file from elsewhere
   goes back to its place with what was written to it. The same holds for what
   may be the last copy: a file the session created or overwrote under the name
   of application data it deleted, a directory it created under such a name,
   but only with such files around it, and everything it made in a directory of
   its own that holds such a file. Not where the path a file has now says what it is, nor, for a
   copy, the path it had before the session (configuration, programs, the
   package database, access files): there it restores.
7. **The supervisor records; only the kernel enforces.** seccomp CONTINUE is
   bookkeeping, and so is any deny the supervisor decides from arguments it
   read in tracee memory: the tracee can change them between our check and
   the kernel's (TOCTOU), so a path that passes the check reaches the kernel
   through the CONTINUE branch. Real enforcement is only (a) the BPF filter
   itself, on syscall numbers and non-pointer arguments, (b) an LSM
   (Landlock, BPF LSM), (c) the kernel's own checks inside a namespace we set
   up (e.g. a read-only bind mount in a private mount namespace). See Threat
   model.
8. **Root-requiring tests run only on the sandbox VM or matrix VMs**, never on a
   developer workstation.
9. **Develop on a new kernel, ship for an old one.** The sandbox runs a much
   newer kernel than our floor (5.15). Any kernel feature newer than 5.15 must be
   detected at runtime, with a fallback or an explicit "unsupported" message.
10. **Rollback never destroys evidence.** Logs and Hostgraph's own journal
   (the state dir) are never rolled back. Changes to them are recorded like
   any other; rollback leaves them as they are. `/var/lib/hostgraph/**`
   (pending markers, the boot unit's binary, the default state dir) is
   Hostgraph's own whatever `--state-dir` is: guarded at capture, never
   restored, record-only (class `hostgraph`, spike 1d). Which paths count as logs
   (and as runtime state, shell history, caches, application data) is one
   table, `src/pathclass.zig`, documented in `docs/path-classes.md`.

## Threat model

- **Phases 0-4: mistakes, not adversaries.** The session is a human, a script
  or a configuration tool that may do the wrong thing but does not try to
  defeat Hostgraph. The supervisor's state-dir guard (EACCES + `denied` event
  for mutations beneath the state dir and `/var/lib/hostgraph`) is enough here. It is a **safety
  guard, not enforcement**: call it that in code, docs and output.
- **Phase 5: a possibly adversarial agent.** The session may try to escape
  recording, tamper with the state dir or attack the supervisor
  (`pidfd_getfd` of the listener, `ptrace`, `process_vm_writev`, `kill`).
  Only invariant-7 enforcement counts. Candidate design to evaluate then: a
  private mount namespace for the session with the state dir bind-mounted
  read-only, plus `mount`, `umount2`, `mount_setattr`, `open_tree`,
  `move_mount`, `fsopen`, `fsmount`, `fsconfig`, `pivot_root`, `setns`
  denied by number in the filter (and `pidfd_getfd`, `ptrace`,
  `process_vm_writev`). Works on 5.15 and does not break `mv` or `mkdir` the
  way Landlock does. Landlock stays opt-in (`--landlock`) as it is.

## Target platforms

- x86_64 only for now.
- **Tested** (in the kernel matrix, see Testing): Ubuntu 24.04 and 26.04,
  Debian 13. Kernel floor 5.15 (tested as mainline 5.15 on Ubuntu 24.04
  userspace).
- **Expected to work, untested**: Ubuntu 22.04 (its dpkg, apt, systemd 249)
  and Debian 12 (kernel 6.1). Say so wherever support is claimed.
- Every newer Ubuntu and Debian release is a target; 5.15 is the floor, not
  the only target.
- Why not older: Ubuntu 20.04 ships kernel 5.4, which lacks
  `SECCOMP_USER_NOTIF_FLAG_CONTINUE` (5.5), `openat2` (5.6) and
  `CLONE_INTO_CGROUP` (5.7), and boots with cgroup v1 by default.
- Required kernel features: seccomp user notification with
  `SECCOMP_USER_NOTIF_FLAG_CONTINUE` (5.5), `openat2` (5.6), cgroup v2,
  `CLONE_INTO_CGROUP` (5.7), pidfd (5.3).
- Enforcement layers, each optional and detected at runtime, recorded in
  `meta.json`:
  - seccomp returning errno: always available.
  - Landlock (5.13+; ABI grows with the kernel): filesystem restrictions that
    the session cannot lift, no root or reboot needed. Enabled by default on
    Ubuntu (it is in the LSM list of the sandbox). Check the ABI version with
    `landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)`.
    ABI limits that matter on our floor:
    - ABI 1 (5.13–5.18, incl. 5.15): any rename or link into a different
      directory is always denied inside a domain. Never apply Landlock to a
      whole session on ABI 1: it breaks `mv` across directories.
    - ABI < 3 (before 6.2): `truncate(2)` by path is not restricted.
    - "Everything except X" needs one rule per sibling along X's ancestors and
      blocks creating entries directly in those ancestors (e.g.
      `/var/lib/<new>`). So state-dir protection via Landlock is opt-in
      (`trace --landlock`), experimental, and only on ABI >= 2. The always-on
      protection is the supervisor's state-dir guard, a safety guard, not
      enforcement (invariant 7, Threat model). Details and costs:
      `docs/notes.md` → Landlock spike.
  - BPF LSM: only if `bpf` is in `/sys/kernel/security/lsm`. It is **not**
    enabled by default on Ubuntu 24.04 or 26.04 (verified on hg-u24 and the
    sandbox), so never make it a requirement. Debian 13 enables it by
    default (hg-deb13).

## Phase 2 direction (decided; files implemented in 2a, packages and system state follow in 2b)

- **Rollback goes from the end to the start, by object.** The log, read
  backwards, says which object had which name when the session started. Each
  goes there from where it is now, never through the places in between, and
  never by path alone: directory renames make that wrong.
- **Units roll back around the file steps** (2b step 11, D6): stops and
  disables before, then files and packages, then daemon-reload,
  the rest of the enablement, `reset-failed`, starts, restarts of services a restored file affects; only
  units the session named (also by an alias, a pattern or a path) or whose
  files change are started or stopped, and what went down with one that the
  rollback started is started too; active states only within the session's boot,
  except that a unit that has no unit file left after the rollback is
  stopped in any boot (the boot may have started it from the session's links), an
  instance with its template, but not a socket's connection; the files go
  only when it is down (inactive or failed, no start queued). A failed
  unit is no matter of its boot: one the session named or whose files go
  back is reset, and started if it was active before
  (`docs/rollback.md` -> Units). At boot (phase 3 step 5) no unit is
  called: the enablement goes back as link files and a full reboot
  applies it (`docs/rollback.md` -> The boot split).
- **Network after the unit stops, before the files** (2b step 13):
  firewall (nf_tables per table, iptables per table, legacy), ipset,
  links, addresses, routes, rules, then the `net.*` keys; per object
  only when the live state is the one the session left (else a
  conflict); not after a reboot, not in another network namespace. A
  crashed session has no end snapshot: the live state stands for it, and
  the nf_tables generation says whether the log has every commit
  (`docs/rollback.md` -> Network).
- **Kernel parameters last** (2b step 12): after the units, each key
  the session wrote goes back when its live value is the one the
  session left (else a conflict, as for files); keys changed outside the
  tree (snapshots) only if a step started or reloaded a service; nothing written
  after a reboot (the boot unit runs before systemd-sysctl)
  (`docs/rollback.md` -> Sysctl).
- **Every inverse step is conditional**: it runs only if the current state
  matches the post-state the event leads us to expect (existence, inode,
  size/hash); otherwise it is skipped and reported. This handles syscalls
  that failed after their event was logged, and makes rollback idempotent
  after a crash in the middle of it (invariant 5).
- **Events carry those post-state expectations** (implemented,
  `docs/events.md` → Object identity, End state): `id` on every event
  whose object existed (also with `prior`), `to_id` for replaced rename
  destinations, `identity` events for created objects, the linked inode's
  `id` on `link`, the new value's hash on `setxattr`, old and new flags on
  `setattr`, requested times on `utimes`, and `final` events with the end
  state of every touched path. A crashed session has no `final` events,
  only identities to compare.
- **Full metadata with every original** (implemented): atime/mtime/ctime
  (ctime cannot be restored), all xattrs including `security.*` and POSIX
  ACLs, inode flags and xflags/project id.
- **Never-restored paths are recorded but never copied** (record-only,
  2b step 9): logs, runtime, shell history, caches (apt's `pkgcache.bin`,
  `/var/lib/apt/lists/`, ...) and application data. Their events say so
  (`record_only`); `final` has stat fields only (with a hash for what
  capture copies there); anything that may hold a
  restorable object (a second name, a subtree with restorable paths, a
  rename between classes, something moved there from a restorable path)
  is copied as before (`docs/events.md` -> Record-only paths).
- **Changes outside the session in the risk zone** (2b step 14,
  `docs/events.md` -> Risk zone): `/etc` (default; `--risk-zone`) is
  pre-copied at start (a pax tar and a manifest, synced, deleted at
  the end) and rescanned at checkpoints and at the end; what differs
  and no session event explains is an `external` event, its original
  copied from the tar into `undo/` first. Rollback restores it only
  when a daemon client of the session (`isDaemonClient`) ran when it
  changed; never a removal, a unit link (the unit step's), a path
  another transaction logged, or a file over the caps (1 MiB, 64 MiB
  per session: `uncaptured`). The rest is reported; a crashed session's
  differences are reported only. Directories the session created
  (anywhere, also with `--risk-zone none`) are walked at the same
  times as zones with an empty manifest, so what a daemon it started
  makes there (nginx in `/var/lib/nginx`) is `created` too
  (`docs/events.md` -> Directories the session created). A `created`
  entry is judged by its birth time: (a) in a daemon client's run, or
  (b) beneath a directory the session created, after a client started
  a unit now active or failed whose package (or one installed in that
  step) lists the directory; never without a birth time, born before
  the session (moved in), or in a new subtree over 1000 entries or
  64 MiB. Ownership: a renamed or removed directory makes its tree the
  session's unless the session created it (and moved nothing
  pre-session beneath it). Rollback removes only what the log names: a
  created directory holding anything else is kept, and the conflict
  says whether an unattributed event or no event names the entry.
- **What rollback restores is decided by path class** (`src/pathclass.zig`,
  `docs/path-classes.md`): `system` restored, `dpkg-db` (incl. debconf,
  apt's `extended_states`, ucf and deb-systemd-helper state, D5) restored
  together with packages (2b), `run-config` (an allow-list of
  configuration dirs in `/run`) restored only in the session's boot,
  `log`, `runtime`, `shell-history`, `cache` and `app-data` never restored
  and record-only at capture. Capture, `show` and rollback use the same
  table; rollback judges an object by its name before the session's
  renames.

## Stack

- **Zig 0.17.1, pinned.** Record it in `build.zig.zon`
  (`minimum_zig_version`) and `.zig-version`. Do not use master. Zig breaks APIs
  between releases, so do not rely on examples or memory from older versions
  (0.13–0.16): check the 0.17 std source and release notes. `@cImport` no
  longer exists; if C headers are ever needed, go through the build system.
  Upgrading Zig is a separate, deliberate task, never a side effect.
- Prefer raw syscalls via `std.os.linux` and no libc. Static binary.
- BPF programs (phase 5 and later): C with CO-RE, compiled with
  clang (`zig cc -target bpfel`), loaded via libbpf linked statically (musl).
  Do not try to write BPF programs in Zig.
- Shell out to `dpkg`, `dpkg-query`, `apt-get`, `systemctl`; do not link libapt
  or libsystemd.
- No database. JSON lines and content-addressed files only.

## Code layout

```
src/
  main.zig              # CLI entry, subcommand dispatch
  version.zig           # release version (`zig build -Dversion=`), the `--version` line; a binary's
                        #   version from its bytes, semver order (the boot unit's copy)
  cmd/supervise.zig     # `trace` and `begin`: options, nested-session refusal, shell choice
  cmd/client.zig        # `checkpoint`, `end`, `_step` (bash hooks): talk to the supervisor
  cmd/confirm.zig       # `confirm`: the login's rules (D15), the old shell, the checks, the decision
  cmd/view.zig          # `list`, `show`, `blame`: find transactions, read files, terminal width and locale
  cmd/rollback.zig      # `rollback`: refusals, lock, dry run, the rollback transaction, report;
                        #   resume, pending markers, `recover`, the boot unit; `--to` and chains
                        #   (incl. the state a rollback.sh-finished rollback left, rebuilt from its plan)
  probe.zig             # `hostgraph probe`: kernel feature detection by trying syscalls
  own.zig               # Hostgraph's own files: one durable writer, one reader with three answers (there, absent, error);
                        #   only ENOENT is absent; unattended, a failed read is tried again for 30 s
  pending.zig           # the markers in /var/lib/hostgraph/pending: list, read (a damaged one by its name)
  bigarena.zig          # an arena that gives large blocks back (a log's tables)
  sha256.zig            # SHA-256 by the CPU's instructions if it has them (found at run time), else as built;
                        #   std's code both times; sha256ni.zig: an object of its own built with those features
  testhooks.zig         # test hooks (`--test-*`, `_crypttab`, `_risk-zone`): only with -Dtest-hooks,
                        #   refused (exit 2) in any other build
  risk/zone.zig         # risk zone: pre-copy (pax tar + manifest, forked at start), rescan,
                        #   walks of directories the session created, the ownership rule,
                        #   daemon-client windows (pidfd), concurrent transactions' paths
  landlock.zig          # Landlock ruleset for state-dir protection (std only)
  pathclass.zig         # path classes (system, dpkg-db, log, ...): capture, show and rollback policy;
                        #   the access table (D17: what an unattended rollback forces)
  userinfo.zig          # login uid, /etc/passwd lookup (meta.json `user`)
  unit_tests.zig        # root of `zig build test`
  linux/sys.zig         # raw syscalls, constants and structs we need (no libc)
  linux/sockdiag.zig    # TCP sockets over NETLINK_SOCK_DIAG: a login's peer and TCP_INFO, listeners
  try/                  # `try` (docs/try.md)
    arming.zig          # before the command: record, marker, backstop, watcher, in this order
    arm.zig             # the armed marker; durations
    watch.zig           # the watcher (`_watch TXID`): records replayed, clock, checks, the unattended rollback
    clock.zig           # pure: exit, crash, loss and max clocks, one deadline
    loss.zig            # pure: loss signals (keepalive probes, unacked output, idle prompt)
    keepalive.zig       # the login socket's keepalive values, set and put back
    checks.zig          # health checks: ssh, units, --check
    decision.zig        # the one decision (confirmed, expired, requested, check_failed)
    login.zig           # the confirming login: its per-connection sshd, start time, wording of refusals
    record.zig          # try.jsonl
    units.zig           # pure: the watcher's and the backstop's units
    backstop.zig        # `recover --armed`
  supervisor/
    session.zig         # trace and begin: tx setup, cgroup, clone3, child setup, notification loop, finish
    control.zig         # control socket @hostgraph/<txid>: checkpoint, end, step hooks; peer must be in the session cgroup;
                        #   `inSession`: the one check for that (in it or in any cgroup beneath)
    shellrc.zig         # session shell kind, prompt marker, generated bash rcfile with the step hooks
    filter.zig          # classic BPF filter, built at comptime, + a test interpreter
    syscalls.zig        # table of notified syscalls and their argument layout
    procs.zig           # pid -> parent/name/step map, `chain`, typed-line intervals
    tracee.zig          # process_vm_readv string/argv reads, NOTIF_ID_VALID
  capture/
    capture.zig         # per-syscall handlers: resolve, snapshot, emit event, respond
    resolve.zig         # path resolution from the tracee's view via /proc/<pid>/{root,cwd,fd}
    undo.zig            # content-addressed undo store (hash, copy, fsync, rename)
    objset.zig          # objects created in the session (dev, ino, btime): group-commit rule
    meta.zig            # full metadata (times, xattrs, flags), object identity (dev, ino, btime|gen), file handles
    pathutil.zig        # pure path helpers
  events/               # event types + encoder, JSON writer, JSONL writer with fsync
  view/                 # pure, unit-tested: jsonread (exact bytes back), model (replay,
                        #   steps, net changes), diff (Myers line counts), render (text, JSON),
                        #   tz (TZif and POSIX TZ, local time without libc)
  tx/                   # transaction dir, meta.json, stats, fsmap (dev -> mount point, UUID;
                        #   `onDisk`: what a record describes is synced before the record counts)
  rollback/
    model.zig           # pure: replay a transaction's events into objects and their histories
    plan.zig            # pure: objects -> ordered conditional steps; render
    from.zig            # a rollback after an earlier one: which of its steps are done (from the host),
                        #   where they left every object of the log (from.jsonl)
    live.zig            # live host state of a path (no symlinks followed), identity matching
    hashpool.zig        # files read and hashed ahead by several threads; one thread judges, in order
    exec.zig            # evaluate steps (overlay for dry run), run them with a WAL (batches,
                        #   temps, link of an unchanged other name), verify; end state of a plan
    script.zig          # pure: plan -> rollback.sh (data per step and object)
    endstate.zig        # the session's end_state file: format, append, the one judging of an object
                        #   (L, E; supervisor, binary; script.sh judges by the same rule)
    sessend.zig         # pure: the session's end E, clock steps
    leftovers.zig       # what a session left running: its cgroup's processes, stopped by pidfd
                        #   (membership checked), cgroup.kill; a crashed session's cgroup removed
    unattended.zig      # pure: `--unattended` reasons, first line, account names
    bootsplit.zig       # pure: the boot split's marks, the early part's retry rule, the reboot rule
                        #   (R2': clean boot, at most two reboots), R5's crypttab check
    script.sh           # rollback.sh's logic, embedded verbatim: exec.zig ported to POSIX sh
                        #   (plan data as shell functions; reads and metadata in groups)
  pkg/
    dpkg.zig            # pure: status file parser, Debian version order, package diff
    txpkg.zig           # pure: a transaction's package diff (saved status vs its end), per step
    debs.zig            # session end (and a rollback's end, for a rollback of it): keep the .debs of
                        #   packages whose files were not all saved, with their members
    end.zig             # session end: meta.json `packages` (diff + debs)
    member.zig          # live path <-> .deb member (aliased dirs, diversions, hard links), a tar
                        #   reader over `dpkg-deb --fsys-tarfile`: members hashed, staged as blobs
    rb.zig              # rollback: dpkg locks, dpkg checks, unsaved package files (repair command),
                        #   app-data and process reports
  sysctl/
    sysctl.zig          # /proc/sys keys and paths, value read and compare, snapshots (take, save, parse)
    plan.zig            # pure: what a rollback writes back (written keys, outside changes, D6), verdicts
    rb.zig              # rollback: plan against the live host, write and read back, report, JSON;
                        #   rollback.sh's sysctl data
  net/
    tools.zig           # network tools from PATH, run with LC_ALL=C, several at once
    snapshot.zig        # net/<tag>.txt: take (parts by condition), save, parse
    listener.zig        # nf_tables NEWGEN listener: commits attributed to processes (D11); the generation
    diff.zig            # pure: snapshot -> objects (key, canonical text), changes between two
    attr.zig            # pure: who changed an object (commits, legacy replaces, tool steps); which
                        #   generations the log lacks; commands that only read
    end.zig             # session end: `netstate` events (diff + attribution); a session's start and end
                        #   snapshots, or what stands for the end; is this its network namespace
    plan.zig            # pure: changed objects vs live -> verdicts, nft/iptables/ipset/ip actions
    rb.zig              # rollback: plan against a live snapshot, run (WAL), verify, report, JSON
    nfdel.zig           # delete an nf_tables table or chain over netlink (no nft needed)
  units/
    systemd.zig         # pure: unit snapshots (list-units + links), unit plan (stop, enablement,
                        #   start; D6 attribution), unit of a path; take/save the snapshot
    rb.zig              # rollback: unit actions around the file steps, restarts, report, JSON;
                        #   rollback.sh's unit data
bpf/                    # C BPF programs (later)
test/
  remote.sh             # build here, run the e2e suite on one or more targets (matrix)
  helpers/testhelper.zig  # `hg-testhelper`: raw-syscall programs for scenarios
  helpers/riskbench.zig   # `hg-testhelper risk-bench`: risk-zone pre-copy cost (bench only)
  e2e/run.sh            # runner: probe, fingerprint, scenarios, leak check
  e2e/lib.sh            # scenario helpers (setup, hg, pycheck, ...)
  e2e/hgcheck.py        # event/undo assertions used by scenarios
  e2e/hgpty.py          # drive interactive sessions through a pty (begin-* scenarios)
  e2e/rbrandom.py       # random sessions on few names, by seed: the tree before and after the rollback,
                        #   by hand, unattended, rollback.sh, --to 1 first, killed runs (rb-random)
  e2e/goal-2a.py        # the phase 2a Goal end to end with the default state dir (transcript)
  e2e/procleft.py       # processes a scenario left running (+ .ignore): fails it by name
  e2e/laterboot.py      # run a command in a boot that began at uptime N (time namespace, another boot id,
                        #   a journal that names the boot before it)
  e2e/fulldisk.sh       # helpers of the rb-full-disk* scenarios (small loop filesystems)
  e2e/fingerprint.sh    # host state fingerprint for leak detection (+ .ignore)
  e2e/bootheal.sh       # a host firewall test's safety net at the next boot (/etc/ufw back, before ufw)
  e2e/fusefs.py         # a small FUSE filesystem run as a normal user, no libfuse (look-fuse)
  e2e/tryunread.sh      # helpers of the try-unread-* scenarios (files that are there and cannot be read)
  e2e/tryshell.sh       # helpers of the `confirm` scenarios with an old shell (try-confirm-idle, -late)
  e2e/hostunits.sh      # the host's ssh.service and ssh.socket compared around each scenario (run.sh);
                        #   host-ssh-allowed: scenarios that must touch them, with the reason
  e2e/pkg/              # sources of hostgraph-testpkg and hostgraph-testpkgd (a daemon), built with dpkg-deb
  e2e/scenarios/*.sh    # one scenario per file
  e2e/cases/*.sh        # case lists shared by scenarios (rb-ops, rb-dirrename, rb-hardlink -> rb-script;
                        #   rb-incomplete -> rb-incomplete-sh)
  e2e/appobject.sh      # helpers of rb-app-object and rb-app-property
  crash/rollback-crash.sh  # rollback crash test (sysrq b) on the matrix, run from the driver's clone
                        #   (phase 3 step 7: a `try` crashed while armed, at a decision, in its rollback; boot parts);
                        #   logs in test/crash/logs/<run>/ (one per run, logs/latest)
  crash/node.sh         # its steps on the machine (reference, arm, check, cleanup)
  crash/reset-session.sh # a real reset (sysrq b) right after a package install in a session, then its
                        #   rollback by hand, or a `try`'s by the boot units; manual, from the driver
  crash/reboot-units.sh # units across a real reboot (sysrq b, boot unit; `hand`: a rollback by hand
                        #   after it), manual, on the machine
  goal/moved-database.sh  # a PostgreSQL moved to another disk in a session keeps its rows when the
                        #   session is rolled back; on a test machine, as root
  boot/split.sh         # the boot split across real reboots (test sshd socket, firewall unit), manual
  boot/disk.sh          # an armed `try` at a boot with a read-only disk, or with `/` full, manual
  boot/bootheal.sh      # test/e2e/bootheal.sh at a real boot (ufw, allow 22/tcp kept), manual
  crash/workload.py     # the crash test's tree and session workload
  bench/apt-install.sh  # overhead benchmark (changes the host; test machines only)
  bench/capture-fsync.sh  # fsync cost per capture by kind + concurrent-sync microbenchmark
  bench/loopfs.sh       # loop-mounted XFS/btrfs for the benchmarks' state dir (BENCH_DIR)
  bench/net-snapshot.sh # network snapshot cost: host, empty netns, a large docker-like ruleset
  bench/deb-extract.sh  # a .deb member taken out alone vs what `dpkg -i` leaves (changes the host;
                        #   test machines only; deb-extract.py: a path's state as JSON)
  bench/dpkg-trace.sh   # what a same-version `dpkg -i` writes besides package files and dpkg's database
                        #   (traced; changes the host; test machines only; dpkg-trace.py classifies)
  bench/full-upgrade.sh # a real apt full-upgrade in a chroot copy of the machine: time per binary, how
                        #   soon created objects are identified (KEEP=1: the session stays for more)
  bench/rollback-large.sh # the rollback of such a session (its supervisor killed), cold, from a loop
                        #   image, a snapshot per run: pass, first change, whole time, memory
                        #   (MEM=512M CPUS=1 SH=1)
  bench/risk-zone.sh    # risk-zone pre-copy cost: manifest, blobs, tar, rescan (step 14)
  goal/lockout.sh       # the 2b lockout Goal over SSH from the driver (cuts SSH: agreed time only;
                        #   REHEARSAL=1 cuts nothing)
  goal/try-lockout.sh   # the 3a Goal over SSH from the driver, one run per call (expire, confirm, reboot,
                        #   silent; cuts SSH: agreed time, GO="ALIAS RUN"; REHEARSAL=1 cuts nothing)
  goal/healnet.sh       # its safety net on the machine: persistent timers, a power cycle keeps them
  goal/noipv6.sh        # the no-IPv6 boot (Q3): `show` prints the diff of grub.cfg, `run` needs its go
  goal/apache2.sh       # the 2b Goal on a test machine, as root: apt-get install apache2 in a
                        #   session, its rollback, fingerprint/process/port checks, duration
  goal/pgwatch.py       # when PostgreSQL's last process was gone, against a rollback's first file step
  goal/moved-installed.sh # a PostgreSQL installed in a session and moved on the same filesystem keeps its
                        #   data when the session is rolled back; on a test machine, as root
  goal/databases.sh     # a real database server (postgresql, mariadb-server) installed in a session keeps
                        #   its data when the session is rolled back; on a test machine, as root
  bench/sync-reasons.py   # why a transaction's events were synced (used by apt-install.sh)
  matrix/targets        # the full matrix: alias or alias@kernel per line
  matrix/boot-kernel.sh # one-shot boot into a kernel (grub-reboot), verified
  machines/provision.sh # bring a freshly created test machine to a known state
scripts/
  release.sh            # release artifacts for a tag: tarball + SHA256SUMS in zig-out/release/
docs/
  HANDOFF.md            # current project state, rewritten at the end of every task
  events.md             # event log format (part of the rollback contract)
  path-classes.md       # path classes: what show hides, what rollback restores
  rollback.md           # rollback: model, plan and steps, conflicts, WAL, recovery,
                        #   --to and chains, rollback.sh, failpoints, limits
  phases/               # one task file per phase
  releases/             # release notes collected during a phase (vX.Y.Z.md)
  later.md              # decided for after v0.2.0, with the measurements
  notes.md              # durable findings: machines, kernel quirks, measurements, gaps
```

## Known pitfalls (read before touching the supervisor)

- **Deadlock at filter install.** After the child installs the filter, it must
  not make any filtered syscall until the listener fd has been handed to the
  parent (SCM_RIGHTS over a socketpair; `sendmsg` must not be filtered).
- **Architecture checks.** The filter must check `AUDIT_ARCH_X86_64` and reject
  x32 syscalls (`nr & __X32_SYSCALL_BIT`). Otherwise i386 or x32 entry points
  bypass it.
- **io_uring bypasses seccomp.** Deny `io_uring_setup` with EPERM in sessions.
- **Path arguments live in the tracee's memory.** Read them with
  `process_vm_readv`, then call `SECCOMP_IOCTL_NOTIF_ID_VALID` to make sure the
  request is still alive (pid reuse). Resolve relative paths against the dirfd
  (`/proc/<pid>/fd/<n>`) or cwd (`/proc/<pid>/cwd`), from the tracee's view.
- **fd-based writes** (`write`, `ftruncate`, `mmap MAP_SHARED`, `copy_file_range`,
  `fallocate`) are covered by capturing at open time with write flags.
- **Inherited fds.** fds opened before the session (e.g. a redirect in the
  parent shell) are not seen at open time. Record writable inherited fds at
  session start as `uncaptured`.
- **Renames over existing files** (`sed -i`, dpkg, editors): save the
  destination before `rename*` continues.
- **`O_TMPFILE` + `linkat`**: capture at `linkat`.
- **Hardlinks:** the undo copy must be a real copy, never a hardlink.
- **Large files:** above `--max-copy-size` (default 256 MiB) emit `uncaptured`.
- **Signals.** The session's command starts with the signal dispositions and
  the signal mask hostgraph was started with, as it would without hostgraph
  (nohup's SIGHUP, a background job's SIGINT and SIGQUIT, a service's
  SIGPIPE); what the supervisor needs for itself, it sets for itself only.
  So it ignores SIGINT, SIGQUIT, SIGTSTP, SIGTTIN, SIGTTOU and SIGPIPE only
  *after* `clone3`; SIGCHLD and SIGHUP it blocks before, reads them via
  signalfd, and the child puts the old mask back. A SIGHUP is the session's
  (sudo-rs keeps its own terminal open and sends it to the supervisor alone):
  it is passed on to the root while that runs. Ignored at the start (nohup),
  it stays ignored and is not blocked. Never set it to SIG_IGN, not for a
  moment: that discards a pending one, and no clock starts. The one
  exception: `main` sets SIGCHLD to its default, for the command too
  (ignored, no child could be waited for).
- **NO_NEW_PRIVS.** Root sessions (CAP_SYS_ADMIN) install the filter without
  NNP, so setuid binaries and LSM exec transitions behave as outside the
  session; `meta.json` records the choice. Non-root sessions (phase 5) must
  set NNP, the kernel requires it for them.
- **Leftover processes.** When the root exits with the cgroup still populated
  (`sleep 1000 &`), keep supervising, print the leftover pids, exit when the
  cgroup empties. The supervisor is a child subreaper and reaps everything.
- **`/proc/self` in a tracee's path** means the tracee: rewrite it to
  `/proc/<tgid>` before resolving.
- **`open_by_handle_at`** rejects an `O_PATH` mount fd (EBADF); reopen the
  tracee's mount fd read-only before resolving the handle.
- **dpkg** creates directories as `<dir>.dpkg-new` and renames them; never
  expect a `mkdir` of the final path.
- **Benchmarks and durability tests on tmpfs are meaningless** (fsync is
  free). `/tmp` is tmpfs on the sandbox and on Debian 13; keep state dirs on
  the root fs (e2e uses `/var/tmp/hg-e2e`, and refuses tmpfs).
- **dash slows down every program it starts as its variable count grows**
  (it walks all variables to build each child's environment; lookups scan
  a 39-bucket table): ~3 ms per `$(stat)` with none, ~14 ms with 100 000.
  Generated shell (`rollback.sh`) keeps bulk data in functions, not
  variables, and reads many paths with one program (`docs/notes.md` →
  Rollback timing).
- **`chown` clears setuid/setgid and `security.capability`.** Restoring
  metadata: content, `chown`, `chmod`, xattrs, times, flags last; a
  target with `i`/`a` set has them cleared first and set again at the end.
- **`dev_t` is not stable across reboots** (and on btrfs every subvolume
  has its own). Never compare a recorded `dev` with a live one directly:
  map it through `meta.json` `filesystems` (UUID, subvolume id, mount
  point), as `src/tx/fsmap.zig` does; a resumed rollback after a reboot
  depends on it.
- **Atomic replace vs in place.** Rollback puts an original back through
  a temp name in the same directory and `rename`, so a crash never leaves
  half a file at the path and the path never goes missing (a missing
  `libc.so.6` for a moment breaks every new process). In place (truncate
  and write) only when the inode has other names that must get the
  content too, or the file is a mount point (`EBUSY` on rename). A rename
  over a hard-linked file breaks the link: put back anew, it is a copy,
  unless the file itself is still there (at a name the plan knows, or by
  its handle, `before.handle`, whatever its names are), or an earlier step
  put back the same file under another name (then `link`).
- **`systemctl enable/disable/mask/start` act through PID 1**: their
  links are not seen by seccomp (deb-systemd-helper's are). Units roll
  back from snapshots (`systemd-*.txt`), not from events. systemd 255
  fails `disable` once the unit file is gone: disable before removing
  files. `list-unit-files` costs 0.3-0.6 s (PID 1 scans everything): read
  the links instead.
- **dpkg's locks are fcntl (POSIX) locks** on `/var/lib/dpkg/lock-frontend`
  and `lock`; `flock(1)` does not see them. Shell code checks
  `/proc/locks` (major:minor:inode; on btrfs the device differs from
  `stat`'s). `DPKG_FRONTEND_LOCKED=1` lets a dpkg run under a frontend
  lock someone else holds.
- **A deleted file in `/proc/<pid>/maps` or `fd/` carries its last name**
  (after a rollback often dpkg's `.dpkg-new`): match by device and inode,
  never by path.
- **Session paths are untrusted bytes** in anything that parses tool
  output (`rollback.sh`): never match a multi-file tool's lines to paths
  by name, keep paths with a newline out of such calls, and use the
  output only if the tool succeeded, gave one well-formed line per path;
  else read path by path.

## Testing

Three levels. No Docker: containers share the kernel, add their own seccomp
profile, have no real systemd, and share sysctl and modules with the host, so
they would test Docker rather than Hostgraph.

1. **Unit tests** (`zig build test`): no root, run anywhere.
2. **E2E on the sandbox VM** (main dev loop). Root, run directly on the host, no
   containers. Environment facts are in `docs/notes.md`. Code and git live on
   the driver server (`driver`, Linux): development happens in the clone
   `/home/dev/hostgraph`. The repository and v0.1.0-alpha.1 are
   published on GitHub (github.com/hostgraph/hostgraph); the maintainer
   pushes from another clone. This clone has no remote; do not add one
   or push from it. Builds, `test/remote.sh`, the crash test and
   `provision.sh` run from it (the scripts stay compatible with macOS's
   bash 3.2).
   `test/remote.sh <alias> [scenario...]` builds for
   x86_64-linux-none, rsyncs `zig-out/bin` and `test/` to `/root/hostgraph/` on
   the machine, runs the runner there as root and propagates its exit code.
   Test machines are disposable (cattle): when one is dirty or broken it is
   deleted, recreated from the provider's image and brought to a known state
   with `test/machines/provision.sh <alias> <role>`. A recreated machine gets
   a new IP and a new host key. Never keep the only copy of anything there.
   Rules:
   - Each scenario uses only its own paths: `/var/tmp/hg-e2e/<scenario>/`
     for the state dir and scratch files (disk-backed on every machine; the
     runner and `setup` fail on tmpfs unless a scenario passes
     `--allow-tmpfs`), `/etc/hostgraph-test/<scenario>/` when a file must
     live under `/etc`. Package scenarios use a dedicated test package
     (`hostgraph-testpkg`; `hostgraph-testpkgd` for a daemon writing in
     its state directory) that the scenario installs and purges itself.
   - **Leak detection:** the runner takes a fingerprint before the suite
     (hashes of `/etc`, `dpkg-query -W`, enabled units, `sysctl -a` minus
     volatile keys) and compares after. Any difference fails the run, even if
     every scenario passed.
   - **A unit that failed during a scenario** and is still failed after it
     fails that scenario by name; one that makes a failed unit on purpose
     resets it itself.
   - **The host's sshd is never the subject**, and the runner checks it:
     the host's `ssh.service` and `ssh.socket` (InvocationID, last state
     change) are compared around every scenario; a difference fails that
     scenario by name, unless `test/e2e/host-ssh-allowed` lists it with
     its reason. Use a test sshd (`trynet.sh`, `--test-ssh-units`).
   - From the code freeze of 3b on, an existing e2e scenario changes only when
     behaviour it checks was changed on purpose, or when the scenario itself is
     shown to be wrong (a race, a wrong assumption about the system).
     `docs/notes.md` and the report name the scenario, the old and the new
     expectation, and why. A red scenario counts as a fault of the code until shown otherwise.
     New scenarios can always be added.
   - Scenarios that need a newer kernel feature exit 77 (SKIP) when the
     syscall is missing; the runner reports them separately.
   - Before risky work (from phase 2: breaking sshd, the network, the boot
     config) tell the maintainer first: the provider has no snapshots, so a
     broken machine is deleted, recreated and provisioned again.
     The sandbox has no `/dev/kvm`, so nested VMs are not an option there.
   - **Hidden test options** (test only, named `--test-*`, not in the
     usage text; only in a binary built with `-Dtest-hooks`, which
     `test/remote.sh` and the crash and boot tests use: any other build,
     releases included, refuses them with exit 2, `src/testhooks.zig`):
     `rollback --test-crash-at POINT[:N] [--test-crash-mode
     kill|sysrq]` (failpoints, `docs/rollback.md`
     -> Failpoints; also the boot split's `early-slow:MS`,
     `early-hang:N`, `boot-passphrase`, `boot-ext-eio`, `boot-ext-enospc`;
     `--test-crash-at` may repeat);
     `recover --test-crash-at early-steps:N` (the boot split's early
     part runs out of time at plan step N), `early-judged:N` (at the Nth
     object it looks at, before any step) and `no-reboot` (everything
     as for a reboot, its marks included, but no request);
     `try --test-no-watcher`, `try --test-confirm-ms MS` (a deadline
     under 30 s), `try --test-max-ms MS` (a `max` clock under 1 m), `try --test-watcher-slow` (the watcher's record after
     `try` gave up: an abort with keepalive set), `try
     --test-refuse-getfd` (the login socket's `pidfd_getfd` fails), `try --test-crash-at watcher-after-decision|after-marker`
     (`--test-crash-mode sysrq`: the machine crashes),
     `try --test-rollback-crash-at POINT[:N] [--test-rollback-crash-wait FILE]`
     (the watcher's rollback crashes, sysrq; the crash test),
     `confirm --test-crash-at after-decision [--test-crash-mode sysrq]`,
     `rollback --test-crash-at after-decision` (a person's `requested`
     before its marker) and `boot-crash:...` (a boot part crashes once),
     `trace`/`try
     --test-hang-end before-snapshots|before-finals|after-finals` (session end hangs);
     `hostgraph _crypttab FILE CMDLINE | --cases` (R5's crypttab check),
     `hostgraph _risk-zone` (the risk zone's pre-copy and rescan);
     `rollback
     --test-ssh-units SOCKET,SERVICE --test-sshd-config PATH` (a test
     sshd stands for the host's in the access rules, D17: its config is
     an access object followed by the ssh reload, its units the ssh
     units; the host's `ssh.*` units are then not acted on as such).
     Recorded in the rollback's `meta.json` `test`, adopted on resume.
     `try --test-ssh-units ,SERVICE --test-sshd-config PATH`: the same
     test sshd for the `ssh` health check (`$TN_TRY` in trynet.sh).
   - **Reboot tests** (manual, crash or reboot the machine; one-shot,
     recoverable by a power cycle): `test/crash/reboot-units.sh`,
     `test/boot/disk.sh` (a disk that is read-only, or `/` full, at boot),
     `test/boot/split.sh` (the boot split: a test sshd's socket moved,
     a session's firewall unit, a mask, a netplan file; the ssh reload
     under socket activation; the early part cut short or killed; a
     writer at boot or at shutdown: two reboots, one that survives the
     restore: a person needed; a test unit guards against a reboot
     loop), `test/boot/bootheal.sh` (the firewall safety net
     at a real boot: ufw enabled with `allow 22/tcp`, healed before
     `ufw.service`).
3. **Kernel matrix** (before releases): the same e2e suite on separate VMs,
   `test/remote.sh all` (targets in `test/matrix/targets`; `alias@kernel`
   boots that kernel first, machines end on their default kernel; machines
   run in parallel; a summary table at the end). `provision.sh` disables unattended-upgrades and the apt timers on all of
   them; updates are applied manually, or the machine is recreated.

   | Alias | Userspace | Kernels |
   |---|---|---|
   | `hg-sandbox` | Ubuntu 26.04 | 7.0 (main dev loop) |
   | `hg-u24` | Ubuntu 24.04 | 6.8 (default boot), 5.15 mainline (the floor, one-shot via `grub-reboot`) |
   | `hg-deb13` | Debian 13 | 6.12 (Debian cloud flavour) |

   Not covered: Ubuntu 22.04 userspace (dpkg, apt, systemd 249) and Debian 12
   (kernel 6.1).

## Commands

```
zig build                        # build zig-out/bin/{hostgraph,hg-testhelper} (x86_64-linux-none)
zig build -Drelease              # ReleaseSafe build (remote.sh adds -Dtest-hooks; release.sh does not)
zig build -Dversion=X            # version for --version and meta.json (default 0.1.0-alpha.1-dev)
zig build -Dtest-hooks           # with test hooks (failpoints, --test-*): what test/remote.sh builds
scripts/release.sh vX.Y.Z[-PRE]  # tagged HEAD, clean tree: zig-out/release/hostgraph-vX-x86_64-linux.tar.gz + SHA256SUMS
zig build test                   # unit tests, no root needed, run on the driver
test/remote.sh hg-sandbox        # all e2e scenarios + leak check on a test machine
test/remote.sh hg-u24 goal dpkg  # selected scenarios
test/remote.sh all               # the whole kernel matrix (test/matrix/targets), summary table
test/remote.sh hg-u24@5.15,hg-deb13 goal   # chosen targets; @kernel boots it first
test/matrix/boot-kernel.sh hg-u24 5.15|default [--arm-only]   # switch a machine's kernel, verified
[CRASH_TO=1] [CRASH_FAILPOINTS="..."] [CRASH_STEP7="..."] [CRASH_MAXCOPY=N] test/crash/rollback-crash.sh all [RANDOM [NOBIN [FAILPOINTS]]]   # rollback crash test: sysrq b, boot recovery (crashes the machines); CRASH_TO=1: rollback --to 1, then full; CRASH_STEP7: phase 3 step 7's try and boot-part modes (default all; "" none)
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # on a test machine: the 2a Goal, real output (uses /var/lib/hostgraph, /etc/hostgraph-test/demo)
bash /root/hostgraph/test/goal/apache2.sh   # on a test machine: the 2b Goal (apache2 install + rollback; default state dir)
bash /root/hostgraph/test/goal/databases.sh postgresql|mariadb-server   # on a test machine: a database installed in a session survives its rollback
test/machines/provision.sh ALIAS ROLE        # bring a recreated machine to a known state
sudo test/e2e/run.sh [name...]   # the same, when already on a test machine
test/bench/apt-install.sh [PKG] [RUNS]  # overhead benchmark, on a test machine only
test/bench/capture-fsync.sh [N] [RUNS]  # fsync cost per capture, on a test machine only
BENCH_DIR=$(test/bench/loopfs.sh up xfs) test/bench/apt-install.sh   # state dir on XFS (or btrfs); loopfs.sh down xfs after
hostgraph probe [--json]         # what the running kernel offers
hostgraph --version              # hostgraph X (x86_64-linux, zig 0.17.1); also `hostgraph version`
hostgraph trace [--state-dir DIR] [--max-copy-size N] [--fsync group|all] [--fsync-interval MS] [--landlock] [--risk-zone DIR|none]... -- CMD...
hostgraph begin [same options]   # supervised $SHELL with prompt marker [hgr <short id>]; `exit` ends it
hostgraph checkpoint LABEL       # inside a session: numbered, synced checkpoint event
hostgraph end                    # inside a shell session: end it (from any process in it)
hostgraph try --confirm DUR [trace options] [--idle DUR] [--max-duration DUR] [--no-keepalive] [--check CMD]... [--checks ssh,units|none] [--check-failures N] [-- CMD...]   # rolled back unless confirmed (docs/try.md)
hostgraph confirm [TX] [--wait|--end] [--from-any]   # from a new SSH login: keep what a `try` changed; exit 2: refused
hostgraph list [--json]          # transactions, newest first (--state-dir DIR, default /var/lib/hostgraph)
hostgraph show TX [--files] [--tree] [--all] [--json]   # a summary; --files: every path; TX: full txid, short id, a unique prefix, or `last` (the newest session)
hostgraph blame PATH             # who changed PATH: `show`'s net change per step over all transactions; exit 1: not all could be read
hostgraph rollback TX [--to N|LABEL] [--dry-run] [-v] [--skip-conflicts|--force] [--no-units] [--json]   # exit 3: conflicts, nothing changed (leftover processes stopped only if the conflict showed after their stop); 4: with exceptions
hostgraph rollback TX --script   # (re)write TX's rollback.sh and rollback-to-N.sh, e.g. for a crashed session
hostgraph rollback TX --unattended expired|check-failed|boot [--dry-run] [--json]   # what the watcher and boot unit run (D17): access objects forced, not for people; exit 5: deferred (another rollback running), retried
sh /var/lib/hostgraph/tx/TX/rollback.sh [--to N|LABEL] [--dry-run] [--skip-conflicts|--force] [--no-units]   # without the binary
hostgraph recover [--boot|--late] [--install-unit]   # resume interrupted rollbacks (at boot: hostgraph-recover.service
                                              #   --boot, the early part; hostgraph-recover-late.service --late, the rest);
                                              #   --install-unit: the boot units and the copy of this binary, even over a newer one,
                                              #   and try's backstop units (never enabled)
```

## Handoff

`docs/HANDOFF.md` is the first thing to read when starting work and the last
thing to write when finishing a task. It describes **the project as it is now**,
so the next session (human or agent) can continue without any other context.

At the end of every task, **rewrite the whole file** from scratch:

- Do not append, do not keep history, do not write "in this session I...".
- No commit hashes, branch names, or dates as a timeline. History is git's job.
- Every statement is about the current state: what exists, what works, what
  does not, what is next.
- Keep it under ~150 lines. Durable findings (kernel quirks, measurements) go to
  `docs/notes.md`; decisions that change architecture or invariants go to
  `CLAUDE.md`. HANDOFF links to them instead of copying.
- If the task stopped halfway, say exactly what is half-done and in what state
  the files are, so nobody mistakes it for working code.

Required sections, in this order:

```
# Handoff
## Phase            current phase and one-line status
## Works            what is implemented and verified, and how it was verified
## Does not work    known bugs, gaps, unsupported cases
## Half-done        unfinished work and its exact state (or "nothing")
## Next             ordered list of next steps
## Questions        decisions waiting for the maintainer
## Run              how to build, test, and try it right now
```

## Working agreements

- Code, comments, commit messages, and docs in English.
- Commits use the identity from the git config; never set an author or an address by
  hand, also not the address of the Claude account.
- A commit message is one line: no body, no trailers, no Co-Authored-By. What was
  run, what was found and why goes into the docs or the report.
- Before a non-trivial change, state the plan briefly. For anything touching
  invariants, ask first.
- Every new captured syscall gets an e2e scenario.
- When the kernel surprises you, write it down in `docs/notes.md` with the
  kernel version and a minimal reproducer.
- A special case names the invariant it protects, or it does not exist.
- Every finding of a `/code-review` is fixed or answered; the report names each
  one and what was done with it.
