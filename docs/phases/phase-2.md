# Phase 2: rollback

Read `CLAUDE.md` and `docs/HANDOFF.md` first. Phases 0 and 1 record every
change a session makes and save originals before they are overwritten.
Phase 2 is what that record is for: put the host back. It is the core
promise of the project, so correctness and the user's ability to trust the
result come before speed and features. A rollback that is unsure must stop
and say why. It must not guess.

The phase has two parts, each with its own "Done when":

- **2a, file rollback**: `hostgraph rollback`, conditional reverse replay,
  conflicts, a rollback WAL that survives power loss, `rollback.sh`, full
  metadata.
- **2b, beyond files**: path classes drive capture, packages, systemd units,
  sysctl, network kernel state (firewall, routes), risk-zone pre-copy of
  `/etc`.

2b starts only after 2a is done and reviewed.

Out of scope: `try --confirm` and its timer, health checks, `blame`, dry
run, agents, host-wide recording, kernels and boot configuration. Kernel
modules loaded during the session, mounts and tc qdiscs stay known gaps
(`docs/notes.md`). If one of these looks necessary, write it down in
`docs/notes.md` and ask.

**Status: approved**, with the decisions D1–D11 as recorded at the end.
Anything that changes them, or touches an invariant, needs the
maintainer's OK first.

**Review stops.** Stop and report after step 1 (the new event data and
its measured capture cost), and after step 3 (real output of a rollback
of the Goal session, of a conflict, and of `--dry-run`). Continue after
the maintainer's OK.

## Goal

### 2a

On a test machine, as root. The output below is real (hg-sandbox after
step 4b; the session's end and the two rollbacks on hg-deb13 after step
7). Times are local, as in `list`.

```
# hostgraph begin
hostgraph: session 20261210T091502.114Z-a1b2c3 started (short id a1b2c3).
hostgraph: 'exit' or 'hostgraph end' finishes it.
[hgr a1b2c3] # cd /etc/hostgraph-test/demo
[hgr a1b2c3] # sed -i s/80/8080/ site.conf
[hgr a1b2c3] # hostgraph checkpoint "port changed"
hostgraph: checkpoint 1 "port changed" (seq 9)
[hgr a1b2c3] # mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
[hgr a1b2c3] # setfacl -m u:nobody:r key.pem; chattr +i site.conf; rm legacy.conf
[hgr a1b2c3] # exit
hostgraph: session a1b2c3 ended: 4 steps with changes, 4 originals saved.
hostgraph: see 'hostgraph show a1b2c3 --tree'.
# hostgraph rollback a1b2c3 --to "port changed"
rolling back a1b2c3 (shell, root, started 2026-12-10 10:15:02 CET) to checkpoint 1 "port changed": 8 actions
rolled back a1b2c3 to checkpoint 1: 7 steps done, 1 already done, 0 skipped, 0 failed; 7 paths verified
rollback transaction 20261210T102044.310Z-d4e5f6 (hostgraph show d4e5f6)
# hostgraph rollback a1b2c3
rolling back a1b2c3 (shell, root, started 2026-12-10 10:15:02 CET): 2 actions
rolled back a1b2c3: 2 steps done, 0 already done, 0 skipped, 0 failed; 2 paths verified
rollback transaction 20261210T102101.022Z-7a8b9c (hostgraph show 7a8b9c)
```

The first rollback undoes steps 4 and 5 (the checkpoint's state of
`site.conf` is the one after `sed`, saved again at its first touch after
the checkpoint); the second plans only steps 1 and 2 and reads what the
first one left from its `final` events. Four originals: `site.conf`
twice, once per capture interval. (Five in 2a: `/root/.bash_history` was
copied too; since step 9 it is record-only.) (The step already done: `restore
site.conf`, whose only change after the checkpoint was `chattr +i`; once
`clear +i` has run there is nothing left to restore. A dry run cannot see
that and counts it as to do.)

After that, `/etc/hostgraph-test/demo` matches its state before the session:
content, type, mode, owner, symlink targets, all xattrs including ACLs,
inode flags, the mtimes of everything the session changed, and the times
of the directories whose entries it changed (`demo/` itself, step 4b). A
second `rollback` changes nothing and
says so (`nothing to do: every step is already done`, exit 0, no new
transaction).

By default only the header, the steps that conflict, were forced,
skipped or failed, and the summary are printed; `-v` and `--dry-run`
print every step:

```
# hostgraph rollback a1b2c3 --dry-run
rollback plan for a1b2c3 (shell, root, started 2026-12-10 10:15:02 CET): 8 actions
step 5  setfacl -m u:nobody:r key.pem; chattr +i site.conf; rm legacy.conf
  recreate  /etc/hostgraph-test/demo/legacy.conf  (removed in the session)
step 4  mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
  remove    /etc/hostgraph-test/demo/conf.d/a.conf  (new in the session)
  remove    /etc/hostgraph-test/demo/conf.d  (new in the session)
  move back /etc/hostgraph-test/demo/conf.d.old -> /etc/hostgraph-test/demo/conf.d
step 2  sed -i s/80/8080/ site.conf
  clear +i  /etc/hostgraph-test/demo/site.conf  (so it can be changed)
  replace   /etc/hostgraph-test/demo/site.conf  (original back, the session's file goes)
then content and metadata:
  restore   /etc/hostgraph-test/demo/key.pem  (changed in step 5)
  times     /etc/hostgraph-test/demo  (changed in step 2)
left as they are:
  /root/.bash_history  (shell-history, never restored)
dry run: 8 to do, 0 already done, 0 conflicts; nothing changed
```

Conflicts stop the rollback before it changes anything:

```
# echo '# local' >> /etc/hostgraph-test/demo/conf.d/a.conf     # outside any session
# hostgraph rollback a1b2c3
rolling back a1b2c3 (shell, root, started 2026-12-10 10:15:02 CET): 8 actions
  remove    /etc/hostgraph-test/demo/conf.d/a.conf  (new in the session)  [CONFLICT: content changed after the session (ctime 2026-12-10 10:21:07 CET)]
  remove    /etc/hostgraph-test/demo/conf.d  (new in the session)  [CONFLICT, cannot be forced: depends on the conflict at /etc/hostgraph-test/demo/conf.d/a.conf]
  move back /etc/hostgraph-test/demo/conf.d.old -> /etc/hostgraph-test/demo/conf.d  [CONFLICT, cannot be forced: depends on the conflict at /etc/hostgraph-test/demo/conf.d]
stopped before changing anything: 3 conflicts, 1 can be forced.
  --skip-conflicts runs every step that does not depend on a conflict; --force also overwrites the one that can be forced
# echo $?
3
```

`sh /var/lib/hostgraph/tx/<txid>/rollback.sh` (step 5) gives the
same result as `hostgraph rollback`, with the `hostgraph` binary deleted.

### 2b

```
# hostgraph trace -- apt-get install -y apache2
# hostgraph rollback b7c8d9
hostgraph: rolling back b7c8d9: 10 packages (removed), 2 units, 845 paths.
  stop apache2.service, apache-htcacheclean.service (started by the session)
hostgraph: done: dpkg state equals the snapshot; 845 paths verified. Rollback transaction e1f2a3.
```

Afterwards `test/e2e/fingerprint.sh` (`/etc`, packages, enabled units,
sysctl) is identical to its output before the install. No apache2 process
is running and nothing listens on port 80. The same holds for an upgrade
(`hostgraph-testpkg` 1.0 → 2.0, rolled back to 1.0), and for
`systemctl enable` and `sysctl -w` done inside a session.

The lockout case, over SSH:

```
# hostgraph begin
[hgr c4d5e6] # ufw default deny incoming && ufw --force enable    # no rule for SSH
[hgr c4d5e6] # exit
# hostgraph show c4d5e6 --tree
step 1  ufw default deny incoming && ufw --force enable
  ├─ firewall: ip filter: 14 chains added (ufw-*), INPUT policy accept → drop
  ├─ firewall: ip6 filter: 14 chains added (ufw6-*), INPUT policy accept → drop
  └─ /etc/ufw/ufw.conf  ~1 line
# hostgraph rollback c4d5e6
hostgraph: rolling back c4d5e6: firewall (2 tables, 30 chains), 3 paths.
hostgraph: done: firewall equals the snapshot for the restored chains; 3 paths verified.
```

New SSH connections work again. A rule that docker or fail2ban added
outside the session, during or after it, is still there.

## Part 2a: file rollback

### 1. Events carry what rollback needs

These are additions within `v: 1`. `docs/events.md` and `CLAUDE.md` change
together. This step comes first because every later step reads these
fields, and transactions recorded before it cannot be rolled back
(`rollback` refuses them with a clear message).

- **Identity on every event** that names an existing object, as seen before
  the syscall: `id` for `path`, `to_id` for a rename destination. Its fields
  are `{"dev":"253:1","ino":5521,"btime":"1733673612.123456789"}`, or
  `"gen"` where the filesystem has no birth time. Events with `prior` carry
  it too, and so do `unlink`/`rmdir` (plus `kind`, the kind of the removed
  object).
- **Filesystem map** in `meta.json`. `filesystems` maps each `dev` seen to
  its UUID (when `/dev/disk/by-uuid` has one), mount point and fs type.
  `meta.json` also gets `boot_id`. A `dev_t` can change across reboots
  (device mapper, NVMe enumeration), so rollback maps a recorded `dev` to
  the current one through the UUID, or the mount point if there is no
  UUID. It never compares raw `dev_t` across boots.
- **Identity of created objects.** `create`, `mkdir`, `symlink` and `mknod`
  are logged before the object exists. When the supervisor learns the
  object's identity (it already does this today for `objset.zig`), it
  appends an `identity` event: `of` (seq of the create) and `id`. Objects
  still pending at session end are resolved then. Group-committed: losing
  one can only make rollback unable to prove an object is the session's,
  which leaves it in place and reports it.
- **Full metadata in `before`** (and `to_before`):
  - `atime`, `mtime`, `ctime` as `"sec.nsec"`. ctime is for comparison
    only; it cannot be restored.
  - `xattrs`: every xattr, `{name: base64}`. This includes
    `system.posix_acl_access`/`_default`, `security.capability` and
    `trusted.*`. A value that cannot be read is listed in
    `xattrs_unreadable` with its errno.
  - `flags`: `FS_IOC_GETFLAGS` (works on 5.15), or null where the fs does
    not support it. `fsx`: `FS_IOC_FSGETXATTR` xflags and project id.
  - Shared code in `src/capture/meta.zig` reads all of this for capture
    and applies it for rollback.
- **Newly captured syscalls** (D9), each with an e2e scenario:
  - `utime`, `utimes`, `futimesat`, `utimensat` become op `utimes`, with
    `new_atime`/`new_mtime` (`"now"`, `"omit"` or a time).
  - `ioctl` with `FS_IOC_SETFLAGS` or `FS_IOC_FSSETXATTR` (`chattr`)
    becomes op `setattr` with `flags_before`/`flags_new`. The filter
    compares the request number, a non-pointer argument, so other ioctls
    never reach the supervisor. `file_setattr` (6.17) records
    `flags_before` too, which it does not today.
  - `setxattr` records the new value's `xattr_new_sha256` and size.
  - **Record-only ioctls** (D9, extended at review stop 1): btrfs
    subvolume/snapshot create and destroy, the subvolume read-only flag,
    default subvolume, received-subvol; filesystem label; fs-verity;
    fscrypt policy; `FS_IOC_SETVERSION`; ext4 swap-boot, move-extent,
    set-UUID, resize (`record_only_ioctls` in `src/supervisor/syscalls.zig`).
    Each becomes `uncaptured` with `ioctl` (the name) and `fstype`. A
    request on an fd that is not on the ioctl's filesystem is another
    driver's: no event. Never denied (invariant 7). Scenarios
    `ioctl-record` (ext4) and `btrfs-subvol`.
- **End state: `final` events** (D1). When the cgroup is empty, the
  supervisor appends one `final` event per path touched in the session.
  Each holds the state there at the end: exists or not, `id`, kind, mode,
  owner, size, ctime, mtime, `sha256` (files up to `--max-copy-size`),
  link target, a hash of all xattrs, and flags. They are synced with the
  last group commit, before `meta.json` says `finished`. `show` still
  counts lines against the current files (the content at session end is
  hashed, not saved); per change, `lines_against` says `"session end"`
  when the file still has its `final` content and `"current file"`
  otherwise, and a file that differs is marked "edited later"
  (`changed_since_session` in JSON). A
  transaction without `final` events is crashed or still running.
- **Checkpoints start a new capture interval** (D2). The data is captured
  here because it cannot be recovered later; `--to` execution is built
  last in 2a (step 7). After a checkpoint,
  the first touch of a path records `before` again. That is the state at
  the checkpoint, and `--to` needs it. The session original of a path is
  still its first `before` in the log. At a checkpoint, the supervisor also
  records a `held` event (with `before`, content saved) for every regular
  file a session process holds open for writing. It finds them through
  `/proc/<pid>/fdinfo` of the cgroup's processes. Writes through those fds
  are never notified, so without this the checkpoint state of such a file
  would not exist. A concurrent writer races with the capture; document
  that.

Scenarios: `utimes`, `chattr` (set and clear `i` and `a` on files the
session created and on originals), `xattr-full` (every namespace we can
set, ACLs and caps through raw `setxattr` in `hg-testhelper`, so no `acl`
or `libcap` package is needed), `identity` (each create kind gets its
`identity` event; `final` matches `stat`), `checkpoint-recapture` (a file
written before and after a checkpoint has two `before`s; a fd held across
the checkpoint gets `held`). Re-run `test/bench/apt-install.sh apache2 3`
and record the cost of the new notifications and the `final` pass.

### 2. Rollback model and plan (pure code)

`src/rollback/model.zig` and `plan.zig` take `meta.json`, `events.jsonl`
and the rollback transactions already done for this tx, and produce a plan.
They do no I/O, are unit-tested on fixture logs (`zig build test` on the
Mac), and get golden tests for the plan text.

A transaction whose `meta.json` has no `rollback_data` (written before
step 1) or a version this binary does not know is refused with a message
saying so; nothing is planned from partial data. Paths on a device the
filesystem map cannot identify (no entry, or btrfs with `subvol_id: null`)
are refused as conflicts, never matched by guess.

**Model: forward replay by object.** An object is its identity, not its
path. The replay keeps name → object for every path the log mentions. A
directory rename moves every tracked name beneath it, which is why
path-based restore is wrong. Each object is either:

- **pre-session** (pre-checkpoint for `--to`): its original state is its
  first `before`, under whatever name it had then; or
- **session-created**: its create event, and the identity from its
  `identity` event. One rule: every event that creates an object has
  exactly one `identity` event, before any later event on that path. With
  `id: null` the object was never seen; removing "it" later is planned
  only after a check against `final` (or, without `final`, skipped and
  reported).

The end state of each name comes from `final`.

(The plan changed in phase 3b: each object goes from its place at the end straight to
its place at the start, `docs/rollback.md` -> The plan.)

**Plan: reverse replay.** Walking the events backwards, the planner emits
inverse steps. Each step carries three things:

- a **precondition**: the state it expects to find, computed backwards from
  `final`;
- an **action**;
- a **done-check**: the state the action produces.

At execution time there are three outcomes:

- the done-check holds: the step is skipped as done. This covers a rollback
  resumed after a crash, a second rollback, and a syscall that failed after
  its event was logged.
- the precondition holds: the step runs.
- neither holds: **conflict**.

| Event | Step | Precondition | Done when |
|---|---|---|---|
| pre-session object first touched at P (content or metadata) | `restore` P to its original: content from the blob (hash verified first), then owner, mode, xattrs, times, flags | P holds the object (or the replacement this rollback made); if this is its last event, P equals its `final` state | P equals the original |
| `unlink` P of a pre-session object | `recreate` P from its original | P absent | P equals the original |
| `rmdir` P of a pre-session dir | `mkdir` P with its original metadata | P absent | P is a dir with that metadata |
| `rename` A→B of a pre-session object | `move` B→A | B holds the object, A absent | A holds it |
| same, replacing pre-session R at B | then `recreate` R at B | | |
| `rename` exchange | `exchange` back | both sides hold the expected objects | swapped back |
| `rename` A→B of a session-created dir | `move` B→A | B holds it, A absent | A holds it |
| `link` of a pre-session object to new name N | `unlink` N | N holds the object | N absent |
| create of a session object (file, symlink, fifo, dir) | `remove` it where it is then (dirs only if empty) | the name holds the object; files equal their `final` state | name absent |

Rules:

- **Session-created non-directories get no structural inverses.** They are
  removed where they are at the end. This turns dpkg's `x.dpkg-new` → `x`
  and `sed -i`'s temp file into one step each. A session-created
  **directory** is moved back along its renames and removed, empty, at its
  create event: it may hold pre-session objects (`mkdir n; mv f n/; mv n
  m`), and their moves back need the directory at the path it had then.
  (Changed after phase 2: such a directory now stays at its final name
  unless a pre-session object needs one of its names or it held one;
  `docs/rollback.md` -> The plan.)
- **Order.** Structural steps (move, recreate, replace, remove, unlink,
  exchange) in reverse event order; then content and metadata `restore`
  of pre-session objects still in place, files first, then directories
  deepest first (a directory's mtime is set after its entries change).
- **Replace atomically.** `remove` of a session object at P followed by
  `recreate` at P becomes one `replace`: write the original to a temp file
  in the same directory, apply metadata, check P, `rename` over P. During
  a package rollback a missing `libc.so.6` for even a moment breaks every
  new process.
- **Restore in place** (truncate and write) only when P still holds the
  original inode and it had other links (`nlink` > 1), so the other names
  get their content back too. Otherwise restore with the atomic replace. A
  file that is a mount point (`EBUSY` on rename) is restored in place.
- **Metadata order**: content, `chown` (it clears setuid/setgid and
  `security.capability`), `chmod`, xattrs, times, flags last. A target
  with `i` or `a` set by the session has them cleared first. If they were
  set outside the session, that is a conflict.
- **What cannot be put back keeps its replacement.** When the
  pre-session object at P cannot be restored (content not saved, a
  never-restored class, the state dir), the session's object that took its
  place at P stays; removing it would leave P missing. Both are reported.
- **Path classes** (`src/pathclass.zig`): rollback never restores `log`,
  `runtime`, `shell-history`, `cache` or `app-data` (invariants 6 and 10).
  It never removes files the session created there, and it never touches
  the state dir. Files are restored by the class of their **original**
  name: a pre-session `/etc` file the session moved into `/var/cache` is
  moved back.
- **Packages before 2b.** A transaction that changed `dpkg-db` is refused
  with "package changes need phase 2b". Restoring package files without
  the database would leave dpkg inconsistent.
- **Not restorable, reported by name and reason**: `uncaptured` content
  (structure is still restored, e.g. a big file moved back; a file with
  no saved content is never recreated), sockets,
  writes through inherited fds, and changes made by daemons for the
  session (2b closes part of this).
- **`--to N|LABEL`** is built in step 7 (As built there), after full
  rollback and the crash tests pass.

**Conflicts.** A conflict is anything the precondition check finds changed
since the session ended (by an outside process, a later session or a
later rollback), or a precondition on a path the session never touched (a
name that must be absent now exists). Each conflict reports the path, what
differs (content, metadata, identity, existence), its ctime, and the later
Hostgraph transaction that touched the path if one did (found by reading
the logs of later transactions), with "roll back X first". For a crashed
transaction (no `final`), see D4.

`hostgraph rollback TX --dry-run [--json]` prints the plan: steps grouped
by the session step that caused them, the conflicts, and what cannot be
restored. It runs every precondition against the live host without
changing it.

### 3. Executing a rollback

`src/rollback/exec.zig`, `src/cmd/rollback.zig`.

```
hostgraph rollback TX [--to N|LABEL] [--dry-run] [--skip-conflicts | --force]
                      [--state-dir DIR] [--json]
```

- **Refused**: inside a session (by cgroup, as for `begin`); for a
  transaction whose supervisor is alive; while any other session or
  rollback runs on the host (they are listed; one `flock` on
  `<state>/rollback.lock`); for transactions recorded before step 1.
- **Conflicts** (D4): by default the whole rollback stops before it changes
  anything, with exit 3. `--skip-conflicts` runs every step that does not
  depend on a conflicted object. The identity preconditions make this fall
  out: a step after a skipped move finds the wrong object and is skipped
  too. `--force` restores the conflicts as well.
- **A rollback is a transaction** (D3) of `kind: "rollback"`, `rolls_back:
  TX`, `to_checkpoint`. Its `events.jsonl` is the WAL:
  - every step is logged before its action, in the same ops as a session
    (`rename`, `unlink`, `create` of the temp file, ...), plus `rb_step`
    (step number) and `rb_of` (the event in TX it inverts);
  - the state it overwrites is captured like any original, so a rollback
    can be rolled back;
  - outcomes are `rb_done` and `rb_skipped` events, with a reason.
  - **Write-ahead** (invariant 1) is kept in batches: events and blobs of
    the next batch of steps are durable before the first action of the
    batch. Each action is made durable (file fsync, then its directory)
    before the step's `rb_done`. Batching keeps the ~4 fsyncs per step
    from making a package rollback slower than the install. Built in
    step 6 (see step 6, As built).
  - The rolled-back transaction's directory is never modified (evidence).
    `list` and `show` find rollbacks through the `rolls_back` field of
    rollback transactions: status `rolled back`, `rolled back to 1`,
    `rollback interrupted`.
- **Unexpected errors** (`EIO`, `ENOSPC`, `EBUSY` on something not
  expected to be a mount point) stop the rollback at that step, exit 1.
  The rollback stays pending, and the next `hostgraph rollback` or
  `hostgraph recover` resumes it.
- **Verify** at the end: every restored path is compared with its target
  state (content hash, type, mode, owner, xattrs, flags, mtime), and every
  removed name is checked to be absent. The summary line gives the
  verified count. Any mismatch means exit 4 and is listed.
- **Lost SSH** is the core case. Rollback ignores SIGHUP, SIGINT, SIGQUIT,
  SIGTSTP, SIGTTIN, SIGTTOU and SIGPIPE once it has written its first event,
  stops printing when the terminal is gone, and keeps the full report in
  the rollback transaction (`hostgraph show <rollback tx>`).
- **Exit status**: 0 done and verified; 1 error (rollback pending, rerun to
  resume); 2 usage; 3 conflicts, nothing changed; 4 finished with skipped
  steps or failed verification.

Scenarios (each compares a tree fingerprint of its own directory: type,
mode, owner, size, sha256, link target, every xattr, flags, mtime of non-
directories; never inode numbers or ctime. `hgcheck.py` gets `treefp`):

- `rb-ops`: one session per op and variant, then rollback. The ops are:
  write, `O_TRUNC`, `truncate(2)`, create, unlink, rename (to absent, over
  an original, over a session file, exchange), mkdir/rmdir, chmod/chown
  (including setuid), link and symlink, setxattr/removexattr, `chattr`,
  `utimes`, `mknod` fifo, `O_TMPFILE` + `linkat`, `sed -i`, the dpkg
  pattern (`d.dpkg-new` dir renamed into place, files renamed over
  originals) done by hand.
- `rb-dirrename`: changes beneath renamed directories, a directory moved
  into a new directory that is then renamed (the invariant 1 example), a
  directory renamed back and forth.
- `rb-hardlink`: an original with two names written in place (both names
  restored), and the same file replaced by rename (see "Known limits").
- `rb-metadata`: ACLs, file caps, `trusted.*`, `user.*`, immutable and
  append-only files, setuid binaries after `chown`; mtimes restored.
- `rb-conflict`: an outside change after the session (exit 3, tree
  unchanged), `--skip-conflicts`, `--force`; a later session on the same
  path is named, and rolling back that one first then works; a foreign
  file inside a directory the session created (directory kept, reported).
- `rb-idempotent`: a second rollback changes nothing; rolling back the
  rollback gives the session's end state.
- `rb-failed-syscall`: logged mutations whose syscall failed (`EACCES`,
  `ENOENT`, `ENOTEMPTY`) roll back cleanly.
- `rb-blob`: a corrupted or missing undo blob: that step is refused and
  reported, and no wrong content is ever written.
- `rb-classes`: logs, runtime files, shell history and caches the session
  changed or created stay as they are; the state dir is untouched.
- `rb-refuse`: inside a session, a running transaction, a concurrent
  rollback, a dpkg-db transaction (until 2b), a pre-phase-2 log.
- `rb-crashed`: supervisor killed with `kill -9` mid-session, rollback of
  the crashed transaction (D4).
- `rb-sighup` (added): the terminal hangs up after the rollback has done
  some of its steps and before the last; it finishes and verifies.
- `rb-goal` (added): the Goal session, `--dry-run`, rollback, second
  rollback, the rollback transaction's log.

**As built** (where the code is more specific than the plan above, or
differs from it):

- **Write-ahead** was per step here (about 4 fsyncs per step); step 6
  batched it (step 6, As built).
- **Evaluation** (`src/rollback/exec.zig`): each step is `done`, `ready`
  or a `conflict` (forceable or not). `--dry-run` and the pre-check run
  against an overlay of the steps before (virtual put, gone, move, swap)
  that maps paths back to the live tree, so later steps are judged as
  if the earlier ones had run. Paths are opened with `openat2`
  `RESOLVE_NO_SYMLINKS`; a symlink on the path is a conflict, never
  followed. Not forceable: an object not where a move expects it, a
  missing parent, a directory holding entries that did not come from the
  session ("directory holds NAME, not from the session (kept)"). When
  what blocks a step is the leftover of an earlier step that does not
  run (at, beneath or above the same path), the step says "depends on
  the conflict at PATH" instead, and is not forceable by itself.
- **Removing a session object** is done when the name is absent, and also
  when a different object holds the name now (reported "the session's
  object is gone; another one is there now (kept)"); it is never
  removed. A changed session object is a forceable conflict.
- **Putting an original back** (`recreate`, `replace`, content restore):
  a temp file `.hostgraph-rb-<step>-<hex>` in the same directory, the
  blob's hash checked while copying, metadata applied (owner, mode,
  xattrs, times), then `renameat2` (`RENAME_NOREPLACE` unless replacing),
  and only then inode flags: an append-only or immutable file cannot be
  renamed (`docs/notes.md` → Kernel quirks). `i`/`a` on a target are
  cleared before it is replaced or removed. In place only when the inode
  has other links (nlink > 1) or the rename gives `EBUSY`; the blob is
  verified before the file is truncated. Recreated directories get their
  times and flags in a last pass, deepest first.
- **A corrupted or missing blob** skips that step (`rb_skipped`, "saved
  original is corrupted (hash mismatch); nothing written" / "saved
  original is missing"); the rollback goes on and exits 4.
- **Later runs** read earlier rollbacks of the same TX (`identity` events
  with `rb_obj`) to know the objects they created, so a resumed or
  repeated rollback finds its own work done. Rollbacks of *other*
  transactions that replaced an object with a restored copy (`rename` with
  `to_id` → `id`) make the copy count as that object (successors).
- **Conflict reports name later transactions** that touched the path:
  "changed later by TX (hostgraph show ...): roll that back first".
  Rollback transactions are never named.
- **Crashed sessions** (D4): a transaction whose `meta.json` says
  `running` and whose supervisor pid is not a hostgraph process. With no
  `final` events, a step is a conflict when the object's ctime is no
  earlier than the last event (any op) minus 3 coarse-clock ticks + 1
  ms: file timestamps come from the coarse clock and lag the event clock
  by up to about two ticks (`docs/notes.md` → Kernel quirks), so the same
  millisecond, and a little before it, counts as after. When that
  object's own last change falls in the window, the reason says the two
  cannot be told apart ("--force if it was the session"). To make the filesystem map
  available after a crash, the supervisor rewrites `meta.json` whenever
  it first sees a device.
- **Immutable and append-only flags are plan steps** (`clear +i`,
  `set +i`): `unflag` before the first step that changes an object, or
  the entries of a directory, that the session left with `i`/`a` (end
  flags from `final`, else the last `setattr`, else the original);
  `flag` at the very end, files then directories deepest first, after
  recreated directories got their times. No other step sets `i`/`a`, and
  the other steps' comparisons leave out the bits these steps own, so a
  run interrupted between them resumes. Flags are read from statx
  attributes. A flag set outside the plan (after the session) is a
  conflict ("flags changed after the session"); `--force` clears it and
  the step says "immutable/append-only cleared". Both steps log `setattr`
  with `flags_before`/`flags_new` and the object's `before`.
- **`--to`**: step 7.
- **Not forceable** (`[CONFLICT, cannot be forced: ...]`): a symlink on
  the path, a path that cannot be examined, a step refused by the plan
  (unknown device), a missing parent directory, an object not where a
  move expects it, an exchange whose names no longer hold the swapped
  objects, a directory holding entries that did not come from the
  session, a flag step whose object is not the restored original, and
  any step that depends on another conflict. Forcing them would mean
  acting on an object rollback cannot identify, or deleting something
  that is not the session's. Under `--force` they are skipped (exit 4).
  The stop line counts them: "4 conflicts, 1 can be forced".
- **Text output** (times in local time, as `list`): a header line
  (`rolling back ID (kind, user, started TIME): N actions`, printed
  before the first change), then only steps that conflict, were forced,
  skipped or failed, as `  KIND PATH (why planned)  [STATUS: reason]`,
  paths left that the user may expect back (original not saved,
  identity unknown), not covered steps, mismatches as `verify: PATH:
  why`, then `rolled back ID: N steps done, M already done, K skipped, F
  failed; V paths verified` and the rollback's own id. `-v` and
  `--dry-run` print every step with its status, grouped by session
  step, and every path left. A dry run ends with `dry run: N to do, M
  already done, K conflicts[, F can be forced]; nothing changed`.
- **Nothing to do** (every step done) prints so, exits 0 and creates no
  rollback transaction.

### 4. Resume after a crash: `hostgraph recover` and the boot unit

Invariant 5.

- When a rollback starts, it creates `/var/lib/hostgraph/pending/<rollback
  txid>` (always there, whatever `--state-dir` is). The file contains the
  state dir, the rollback's options and the path of `rollback.sh`. It is
  fsynced before the first action and removed after verification.
- `hostgraph recover` resumes every pending rollback. It reads the rollback
  transaction's log, re-plans (same code as step 2), skips steps whose
  done-check holds, and continues. The `--skip-conflicts`/`--force` choice
  made at the start is kept. A crash before the first durable event leaves
  nothing pending; the user simply runs `rollback` again.
- **Boot unit** `hostgraph-recover.service` (D7), generated by the binary
  so its `ExecStart` is the binary's real path:
  - `DefaultDependencies=no`, `After=local-fs.target`,
    `Before=sysinit.target`, `ConditionDirectoryNotEmpty=` the pending dir.
  - It runs the file steps and `systemctl daemon-reload` before any service
    starts, so services start with the restored files. Steps that need a
    running system (2b: dpkg fallback, unit start/stop) are queued for a
    second unit, `hostgraph-recover-late.service`
    (`After=multi-user.target`).
  - If the binary is missing, the unit runs the pending rollbacks'
    `rollback.sh` instead (invariant 4).
- **Failpoints for tests**: a hidden `--test-crash-at POINT:N` (e.g.
  `after-wal-batch:3`, `after-temp-write:17`, `after-rename:17`,
  `before-rb-done:17`, `before-pending-removal`) and `--test-crash-mode
  kill|sysrq`. Documented in `docs/rollback.md`, ignored unless given
  explicitly.

Scenario `rb-resume`: every failpoint × `kill`, then `hostgraph recover`.
The result is identical to an uninterrupted rollback, and each rollback
transaction's log shows exactly one action per step.

**As built:**

- **Marker** `/var/lib/hostgraph/pending/<rollback txid>` (dir 0700, file
  0600), `key=value` lines so the boot unit's fallback can read it with
  `sed`: `v=1`, `rollback`, `rolls_back`, `state_dir`, `conflicts`
  (`stop`, `skip_conflicts` or `force`), `rollback_sh`. Written to a temp
  name, fsynced, renamed, and the pending dir and `/var/lib/hostgraph`
  fsynced, after the rollback transaction exists and before the first
  action. Removed after verification, unless the run stopped on an error
  (exit 1), which stays resumable. A crash before the marker leaves a
  rollback transaction marked `running` whose process is gone: a later
  `rollback TX` continues it like any other.
- **Resume continues the same rollback transaction**: `rollback TX`
  (manual) or `recover` finds the newest rollback of TX that is
  `running` with a dead process, or `interrupted`, reopens its log (a
  torn last line is cut off), continues its `seq`, keeps its start time
  and counts `resumes` in `meta.json`. It refuses while that rollback's
  process is still alive. The plan is rebuilt from TX as in step 2;
  steps are evaluated as usual, so a step an earlier run finished is
  `done`. A step that had logged actions and is found done counts as
  ran, and gets its `rb_done` if the crash lost it, so each acted step
  has exactly one `rb_done`. Leftover temp objects (a create of
  `.hostgraph-rb-*` whose name still exists) are removed first, logged
  as `unlink`/`rmdir` of that step.
- **Every object a rollback creates starts as a temp** next to its path
  and is renamed into place, directories included (no in-place `mkdir`):
  a crash leaves either a recognisable leftover or the finished object.
  A temp's `identity` event counts for later runs only when its rename
  was logged, the temp name is gone and no resume removed it as a
  leftover: a crash between the rename's WAL event and the rename leaves
  the old object in place, which must not then look foreign (`rb-resume`
  caught this).
- **"Exactly one action per step"** is checked as: at most one `rb_done`
  per step, every step with logged actions has one, and their number
  equals the summary's `ran`. A step interrupted after its WAL event
  but before the syscall logs the same action again when it is redone
  (the WAL records intent; the first one did not happen).
- **`hostgraph recover [--boot] [--install-unit]`**: resumes every
  marker in name (time) order with the options it records; a marker
  whose rollback had finished (crash before the marker's removal) is
  just removed; a marker whose rollback transaction is gone is removed
  ("no longer exists"); one whose state dir is missing is kept and
  reported (exit 1: maybe a filesystem not mounted). Nothing pending:
  "no interrupted rollback", exit 0. `--boot` runs `systemctl
  daemon-reload` after anything ran. `--install-unit` installs the unit
  and nothing else (the e2e runner calls it before its first
  fingerprint, so the unit is not a leak; D7 said `provision.sh`, but the
  binary is not on the machine yet when it runs).
- **Boot unit** `/etc/systemd/system/hostgraph-recover.service`, enabled
  by a symlink in `sysinit.target.wants` (no `systemctl enable` needed at
  boot), rewritten and `daemon-reload`ed only when its text changes (the
  binary moved). `Type=oneshot`, `TimeoutStartSec=0`, output to journal
  and console, `Conflicts=shutdown.target` and `Before=shutdown.target`
  besides the above. `ExecStart` is `/bin/sh -c`: the binary's `recover
  --boot` if it is executable, else each marker's `rollback_sh` with
  `--pending MARKER`, which takes the conflict choice from the marker
  (step 5 generates it; the script records the end and removes the
  marker). A
  binary path with quotes, `$`, `%`, backslash or newline is refused
  (the rollback still runs, without the unit, and says so).
  `systemd-analyze verify` is clean on hg-sandbox; `rb-resume` resumes
  one case through `systemctl start hostgraph-recover.service`.
- **The late unit** (`hostgraph-recover-late.service`) is not built: no
  2a step needs a running system. It comes with 2b's first such step.
- **Failpoints**: `--test-crash-at POINT[:N] [--test-crash-mode
  kill|sysrq]`, N the plan step (0-based, the events' `rb_step`).
  Points: `after-wal` (the step's WAL event is synced, before its
  syscall; the first such event of the step; for an original put back
  through a temp, before the temp exists), `after-temp-write` (temp
  written, synced and identified, before the rename),
  `after-rename` (after the rename into place and the directory fsync),
  `before-rb-done`, `after-end-times` (no N: the end pass put directory
  times back, before the `final` events; step 7) and
  `before-pending-removal` (no N: verified, before the marker goes). `kill` is SIGKILL to itself; `sysrq` writes `b` to
  `/proc/sysrq-trigger` first. `after-wal-batch` is not a separate
  point: `after-wal:N` of a batch's first step is that moment. Under
  batching (step 6) the points keep their order within a step, with
  shared syncs between them (step 6, As built). `docs/rollback.md`
  (step 8) documents them.
- **Leak check**: the e2e fingerprint lists the pending dir, so a marker
  left behind fails the run.
- `rb-resume` on hg-sandbox: 8 plan steps; `after-wal` hit at 8,
  `after-temp-write` at 3, `after-rename` at 4, `before-rb-done` at 8;
  every one resumed (one by a rerun of `rollback TX`, one through the
  unit, the rest by `recover`), plus `before-pending-removal` and a
  deleted rollback transaction.

### 4b. Directory times (decided after review stop 3)

Before `rollback.sh`, so the script has it from the start.

- **Capture** (`rollback_data: 2`): `parent_before` on the first entry
  change of a directory per capture interval (D2), like `before`, with the
  directory's identity and atime/mtime/ctime; `to_parent_before` for a
  rename's destination directory. Not for directories created in the
  session or under the state dir. Each such directory gets a `final`.
  Group-committed (`docs/events.md` → Directory times).
- **meta.json `clock.coarse_res_ns`**, sessions and rollbacks: the
  crashed-session ctime window uses the tick of the kernel that recorded
  the session, not the one that rolls it back (another HZ after a reboot).
  Version 1 transactions fall back to the running kernel's.
- **Plan**: a `times` step (`times  DIR  (changed in step N)`) per
  pre-session directory with recorded times that is not recreated, after
  every restore, deepest first, before `set +i`; `clear +i` before it
  when the session left the directory immutable. The times are the
  earliest record: `parent_before`, or the directory's own `before` when
  that came first. A `utimes` of a directory is a times record too (no
  metadata `restore` for it). Recreated directories get those times in
  the run's directory pass. A directory known only as a parent gets
  `set +i` from its end flags (it was not changed itself).
- **"Unchanged since session end"**: its mtime and ctime equal its
  `final`; a crashed session uses the ctime window. Decided once, at the
  directory's session-end location, before any step runs (the dry run's
  overlay would hide it), and stored in the rollback's `meta.json`
  `dir_times`, which a resumed run reads back. Not a conflict: a changed
  directory's step is "already done" with "changed after the session;
  its times are kept (ctime ...)", printed by default.
- **The rollback changes entries too** (a restore through a temp file,
  a recreate): every directory whose entries it changes and that no
  `times` step restores gets the times it had at the rollback's first
  change to it, in a pass after the last entry change (also the
  directories the session never changed). The rollback records these
  with `parent_before` like a session, so a resumed run and a rollback of
  the rollback have them, and durably: the record is on the step's WAL
  event or on the temp's create, which is logged with the rename's WAL
  event and synced with it before the temp exists (no extra fsync; the
  temp's identity follows, group-committed). A blob is checked before
  anything is logged, so a missing blob leaves no rename in the log.
- **Verify** checks each `times` step's mtime; directory mtimes are left
  out of the "unchanged since the session" comparison of other steps
  (earlier steps of the same run change them).
- **Version 1 transactions** roll back as before, with "recorded without
  directory times (rollback_data 1): directories whose entries changed
  keep the time of the rollback".
- **Tests**: `hgcheck.py treefp` includes directory mtimes
  (`--no-mtime REL` to exclude one; no scenario needs it); every rb-*
  scenario passes with it. `rb-conflict`: a directory changed after the
  session keeps its times, reported. `rb-crashed`: the window follows
  `clock.coarse_res_ns` (set to 1 s, the session's own changes
  conflict). Unit tests: times steps from the first record, the
  version-1 note, a directory `utimes`.

Also from review stop 3:

- **Resume keeps the conflict choice**: `recover` uses the marker's;
  `rollback TX` again uses the unfinished rollback's `conflicts` unless
  `--skip-conflicts`/`--force` is given, and says "(as it started:
  --force)". `rb-resume` covers it.
- The pending marker is written after the conflict check (exit 3 leaves
  none: `rb-conflict` checks) and the pending dir and
  `/var/lib/hostgraph` are fsynced after it.
- The unit installation is reported on the first rollback (stderr with
  `--json`); `rb-resume` removes the unit, rolls back, and checks the
  message and that the reinstalled unit is identical.

### 5. `rollback.sh`

Invariant 4. Generated at session end into the tx dir (0700), from the
same plan (`src/rollback/script.zig`, pure, golden tests). `hostgraph
rollback TX --script` regenerates it, for example for a crashed
transaction.

- POSIX sh, coreutils and dpkg (2b also uses `systemctl` and writes to
  `/proc/sys`). `setfattr`, `setfacl` and `chattr` are used when present;
  otherwise the script lists what it could not restore. It must work with
  dash and bash, GNU coreutils and uutils (hg-sandbox).
- `sh rollback.sh [--to N] [--dry-run] [--skip-conflicts|--force]`:
  - the same two passes as the binary: check every precondition, stop on
    conflicts, then act;
  - every step is a short function with a comment giving the event seq,
    the step and the command that caused it;
  - identity checks use `stat -c` (inode, birth time) with the filesystem
    matched by mount point; content checks use `sha256sum`. Each blob's
    hash is checked before it is used.
- It keeps no WAL of its own: rerunning it is the resume (every step is
  conditional). If a pending marker exists for this transaction, it
  refuses to run concurrently with `hostgraph recover`.

Scenario `rb-script`: every `rb-ops` and `rb-dirrename` case rolled back
by the script with `hostgraph` removed from `PATH`, compared with the
binary's result; the script run twice; `sh -n` with dash.

As built:

- **Generator** `src/rollback/script.zig` (pure; unit tests on times,
  flag letters and a rendered plan with quoted names) writes data only:
  a header (command, version, the plan as `rollback --dry-run` prints it),
  then per step `K_n P_n F_n O_n X_n Y_n G_n RF_n E_n D_n` and an overlay
  function `ov_n` (what the step does to names, for pass 1), with a
  comment `# n: undoes seq S, step N (command line)`; per object `o_N()`
  with its original, its identity and its `final`. Every name is
  single-quoted. The logic is one library, `src/rollback/script.sh`,
  embedded verbatim: the same in every script, a port of `exec.zig`
  (evaluate, act, verify) without the WAL.
- **Written** at session end (after `meta.json`; a failure is reported
  with the `--script` command, the session's result is unchanged) and by
  `hostgraph rollback TX --script` (alone: no other mode or flag), to a
  temp (0700, `O_NOFOLLOW`), fsynced, renamed, directory fsynced.
- **Run**: `sh rollback.sh [--dry-run] [--skip-conflicts | --force]`,
  root only, exit codes as the binary (0, 1, 2 refused, 3 conflicts and
  nothing changed, 4 with exceptions). Blobs come from
  `STATE_DIR/tx/TX/undo`, or from `undo/` next to the script if that
  exists (a copied tx dir); each blob's sha256 is checked before use.
  The summary line is the binary's.
- **Identity**: inode and mount point (`stat -c %i %m`), birth time
  (`%w`) when the nanosecond test passes, inode generation (`lsattr -dv`)
  when present. An object the script itself put back is known by its new
  identity for the rest of the run.
- **Times, to the nanosecond or not at all.** Compared as `stat -c
  %y/%z/%w` strings against strings the generator computes, with
  `LC_ALL=C TZ=UTC0` exported at the top whatever the caller's zone (the
  boot unit, a DST change);
  set with `touch -d @SEC.NSEC`. uutils 0.10 `%.9Y` loses the last digits
  (`docs/notes.md`), `%y` is exact in both. A self-test at start (`touch
  -d @1600000000.123456789`, read back with `%y`) decides: without
  nanoseconds, directory times are left alone and every `times` step says
  "left alone: this stat does not print nanoseconds", file mtimes and
  birth times are not compared, and a crashed session's ctime test is a
  conflict (forceable). Never whole seconds.
- **Missing tools**: without `getfattr`/`setfattr`, xattrs (ACLs and
  security labels are xattrs; no `setfacl` needed) are neither compared
  nor restored, and each original that had some is listed under "not
  fully restored" (exit 4); without `lsattr`/`chattr`, flags and project
  ids the same; a file left immutable or append-only is a conflict that
  cannot be forced ("needs chattr"). Each missing capability is a `note:`
  line at the top.
- **Exchange** uses `exch` (util-linux 2.40+) when present, else three
  renames through `.hostgraph-rb-xchg-N` next to P (not atomic; N the
  step), each directory synced. The name is the same in every run: a
  rerun finds P's object there after the first rename (F's object still
  at F) or after the second (F's object at P) and does the rest; the dry
  run's overlay follows the objects to where they are. Any other state
  with that name is a conflict naming it. The script's own temps for
  originals (`.hostgraph-rb-N-shPID`) and the binary's are removed by the
  next run before acting.
- **Pending marker**: a marker naming this transaction makes the script
  refuse (exit 2, naming `hostgraph recover` and the fallback command),
  unless it runs as `--pending MARKER`: it then goes on with the marker's
  conflict choice (an option given overrides it), removes the binary's
  temps, and when it finishes writes a `completed` record into the
  rollback's transaction directory, then removes the marker
  (`docs/events.md` → Rollback transactions). `list`, `show`, `recover`
  and `rollback TX` read the record. The boot unit's fallback (no binary)
  runs `sh rollback.sh --pending MARKER`.
- **Objects another rollback put back** as copies: the script reads no
  other transaction, so such a step is a conflict; a remove whose name
  holds what the session left, in the directory it left it in, is the
  forceable conflict "another object, the same as the session left it
  (put back by another rollback?)". The binary has the same rule for the
  copies it does not follow (recreations, `docs/notes.md` → Successors).
- **Limits** (`docs/rollback.md`, step 8): run on its own, the script
  leaves no record in the state dir (no rollback transaction to show,
  resume or roll back; `--pending` writes only `completed`); it does not
  read other rollbacks (conflicts, above); directories whose entries it
  changes get the times they had at its first change to them, which an
  interrupted run forgets (the rerun keeps the times it finds), and with
  `--pending` it uses the binary's `dir_times` decision (step 6), or
  decides afresh when that file is missing or for another plan, so a
  directory the binary's interrupted run already changed keeps its
  current times; a
  chain of moves of one directory (d -> e -> d) is replayed again on a
  rerun, to no effect.
- **Found on the way, fixed in the binary too**: a rerun (or a resume)
  stopped with a conflict when an object went back through several steps
  (an intermediate move found it neither at its source nor at its
  destination; a directory recreated at an intermediate name, then moved
  back). Such a step is now done when the last later step that moves or
  removes the object is done, or when the object and every directory
  above it that the plan puts back are at their start: the object itself,
  or a copy of its original that no plan step knows as another object (a
  directory the session created there with the same mode is not one).
  `rb-idempotent` covers three such cases.
- **Tests**: `rb-script` on every matrix target: every `rb-ops` case
  under dash, every `rb-dirrename` case under bash, each passing `dash
  -n`, run with `env -i` and a `PATH` without `hostgraph`, compared with
  the tree before the session (what the binary leaves, `rb-ops`), and run
  again (exit 0, tree unchanged); names with quotes, spaces, a newline,
  `*`, `$`, a leading `-`; a copy in a new directory with the original
  directory moved back over it (rerun); the exchange without `exch`, and
  killed after its first and before its last rename (a `mv` wrapper),
  then rerun; conflicts (dry run and run exit 3 with nothing changed,
  `--skip-conflicts` 4, `--force` 0); the binary killed after its first
  temp under `--force`, then the script refusing, then `--pending`
  (force from the marker, the binary's temp removed, `completed` written,
  `list`/`show`/`rollback TX`/`recover` after it); objects another
  rollback recreated (four conflicts in the script and the binary,
  `--force`); a run with `TZ=Pacific/Chatham` after a session in
  `America/New_York` (directory times back to the nanosecond); no xattr
  or flag tools (a `PATH` without `getfattr`, `setfattr`, `lsattr`,
  `chattr`); a `stat` without nanoseconds; a crashed session through
  `--script`. The case
  lists live in `test/e2e/cases/` and are shared with `rb-ops` and
  `rb-dirrename`. `provision.sh` installs `attr` (`setfattr`) everywhere.

### 6. Crash tests on the matrix

**First** (decision after review stop 2): time an uninterrupted rollback
of the crash workload on every target, 5.15 especially, against the
session it undoes (the reference fingerprint run gives it anyway). If it
is clearly slower than the session, batch the write-ahead (step 3's
plan) before the first `sysrq` run, so the crash tests test the final
design. Record the timings in `docs/notes.md`.

`test/crash/rollback-crash.sh <target>[,<target>...]|all [iterations]`,
run from the Mac like `remote.sh`. Per iteration:

1. A workload session in `/var/tmp/hg-e2e/crash/` and
   `/etc/hostgraph-test/crash/`: about 2000 originals written, 500
   removed, 300 renamed, nested directory renames, xattrs, flags. Large
   enough that a rollback takes a few seconds.
2. Fingerprint the tree before the session, and keep the fingerprint of an
   uninterrupted rollback of the same workload as the reference.
3. Start the rollback. Trigger `echo b > /proc/sysrq-trigger`, either
   after a random delay within the measured rollback duration or at a
   failpoint with `--test-crash-mode sysrq`.
4. Wait for SSH and a new `boot_id` (timeouts as in `boot-kernel.sh`).
5. Check that `hostgraph-recover.service` ran and the pending dir is empty,
   then compare the fingerprint with the reference. If the crash came
   before the rollback was durably started, run `rollback` again and
   count that case separately.

`sysrq b` reboots without syncing, so this is a real power-loss test of the
rollback's fsyncs. It is risky work under `CLAUDE.md` → Testing
(approved). A machine that does not come back is
recreated and provisioned. On `hg-u24@5.15`, `grub-reboot` the 5.15 entry
again before every crash, otherwise recovery runs on 6.8. The summary
table (target, iterations, by failpoint and random, recovered, identical,
reruns) goes to `docs/notes.md`.

**As built:**

- **Timing first** (`test/crash/node.sh reference`, 3373 steps): with
  per-step write-ahead the rollback took 33-37 s against a 21-22 s
  session on every target (about 4.2 syncs per step, ~2 ms each). So the
  write-ahead is batched; the rollback now takes 2.4-3.3 s. Numbers in
  `docs/notes.md` -> Rollback timing.
- **Batches** (`src/rollback/exec.zig`, `Run.flush`): up to 256
  consecutive steps that are ready (or forced) and unrelated: no shared
  path, ancestor or descendant (a directory rename and a step beneath
  it), object (hard links of one inode are one object) or live inode (a
  link made after the session). The rule: `docs/rollback.md` -> Batches. A step that is not
  independent, a `flag` step that needs the directory times done first,
  or a full batch ends it. Per batch:
  1. each step decided and logged: events held in the writer, blobs of
     what it overwrites written without fsync;
  2. `syncfs` of the state dir's filesystem (the blobs), then the events
     in one write and one fdatasync: write-ahead before any action
     (invariant 1);
  3. temp files of originals written (identity events group-committed),
     then `syncfs` of every filesystem the batch's directories are on;
  4. the actions (renames, removes, setattr, ...), without per-file
     fsyncs, then `syncfs` of those filesystems again;
  5. `rb_done` per step (group-committed).
  A step that fails stops the run after the steps before it in the batch
  finished; the ones after it are logged but not acted on, and a resume
  redoes them. A failed `syncfs` stops the run without any `rb_done` of
  the batch. A restore that meets a mount point (EBUSY) falls back to an
  in-place write with its own synced write-ahead, as before. Directory
  times and leftovers (`endTimes`) keep their per-step syncs.
- **Failpoints under batching**: `after-wal:N` is before step N's action,
  with the whole batch logged and synced and the steps before N in the
  batch acted but not yet synced; `after-temp-write:N` after N's temp is
  written, before the temps are synced; `after-rename:N` after N's
  rename, before the actions are synced; `before-rb-done:N` after the
  batch's actions are synced.
- **`dir_times`** in the rollback transaction (key=value: `v`, `steps`,
  `times` the plan's `times` steps, `run` those this rollback applies),
  written and synced before the pending marker. `rollback.sh --pending`
  uses it when `steps` and `times` match its own plan, so the boot
  unit's fallback restores directory times as the interrupted binary
  decided; otherwise (missing, another plan) it decides again and says
  so. Covered in `rb-script`.
- **Driver**: `test/crash/rollback-crash.sh <target>[,...]|all [RANDOM
  [NOBIN [FAILPOINTS]]]` (defaults 20, 3, 1: "Done when"); on the
  machine `test/crash/node.sh` (`reference`, `arm MODE`, `status`,
  `check MODE`, `cleanup`), the workload `test/crash/workload.py`. Per
  target each of the five failpoints once (FAILPOINTS 0 skips them),
  then RANDOM crashes at a random delay; NOBIN crashes run the rollback from
  a copy of the binary that is deleted (and synced) once the pending
  marker exists, so the boot unit falls back to `rollback.sh --pending`;
  they are counted apart. `boot-kernel.sh --arm-only` sets GRUB's
  one-shot entry before every crash on `alias@kernel` targets. A random
  crash that lands before the rollback was durably started (`rerun`) or
  after it ended (`ended-first`) recovers nothing: it is counted apart
  and another random crash follows (at most RANDOM more), so RANDOM
  counts recovered random crashes. A failpoint never reached (no crash)
  is retried. Results: `docs/notes.md` → Rollback crash test.
- **Reference vs. before**: the reference differs from the state before
  the session in the mtimes of 15 directories. They are the known limit
  (`docs/notes.md` -> Known gaps): a directory whose entries the session
  changed, and whose path at session end is none of the paths the
  session touched it under (an ancestor was renamed later), has no
  `final`, so the rollback keeps its times ("its state at session end is
  not recorded"). `workload.py` computes that set itself, following its
  own renames, and prints it (`no_final`); `node.sh reference` fails
  unless the reference differs from the state before exactly there, in
  mtime only, and `check` exempts exactly those directories' mtimes. Any
  other difference fails.
- **Boot unit** (D7, decided at this step): boot waits for recovery with
  no limit (`TimeoutStartSec=infinity`; services must not start on a
  half-restored `/etc`); `recover` and `rollback.sh --pending` print
  `step N/M` about every 5 seconds to the console
  (`StandardOutput=journal+console`); `hostgraph.norecover` on the kernel
  command line skips the unit for one boot, the marker stays
  (`ConditionKernelCommandLine=!hostgraph.norecover`). `docs/rollback.md`
  -> Recovery at boot.
- **rollback.sh is linear in the plan, and a few minutes on 3373 steps.**
  Found on the first no-binary crash: the boot unit's `rollback.sh
  --pending` took 32 minutes (boot blocked) for the last 650 of 3373
  steps. The generator does the plan scans once (`script.zig` `indexes`):
  per step the earlier steps whose overlay can change what it looks up
  (`JRL`, following renames and exchanges, also beneath a directory for
  `foreign_entry`), `JLP`, `JLD`, `JFB`; per object `JST`, `JSA`, `JIB`;
  the distinct directories `TD_I`; steps not run are a list (`NOTRUN`);
  kept directories are indexed by inode. The plan's data are shell
  functions (`s_N`, `i_N`, `a_O`, `o_N`), not variables: dash walks every
  variable on each program it starts (`docs/notes.md` -> Rollback timing).
  Pass 2 runs a step on pass 1's verdict (`trusted`) when pass 1's check
  saw only the live host, unchanged for a second, every earlier step went
  as pass 1 decided, and one `stat` finds the same inode, ctime, mtime and
  size at P (and F); otherwise, and for exchanges, it checks the step
  again after finishing the current batch. Originals go back in batches
  of up to 64 unrelated steps (`flush`, the binary's relation rule): each
  temp written, then owners, modes, xattrs (`setfattr --restore`), times
  and flags with one program per distinct value, one `sync` of the temps,
  the renames, one `sync` of their directories; if a group fails, each
  entry is finished on its own. Verify reads 100 paths per `stat`,
  `sha256sum`, `getfattr` and `lsattr` (`prefetch`); the saved originals
  are hashed 100 per `sha256sum` before pass 2 (`blobs_check`). Measured:
  228 s on hg-sandbox, 140-152 s on hg-u24 (6.8, 5.15) and hg-deb13, all
  equal to the binary's result. `rb-script` checks the growth: `--dry-run` of a
  10 times larger plan must take less than 30 times longer (measured 9).
- **Driver outcomes**: a machine that refuses SSH (up, boot not done) or
  is unreachable while another test machine answers fails after
  `CRASH_WAIT` (1200 s); while every test machine is unreachable it is
  the provider: the driver waits up to `CRASH_PROVIDER_WAIT` (3600 s) and
  counts the iteration as `unreachable`, not as a failed recovery.
- **Boot unit durability**: `installUnit` fsyncs
  `/etc/systemd/system/sysinit.target.wants` and `/etc/systemd/system`
  after creating the link, so the unit is enabled durably before the
  marker exists.

### 7. `rollback --to N|LABEL` (D2)

Built last in 2a, on the capture from step 1.

- Only events after checkpoint N; "original" means the state at the
  checkpoint (the first `before` after it, and `held` events).
- After `rollback --to N`, a full rollback plans from checkpoint N: the
  planner reads the earlier rollback transaction's `final` events as the
  expected current state.
- `--to` a point behind an earlier partial rollback is refused.
- `rollback.sh --to N` runs the script's steps down to checkpoint N's
  marker.

- A path whose state at the checkpoint was not saved (`uncaptured` after
  it, e.g. over `--max-copy-size`) is refused by `--to` (a conflict with
  that reason), never guessed from an earlier state.
- The output marks files restored from a `held` event: their state was
  copied while a process held them open for writing, so it can contain
  part of a write that was in progress.

Scenario `rb-checkpoint`: `--to N` and `--to LABEL`, then full; a fd held
across the checkpoint (`exec 3>>f` in bash); `--to` behind a partial
rollback refused; the same through `rollback.sh`. The crash tests of step
6 are re-run with a `--to` rollback in the workload.

**As built:**

- **Range** (`model.Range`): `after` is the `--to` checkpoint's seq; an
  object first seen after it counts as existing before, and its first
  `before` (or `held`) after the checkpoint is its original. `until` is
  the checkpoint an earlier finished rollback went back to: a full
  rollback after `--to N` replays only events up to checkpoint N.
  `later` are the event logs of the earlier rollbacks of the session;
  their `final` events replace the session's as the expected state. They
  are matched to the session's objects by identity, else by name at the
  end of the range; a different identity there is the rollback's copy
  (restores are copies), so the object takes that identity. Events
  outside the range only feed step labels, checkpoints and identities.
- **`held`** counts only under `--to`, and only as an object's first
  touch after the checkpoint; a full rollback ignores it (the session
  original comes earlier). Its steps say "(saved while held open for
  writing: may contain part of a write)", JSON `"held": true`. A `held`
  event on an fd inherited from outside the session (stdout redirected to
  a file, `uncaptured` "inherited writable fd" at session start, matched
  by identity or path) is not restored: "left as they are: ... (open for
  writing since before the session, never restored)".
- **Not saved at the checkpoint** (`uncaptured` after it, e.g. over
  `--max-copy-size`): a `keep` step, `[CONFLICT, cannot be forced: its
  state at the checkpoint was not saved: <reason>]`. Exit 3;
  `--skip-conflicts` and `--force` run the rest and exit 4.
- **Checkpoint**: `--to N` (digits are always a number, so a label made
  of digits is reached by its number) or `--to LABEL` (exact, unique
  among the session's checkpoints). A session without checkpoints, an
  unknown or ambiguous one: exit 2, the same in `rollback.sh`.
- **Chaining** (`cmd/rollback.zig` `chainFor`, the session's earlier
  rollbacks, oldest first). Refused with exit 2: another rollback of the
  session running; an unfinished rollback to another point ("resume it
  first"); any earlier rollback that went further back than the target,
  a full one included ("going to a later checkpoint would redo changes,
  which rollback does not do"); a rollback finished by `rollback.sh` to a
  later point (it records nothing a rollback further back could plan
  from); the latest rollback to a later point not finished (incomplete,
  skipped conflicts: "a rollback further back needs the state it left").
  A rollback to the same point is a rerun: it resumes or reruns that
  plan (objects the earlier run created are known by identity).
- **Scripts**. At session end, beside `rollback.sh`, one
  `rollback-to-N.sh` per checkpoint (the plan of `--to N`). `rollback.sh
  --to N|LABEL` resolves the checkpoint and runs `rollback-to-N.sh` with
  the same options (`exec`, before the root check); `rollback-to-N.sh`
  rolls back to N, and refuses `--to` naming another checkpoint. A binary rollback whose plan is not the
  session's (`--to`, or a full rollback after one) writes its own
  `rollback.sh` into its transaction directory (`BLOBS=../<session
  txid>`: it uses the session's undo store) before the pending marker,
  which then names it (`rollback_sh=`) and the target (`to=N`). `rollback.sh
  --pending` runs a marker only when the marker names that very file
  (same device and inode). Scripts plan from the session alone: after
  `rollback.sh --to 2`, `rollback.sh --to 1` sees the changes of the
  first run as made after the session (conflicts, exit 3), and the
  binary refuses to chain onto a rollback `rollback.sh` finished.
- **Records**: meta.json `to_checkpoint` (`{"n","label","seq"}`, null for
  a full rollback), `command` ends in `--to N`; JSON output has
  `to_checkpoint`. `list` shows the session as "rolled back to checkpoint
  N" and the rollback's command as `rollback <id> --to N`; headers and
  summaries name the checkpoint.
- **`rollback.sh --pending` and directory times** (found by the first
  `--to` crash run, nobin-after-wal: one directory off). A directory
  with no `times` step whose entries the rollback changes (a restore
  through a temp file) gets back, at the end, the times it had before
  the rollback's first change to it. The binary takes them from its log
  (`parent_before`), also when it resumes; the script kept them only
  from its own run, so after the binary had changed such a directory the
  script kept the binary's time. It now reads the binary's
  `parent_before` records (`pending_kept`, `docs/events.md` ->
  Resuming), except for directories of `times` steps that run. The
  step 6 workload never hit it (every directory there had a `times`
  step); `rb-script`'s `--pending` case now checks the directory's times
  instead of ignoring them.
- **`final` for every directory whose times a rollback keeps** (found by
  the matrix `--to` crash run on hg-u24, a random crash: a chained full
  rollback kept the times of 3 directories). The end pass's `utimes` are
  group-committed; a crash right after it can lose them while the times
  are already back. The resumed run then found nothing to do for those
  directories and recorded no `final`, so the full rollback compared
  them with the session's `final` (their ctime is the first run's) and
  judged them changed after the session. The end pass now records every
  directory it kept (same device and inode) as touched, so its state at
  the end is in a `final` whether or not this run changed its times.
  `rb-checkpoint` reproduces it with the failpoint `after-end-times`
  and the log cut before the pass's first `utimes`.
- **A resumed rollback** (`recover`, or a rerun) records `final` events
  for the paths of every earlier run too, so its log alone describes
  the state it left.
- **Known gap**: a directory the session created before the checkpoint
  and changed after it keeps the rollback's times after `--to` (capture
  records `parent_before` only for directories that existed before the
  session; `docs/notes.md` -> Known gaps).
- **Crash test** (`CRASH_TO=1 test/crash/rollback-crash.sh`): the
  workload sets checkpoint 1 after its writes and half its removals, with
  a file held open across it, prints the trees' fingerprint at that
  moment, then changes files written before again (appends, unlinks,
  renames over them, xattrs, flags). Each crashed rollback is `--to 1`;
  after recovery the trees must equal that run's checkpoint fingerprint
  (directories without a `final` aside, `no_final_to`), then a full
  rollback must give the state before the session (`chained`; after a
  `--to` finished by `rollback.sh` it must be refused). Results:
  `docs/notes.md` -> Rollback crash test.

### 8. Docs

- `docs/rollback.md` (new, part of the rollback contract like
  `events.md`): the model, the plan rules and the step table, conflicts,
  the rollback transaction and WAL, `recover` and the boot units,
  `rollback.sh`, failpoints, known limits.
- `docs/events.md`: every field and op from step 1, and the rollback
  transaction's ops.
- `CLAUDE.md`: event ops; invariants 1 and 5 as decided (D3, D8); the
  transaction directory (`final`, `rollback.sh`, rollback transactions,
  the pending dir); code layout; commands; pitfalls (`chown` clears caps
  and setuid, `dev_t` is not stable across reboots, atomic replace vs in
  place).

- Directories without a `final` (an ancestor renamed after their last
  touch, step 6 "Reference vs before"): at session end, find their end
  path by replaying the later renames of their ancestors and record
  their `final` there (step 8 or later; `docs/notes.md` → Known gaps).
- `list` and `show` for rollback transactions (after review stop 2):
  the plan's action count instead of session steps and changes, a
  command column that fits ("rollback a1b2c3"), and directories moved
  back shown as "moved back from" rather than "changed".
- Hard links broken by a rename-over: if the other name still holds the
  original inode unchanged (same identity and content hash), put the
  original back with `link()` instead of a copy, so the two names are one
  inode again.

**As built:**

- **Further back after `rollback.sh` finished a rollback** (asked for
  with step 8; was refused in step 7). A rollback that the boot unit's
  `rollback.sh --pending` finished has a `completed` record and no
  `final` events. `chainFor` (`src/cmd/rollback.zig`) now plans from it:
  `ChainSource.scriptLeft` rebuilds that rollback's plan (same session
  events, checkpoint and chain before it), checks it against the host
  (`exec.Run.check`), and `Run.endState` turns the steps found done
  (`why` empty) into `final` events: the step's path, and for structural
  steps the source and both parents, with their live state, unless the
  path's ctime is not clearly before the script's end (`completed`'s
  `end_ns` minus the coarse-clock window of crashed sessions: when in
  doubt, a conflict; added after review). Those stand in for the
  missing log in `model.Range.later`. Refused as before when `completed`
  says `incomplete`, or the record or plan cannot be read. The header
  of the new rollback says it ("rebuilt from its plan and the host
  now"). `rb-checkpoint` (crash after the WAL of `--to 1`, script
  finishes, full binary rollback ok; and with a later local edit, a
  conflict on that file) and the crash test's nobin iterations
  (`chained=ok` now required).
- **Not done: a full `rollback.sh` after its own `--to`** (the second
  request; not cheap, `docs/notes.md` -> Known gaps has the design).
- **Hard links broken by a rename-over** come back as one inode: a
  `recreate`/`replace` of a file whose original had `nlink` > 1 looks
  in the same directory for a name holding the original inode with its
  identity, content and metadata unchanged and puts the original back
  as a `link` of it (WAL: a `link` event for the temp name instead of a
  `create`; the rename and `identity` as usual). If the temp's identity
  is not the original's, it falls back to a copy. `rollback.sh` does the
  same (`link_src`, object data `ONL`). Found on the way: the planner
  put an original with two names in the log back under one name only
  (the `where` of the object; the other name stayed missing). Fixed with
  per-object name counts (`nnames`) and objects put back anew
  (`fresh`); unit test "an object with two names in the log is restored
  under both". `holds` accepts the recorded identity as well as a copy's
  (a name still holding the original next to one replaced by a copy).
  Cases in `test/e2e/cases/rb-hardlink.sh`, run by `rb-hardlink` and
  `rb-script`.
- **`list` / `show` of rollback transactions**: STEPS is the plan's
  action count (meta `summary.steps`, else the highest `rb_step` + 1),
  `list --json` adds `actions`; the command column is never cut for a
  rollback; moves back are `R a → b  moved back` (a `rename` with no
  `before` and no `prior` has an existing source); `show` says "N paths
  by M actions, K states saved first"; `--tree` labels groups "undoing
  step N of <short id>".
- **`--dry-run` prints the general limits** (`plan.limits_text`)
  before its summary line.
- **Deferred: `final` for directories moved by an ancestor** (session
  end in the supervisor; crash workload counts). `docs/notes.md` ->
  Known gaps.

**Known limits, printed by `rollback --dry-run` and documented**: inode
numbers and ctime change; directory times are put back only when the
directory is unchanged since the session ended (else kept as they were
when the rollback started), and not at all for `rollback_data` 1
transactions; a hard link broken by a rename-over comes
back as a separate copy; running processes keep the old files open and
mapped (restarts are 2b); writes through fds inherited from outside the
session, and through `mmap` after the fd is closed, are not seen.
State changed through the record-only ioctls (step 1, D9: btrfs
subvolume create, snapshot, delete and read-only flag, default subvolume,
filesystem label, fs-verity, encryption policy, ext4 swap-boot, ...) is
recorded as `uncaptured` but not rolled back: the output names each step
that ran one, with the ioctl and the path. Files restored from `held` events can hold
part of a concurrent write (step 7).
Kernel modules, mounts and tc qdiscs are not rolled back. When the session
ran `modprobe`, `insmod`, `rmmod`, `mount`, `umount` or `tc` (seen in its
`exec` events), the rollback output names those steps as not covered.

### Done when (2a)

- `test/remote.sh all` passes on hg-sandbox, hg-u24@default, hg-u24@5.15
  and hg-deb13 with clean leak checks, including every scenario above. The
  table is in `docs/notes.md`.
- The 2a Goal works as shown.
- Crash tests: per target at least 20 random sysrq crashes plus every
  failpoint once with `sysrq`, all recovered after reboot and identical to
  the uninterrupted rollback. Table in `docs/notes.md`.
- `rollback.sh` gives the same result as the binary in every `rb-script`
  case, on uutils (hg-sandbox) and GNU coreutils.
- `docs/rollback.md`, `docs/events.md` and `CLAUDE.md` are updated
  together; `docs/HANDOFF.md` is rewritten.

## Part 2b: beyond files

### 9. Path classes drive capture

- `log`, `runtime`, `shell-history` and `cache` become **record-only**.
  Their events still have `before` metadata and identity, but no content
  is copied and they have no `sha256`. A new field `record_only` holds the
  class name.
- **Package state is not cache** (D5): `/var/cache/debconf/**` (the
  debconf database) and `/var/lib/apt/extended_states` move to the
  `dpkg-db` class, restored together with the packages. This must land
  before `cache` becomes record-only. Audit `cache` and `runtime` for
  other paths that are really state (alternatives, ucf, `/var/lib/
  systemd`, `/run` state that outlives a reboot, ...) and list in
  `docs/path-classes.md` what was checked and the verdict for each.
- `app-data` is **excluded from capture by default**: record-only too,
  which implements invariant 6 as written ("recorded, never restored").
- **`final` of record-only paths** (decided at review stop 1): no content
  hash, only stat fields, identity and `record_only`; the class is taken
  from the path at session end. `show` then never reports them as "edited
  later". This removes most of the ~0.35 s `final` pass on apt runs
  (`pkgcache.bin`). Lands after the D5 moves and the cache/runtime audit.
- Their events are group-committed (D8). This changes the wording of
  invariant 1, so it needs approval. An event that also involves a
  restorable path (a rename between classes) is still synced, and the
  object's capture follows its restorable end.
- Measure, then record in `docs/notes.md` (from the phase 1 notes):
  - `apt-install.sh apache2 3` with `pkgcache.bin` and logs no longer
    copied;
  - `capture-fsync.sh` and `apt-install.sh` with the state dir on
    loop-mounted XFS and btrfs on hg-sandbox (only ext4 has been measured).

Scenario `classes-capture`: no blob for any record-only path, events still
present, `show` unchanged, rollback leaves those paths as they are.

As built (step 9):
- D5 moves landed first (debconf, `extended_states` -> `dpkg-db`). Audit
  verdicts in `docs/path-classes.md`; two changes beyond D5: project
  dependency lock files (`Cargo.lock`, `composer.lock`, ...) are `system`
  (the `*.lock` rule had made them runtime), and tree rules now come before
  name rules (a lock name inside `/var/cache` or `/var/log` takes the
  tree's class). Proposed, not done: ucf's state and
  `deb-systemd-helper-*` to `dpkg-db` (steps 10, 11); runtime
  configuration in `/run` restored while `boot_id` is unchanged (11, 13).
- Record-only capture is decided by `Handler.recordOnlyAt` from the object's path,
  with the exceptions in `docs/events.md` -> Record-only paths (nlink > 1,
  directories whose subtree may hold restorable paths, renames between
  classes, objects moved there from a restorable path).
- Found on the way: the planner judged a pre-session object by the path
  it was first seen at; a file edited after its directory moved from
  `/etc` into a never-restored tree was left as "cache". It now maps that
  path back through the session's renames (`model.zig` `unmovedBefore`);
  a file the session created beneath such a directory is removed by the
  same rule (it would be left in `/etc` once the directory is back).
- After the step 9 review (maintainer): an object capture copies at a
  never-restored path (moved there from a restorable path, other names,
  a directory whose subtree may hold restorable paths) keeps its hash in
  `final` (`recordOnlyAt` decides both), so a change after the session
  with the same size and mtime (`touch -r`) is a conflict
  (`classes-capture`, binary and `rollback.sh`); i/a flags at session end
  come from the session's `setattr` events. A move-back checks identity
  only, as for any moved object: a file the session only moved goes back
  with edits made after it, and rollback, `--dry-run` and `rollback.sh`
  say so on its move (`moved_only`, `rb-conflict`).
- Lock files as `system` and trees before names: kept (maintainer); the
  paths that changed class are listed in `docs/path-classes.md`.
- Ioctls: no file ioctls beyond step 1's list (reflink ioctls need a
  writable destination fd, whose open is captured: scenario `ficlone`);
  step 13 adds the route and interface ioctls as `net` events.
- D10 after the measurements: concurrent syncs are not needed for capture
  (with D8, ~150 ms of synced fsyncs per apache2 install: blobs, their
  directories and 18 events; `conc` would save ~40%, about 60 ms of
  10 s). The other half of D10, replacing the rollback's `syncfs`
  barriers, stays deferred.
- "`show` unchanged" holds for what is listed and where; a record-only
  file's detail is now its size before and after (`changed, 3B → 5B
  (content not copied)`) instead of line counts, and it is not counted as
  a saved original.
- D8 (group commit of record-only events) is on `main` since the
  maintainer approved the invariant 1 wording and the invariant 3 clause
  after step 9; both are in `CLAUDE.md`. Measured in `docs/notes.md` ->
  Record-only classes.

### 10. Packages

- **Snapshot.** The dpkg state before is the saved original of
  `/var/lib/dpkg/status` (it is always captured before dpkg replaces it).
  The state after is its `final` content. From the two, `src/pkg/dpkg.zig`
  computes the package diff (installed, removed, upgraded, downgraded,
  config-files). `show` gets the `packages:` line that phase 1 deferred,
  per step and in the header.
- **Rollback** (D5, recommended): restore the package files and the dpkg
  database together, as one unit, through the file rollback of step 3.
  Every old file of a changed package is already in the undo store,
  because dpkg renames each new file over the old one. Then verify with
  dpkg: `dpkg-query -W` equals the snapshot, `dpkg --verify` passes for
  every changed package, `dpkg --audit` is clean. No maintainer script
  runs, so no downgrade path has to be supported by the package. Their
  non-file side effects are handled by step 11 (units). Users and groups
  are files and are restored with them.
- **A package that cannot be restored as files** (an `uncaptured` file
  over `--max-copy-size`, a conflict on one of its paths): its files are
  restored as far as possible, the database is restored, then the package
  is reinstalled from the `.deb` cache (`dpkg -i`, a same-version
  reinstall, which Debian supports). If no `.deb` exists, it is reported
  with the command to repair it (`apt-get install --reinstall P=V`).
- **A conflict on `dpkg-db` itself** (packages changed after the session)
  stops package rollback even with `--force`. Overwriting the database
  would corrupt it for the later change. The report says to roll back the
  later change first.
- **`.deb` cache.** At session end, for each package that was removed,
  upgraded or downgraded, the old `.deb` is copied into `tx/<txid>/debs/`
  from `/var/cache/apt/archives` (matched by package, version,
  architecture and size, and verified with `dpkg-deb -f`). Otherwise,
  `apt-get download P=OLD` is tried with a timeout; otherwise the package
  is marked "no .deb" in `meta.json`. The cache is only needed for files
  that were not captured, so repacking from the undo store is pointless
  and not planned.
- `rollback.sh` does the same with `dpkg -i` from `debs/` for the
  fallback.
- **Maintainer scripts writing to app-data** (e.g. a postinst creating a
  database cluster): the rollback output names each one, "package X wrote
  to Y (app-data), not restored", attributing by the script's exec chain.
- **Processes still using replaced files.** After a package rollback,
  report processes that map (`/proc/<pid>/maps`) or hold open
  (`/proc/<pid>/fd`) a file the rollback replaced or removed, the way
  needrestart does. They are not restarted beyond step 11's rules.

Test package: `hostgraph-testpkg` gets versions 1.0 and 2.0 (built by
`test/e2e/pkg/build.sh`). They have a conffile, a systemd service (`sleep
infinity`) enabled and started through `deb-systemd-helper` and
`deb-systemd-invoke`, a system user created by `adduser`, and in 2.0 a
renamed file and one file over a lowered `--max-copy-size` (the `.deb`
path).

Scenarios: `rb-pkg-install`, `rb-pkg-upgrade` (1.0 → 2.0, back to 1.0,
conffile edited in the session too), `rb-pkg-remove` (purge with the
`.deb` in the archive cache), `rb-pkg-nodeb` (reported, nothing
corrupted), `rb-pkg-conflict` (an outside `dpkg -i` after the session).
Each one ends with `dpkg --audit` clean and the leak fingerprint's
package section identical.

### 11. systemd units

- **Snapshot** at session start and end when PID 1 is systemd:
  `systemctl list-unit-files` (enablement) and `systemctl list-units
  --all` (active state), as `systemd-before.txt` and `systemd-after.txt`
  in the tx dir. The cost is measured and recorded.
- **Rollback, in order:**
  1. stop units that are active now and that rollback removes or that
     were inactive before the session (so a unit the session started
     cannot re-add firewall rules after they are restored);
  2. network kernel state (step 13), before any file step and before any
     service starts or restarts: in the lockout case, connectivity comes
     back first;
  3. file steps;
  4. `systemctl daemon-reload` if a unit file, drop-in or
     `/etc/systemd/*.conf` changed;
  5. enablement back to the snapshot: the files restore what the session
     did itself, and `systemctl enable|disable|mask|unmask` restores what
     PID 1 did for a `systemctl` the session ran (D6);
  6. start units that were active before and are not now;
  7. restart **affected** units that are active, where affected means
     their unit file or drop-in changed, a file of their package was
     restored, or a restored path appears in their `ExecStart*`,
     `EnvironmentFile` or `*Directory=` settings.

  Each unit is printed with its reason. `--no-units` skips steps 1, 5, 6
  and 7 and lists what it skipped.
- A unit that fails to start or restart is reported (exit 4). Health
  checks are phase 3.

Scenarios `rb-units`: enable/disable/mask through `systemctl` (PID 1
writes the symlinks), start/stop, a changed drop-in, the test package's
service after an install and after an upgrade.

### 12. sysctl

- Writes opened under `/proc/sys` (they are `uncaptured` today, as a
  pseudo-fs) become op `sysctl` with `key` (dotted name) and
  `value_before` (the file's text, capped at 4 KiB). They are synced, as
  originals are. `final` records the value at the end.
- `sysctl -a` is snapshotted at session start and end, minus the volatile
  keys of `fingerprint.ignore`, for changes made outside the tree (e.g. a
  `systemctl restart systemd-sysctl`; D6).
- Rollback writes the old value when the current one equals the end value
  (otherwise it is a conflict). `/etc/sysctl.d` files are ordinary files.
  After a reboot, runtime values are left to `systemd-sysctl` reading the
  restored files, so the boot unit runs `Before=systemd-sysctl.service`.
- `/sys` writes stay `uncaptured` (reported).

Scenario `rb-sysctl`: `sysctl -w`, `echo > /proc/sys/...`, a file in
`/etc/sysctl.d` with `sysctl --system`, all rolled back; leak fingerprint
sysctl section identical.

### 13. Network kernel state: firewall and routes

Today none of this is captured: a session that runs `ufw enable` leaves no
trace in the log beyond the files ufw writes, and a rollback could not
restore the rules it loaded.

**Snapshot** at session start (before the root process starts) and at
session end, into `tx/<txid>/net/`, of the supervisor's network namespace:

- `nft list ruleset` (nf_tables: native nft, and iptables-nft and ufw on
  current Ubuntu and Debian);
- `iptables-legacy-save` and `ip6tables-legacy-save` when the legacy
  tables are in use (`/proc/net/ip_tables_names` not empty);
- `ipset save`, when ipset is installed;
- `ip -j` for `link`, `addr`, `rule` (`-4` and `-6`), and `route show
  table all` (`-4` and `-6`).

A tool that is missing means that part is not snapshotted. `meta.json`
`net` says which parts exist, and `show` and `rollback` say what was not
covered. Record on each matrix machine which tools exist by default
(`docs/notes.md`). Measure the snapshot cost, including on a host with a
large docker ruleset, and record it.

**Attribution events** (the supervisor, D9 extended):

- `socket(AF_NETLINK, *, NETLINK_NETFILTER | NETLINK_ROUTE)`. The filter
  matches these non-pointer arguments, so other sockets never reach the
  supervisor. The event is op `net` with `via` (`netlink-netfilter`,
  `netlink-route`), at most one per process and protocol: glibc's
  `getaddrinfo` opens `NETLINK_ROUTE` for every lookup, so opening the
  socket is not a change by itself.
- `setsockopt` at the `IPPROTO_IP`/`IPPROTO_IPV6` level with the
  iptables-legacy replace options (`via: "iptables-legacy"`). Legacy
  iptables does not use netlink.
- `ioctl` with the route and interface requests (`SIOCADDRT`,
  `SIOCDELRT`, `SIOCSIF*`: `route`, `ifconfig` and other net-tools), as
  op `net` with `via: "ioctl"` and the request's name, for attribution
  only; the network snapshot covers the state itself (maintainer, after
  step 9). No other ioctls are added (`docs/events.md` -> ioctl).
- Group-committed: no original is involved.

**Diff at session end** (`src/net/`), three snapshots (start S, end E,
and at rollback time the current state N), per object:

- nf_tables: per table, chain (its rules in order, and the base chain's
  hook, priority and policy) and named set;
- legacy: per table and chain;
- ipset: per set, element by element;
- routing: per route (table, destination, metric), rule, address and link
  attribute (up/down, MTU; links the session created).

Each object that differs between S and E becomes a `netstate` event
(object, change, before and after text in `net/`). The event names the
step it is attributed to:

- **exact** where the kernel says who made the change. nf_tables
  generation messages carry the changing process (D11): the supervisor
  listens to them during the session, and a change by a process outside
  the session's cgroup (docker, kube-proxy, fail2ban) is not the
  session's. The pid in each `NFT_MSG_NEWGEN` is matched against the
  session pids the supervisor already knows (from its exec and
  notification events, and the cgroup's members at that moment), never
  by reading `/proc/<pid>/cgroup` later: the `iptables` process is
  usually gone by then and its pid may be reused. A `/proc` lookup is
  only a fallback, and such attributions are marked as such. Check
  whether `NFTA_GEN_PROC_PID` exists on 5.15; runtime-detected.
- otherwise **by step**: the steps that ran `ufw`, `iptables*`, `nft`,
  `ip` or `ipset`, or that have a `net` event. One candidate is
  attributed; several are listed; with none, the change is `external` and
  never restored.

`show` prints firewall and routing changes per table and chain in the
step they are attributed to (see the Goal), and `show --json` has them.

**Rollback** restores only the objects the session changed, and only when
N still equals E for that object:

- **nf_tables**: one `nft -f` file, which is one kernel transaction: for
  each restored chain `flush chain` and its rules from S, or `add`/`delete
  chain` for chains the session removed or created, the base chain's
  policy, and set elements. A table is replaced as a whole only if the
  session created or deleted it.
- **legacy**: `iptables-legacy-restore --noflush` per table (one `COMMIT`,
  atomic per table), flushing and refilling only the changed chains.
- **ipset**: element-level inverse delta (remove what the session added,
  add back what it removed); elements added by others stay.
- **routes, rules, addresses, links**: `ip -batch`, inverse deltas in
  dependency order (links, addresses, routes, rules). Not atomic (rtnetlink
  has no transactions); say so in the output. Physical links the session
  deleted cannot be recreated: reported.
- **Conflict** when N differs from E for an object the session changed,
  e.g. docker added a rule to a chain ufw also changed. As with files, this
  stops the rollback by default (D4); `--force` overwrites that chain.
- **Order** (step 11): after stopping units, before files and before any
  service is started or restarted.
- **After a reboot** the kernel state is gone and comes back from files
  (`/etc/ufw`, `/etc/nftables.conf`, `/etc/iptables/rules.v*`, netplan).
  `recover` therefore skips network steps when `boot_id` differs, and
  reports that; the boot unit runs before `network-pre.target`, so the
  restored files are what the network services load.
- **`rollback.sh`** applies the same `nft -f`, `*-restore` and `ip -batch`
  files from `net/`, after the same three-way check (it compares the
  current object text with E). `nft`, `iptables` and `ip` join the
  script's tool list where the snapshot used them.

**Leak check**: `fingerprint.sh` gets a network section (`nft list
ruleset`, legacy saves, `ipset save`, routes and rules, with volatile
counters stripped), so a leaked rule fails the run.

**Test machines**: `provision.sh` installs `nftables`, `iptables`, `ipset`
and `ufw` (left disabled) on every role (approved for the existing
machines).

Scenarios. They change the firewall of a machine reached over SSH, which
is risky work under `CLAUDE.md` → Testing. Approved: run them first on
hg-deb13 only, then the other targets, and tell the maintainer before the
first run (they will be at the provider's console). Each one first arms a safety net outside the session
(`systemd-run --on-active=120` that flushes back to the start state),
which it cancels on success. Each ends with the network section of the
fingerprint equal to the start.

- `rb-net-ufw`: `ufw default deny incoming && ufw --force enable` without
  allowing SSH; existing connections survive, a new SSH connection from
  the Mac fails; rollback; a new connection works; `/etc/ufw` restored.
- `rb-net-iptables`: `iptables -A INPUT ...` and `-N` of a new chain with
  a jump to it, directly; rollback removes exactly those.
- `rb-net-concurrent`: a rule added to another chain of the same table by
  a process outside the session, during and after the session, survives
  the rollback; the same rule added to a chain the session changed is a
  conflict (exit 3, nothing changed).
- `rb-net-ipset`: the session adds a set and entries, a fail2ban-like
  helper outside the session adds an entry to a set the session also
  changed; after rollback only the helper's entry remains.
- `rb-net-route`: `ip link add` dummy, `ip addr add`, `ip route add` in a
  test table, `ip rule add`; rollback removes them in order.

**Decided with the maintainer during step 13** (after step 12):

- `net.*` kernel parameters roll back with the network state (after the
  unit stops, after firewall, links, addresses and routes, before the
  file steps), not last with the other keys: they can cut access like
  firewall rules. Conflicts are still checked before any change; at the
  end the `net.*` keys are read again and a value a restart changed is
  reported (exit 4). Nothing is written after a reboot.
- `provision.sh` installs `nftables` on Debian 13 (absent by default);
  at least one scenario runs with `nft` hidden from PATH (iptables-nft
  only), so the default Debian 13 case stays covered.
- `iptables-nft` creates the `filter` table on first use and removing
  its rules leaves it; without `nft` no tool deletes a table. The binary
  removes it over netlink; for `rollback.sh` it is a documented limit.
- Firewall/route runs: always behind a safety net that heals a lockout
  by itself (restore the saved ruleset and routes, disable ufw, reboot as
  the last stage); on hg-deb13 without an agreed time. An agreed time,
  waited for to the minute, only before the lockout Goal (SSH cut on
  purpose) and before the first firewall run on each other target. Until
  then the firewall scenarios skip on those targets.

### 14. Risk-zone pre-copy (measure, then propose)

Daemons acting for the session write outside its process tree (PID 1 for
`systemctl enable`, hostnamed, timedated, ...). A pre-copy of `/etc` at
session start gives their changes an original.

Measure first, and implement only after the maintainer's OK:

- the size and file count of `/etc` on each matrix machine, and after an
  apache2 install;
- the cost at session start of a manifest only (path, identity, ctime,
  metadata, hash), of the manifest plus one blob per file (fsyncs issued
  concurrently), and of the manifest plus a single pax tar (`risk/etc.tar`,
  one fsync, readable with `tar --xattrs` without Hostgraph);
- the cost at session end of walking `/etc` again and diffing.

Then propose the format, a size cap per file, and whether it is on by
default (`--risk-zone PATH`, repeatable, default `/etc`), with the numbers.
`docs/notes.md`.

Once approved:

- At session end, every risk-zone path that differs from the manifest and
  has no session event becomes an `external` event (`before` from the
  pre-copy, `final` state).
- It is attributed to a step when its ctime falls inside a step that ran a
  daemon client (the same detection as `show`'s `(executed by systemd)`).
- Rollback restores attributed ones and reports the rest (D6).

Scenario `rb-external`: `systemctl enable` (PID 1 writes in `/etc`) rolled
back; an unrelated write to `/etc/hostgraph-test/` by a process outside the
session during the session is reported, not restored.

### 15. Crash tests, part 2

Re-run step 6 with a workload that also installs and upgrades
`hostgraph-testpkg`, enables its unit, and adds nft rules and routes in
test tables (so network steps are interrupted too; after a reboot they are
expected to be skipped). Recovery is checked after the
late unit has run as well: dpkg state, units and files identical to the
uninterrupted rollback.

### Done when (2b)

- `test/remote.sh all` passes on all four targets with clean leak checks,
  including every scenario of 2b.
- The 2b Goal works on hg-sandbox, hg-u24@default, hg-u24@5.15 and
  hg-deb13: after `apt-get install -y apache2` in a session and its
  rollback, `fingerprint.sh` equals the output before the install, no
  apache2 process runs and port 80 is free. The rollback's duration is
  recorded.
- The `hostgraph-testpkg` 1.0 → 2.0 upgrade rolls back to 1.0 on all
  targets.
- The lockout Goal works on all targets: after rollback a new SSH
  connection succeeds, and rules added outside the session survive.
- Crash tests part 2 pass (same counts as 2a).
- Measurements (record-only, XFS/btrfs, network snapshot, risk zone) and
  the approved risk-zone proposal are in `docs/notes.md`.
- Docs as in step 8, plus `docs/path-classes.md` (capture policy now in
  effect), `docs/events.md` (`net`, `netstate`, `sysctl`, `external`), and
  `CLAUDE.md` (the phase 2 roadmap row gains network state; the rollback
  order and the `rollback.sh` tool list); `docs/HANDOFF.md` rewritten.

## Code layout (proposal)

```
src/cmd/rollback.zig         rollback, recover: options, refusals, lock, output
src/rollback/model.zig       forward replay by object identity (pure)
src/rollback/plan.zig        reverse replay -> conditional steps, conflicts (pure)
src/rollback/exec.zig        preconditions, actions, durability, rollback transaction
src/rollback/verify.zig      compare the host with the target state
src/rollback/script.zig      plan -> rollback.sh (pure, golden tests)
src/rollback/unit.zig        boot units (text generated from the binary path)
src/capture/meta.zig         full metadata: read for capture, apply for rollback
src/capture/final.zig        end-of-session `final` and `identity` resolution
src/capture/sysctl.zig       /proc/sys captures (2b)
src/capture/riskzone.zig     pre-copy and end diff (2b, after approval)
src/pkg/dpkg.zig             status parsing, package diff, .deb cache (2b)
src/net/snapshot.zig         nft/legacy/ipset/ip snapshots, nft generation listener (2b)
src/net/diff.zig             per-object three-way diff, attribution (pure, 2b)
src/net/restore.zig          nft -f, *-restore and ip -batch files (2b)
src/units/systemd.zig        snapshots, affected units, unit actions (2b)
docs/rollback.md
test/e2e/scenarios/rb-*.sh
test/crash/rollback-crash.sh
test/crash/workload.sh
```

`src/view/model.zig` keeps its path-based replay for `show` in this phase.
Moving `show` onto the rollback model is worth doing later, but not here.

## Decisions (approved)

- **D1. End state as `final` events.** `events.jsonl` is append-only, so
  the `after` field can never be filled in: `final` events are appended at
  session end; `after` stays null and is documented as unused.
  `CLAUDE.md` → Event model changes accordingly.
- **D2. Checkpoints start a new capture interval**, plus `held` events for
  files open for writing at a checkpoint. The session original of a path
  is its first `before` in the log. The capture lands in step 1 (it cannot
  be recovered later); `--to` execution comes last in 2a (step 7), after
  full rollback and the crash tests pass.
- **D3. A rollback is a transaction** whose log is the WAL and which
  captures what it overwrites, so a rollback can itself be rolled back.
- **D4. Conflicts stop a user-run rollback** before any change (exit 3),
  with `--skip-conflicts` and `--force`. For crashed transactions (no
  `final`), conflicts are judged by identity and by ctime after the last
  logged event. Unattended rollbacks (phase 3) behave differently; see
  `docs/notes.md` → "For phase 3".
- **D5. Packages are rolled back as files plus the dpkg database**, as one
  unit, verified with dpkg; no maintainer script runs. A package file
  whose original was not saved is taken from the package's kept `.deb`
  (the member alone, written as a file step; no `dpkg -i`: D24,
  `docs/notes.md`). With the additions in step 10: debconf and
  apt's `extended_states` are package state, app-data written by
  maintainer scripts is named, and processes still using replaced files
  are reported.
- **D6. Changes outside the session's tree during the session** are
  restored only when attributed to a step that ran a daemon client;
  otherwise reported.
- **D7. Boot units** are installed by the first rollback (idempotent,
  reported); `provision.sh` installs them on test machines.
- **D8. Invariant 1 for never-restored classes**: events that touch only
  record-only paths are group-committed; anything that also touches a
  restorable path is synced. `CLAUDE.md`'s invariant 1 is reworded when
  that code lands (step 9). Done: approved and in `CLAUDE.md`.
- **D9. New notified syscalls**: the `utime*` family and `ioctl` filtered
  to `FS_IOC_SETFLAGS`/`FS_IOC_FSSETXATTR`; cost measured in step 1.
  Extended at review stop 1: the record-only ioctls of step 1 are
  notified too and recorded as `uncaptured` with the ioctl's name and the
  fd's filesystem type, only when the fd is on that filesystem (request
  numbers are not unique across drivers), never denied. Rollback lists the
  steps that ran them as not covered, like `modprobe` and `mount`.
- **D10. Concurrent syncs** are not in phase 2; revisit after step 9's
  measurements. Revisited for capture: not needed (with D8, ~150 ms of
  synced fsyncs per apache2 install; concurrency would save ~60 ms). The
  `syncfs` barrier replacement below stays deferred. Also deferred here: the binary's rollback batches use
  `syncfs` barriers (step 6), which flush every dirty page of each
  filesystem involved, other processes' too; on a busy host one barrier
  can take seconds. The replacement is fsync of exactly the files and
  directories a batch wrote, issued concurrently (`docs/rollback.md` →
  Why `syncfs`).
- **D11. Exact attribution of nf_tables changes** from the generation
  messages, matched against the session pids the supervisor already
  knows (step 13).

Approvals for risky work: `provision.sh` on the existing machines
(installing `nftables`, `iptables`, `ipset`, `ufw` disabled); the sysrq
crash tests; the firewall scenarios, first on hg-deb13 only, then the
other targets. Tell the maintainer before the first firewall run (they
will be at the provider's console).

`CLAUDE.md` (roadmap row with network state, invariant 1 per D8, event
model per D1) is updated when the corresponding code lands.

## Report back

For each part:

- what works, with the matrix table and the crash test table;
- rollback times (Goal sessions, apache2) and the capture cost of the new
  fields and syscalls;
- the risk-zone numbers and proposal (2b);
- what surprised you: kernels, filesystems, dpkg, systemd, uutils in
  `rollback.sh`;
- anything in `CLAUDE.md` that is now wrong.

## Report (part 2a)

Part 2a (steps 1–8: files, directories, links and their metadata) is
done. Part 2b (steps 9–15) has not started. Operators' documentation:
`docs/rollback.md`; formats: `docs/events.md`; measurements and gaps:
`docs/notes.md`.

### "Done when (2a)", item by item

| Item | Status | Where it is shown |
|---|---|---|
| `test/remote.sh all` on the four targets, leak checks clean, every scenario above | met | `docs/notes.md` → hg-sandbox → "End of phase 2a" (table below). Every scenario named in steps 1–8 exists in `test/e2e/scenarios/` and runs in it |
| The 2a Goal works as shown | met, deviations below | `test/e2e/goal-2a.py` on hg-sandbox; real output in `docs/phases/goal-2a-transcript.txt` |
| Crash tests: per target ≥ 20 random sysrq crashes + every failpoint once with sysrq, all recovered and identical | met: 26 recovered and identical per target (6 failpoints + 20 random), plus 3 without the binary, run on the final rollback code | `docs/notes.md` → Rollback crash test at the end of phase 2a (this run), and the step 6, 7 sections; table below |
| `rollback.sh` = binary in every `rb-script` case, on uutils (hg-sandbox) and GNU coreutils | met | `rb-script` passes on hg-sandbox (uutils 0.10) and on hg-u24 and hg-deb13 (GNU coreutils) in every matrix run |
| `docs/rollback.md`, `docs/events.md`, `CLAUDE.md` updated together; HANDOFF rewritten | met | `docs/rollback.md` (every section; Chains and Limits for the `end_ns` window), `docs/events.md` (rollback transactions, `completed` with `end_ns`), `CLAUDE.md` (the parts listed under CLAUDE.md below), `docs/HANDOFF.md` |

Goal deviations, all in the transcript (the first run wrote the ACL
with `hg-testhelper`; after the review `provision.sh` installs `acl`
and the transcript is from a run with `setfacl` as written):
- The conflict and `rollback.sh` cases need the session not yet rolled
  back, so the script runs the same session three times: 1. `--dry-run`,
  `--to`, the full rollback, the second one; 2. the conflict, then
  `--force`; 3. `rollback.sh` with no binary.
- "The binary deleted": the copy the session used is deleted; the real
  build (`/root/hostgraph/zig-out/bin/hostgraph`) is moved out of PATH
  for part 3 and put back after it, and `find /` shows no other
  `hostgraph` binary. Deleting the build would also break the boot unit,
  which points at it.
- `--dry-run` prints a `limits:` block that the Goal text predates
  (step 8). `--to` prints `installed hostgraph-recover.service` once,
  because the session's binary is a copy (the unit follows the binary
  that ran a rollback; the script points it back at the end).
- Times are UTC (the sandbox's zone), and seq numbers differ: the
  checkpoint is seq 23, not 9, because `cd` and the bash hooks come
  first.

### What works

- **Rollback of files** as a reverse replay of the event log into
  conditional steps (`docs/rollback.md` → The plan): restore, recreate,
  atomic replace, move back, exchange back, remove, unlink, directory
  times, `i`/`a` flags; full metadata (owner, mode, every xattr incl.
  ACLs and `security.*`, inode flags, xflags, times but ctime).
- **Conflicts** stop the rollback before any change (exit 3);
  `--skip-conflicts`, `--force` (what it overwrites is saved). Crashed
  sessions are judged by identity and ctime.
- **The rollback is a transaction** (D3): its log is the WAL, batched
  (up to 256 independent steps per sync barrier), with `final` events,
  so it can be shown, resumed and rolled back itself.
- **Resume after a crash**: `hostgraph recover`, the boot unit before
  `sysinit.target`, or the same command again; without the binary the
  boot unit runs `rollback.sh --pending`.
- **`rollback.sh`** per session (POSIX sh, coreutils), same result as
  the binary.
- **Checkpoints and `--to`** (D2), chains of rollbacks further back,
  also after `rollback.sh` finished one (step 8, rebuilt from the plan).
- **Hard links** broken by a rename-over come back as one inode when an
  unchanged name in the same directory holds the original.

Matrix at the end of 2a (`test/remote.sh all`):

```
target           kernel                      pass fail skip  leak          time
hg-sandbox       7.0.0-38-generic              66    0    0  clean        3m29s
hg-u24@default   6.8.0-151-generic             64    0    2  clean        2m11s
hg-u24@5.15      5.15.227-0515227-generic      63    0    3  clean        2m34s
hg-deb13         6.12.118+deb13-cloud-amd64    64    0    2  clean        2m08s
```

Skips: `xattrat` and `file-setattr` where the kernel lacks the syscalls
(6.8, 6.12, 5.15), `landlock` on ABI 1 (5.15).

Crash tests (sysrq b, no sync; each iteration recovered at boot and
compared with an uninterrupted rollback; `docs/notes.md` has the runs,
logs and per-iteration times):

```
target         failpoint random recovered identical reruns ended-first nobin nobin-rec nobin-ident unreachable chained fail
hg-sandbox             6     25        26        31      4           1     3         3           3           0       0    0
hg-u24@default         6     22        26        28      1           1     3         3           3           0       0    0
hg-u24@5.15            6     25        26        31      3           2     3         3           3           0       0    0
hg-deb13               6     21        26        27      1           0     3         3           3           0       0    0
```

Each target: the 6 failpoints (after-wal, after-temp-write,
after-rename, before-rb-done, after-end-times, before-pending-removal)
and 20 random crashes recovered by the boot unit, every one identical
to the uninterrupted rollback. "random" counts every random crash: those
that hit before the rollback was durably started (reruns) or after it
ended (ended-first) recover nothing, so another one followed; their
host was identical too. nobin: 3 more per target with the binary
removed, finished by `rollback.sh --pending` from the boot unit, all
identical. Boot unit time for a crashed 3373-step rollback: 2.2–7.0 s
with the binary (`before-pending-removal`, 0.1 s, only removes the
marker and is left out) (random: mean 4.6–4.9 s), 69–138 s with `rollback.sh`.
With `CRASH_TO=1` (`--to 1` crashed, then the full rollback chained
on it): 3 nobin crashes per target, 12/12 recovered, identical and
chained ok. Logs: `test/crash/logs/` (not in git), runs listed in
`docs/notes.md`.

The `end_ns` window on a small plan, where the script's last change is
only milliseconds before its end: `rb-checkpoint` (a full rollback
chained on a `--to` that `rollback.sh --pending` finished, a plan of a
few steps) passed 20 times in a row on hg-deb13 (4 ms ticks, a 13 ms
window): no false conflict.

### Rollback times

- **Goal session** (hg-sandbox, `goal-2a.py`; real output in
  `docs/phases/goal-2a-transcript.txt`): `--to "port changed"` 0.193 s
  (8 actions), the full rollback after it 0.051 s (2 actions), the
  second rollback changes nothing and makes no transaction; `--force`
  over the conflict 0.087 s (8 actions); `rollback.sh` with no binary
  0.476 s wall clock (8 actions). Times from `meta.json` start/end; the
  shell sessions themselves took 0.14–0.16 s (typing is scripted).
- **Crash workload, full rollback** (3373 steps: 2000 originals written,
  550 removed, 300 renamed, 11 directory renames, xattrs, flags, 310
  created): binary 2.61–3.01 s on the four targets in the final crash
  run (step 6's per-step write-ahead took 33–37 s; batches made it
  8–13x faster); the session itself 27–30 s. After a crash the boot
  unit finishes it in 4.6–4.9 s on average (at most 7.0 s), or in
  69–138 s with `rollback.sh --pending` (no binary; hg-sandbox slowest:
  uutils). `rollback.sh` reads one path per program in its first pass;
  a full uninterrupted run took 140–228 s at step 6.
- **Crash workload, `--to 1`** (1778 steps): 1.70–1.97 s.
- **apache2**: a package rollback is 2b (step 10); not measured.
- **Capture cost of step 1's fields and syscalls** (`apt-install.sh
  apache2 3`, `--fsync group`): +23–28% over an unsupervised install
  (was +15–20% before step 1), about 0.3–0.8 s per install: half the
  `final` pass (hashing 72–76 MB, mostly `pkgcache.bin`, which step 9
  stops copying), half the extra notifications (~810 `utimes` from
  dpkg). `docs/notes.md` → Cost of the rollback data.
- **Risk zone**: 2b (step 14).

### What surprised

Kernels:
- File timestamps lag the realtime clock: mtime/ctime come from the
  coarse clock, up to ~6.5 ms behind on 6.12 (4 ms ticks), ~2 ms on 7.0
  (multigrain timestamps make it exact once a time was read). So ctime
  cannot order a change against a logged timestamp closer than two
  ticks; crashed sessions and the rebuilt state after `rollback.sh` use
  a 3-tick + 1 ms window, erring toward conflict.
- Immutable and append-only files: an append-only file cannot be renamed
  or replaced, and an immutable file's other flags cannot change (EPERM),
  so flags are cleared before and set after everything else.
- `struct file_attr` is 24 bytes (7.0); 16 or 20 give EINVAL.

Filesystems:
- btrfs: a file's `st_dev` never matches mountinfo's `major:minor`, not
  even in the top-level subvolume; every subvolume has its own. And
  `dev_t` is not stable across reboots anyway. Identities are mapped
  through UUID + subvolume id (`meta.json` `filesystems`).
- ext4 with `syncfs` barriers: fast here, but a barrier flushes every
  dirty page of the filesystem, other processes' too (D10, deferred).

Hostgraph's own design, found by tests:
- A WAL event is intent, not fact: the first resume took a logged
  rename that never happened for done (`rb-resume`, after-wal).
- Directory times: the rollback's own temp files change the mtime of
  directories the session never touched (9 of 14 scenarios failed on it
  once directory mtimes were in the fingerprint), hence the end pass.
- The planner put back an object with two names in the log under one
  name only (step 8, unit test); a rename with no `before` showed as
  "+ new" in `show` (rollback logs).
- The crash harness armed failpoints at steps already done (where they
  never fire), and `after-end-times` was missing from its sysrq list
  until step 8: "every failpoint once with sysrq" was not true before.
- The boot unit is (re)installed pointing at whichever binary ran the
  rollback; a copy deleted later leaves the unit to fall back to
  `rollback.sh` (works, but slower). Documented; `recover
  --install-unit` points it back.

dpkg: nothing new in 2a (packages are 2b); dpkg creates directories as
`<dir>.dpkg-new` and renames them (phase 1).

systemd: the boot unit must run before `sysinit.target` with no start
timeout, or services read a half-restored `/etc`; `ConditionKernelCommandLine=!hostgraph.norecover`
gives the operator a way out for one boot.

uutils (Ubuntu 26.04) in `rollback.sh`:
- `stat %.9Y` goes through a float and loses nanoseconds (`%y` is exact);
- `sort -t=` means an empty separator;
- `sync` and `mkfifo` reject non-UTF-8 arguments;
- its multi-call binary starts slower than GNU's programs: the same
  `rollback.sh` takes 228 s there vs 140–152 s on GNU coreutils.
- And dash: every program it starts costs more the more variables the
  shell holds (3 ms with none, 14 ms with 100 000), so the plan's data
  are functions.

### CLAUDE.md

Was wrong, fixed in step 8 and with this report:
- **Transaction directory** listed only the session's files: rollback
  transactions (`kind: "rollback"`, `undo/`, their own `rollback.sh`),
  `completed`, and the rollback lock are added; the lock is per state
  dir, not per host.
- **Invariant 5** said only "recorded in a WAL": now the rollback
  transaction's log (D3), conditional steps, the pending marker, the
  boot unit (one unit, `hostgraph-recover.service`, also the fallback to
  `rollback.sh`), `rollback.sh` idempotent without a log.
- **Invariant 1** did not cover rollback transactions: added (D3).
- **"Phase 2 direction (decided, not implemented)"**: implemented for
  files; the bullets "regenerable paths never copied" and "`cache`
  originals not copied" stated as fact what step 9 will do (caches are
  copied today, only not restored): marked.
- **Commands**: rollback exit 4; crash test `CRASH_FAILPOINTS` and the
  per-run log directories; `goal-2a.py`.
- **Pitfalls** added: `chown` clears setuid/setgid and capabilities,
  `dev_t` not stable across reboots, atomic replace vs in place (and
  hard links).
- **Code layout**: `exec.zig` (link, end state), `cmd/rollback.zig`
  (chains), `docs/rollback.md`, `cases/rb-hardlink.sh`.

Still pending, not wrong yet:
- invariant 1's wording per D8 (record-only classes group-committed)
  lands with step 9; the roadmap row gets network state with step 13;
- **invariant 6** says application data is "excluded by default":
  true for rollback (recorded, never restored), but capture still copies
  its originals (`copy_original = true`); step 9 decides whether that
  stays, and the wording follows.

Fixed after the review: **Testing**, **Commands** and the code layout
said code and git live on the maintainer's Mac and the crash test runs
"from the Mac"; the main copy is now the clone `/home/dev/hostgraph` on
the driver server (no remote, nothing pushed yet), and builds, the
matrix and the crash test run from there.
