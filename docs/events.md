# Event log format (schema v1)

`/var/lib/hostgraph/tx/<txid>/events.jsonl`: one JSON object per line,
append-only. This file is part of the rollback contract (invariant 4): a human
with `jq` and coreutils must be able to read it without Hostgraph.

## Transaction directory

```
tx/<txid>/
  meta.json        written at start (status "running"; a `try` "arming" first), rewritten
                   atomically at the end; the directory appears with it (below)
  events.jsonl     mode 0600
  undo/ab/ab3f...  original contents, named by sha256, mode 0600, never hardlinks
                   (also the end content of /var/lib/dpkg/status, see End state)
  debs/            sessions that changed packages only: the .deb of each package
                   whose files were not all saved, in the version before the
                   session (meta.json `packages.debs`): a hard link of the file
                   in apt's cache, else a copy
  members/<sha256> a rollback's staging of package files from debs/ (D24):
                   the bytes of a member, named by their sha256, mode 0600,
                   synced; written by the rollback (binary or rollback.sh)
  shellrc          bash sessions only: the rcfile with the prompt marker and step hooks
  systemd-before.txt  the units' state at the start (PID 1 is systemd only): written
                   and synced before the command starts; also in rollback
                   transactions, before their first unit action
  systemd-after.txt   the same at the end (before the `final` events), when there is
                   a before; in rollback transactions after their last unit action
  systemd-cp-N.txt    at checkpoint N (before its event), the state `--to N` goes back to
  systemd-left.txt, sysctl-left.txt, net/left.txt  the same three right before the
                   `left` event (a session whose command leaves processes running)
  sysctl-before.txt   kernel parameters (/proc/sys) at the start, synced before the
                   command starts; sysctl-after.txt at the end (before the `final`
                   events); sysctl-cp-N.txt at checkpoint N. Sessions only: a
                   rollback logs each value it writes (op `sysctl`)
  net/before.txt   network kernel state at the start (firewall, links, addresses,
                   routes, rules), synced before the command starts; net/after.txt
                   at the end (before the `final` events), net/cp-N.txt at
                   checkpoint N. In rollback transactions: net/before.txt synced
                   before its first network action, net/after.txt after its
                   last, net/action-N.txt the input of network action N
  rollback.sh      mode 0700, written after meta.json at session end (`rollback TX
                   --script` rewrites it): the rollback plan as POSIX sh, reading
                   only `undo/` (invariant 4). Not part of the log: regenerated
                   from it, never read by Hostgraph. In a rollback transaction
                   whose plan is not the session's (`--to`, or a full rollback
                   after one): that plan, with `BLOBS=../<session txid>` (the
                   session's `undo/`), written before its pending marker
  rollback-to-N.sh sessions only, one per checkpoint N, written with rollback.sh:
                   the plan of `rollback --to N`; `rollback.sh --to N|LABEL`
                   runs it
  risk/            sessions only (phase 2 step 14): the risk-zone pre-copy, one
                   set per zone n (`--risk-zone`, default /etc), written by a
                   child of the supervisor while the other start snapshots are
                   taken, all synced before the command starts (see Risk zone):
    n.manifest.jsonl  one line per entry of the zone
    n.tar          a pax tar of the entries' content (mode 0600); deleted at
                   session end (what was needed is in undo/ then), kept by a
                   crashed session
    n.done         one JSON line: the summary (`meta.json` `risk_zone`) or
                   `error`
  end_state        sessions: what is known about the session's end (E, per
                   object what the session left or that a change is not its
                   own, directory times), added to by the supervisor, a
                   rollback and rollback.sh (see The session's end state)
  from.jsonl       rollback transactions that follow another rollback of the
                   session: where that one left every object of the session's
                   log, one line each (`docs/rollback.md` -> Chains); durable
                   before the pending marker
  try.jsonl        a `try` only: its record (The record of a `try`)
  checks           a `try` only: its health checks and the ssh ports at the start,
                   durable before the armed marker (`docs/try.md` -> Health
                   checks)
  decision         a `try` only: how it was decided, made once (`docs/try.md` ->
                   The decision)
  deferred         a `try` only: why its rollback waits (`docs/try.md` -> The
                   backstop units)
  end_snapshots    sessions whose supervisor died: who took the end snapshots (The
                   record of a `try`)
  stopped          a rollback stopped what the session left running: its txid
  rollback-started a rollback started while the supervisor was still in session
                   end: cancels the .deb downloads
  keeping          rollback transactions only: its end still keeps .debs (its pid)
  completed        rollback transactions only: written by that rollback's own
                   `rollback.sh` (`--pending`, or run by hand) when it finished a
                   rollback the binary did not (see Resuming)
  needs_person     rollback transactions only: a pending run (`rollback.sh
                   --pending`, `recover --boot`, `recover --late`) stopped; the
                   marker removed, or kept for `reason=reboot` (see Resuming)
  early            rollback transactions only: the boot split's early part's
                   attempt (see Resuming)
  files_done       rollback transactions only: the early part's file plan ran
                   to its end in this boot (see Resuming)
  stepped          rollback transactions only: the last boot in which it
                   changed a file, link or package (see Resuming)
  rebooted         rollback transactions only: the boots its reboots were
                   requested in, at most two (see Resuming)
```

The `systemd-*.txt` files are text, one item per line (`src/units/systemd.zig`):
the header `hostgraph systemd snapshot 1`, then `unit NAME LOAD ACTIVE SUB`
for every unit `systemctl list-units --all` shows (with `LC_ALL=C`; ACTIVE is
`activating` for one that is down while `list-jobs` has a start of it), and
`link PATH<TAB>TARGET` for every symlink in `/etc/systemd/system` and
`/run/systemd/system`, top level and in `*.wants`, `*.requires`,
`*.upholds`. Rollback reads them (`docs/rollback.md` -> Units); a missing
or unreadable file means units are not rolled back, and says so.

The `sysctl-*.txt` files (`src/sysctl/sysctl.zig`): the header
`hostgraph sysctl snapshot 1`, then `PATH<TAB>VALUE` per readable key,
sorted, PATH relative to `/proc/sys` (`vm/swappiness`), the value with
its trailing newline removed and `\`, newline and tab escaped as `\\`,
`\n`, `\t`. Left out: write-only keys, values over 4 KiB,
`fs/binfmt_misc`, names with a tab, newline or backslash, and keys that
change on an idle host (counters, random values: the list in
`sysctl.zig`, kept in step with `test/e2e/fingerprint.ignore`). Read from
`/proc/sys` in the supervisor's namespaces, i.e. the host's. Rollback
uses them for changes made outside the session's tree (`docs/rollback.md`
-> Sysctl).

The `net/*.txt` files (`src/net/snapshot.zig`), of the supervisor's
network namespace (the host's): the header `hostgraph net snapshot 1`,
then per part a line `part<TAB>FILE<TAB>N<TAB>STATUS` followed by exactly
N lines, the part's output as the tool printed it (N is 0 unless STATUS
is `saved`; a last line without a newline gets one). Parts, in this
order, each with its tool (found in PATH, run with `LC_ALL=C`, all at
once) and the condition under which it is taken:

| Part | Tool | Taken when |
|---|---|---|
| `nf_tables.generation` | none (`NFT_MSG_GETGEN`) | always, first; no lines, the STATUS is the generation (1 while nf_tables is not loaded, as in every new namespace; the line is missing when it cannot be read, and in v0.1.0-alpha.1). Read before the tools run: no rule set in the snapshot is older |
| `nft.txt` | `nft -s list ruleset` | nf_tables is loaded (`/sys/module/nf_tables`): without it there is no rule, and listing would load it |
| `iptables-nft.txt`, `ip6tables-nft.txt` | `iptables-nft-save`, `ip6tables-nft-save` | the same (the tables iptables-nft manages: their `nft` listing is lossy, `xt` matches `nft -f` cannot load) |
| `iptables-legacy.txt`, `ip6tables-legacy.txt` | `ip[6]tables-legacy-save` | legacy tables are in use (`/proc/net/ip[6]_tables_names` not empty) |
| `ipset.txt` | `ipset save` | ip_set is loaded (as nf_tables above: built into the kernel, or not known, counts as loaded) |
| `link.json`, `addr.json` | `ip -d -j link show`, `ip -j addr show` | always |
| `rule4.json`, `rule6.json` | `ip -j -4/-6 rule show` | always |
| `route4.json`, `route6.json` | `ip -j -4/-6 route show table all` | always |

STATUS is `saved` or why not (`no nft`, `nf_tables not loaded (no
rules)`, `nft failed (exit 1)`, ...). `meta.json` `net` repeats it per
part.

`txid` is `YYYYMMDDTHHMMSS.mmmZ-xxxxxx` (UTC start time + 6 random hex), so
txids sort by start time. The 6 hex digits are the short id shown in the
prompt marker (`[hgr xxxxxx]`) and accepted by the commands.

## Durability

Every event is written with one `write(2)` on an `O_APPEND` fd. Undo blobs
are written to a temp file, fsynced, renamed into place and their directory
fsynced before the event that names them is written; an original whose
content (up to 1 MiB) is already a durable blob of this transaction is not
written again.

`--fsync group` (default), invariant 1:

- synced (`fdatasync`) before the syscall continues: every event with a
  non-null `before` or `to_before` (an original); every `unlink`, `rmdir`,
  `rename`, `setxattr` and `setattr` event unless every object it touches
  was created in the session (see below); a `sysctl` with `value_before`; every
  `uncaptured` (but those a rescan of the risk zone or of a created directory
  finds: no syscall waits for them), `checkpoint`, `held` and `left`
  event (a checkpoint the user was told about must survive a crash, and so
  must the states saved with it); except, for all of these but
  `uncaptured` and `checkpoint`, events with `record_only` (D8);
- group-committed: everything else (`exec`, creates, `identity`, `utimes`
  and other changes to paths whose original is already in the log, and
  removals, renames, xattr and inode flag changes of objects created in the
  session, e.g.
  `foo.dpkg-new -> foo` when `foo` did not exist; and every event whose
  paths are all record-only (`record_only`, Record-only paths): rollback
  never restores them, so losing one loses only the record of a change
  rollback leaves as it is. An event that also involves a restorable
  object has no `record_only` and is synced as above). One `fdatasync` at most
  `--fsync-interval` ms (default 50) after the oldest pending event, and at
  session end. The `final` events are written once the session's processes
  are gone and synced before `meta.json` says `finished`; so is the content
  they describe (one `syncfs` per filesystem the session changed). If that
  fails, `finished` is not written: the session counts as crashed
  (`docs/rollback.md` -> On disk first).

"Created in the session" follows the object, not the path. The supervisor
learns the identity of each object the session creates (dev, ino and birth
time from `statx`) after the create, and only by proof (see Object
identity); without it the object is not counted. While the create is still
in its call, later events at its path may come before its `identity`. A
rename moves the object, so the property moves with it; a directory created
in the session stops counting once a pre-session object is moved or linked
anywhere beneath it. An object whose last name is removed leaves the set,
so a reused inode number is not mistaken for it. Anything the supervisor
cannot prove to be session-created is synced. `meta.json` `stats` counts
the group-committed ones (`deferred_unlink`, `deferred_rmdir`,
`deferred_rename`, `deferred_setxattr`, `deferred_setattr`), and those
group-committed only because they are record-only (`deferred_record_only`).

A crash can lose only group-committed events; their loss can leave leftover
objects after rollback, or lose the record of a change to a record-only
path, never lose, overwrite or misplace a pre-session object that rollback
restores. Since any `fdatasync` makes all
earlier lines durable, the log after a crash is always a prefix of what was
written. The log has whole lines only: a write that fails or is short is cut back to
the end of the last whole line, and that call fails; if it cannot be cut back, every
later call fails too (the same for `try.jsonl`, whose next writer also cuts off half a
line a crash left; `log-half-line`).

`--fsync all`: every event that precedes a mutation is synced before its
syscall continues (slower; `meta.json` records the policy and interval).

A reader must tolerate a final line without a trailing newline (supervisor
killed mid-write): ignore it.

## Compatibility

Within `v: 1` fields and ops are only ever added, never renamed, removed or
given a new meaning (`ppid`, `checkpoint`, `step` and `step_end` were added
this way). Readers must ignore fields they do not know, and must not fail on
an op they do not know (treat it as "something happened at this path").
The same holds for `meta.json` (`stats` in particular grows).

## Common fields

Every event has, in this order:

| Field | Type | Meaning |
|---|---|---|
| `v` | int | schema version, `1` |
| `seq` | int | 0, 1, 2, ... per transaction, no gaps |
| `ts` | string | RFC 3339 UTC with milliseconds |
| `step` | int | top-level command, see Steps below. 0 is the session root itself outside any step |
| `pid` | int | thread group id of the acting process |
| `ppid` | int or null | its parent's tgid as the supervisor knew it (null if unknown); exact process trees for `show` |
| `chain` | [string] | process names from the session root to the acting process (`exec` events: up to the parent). An ancestor that was never observed is `"?"` |
| `op` | string | see below |
| `path` | string or null | canonical absolute path (symlinks in directories resolved; the last component is resolved only if the syscall follows it) |
| ... | | `sys`, then `id`, `of`, `fd` when present (see Object identity) |
| ... | | op-specific fields, then `for` and `reason` |
| `record_only` | string | present when every path of the event is in a record-only class (see Record-only paths): the class of `path`, e.g. `"log"` |
| ... | | `parent_before`, `to_parent_before` |
| `prior` | int | present when the path was already touched in this transaction: the `seq` of the event that holds its original state (`before` is null then) |
| ... | | `rb_step`, `rb_of`, `rb_obj` (rollbacks); `attributed`, `found`, `under` (`external`) |
| `before` | object or null | state of `path` before the session first touched it; `null` = did not exist (or not applicable, see op) |
| `after` | null | always `null`. The log is append-only, so the state at the end of the session is recorded in `final` events instead |

`sys` (string) names the syscall, for diagnostics.

Strings are UTF-8. Bytes that are not valid UTF-8 (Linux paths are arbitrary
bytes) are escaped as `\udc80`–`\udcff` (Python's `surrogateescape`):
`os.fsencode(json.loads(line)["path"])` gives the exact bytes back.

## `before`

```json
{"kind":"file","mode":420,"uid":0,"gid":0,"size":1234,"nlink":1,"ino":5521,
 "sha256":"ab3f..."}
```

- `kind`: `file`, `dir`, `symlink`, `fifo`, `socket`, `chr`, `blk`, `unknown`.
- `mode`: permission bits incl. setuid/setgid/sticky (`st_mode & 07777`).
- `sha256`: regular files only; the original is `undo/<first 2 hex>/<sha256>`.
  Missing when the content could not be saved; the event is then
  `uncaptured`. Missing, without `uncaptured`, on a record-only event
  (`record_only`): the content was not copied by design.
- `link`: symlinks only, the original target.
- `handle`: a regular file with more than one name (`nlink` > 1): `"<type>:<hex>"`,
  the kernel's handle of the file (`name_to_handle_at`). `open_by_handle_at` opens
  the file by it whatever its names are; a file that got the same inode number later
  is refused (ESTALE). A rollback reaches by it a file whose remaining name the log
  never mentions (`docs/rollback.md` -> The unknown name). Missing where the
  filesystem has no handles (overlayfs, some network filesystems) and in sessions
  recorded before the field was added. ESTALE does not prove that the file is gone:
  another filesystem mounted there says it too, and FUSE for a file that the kernel
  has forgotten.
- `same_inode_as`: hardlinks. The inode was already captured under another
  name by event `seq` N; the content saved there is the original for this
  path too. Not copied again (its current content may already be modified).
- `atime`, `mtime`, `ctime`: `"<sec>.<9-digit nsec>"` (seconds since the
  epoch; `ctime` cannot be restored and is there to recognise the object's
  state). On pseudo-filesystems only these times are read. Originals, the `final`
  pass and directory listings read with `O_NOATIME`, so capturing does not
  change a file's atime. Reading a symlink's target does update the
  symlink's atime (no way around it); its `before` holds the value from
  before the read.
- `xattrs`: every extended attribute, name to base64 value, including
  `security.*` (capabilities, SELinux/IMA labels), `trusted.*` (root only)
  and POSIX ACLs (`system.posix_acl_access`, `system.posix_acl_default`, in
  the kernel's binary format). `{}` when there are none. A name whose value
  could not be read is in `xattrs_unreadable` (name to errno); when the list
  itself could not be read, `xattrs_error` is the errno and `xattrs` is
  missing. Filesystems without xattr support give `{}`.
- `flags`: inode flags (`FS_IOC_GETFLAGS`, what `lsattr` shows: immutable
  `0x10`, append-only `0x20`, nodump `0x40`, noatime `0x80`, ...); `fsx`:
  `{"xflags","projid"}` from `FS_IOC_FSGETXATTR`. Regular files and
  directories only (other kinds are not opened), and only where the
  filesystem supports the ioctl.
- In `final` states: `xattrs_sha256` replaces `xattrs`: sha256 (hex) over
  the xattrs sorted by name, each as name, a NUL byte, the value length as
  4 bytes little-endian, and the value. Enough to tell whether the set
  changed after the session; the values themselves are not needed there.

First-touch rule: per canonical path and capture interval, the first event
records `before` (including `null` for "did not exist"). Every later event
on that path in the same interval carries `prior` instead, while the object
there is the one whose state was saved or one the session made. The original
belongs to the object, not to the path: when another object is at the path
(`mv cur old; mv new cur`, and both have a file `conf`; a mount gone; a file
replaced by another program), the next event there records that object's `before`,
and `prior` names this event from then on. A session without checkpoints is one
interval, so the original state of each object at a path is in exactly one event.
Objects are told apart by their identity (below). Where an inode number or a birth
time does not stay with its object the path alone decides, since saved again the
session's own content would be the original: every filesystem but ext2/3/4, XFS,
btrfs, tmpfs, f2fs, bcachefs, ZFS and ntfs3 (`keepsNumber` in
`src/capture/objset.zig`), so vfat, exfat, overlayfs, FUSE, NFS, CIFS. Another object
there has no original in the log, and a rollback names it (exit 4). A checkpoint starts a new interval (see Checkpoints and
capture intervals): the first touch after it records `before` again, the
state at the checkpoint.

One exception: a `link` gives a pre-session file a name the session
created, so the link is that name's first event (`before: null`), and the
file's original is not saved by it (`cp -al` would copy every file). The
first change of the file through such a name (a write, `truncate`,
`chmod`, ...; not `unlink`) saves the original then: that event carries
`before` and no `prior`, unless the original is already saved through
another name in the interval. A rename over its other name, if that comes
first, saves it as `to_before` as always. Rollback takes the first
`before` it meets for such an object (`docs/rollback.md` -> The model).

## Object identity

Rollback works on objects, not only paths (a renamed directory moves
everything beneath it). Events name the object they act on:

```json
"id":{"dev":"259:1","ino":5521,"btime":"1796755212.000000005","kind":"file"}
```

- `dev`: `major:minor` of the filesystem, as `statx` reports it. Device
  numbers can change across reboots; `meta.json` `filesystems` maps each
  one to its mount point, filesystem type, source and UUID.
- `ino`, `kind` (as in `before`).
- `btime`: birth time, where the filesystem has one; otherwise `gen`, the
  inode generation (`FS_IOC_GETVERSION`, regular files and directories);
  neither when the filesystem offers neither. (dev, ino, btime or gen) does
  not repeat when an inode number is reused.
- `id`: the object at `path` as seen before the syscall, on every event
  that changes a path that existed then (also with `prior`); not on `exec` and
  `sysctl`, nor on an `uncaptured` event that stands for one side of an
  operation on two paths. `link`: the linked inode
  (the source). `rename`: `id` is the source, `to_id` the destination when
  one is replaced or exchanged.
- Objects the session creates do not exist yet when their event is written
  (`create`, `mkdir`, `mknod`, `symlink`, and `link` of an `O_TMPFILE`,
  the one `link` without `id`; a file with names that is linked by its
  descriptor has one). Their identity is learned afterwards and
  written as an `identity` event: `path`, `id`, and `of` (the `seq` of the
  create). Rule: every such event has exactly one `identity` event, and it
  comes before any later event of the same thread. When nothing proves
  which object the call made, `id` is `null` and `reason` says why;
  rollback then leaves what is at the path, and names it, whatever its
  `final` event says. A session that did not end cleanly can lack the
  `identity` events of its last creates.

**An object is the session's only by proof**: it was born between the
supervisor's reply to the notification and the moment the call is known to
have returned (`src/capture/objset.zig`).

- **Start**: `CLOCK_REALTIME_COARSE`, read just before the reply (not the
  event's `ts`: an fdatasync can lie between them). Birth times come from
  this clock, which never reads less than it did, so nothing is
  subtracted; a filesystem that stores less than nanoseconds has the start
  rounded down to what it stores (vfat, exfat: 10 ms, ntfs3: 100 ns). An
  older object, renamed over the new one, is not the session's.
- **End**: the same thread's next notification; or the thread is gone; or
  `/proc/TID/syscall` shows it asleep in another call. "running", or the
  same call, proves nothing, and it is looked at again later. (A thread
  that computes on without any call after a create that failed keeps its
  window open.)
- **Looks**: at every notification, and from the supervisor's loop 1, 3,
  7, 15 ms ... after the reply, at last every 128 ms, until the object is
  found or the window has ended; then once more, and an object born after
  the end is not the session's. No other notification waits for a look.
- **`O_TMPFILE` + `linkat(fd, "")`**: the identity is the fd's, taken
  before the call.
- **No birth times**: on a tmpfs (5.15) the mount's inode counter takes
  the clock's place: every new inode gets the next number, and the numbers
  of two unnamed files, made before the reply and after the end, bracket
  the session's. Elsewhere (ext4 with 128-byte inodes) nothing proves it:
  `id` null.
- **Birth times of another clock** (NFS, CIFS, 9p, FUSE; any filesystem
  not in the list in `objset.zig`): `id` null.
- **The clock set** inside the window: forth changes nothing; back puts
  the object's birth outside, `id` null (an object found before the step
  keeps its identity). Never does it make an older object the session's.

## Checkpoints and capture intervals

`hostgraph checkpoint` writes the `checkpoint` event, then starts a new
capture interval: the first touch of each path after it saves that path's
state again (so a rollback to the checkpoint has it), and hardlinks are
deduplicated per interval. This includes objects the session created
before the checkpoint: their content is saved and the event is synced like
any original. Where that state could not be saved (`uncaptured`: too
large, unreadable), `rollback --to` refuses the path rather than guess. Files held open for writing across the
checkpoint are never notified again (writes through an open fd are not
syscalls the filter sees), so at the checkpoint the supervisor walks the
open fds of every session process (`/proc/<pid>/fd`, the session cgroup's
processes) and, for each regular file opened for writing (`fdinfo` flags),
writes a `held` event with its state saved now: `path`, `id`, `pid` (the
holder), `fd`, `flags`, `before`. Synced. A process writing through that fd
at the same moment races with the copy; the saved state can contain part
of that write. Files beneath the state dir, unlinked files and non-regular
files are skipped; a file whose state cannot be saved gets an `uncaptured`
event with `for: "held"`.

`rollback --to N` uses the events after checkpoint N's seq: a path's
first `before` there, or its `held` event if that comes first, is the
state it restores. A full rollback ignores `held` events (the session
original comes earlier). A `held` event for a file the session inherited
open for writing (its `uncaptured` "inherited writable fd" event at
session start, same identity or path) is not restored by `--to`: writes
to it before the checkpoint were not seen either.

## Directory times (`parent_before`)

Every op that adds, removes or moves a name (`create`, `mkdir`,
`symlink`, `link`, `unlink`, `rmdir`, `rename`) changes the mtime and
ctime of the directory holding it. On the first such change of a
directory in a capture interval, the event carries `parent_before`:
`{"id": {...}, "atime", "mtime", "ctime"}`, the directory's identity and
times read before the syscall runs. A `rename` carries `to_parent_before`
for the directory of `to` too (when it is another directory, first
changed by this rename). Not recorded for directories created in the
session (rollback removes them) or beneath the state dir. Each such
directory also gets a `final` event at session end. Rollback puts the
times back when the directory is unchanged since the session ended
(`docs/phases/phase-2.md` step 4b). Not a reason to sync: an event that
carries only this is group-committed, so a crash can lose the times of
the last directories changed (they then keep the time of the rollback).
Such an event only adds or removes session-created names, so the same
crash leaves those names behind too. A rollback's own records are
durable (Rollback transaction below). Since `rollback_data` 2.

## Record-only paths

Paths in the classes rollback never restores (`log`, `runtime`,
`shell-history`, `cache`, `app-data`, `hostgraph`; `docs/path-classes.md`) are
record-only (phase 2 step 9). Their events are written as usual, with
`before` metadata (full metadata, times, xattrs, flags) and `id`, but no
content is copied: no blob, no `sha256`, never `uncaptured` for size. The
event carries `record_only` with the class of `path`. Capture copies as
before whatever may hold a restorable object:

- a regular file with more than one name (another name may be
  restorable);
- a directory (removed or renamed) whose subtree a restorable rule could
  reach (e.g. `/var/cache` holds debconf, which is `dpkg-db`);
- both ends of a rename between a record-only and a restorable path (the
  object's capture follows its restorable end);
- a path beneath (or at) a record-only path that an object from before the
  session was moved to from a restorable path (`mv /etc/app
  /var/cache/app`, then an edit of `/var/cache/app/conf` copies the original
  of what is an `/etc` file). Not one the session created: dpkg's
  `/var/lib/postgresql.dpkg-new`, renamed to `/var/lib/postgresql`, is
  application data like all that is made in it.

`final` events of record-only paths, judged by the path at session end,
carry `record_only` and a `state` with the stat fields, times and `id`
only: no content hash, no xattrs or flags; `show` never calls the file
"edited later". Excepted by the same rules as capture: an object capture
would copy at that path (a pre-session object moved there from a restorable path, a file with
other names, a directory whose subtree may hold restorable paths) gets a
full `final` with its hash and no `record_only`, so rollback compares its
content exactly. Rollback restores only such objects, so it never judges
a restored object by stat fields alone. `meta.json` `stats`: `record_only` (first touches not copied),
`record_only_bytes` (the size of those files), `final_record_only`.

Rollback judges a pre-session object by the name it had before the
session's renames (an object first seen beneath a renamed directory is
mapped back through them), and a name the session created by the path it
would have once those renames are undone, so the planner and capture
agree (`docs/rollback.md` -> The plan).

## End state (`final`)

When the session's processes are gone, the supervisor writes one `final`
event per path the session touched (including paths written through
inherited fds, and directories with a `parent_before`), sorted by path: `path`, `id` (the object there now),
`state` (a `before`-style object with the hash of the current content,
`xattrs_sha256` instead of `xattrs`, and the full metadata; `null` when
nothing is there), `reason` when the path could not be examined. Content
over `--max-copy-size` and pseudo-filesystem files have no `sha256`;
record-only paths have stat fields only, except objects capture would
copy there (see Record-only paths). A kernel parameter (`/proc/sys`) has
`state: null`, `key` (dotted) and `value` (its value now), or `reason:
"unreadable"`.
Nothing is copied, with one exception: the end content of
`/var/lib/dpkg/status` is saved in `undo/`, by a session and by a rollback, under its `sha256` (as an
original would be; counted in `stats.final_saved`, not in
`captured_files`), so the package diff (`meta.json` `packages`) can be
computed again from the transaction alone. Rollback compares the host
with these states to find changes made after the session (conflicts);
`show` uses them to say when a file was edited after the session. A
session that did not end cleanly (the supervisor died) has no `final`
events, or some that do not count (A partial end, under meta.json).

**An object the session touched has its `final` event where it is at the end**, also
if its directory was renamed afterwards. A rollback takes a missing one for "not
changed since the session", and would overwrite what somebody wrote there. If the
session renamed a directory or exchanged two names, the supervisor therefore reads
its log back at the end with the replay a rollback uses (`endNames` in
`src/supervisor/session.zig`) and gives every name that has an object then a
`final` event, besides the paths the session touched. If it cannot, it writes no
`finished`, and says so: a rollback judges the session as a crashed one. The target
of a `ln` has one too: a file changed through its new name is at its old one when the
new one is gone. (Logs written by v0.1.0-alpha.1 do not have them: `docs/notes.md` ->
Known gaps.)

## Ops

| `op` | When | Extra fields |
|---|---|---|
| `exec` | `execve`, `execveat` | `path` (canonical binary), `argv`, `argv_truncated` (true if over 256 args or 16 KiB), `argv_redacted` (the bash step hook's own `hostgraph _step` exec: argv cut to 3 elements, the typed line is only in the `step` event). No `before`. Not synced: it mutates nothing |
| `create` | new file via `open*`/`creat` with `O_CREAT`, `mknod*` | `flags`; `node` (`fifo`, `chr`, ...) and `new_mode` for `mknod`. `before: null` |
| `write` | existing regular file opened for writing without `O_TRUNC` | `flags` |
| `truncate` | `O_TRUNC` open, `truncate(2)` | `flags` for opens |
| `unlink` | `unlink*` | |
| `rename` | `rename*` | `to`; `to_before` (object, or `null` = destination did not exist) or `to_prior`; `exchange: true` for `RENAME_EXCHANGE` |
| `mkdir` / `rmdir` | | `new_mode` (`mkdir`) |
| `chmod` / `chown` | `chmod`, `fchmod`, `fchmodat`, `fchmodat2`, `chown` family | `new_mode`; `new_uid`, `new_gid` (`-1` = unchanged) |
| `link` / `symlink` | `link*`, `symlink*` | `path` is the new name, `target` what it points to. For `linkat(fd, "", ..., AT_EMPTY_PATH)` of an `O_TMPFILE`, `target` is the fd's description. Without `target`, with `id`: a rollback gave the file `id` a name when it knew no other one of it (see Rollback transactions) |
| `setxattr` | set or remove an xattr (all variants incl. `setxattrat`) | `xattr` (name), `xattr_remove`, `xattr_before` (base64 of the old value, or null), `xattr_before_state` (`absent`, `too large ...`, `unreadable: errno N`), `xattr_new_size` and `xattr_new_sha256` (the value being set) |
| `setattr` | inode flags: `ioctl` `FS_IOC_SETFLAGS` (`chattr`), `FS_IOC_FSSETXATTR`, `file_setattr` (6.17+) | `flags_before` / `flags_new` (`FS_IOC_SETFLAGS`), `fsx_before` / `fsx_new` (`{"xflags","projid"}`; `FS_IOC_FSSETXATTR`, `file_setattr`). Only those two ioctl requests are notified (the filter compares the low 32 bits of the request, as the kernel does) |
| `utimes` | `utime`, `utimes`, `futimesat`, `utimensat` (incl. `futimens`, a null path with an fd) | `new_atime`, `new_mtime`: `"now"`, `"omit"` (unchanged) or `"<sec>.<nsec>"`. A call that omits both is not recorded. On a directory, rollback treats its `before` like a `parent_before` (a `times` step) |
| `identity` | the identity of an object created earlier, learned now | `id`, `of` (see Object identity). Group-committed |
| `held` | at a checkpoint, a file held open for writing | `fd`, `flags`, `before` (see Checkpoints). Synced |
| `left` | the session's command has ended and other processes of the session have not, about 1 s after it (L, `docs/rollback.md` -> The session's end); at most once | `rt_ns`, `bt_ns` (CLOCK_REALTIME and CLOCK_BOOTTIME, taken after the walk), `boot`, `procs` (`pid`, `comm` of each), `held` (`"major:minor ino"` of every regular file one of them holds open, or mapped shared, for writing), `unstable` (true: 20 walks never found the same twice, or something of a process could not be read though it had not ended; every object then counts as reachable), `snap_ns` (CLOCK_REALTIME when the snapshots `systemd-left.txt`, `sysctl-left.txt` and `net/left.txt`, taken right before the walk, began), `snap_pids` (processes that were there when those snapshots began and had ended at the walk; absent when none). `path: null`, `pid` the supervisor's. Synced |
| `final` | at session end, once per touched path, and per name at the end if a directory was renamed | `state` (see End state) |
| `sysctl` | a kernel parameter: a file under `/proc/sys` opened for writing (`sysctl -w`, `echo > /proc/sys/...`) | `key` (dotted, `vm.swappiness`), `value_before` (its value when opened, trailing newline removed; `before: null`). Synced, like a captured original. The first open per capture interval; later ones carry `prior`. A write-only key (an action, e.g. `vm.drop_caches`), a value over 4 KiB, or a writer in another net, uts, ipc or user namespace than the supervisor (its value is not the host's) is `uncaptured` with `for: "sysctl"`, `key` and the reason. In rollback transactions: a value the rollback writes, `value_before` the live value it overwrites, `value` what it writes; synced before the write |
| `net` | a process used an interface that changes network kernel state (step 13). Attribution only, group-committed: the state is in the `net/` snapshots | `via`: `netlink-route` or `netlink-netfilter` (`socket(AF_NETLINK, *, NETLINK_ROUTE / NETLINK_NETFILTER)`, at most once per process and protocol since its last exec: glibc opens route sockets for address lookups, so a socket is not a change; `netlink-netfilter` has `gen`, the nf_tables generation at that moment: no commit up to it is the process's), `iptables-legacy` / `ip6tables-legacy` (`setsockopt` table replace at `SOL_IP` / `SOL_IPV6`; `tables`, the table as `"family name"`), `ioctl` (a socket ioctl that changes routes, links or addresses, named in `ioctl`: `SIOCADDRT`, `SIOCDELRT`, `SIOCSIF*`, `SIOCDIFADDR`, `SIOCADDMULTI`, `SIOCDELMULTI`, `SIOCBR*`, `SIOCSIFVLAN`), or `nf_tables` (a committed nf_tables transaction, D11: `gen`, its generation, and `objects`, the keys of the objects it touched, as in Network state; `sys: "nf_tables"`). A commit by a process outside the session has `outside_pid` and `outside_name` (the program and, if it ran in a service that could still be asked, that: `iptables (docker.service)`; the event's `pid` is then the supervisor's, `step` 0, `chain` empty); `pid_from: "proc"` when the committer was known only through `/proc` (still running, in the session's cgroup). `path: null` |
| `netstate` | at session end, before the `final` events: a network object that differs between `net/before.txt` and `net/after.txt` (see Network state) | `object` (its key), `source` (`nft`, `iptables_nft`, `legacy`, `ipset`, `link`, `addr`, `route`, `rule`), `change` (`added`, `removed`, `changed`), `by` (`process`, `step`, `steps`, `external`), `steps` (the session steps it is attributed to; none when external), `outside` (names of processes outside the session that also changed it, from nf_tables commits). `pid` is the supervisor's, `step` the single attributed step or 0, `path: null`. Group-committed |
| `external` | a change no session event made, in the risk zone (phase 2 step 14, see Risk zone) or in a directory the session created (see Directories the session created): found at the session's first touch of the path (before that event; risk zone only), at a checkpoint (before its event) or at session end (before the `final` events) | `change` (`modified`, `created`, `removed`; an object replaced at a path, e.g. by a temp file and a rename, is a `removed` and a `created` event, attributed together; outside the risk zone only `created`), `for` (the op it stands for: `write`, `chmod` for a directory, `create`, `mkdir`, `symlink`, `unlink`, `rmdir`), `found` (`touch`, `checkpoint`, `end`), `attributed` (true: the session's, see Attribution under Risk zone; then `step` is the daemon client's step and `by` its argv, up to 4 words, or for rule (b) `UNIT (started by ARGV)`; false: `reason`, and `step` 0), `under` (the nearest directory above the path that the session created, when there is one, whichever walk found it), `before` and `id` as the pre-copy recorded them (or as the last checkpoint saved them) for `modified` and `removed`, the original's content in `undo/`; `id` of the new object for `created`, followed by its `identity`. `pid` is the supervisor's, `chain` empty. A path with an `external` event gets a `final` event. Group-committed |
| `denied` | the supervisor refused the syscall with `EACCES` (writes beneath the state dir, or beneath `/var/lib/hostgraph` whatever the state dir; a safety guard, not enforcement) | `for` (the op that was refused), `reason` ("the state dir is off-limits to the session", or "Hostgraph's own directory is off-limits to the session"); or with `EIO`, because it could not look at what the call changes (`reason` with the errno; see When the supervisor cannot look). `path` null when not known |
| `uncaptured` | the mutation happened (or may happen) but the original could not be saved | `for` (the op), `reason`; `before` with metadata when known. Without `before` and `id`, and not `for` `sysctl` or `net` (these have none): the supervisor could not look at the object at all (see When the supervisor cannot look); `path` as far as it is known, else null; such a path has no `final` for this event, and a rollback lists it under "not covered" |
| `checkpoint` | `hostgraph checkpoint LABEL` inside the session | `n` (1, 2, ... per session), `label` (at most 256 bytes). `path: null`, `pid` and `step` are the caller's. Synced |
| `step` | a typed command line starts (bash sessions with the step hook) | `line` (as in bash history, a multi-line command joined by bash; `null` when the line did not reach history: `HISTCONTROL=ignorespace`/`ignoredups`, `set +o history`), `line_truncated` (over 16 KiB). `step` is the new step's number, `pid` the hook process |
| `step_end` | the shell is back at its prompt after that line | `step` is the step that ended. Missing when the line never returned (`exit`, the hook was removed) |
| `rb_done` | rollback transactions: a plan step's action is done and durable | `rb_step`, `rb_of`; `path: null`; `via` `boot`: done by a boot part |
| `rb_skipped` | rollback transactions: a plan step was not run | `rb_step`, `rb_of`, `path`, `reason` (the conflict, a corrupted or missing undo blob, or the error that stopped the rollback) |

A risk-zone change whose original has no copy (a file over the pre-copy's
caps, or a tar entry that no longer matches its hash) is `uncaptured`
with the fields of `external` (`for`, `change`, `found`, `before`, `id`)
and `reason` (`risk-zone cap: over 1 MiB, no copy at session start`,
`... over 64 MiB in all ...`, also for a file the pre-copy could not read;
`risk zone: the pre-copy of it is unreadable`); never attributed, so rollback reports it.

`uncaptured` reasons include: file over `--max-copy-size`; unreadable; block
device; pseudo-filesystem (`/proc` outside `/proc/sys`, `/sys`, `cgroup2`, ...) path; inherited
writable fd (at session start, `seq` 0..n, `chain: []`); a place the
supervisor is not allowed to look at (errno); a file held open at a checkpoint (`for: "held"`).
An `ioctl` that changes filesystem state Hostgraph does not capture (btrfs
subvolume create/delete/read-only, filesystem label, fs-verity, fscrypt
policy, ext4 swap-boot and others; `record_only_ioctls` in
`src/supervisor/syscalls.zig`) is `uncaptured` with no `for`, `ioctl` (its
name, e.g. `BTRFS_IOC_SNAP_DESTROY_V2`), `fstype` (`btrfs`, `ext4`, ...),
`path` and `id` of the fd it was issued on (for subvolume create and
delete, the parent directory). The request is recorded only when the fd
is on a filesystem that ioctl belongs to; never denied. Rollback does not
undo it and names the step.

No other file ioctl is notified (D9, settled after step 9): every ioctl
that changes a file's content needs an fd open for writing, and that open
is already captured (the original is saved at the open). Checked for the
reflink ioctls on btrfs (kernels 5.15 to 7.0, scenario `ficlone`) and XFS
(6.8 and 7.0; 
`docs/notes.md` -> Reflink ioctls): `FICLONE` and `FICLONERANGE` fail with
`EBADF` unless the destination fd is open for writing and not `O_APPEND`;
`FIDEDUPERANGE`, which root may run on a read-only destination, shares
extents only between ranges whose content is already identical, so no
content changes. Network ioctls are `net` events (`via: "ioctl"`), only on a
socket fd. Those that change state the snapshots do not cover are
`uncaptured` with `for: "net"`, `via` and the reason: the ARP ioctls
(`SIOCSARP`, `SIOCDARP`; `ioctl` names it) and the legacy arptables and
ebtables table replaces (`via: "arptables-legacy"`, `"ebtables-legacy"`).

nf_tables commits (`via: "nf_tables"`) come from the supervisor's
subscription to the nf_tables multicast group (`NFNLGRP_NFTABLES`), not
from a syscall: every commit in its network namespace ends with an
`NFT_MSG_NEWGEN` carrying the committing pid, and the object messages
before it name the tables. The subscription starts with the session when
nf_tables is loaded, else at the session's first `NETLINK_NETFILTER`
socket (before that socket's syscall continues; joining the group loads
the module). In that second case what others committed before is in no log
and cannot be the session's: that socket's `gen` says up to where. Commits in
another network namespace (`unshare -n`, `ip
netns exec`) are not seen, and are not in the snapshots either. A
commit that touches no object is not recorded.

`gen` counts by one with every commit in the namespace, so the log says
itself whether it has them all: the snapshots have the generation too
(Network state), and a number between two snapshots that no event has is
a commit nobody logged (`docs/rollback.md` -> Who made an nf_tables change: the generation). After an
overflow of the subscription's buffer no commit is logged until the
buffer was empty and one more commit has gone by: that one may be cut,
its `NEWGEN` there and some of its objects not.

An event is written before the syscall runs, so a syscall that then fails
(e.g. `ENOENT`, `EACCES`) still has an event.

Readers must ignore fields they do not know; new optional fields do not
change `v`.

## When the supervisor cannot look

"Could not look" is never "is not there". Every look a handler takes
(the notification's thread in `/proc/TID/status`, the program's
arguments, the path, the object, its flags and content, its directory's
times) returns an error with an errno when it fails, and one function
(`Call.answer`, `src/capture/capture.zig`) turns it into an answer:

| Why it failed | The call | Event |
|---|---|---|
| the kernel fails the call for the same reason: `ENOENT`, `ENOTDIR`, `EFAULT`, `ELOOP`, `ENAMETOOLONG`, `EXDEV`, `EINVAL`, `EBADF` for what the program itself passed; or it is about nothing that has a name (a pipe, a file without any name) | goes on | none |
| the supervisor is not permitted to (`EACCES`, `EPERM`), the program may be: a user's FUSE mount without `allow_other`, NFS with `root_squash`. Also a file changed through a descriptor whose name is gone while the file has another one | goes on | `uncaptured`, synced (`exec`: an `exec` with `argv` empty and `argv_truncated`) |
| anything else: `EMFILE`, `ENFILE`, `ENOMEM`, `EIO`, ..., and every limit of ours (a path too long only for us) | fails with `EIO` | `denied` with the errno in `reason`, when it can be written; stderr names each errno once per session |

The same holds for an original that cannot be read or, for want of a
descriptor or memory, not stored. Originals not kept for another reason
(`--max-copy-size`, a full or failing disk under the state dir) are
`uncaptured` and the call goes on, as before.

Where no call waits for the answer: a checkpoint that cannot look at a
file held open for writing records `uncaptured` with `for: "held"`; a
rescan of the risk zone or of a created directory takes nothing it could
not look at for removed or changed, and records one `uncaptured` with
`for: "external"`, `change: "not compared"`, their number and the first.

## Risk zone

What a daemon writes for the session (PID 1 for `systemctl
set-property`, `edit`; hostnamed, timedated, localed for `*ctl set-*`)
is not seen by seccomp: the daemon is outside the process tree. The risk
zone (`--risk-zone DIR`, repeatable, default `/etc`; `--risk-zone none`
turns it off) is pre-copied at session start, so such changes have an
original.

The walk does not cross mount points (listed in the summary as
`not_covered`) and leaves out the state dir and paths of a record-only
class. Each entry's line in `n.manifest.jsonl`: `path`, `id`, `before`
(the full metadata, as in events; `sha256` for files), `xattrs_sha256`
(as in `final` states), `tar` (`off`,
`size`: where the content is in `n.tar`) for files, symlinks and
directories, and `capped` (`size`: over 1 MiB; `total`: past 64 MiB for
the session; both with its hash; `unreadable`: without) for a file whose
content was not copied.
The tar is pax: `path`, `linkpath`, `mtime`, `atime` (nanoseconds),
`uid`, `gid`, `SCHILY.xattr.*`; `tar --xattrs --xattrs-include='*' -xf`
extracts it (paths relative to `/`).

A rescan (at each checkpoint, before its event, and at session end,
before the `final` events) compares the zone with the manifest: `statx`
first, the content only when size, mtime or ctime differ or the ctime
is within two clock ticks of the pre-copy's start; times alone (and
directory times) are not a change. A difference becomes an `external`
event unless the session's own events explain it (ownership, below). At
a checkpoint the changed path's state now is saved (content in `undo/`)
and replaces its manifest entry: the next interval starts from it.

Ownership: the session owns a path one of its events names, an object
it touched or created (by identity: the `id` of its events and of its
`identity` events, so a file it made keeps being its own after a rename
of its directory), and a path beneath a directory it renamed or removed
(the tree moved with it), except beneath a directory it created itself
(dpkg's `dir.dpkg-new` -> `dir` must not make a daemon's entries in
`dir` the session's). A created directory beneath which a pre-session
object was moved or linked (`mv /etc/old /etc/new.tmp/; mv /etc/new.tmp
/etc/new`) counts as renamed: what came with the old object is the
session's. Identities still pending (a create whose object was not
looked up yet) are resolved before each rescan.

New subtrees: a `created` entry the session does not own is the top of a
new subtree (it and everything beneath it the session does not own).
Over 1000 entries or 64 MiB of files (sizes from `statx`; `final` hashes
each file), the top alone is reported, never attributed (`reason` names
the cap), and nothing beneath it is walked, at that rescan or later.

Attribution: a `modified` or `replaced` change is the session's when its
time (the new object's ctime) falls between the exec and the exit of a
daemon client of the session (`systemctl` with a verb that acts through
PID 1, `hostnamectl`, `timedatectl`, `localectl` with `set-*`; up to 8
at once are timed by pidfd, more stay open to the session end), widened
by the clock's resolution. A `created` entry is judged by its birth time
(`btime`; a directory's ctime moves whenever its entries change), by
either of two rules:

- (a) its birth time falls in the run of a daemon client, as above;
- (b) it lies beneath a directory the session created (`under`), and it
  was born at or after the start of a daemon client that started or
  restarted a unit (`start`, the restart verbs, `enable --now`) that is
  active or failed in the unit snapshot taken just before the rescan
  (`systemd-cp-N.txt`, `systemd-after.txt`), when `under` is a line of
  the file list (`/var/lib/dpkg/info/P.list`) of the package that ships
  the unit's file (`/usr/lib/systemd/system/UNIT` or
  `/lib/systemd/system/UNIT`) or of a package whose list the session
  wrote in that client's step. `by` names the unit and the client. Rule
  (b) only fires beneath a directory the session created, so the rest of
  the zone is judged by (a) alone.

Never attributed: a removal (no time says when), a unit link (the unit
snapshots roll enablement back: `reason` says so; the unit part of a report
names it, not the list of changes outside the session; `blame` of the link
finds the event), a path another
transaction of the state dir logged while it ran (`reason` names it), any
change while a file of a transaction that may have run meanwhile cannot be
read (`reason` names the file: whose change it is is not known), a
change with no copy of its original, a `created` entry without a birth
time or born before the session started (a pre-session object moved in),
and a new subtree over the caps.

Not covered: changes in the zone by an unrelated process while a daemon
client runs are attributed to the session too (the time window is the
only evidence); a session that crashed has no rescan: `rollback` reports
the zone's differences from the pre-copy (kept) and restores none.

Durability (invariant 1): an `external` event answers no syscall. It
becomes durable with the next synced event, the checkpoint that found it
(synced), or the session end; a crash before then leaves it unrecorded,
and rollback of the crashed session reports the zone's differences
instead. Its original is in `undo/`, synced, before the event is
written, as for any captured original.

## Directories the session created

What a daemon the session started writes beneath a directory the
session created is not seen by seccomp either (nginx, started by
`apt-get install nginx`, fills `/var/lib/nginx` with its temp
directories), and rollback could not remove that directory. At each
checkpoint (before its event) and at session end (before the `final`
events), next to the risk zone's rescan, every directory the session
created that is still there is walked as a zone with an empty manifest:
every entry the session does not own is an `external` event, `change:
created`, with its `identity`, a `final` at session end, and `under`.
No pre-copy is needed, so this works with `--risk-zone none` too.

- Which directories: the paths of the session's `mkdir` events and the
  destinations of its directory renames, whose object now is one the
  session created (its identity in the session's created objects); the
  topmost of them, and none a risk zone covers (the zone's rescan walks
  those, with the same ownership and attribution rules).
- Exclusions, as in a zone: the state dir, mount points, record-only
  subtrees (application data is recorded by the session's own events and
  never removed: a directory holding some is kept).
- The caps for new subtrees and the attribution of `created` entries are
  the risk zone's (above).
- An entry reported at a checkpoint is not reported again at the end
  (its end state is in its `final` event); one born after the session's
  end rescan is in no event.

Rollback replays an attributed entry as its `for` op (a `remove` with
the usual identity and `final` checks), before the session's own removal
of the directory. An unattributed entry, or one no event names, keeps
the directory: an unforceable conflict that says which of the two it is
(docs/rollback.md -> Conflicts). Durability as in the risk zone: these
events only touch objects created during the session (group-committed);
a crash before the checkpoint's sync or the end's flush loses them, and
the directory's removal then conflicts as for a crashed session.

## Network state

What a session changed in the network (phase 2 step 13) comes from the
snapshots, not from the log: `net/before.txt` and `net/after.txt` are
parsed into objects (`src/net/diff.zig`), each with a key and a
canonical text, and every object whose text differs (or that exists in
only one of them) is a change. Only parts usable in both snapshots are
compared (`saved`, or the kernel side absent: no rules); a part missing
from either is not compared, and `meta.json` `net` says why.

| Source | Keys | Text |
|---|---|---|
| `nft` | `table F T`, `chain F T C`, `set F T S` (maps too), `set F T S element E`, `KIND F T N` (other blocks, KIND one word: `counter`, `ct-helper`, ...) | the block's lines, trimmed (table: its own attributes); elements without `expires` |
| `iptables_nft` | `table F T`, `chain F T C` (F `ip` or `ip6`; such a table is left out of the `nft` listing) | `:C POLICY` and its `-A` lines, counters dropped |
| `legacy` | `legacy table F T`, `legacy chain F T C` | the same |
| `ipset` | `ipset S`, `ipset S element E` | the `create` line, the element |
| `link` | `link NAME` | type, MTU, master, parent link, MAC, queue length, alias, configuration flags (`UP`, `NOARP`, ...), link kind and its data |
| `addr` | `addr NAME LOCAL/PLEN` | its configuration (no lifetimes); temporary and kernel link-local (fe80::/10, scope link) IPv6 addresses are not objects |
| `route` | `route4`/`route6` `TABLE TYPE DST metric M` (+ `tos T`) | its configuration (no `expires`, no carrier flags); kernel routes (protocol kernel, table local) are not objects |
| `rule` | `rule4`/`rule6` + its JSON | the same JSON |

Attribution (`src/net/attr.zig`, from this log and `meta.json` only, so
`show` and rollback decide the same):

- nf_tables objects (`nft`, `iptables_nft`): the commits (`net` via
  `nf_tables`) whose `objects` cover the key (the same key, a parent such
  as `set F T S` for its elements, or `table F T` for anything in it). A
  session commit makes it `process` with those steps, whoever else touched
  it (`outside`). Without one it depends on whether the log is complete: it
  has every generation after the later of the start snapshot's and the first
  netfilter socket's (`gen`), up to the end's. Complete: `external`, with
  the committers in `outside`. Not complete (the supervisor died before it
  logged a commit; the listener failed or lost messages): the last change
  may be the session's, so by step (below), with the steps that opened a
  netfilter socket, `unexplained`, also when outside commits touched it (then
  with `outside`). No process of the session opened one: `external`. A
  finished session's record without generations (v0.1.0-alpha.1) counts as
  complete.
- `legacy`: the replaces of that table (`net` with `tables`): `process`.
- `ipset`: the steps that ran `ipset`, else those that opened a
  netfilter socket.
- links, addresses, routes, rules: the steps that ran a routing tool
  (`ip`, `ifconfig`, `route`, `ifup`, `ifdown`, `brctl`, `bridge`,
  `vconfig`, `netplan`, `networkctl`, `nmcli`, `dhclient`, `dhcpcd`) or
  used a network ioctl. An `ip` command counts for what it acts on and
  what that takes along: `ip link` for links, addresses and routes, `ip
  address` for addresses and routes, `ip route` for routes, `ip rule`
  for rules (abbreviations as `ip` accepts them; `-batch` and other
  objects count for all). A netlink route socket alone does not count
  (glibc opens one for address lookups).
- one candidate step: `step`; several: `steps` (one of them); none:
  `external`, never restored.

## Steps

A step is one top-level command of the session; `step` 0 is the session
root's own activity outside any step.

- **Typed lines** (`hostgraph begin` with bash): bash's `PS0` hook reports
  each command line before it runs (a `step` event), `PROMPT_COMMAND` reports
  that it finished (`step_end`). Every process the shell starts while the line
  runs belongs to that line's step, including pipelines, subshells and
  background jobs (`cmd &`), whenever they act; the shell's own events
  (builtin redirections like `echo x > f`) belong to the line that is open.
  Processes started between lines (e.g. command substitutions in `PS1`)
  follow the process rule. Attribution is by process start time
  (`/proc/<pid>/stat` field 22), so it is independent of when the event
  happens. Everything the shell starts before the first typed line (bash
  startup files: `/etc/bash.bashrc`, `~/.bashrc`, `lesspipe`, `dircolors`,
  ...; the first prompt's `PROMPT_COMMAND` and `PS1` substitutions) is step
  0, "session shell"; typed lines start at step 1.
- **Process rule** (trace sessions, `sh`/dash, and bash once the user removes
  the hooks): each direct child of the session root starts a new step,
  descendants inherit their parent's. Steps are numbered when they first
  emit an event, so numbers have no gaps but are not in process start order.

The hooks are a labeling aid, not security: a session can remove or fake
them. If both hooks are removed within the same line, that line never closes
and every later command is attributed to it.

## meta.json

`mode` is `transact` for every supervised session (originals are saved).
A session's directory is made as `tx/.<txid>` (no reader lists a name
that starts with a dot) and renamed to `tx/<txid>` once its first
meta.json is durable: no transaction is visible without its meta.json.
A `try` writes it first as `status: "arming"` (before `try.jsonl` and
the armed marker, while its watcher starts and the snapshots are taken),
then `running` before its command starts; `arming` with its supervisor
gone is `crashed`, as `running` is (nothing of its command ran: the
boot rolls back an empty session), and while its supervisor runs,
`confirm` and a person's `rollback` refuse ("still arming"). A failure
before the first meta.json leaves `tx/.<txid>` (nothing ran).
Written as `status: "running"` at start, atomically rewritten at the end with
`status: "finished"` (the `final` events and the content they describe are
on disk; or `"error"`; `"aborted"`: a `try` that could not be armed, nothing ran), `end`, `exit_code`, `stats`, and
`leftover_pids` (processes that outlived the session root). `kind` is
`trace`, `shell` (`hostgraph begin`) or `try` (`shell` then says whether it
was a shell); `command` is the argv that was
started (for shells, e.g. `bash --rcfile <txdir>/shellrc -i`), `shell` the
canonical path of the session shell (or null), `end_reason` one of `exit`
(the shell or command exited), `end` (`hostgraph end`: SIGHUP to the
shell, SIGKILL after 10 s if it is still there), `hangup` (the
terminal went away, or the supervisor got a SIGHUP while the root ran and
passed it on), `signal N` (the root was killed by signal N),
`leftovers_stopped` (the root had exited and a rollback stopped the
processes it left running; the rollback wrote `stopped`, its txid and
then `leftovers` or `session`, into the transaction directory before its
signal: phase 3 step 3),
`stopped` (an unattended rollback ended the running session: SIGHUP to
its root, then the rest of its cgroup; phase 3 step 4);
`checkpoints` counts checkpoint events. `risk_zone` (sessions with a risk
zone): per zone the pre-copy's summary, `zone`, `entries`, `files`,
`bytes` (content copied), `tar_bytes`, `capped` (files with their hash
only), `not_covered` (mount points beneath it), `ms`; or `zone` and
`error`. `stats` counts `external_events`, `risk_originals` (originals
copied from the tar into `undo/`) `risk_rescan_ns`, `risk_wait_ns` (the start waiting for the pre-copy after the other snapshots) and `risk_load_ns` (reading its manifest); for the walks of directories the session created, `created_rescan_candidates` (paths looked at), `created_rescan_dirs` (directories walked), `created_rescan_entries` (entries visited), `created_rescan_ns` (all walks) and `created_rescan_end_ns` (the end's). `stats` holds counters
(`src/tx/stats.zig`): notifications, events, captured and deduplicated
files, bytes copied, `fsyncs` in total and per kind with total nanoseconds
(`fsync_undo_blob`, `fsync_undo_blob_dir`, `fsync_undo_dir`, `fsync_event`,
`fsync_group_commit`, each also `_ns`), synced events by reason
(`synced_original`, `synced_unlink`, `synced_rmdir`, `synced_rename`,
`synced_setxattr`, `synced_setattr`, `synced_uncaptured`, `synced_checkpoint`,
`synced_left`, and
`synced_policy_all` for events synced only because of `--fsync all`, each
also `_ns`), events group-committed because they touch only session-created
objects or only record-only paths (`deferred_*`), session-created objects whose identity was learned
or not (`created_tracked`, `created_untracked`), and time spent handling
notifications. They describe cost,
not content, and may grow. `user` says who started the
session: `uid` and `name` (the effective user of the supervisor),
`login_uid` and `login_name` (`/proc/self/loginuid`, set at login and kept
across `sudo` and `su`; null when unset, e.g. started from a service), and
`sudo_user` (`SUDO_USER` from the environment, or null). Names come from
`/etc/passwd` and are null when the uid has no entry. `SUDO_USER` is the
caller's word, not proof. Also records the
host (`hostname`, `os`, `kernel`), the full `hostgraph probe` result, and
supervisor settings (its `version`, `no_new_privs` and why, fsync policy, max
copy size, state dir and its guard, the session's `cgroup`, Landlock ABI and
decision) and its processes (`supervisor.pid`,
`supervisor.root_pid`: the session's root, in meta.json from just after
the clone, while the session runs; `confirm` ends it during a `loss` or
`max` clock). `rollback_data` (an int, written at
start) is the version of the data rollback relies on: object identities,
full metadata, `identity`, `final` and `held` events, capture intervals.
`1` is the first; `2` adds directory times (`parent_before`) and `clock`
(`{"coarse_res_ns"}`: the resolution of `CLOCK_REALTIME_COARSE`, which
file timestamps come from, so the rollback of a crashed session sizes
its ctime window by the kernel that recorded it). Version 1 still rolls
back, with a note that directory times are not restored. A transaction
without the field predates that data and rollback refuses it, as it
refuses a version it does not know.
`host.boot_id` is the kernel's boot
id (`/proc/sys/kernel/random/boot_id`): whether the host rebooted since.
`filesystems` (rewritten whenever the session first sees a device, so a
transaction whose supervisor died has it too) maps each `dev` that
appears in an `id` to
`{"mount_point","fstype","source","uuid"}` (from `/proc/self/mountinfo`
and `/dev/disk/by-uuid`; `uuid` null when there is none), plus
`subvol_id` on btrfs. Device numbers are not stable across reboots, so a
recorded `dev` is matched to a device by (`uuid`, `subvol_id`) on btrfs,
where every subvolume has its own device number but all share the UUID;
by `uuid` elsewhere; by `mount_point` when there is no UUID (tmpfs,
overlay) or only one side knows it (with two devices of one UUID, a
snapshot or multipath, udev's link leads to either, and moves). On btrfs the device number of a file never matches the
mountinfo line, so `mount_point` is the mount that contains the path, and
`subvol_id` is looked up when the device is first seen in the session
(so a subvolume deleted later keeps it). `subvol_id: null` means it could
not be learned; rollback refuses paths on that device. `stats` also counts
`identity_events`, `identity_found_p50_us`, `_p99_us` and `_max_us` (from
the reply to a create until its object was found), `held_events` (and `held_ns`), `final_events`,
`final_ns` and `final_bytes_hashed`, and for record-only paths
`record_only`, `record_only_bytes` and `final_record_only`.

`systemd`: `{"before", "after"}`, each `"saved"`
or why that snapshot is missing (PID 1 is not systemd, no `systemctl`, it
failed or timed out after 20 s, the write failed). `stats` counts `systemd_snapshots` and
`systemd_snapshot_ns`.

`net`: `{"netns_cookie", "before", "after"}`. `netns_cookie`: the network
namespace the session's supervisor ran in (`SO_NETNS_COOKIE`, 5.14+; a
number never used again in this boot; missing in v0.1.0-alpha.1): a
rollback puts the network back only there. `before` and
`after` map each part (`nft.txt`, ...) to its status (as in the
snapshot), with `error` when the snapshot as a whole could not be
written (then no `after` is taken). (v0.1.0-alpha.1 also wrote
`nf_tables_listener`; nothing reads it.) `stats` counts `net_snapshots` and
`net_snapshot_ns`.

`sysctl`: `{"before", "after"}`, the kernel parameter snapshots, each
`"saved"` or why that snapshot is missing (unreadable `/proc/sys`, the
write failed). `stats` counts `sysctl_snapshots` and `sysctl_snapshot_ns`.

`packages` (only when the session changed packages; written by a second
atomic rewrite of `meta.json` after the `finished` one, so a crash between
the two leaves a finished transaction without it, and the rollback
computes the diff again): the package diff between the saved original
of `/var/lib/dpkg/status` and its `final` content (`src/pkg/dpkg.zig`).
`changes` lists one object per package and architecture: `kind`
(`installed`, `upgraded`, `downgraded`, `removed` (to config-files),
`purged`, or `state`: same version, another dpkg state such as
half-configured), `name`, `arch`, `from` / `to` (the version before and
after, null when not known to dpkg then) with `from_state` / `to_state`
(dpkg's `db:Status-Status`). `debs` lists the packages whose files were
not all saved (an `uncaptured` original of a path the package listed
before the session, e.g. over `--max-copy-size`), one entry per package:
`name`, `arch`, `version` (before the session), `path` and `why` (the
first such path and why it was not saved), `paths` (every such path,
each name of a hard link, without conffiles; if there are only conffiles, the
first), `deb` (`debs/<file>` in this
directory, or null), `sha256` of that file, `source` (`archives`: copied
from `/var/cache/apt/archives`, matched by name, version and
architecture and checked with `dpkg-deb -f`; `download`: fetched with
`apt-get download P:A=V` within 60 s, 300 s for all, and none after a
download that timed out; null: none) and `error` (why there is none,
e.g. "download cancelled: a rollback of the session started": a
rollback that found the supervisor still in session end wrote
`rollback-started` in this directory, or one that stopped the session's
leftovers `stopped`: both cancel the downloads).
With a `deb`, `members` lists what a rollback can take from it (D24),
one object per path whose original was not saved (every such path of
the package, not only the first, every name of a hard link; conffiles
excluded): `path` (the live path, as capture names it: through the
diversions before the session and the merged-/usr aliases), `member` (its name in the .deb's data tar, `./usr/...`: the
path dpkg lists, before diversions and aliased directories), `data`
(the member whose bytes it has: itself, or a hard link's target),
`sha256` and `size` of those bytes, `mtime` (`"SEC.NSEC"`, as event
times: the member's), and `error` (null, or why it has no record, e.g.
not in the .deb or not a regular file). Rollback puts such a path back
from the member when the original's recorded `size` and `mtime` are the
member's: the content from the .deb, everything else from the recorded
original; otherwise the original was not the package's version and it
is not restored (`docs/rollback.md` -> Packages). A transaction without
`members` (kept before D24) gets none of this.

## The record of a `try`

`meta.json` says `kind: "try"` and nothing more about it: the events of a
`try` go on after its session has ended. They are in `<txdir>/try.jsonl`: one
JSON object per line with `v`, `seq`, `ts` as in `events.jsonl`, and `type`.
Several processes write it (the supervisor, the watcher, `confirm`, the
backstop, a rollback): each line under an exclusive `flock`, in one write,
synced (but `check` and the notice of changed ports). A last line without a
newline is ignored. `*_boot_ns` are CLOCK_BOOTTIME nanoseconds. It describes;
what decides is `decision` (`docs/try.md` -> The decision).

| `type` | Written by, when | Fields |
|---|---|---|
| `armed` | the supervisor, first | `confirm_ms`, `idle_ms`, `max_ms` (0: none), `max_fallback_ms` (a shell's, used without the keepalive signal), `keepalive` (wanted), `shell`, `start_boot_ns`, `tty`, `unit` (the watcher's), `login`: `pid`, `start_ticks`, `inode` (its socket), `peer`; null without an SSH login |
| `watcher` | a watcher, once it watches | `pid`, `n` (how many before it) |
| `keepalive` | the watcher, before it changes the login socket | `old`, `new`: `on`, `idle`, `intvl`, `cnt`; or `refused` (the call) and `errno` |
| | whoever puts it back | `restored`, and `now` (the watcher) or `by` (`confirm`); `note` when the socket is gone |
| `root_exit` | the supervisor: the shell or CMD exited | `boot_ns`, `status` |
| `loss` | the watcher: a loss signal | `signal` (`keepalive`, `unacked`, `idle`), `detail` |
| `clock` | the watcher: a clock started, or its source changed | `source` (`exit`, `crash`, `loss`, `max`), `start_boot_ns`, `deadline_boot_ns`, `now_boot_ns`, `signal` (`loss`) |
| `clock_cancelled` | the watcher: life on the connection | `signal`, `evidence` |
| `check` | a health check ran | `name`, `phase` (`before`, `start`, `interval`, `confirm`), `ok`, `exit` (-1: killed or not run), `ms`, `ports` (`ssh`), `output` (4 KiB) |
| `notice` | the watcher or `confirm` | `check`, `text` (the ssh ports changed); `supervisor_gone`; `checks_unreadable`; `exit_code`, `needs_person` (the rollback failed three times) |
| `warned` | the watcher, 60 s before the deadline | `deadline_boot_ns` |
| `confirmed` | `confirm` | `kind` (`new`; with `--from-any` also `old`, `close`, `local`, `console`, `none`), `address`, `process` (`pid`, `comm`, `start_boot_ns`), `change` (the last change it was judged against: `seq`, `step`, `op`, `what`, `ts`), `ended_running` (`--end`), `uid` |
| | who follows a `confirm` that was killed | `by`, `decided_at`, `recovered` (who) |
| `expired` | the watcher, the backstop, the boot | at boot `by`, `why` |
| `requested` | a person's `rollback` before the deadline | `by`, `pid` |
| `check_failed` | the watcher | `check`, `output`, `failures` |
| `aborted` | the supervisor: arming failed, nothing ran | `why` |
| `rolled_back` | who ran the rollback, at its end | `exit_code`; `by` when it was not the watcher, and `rollback` (its txid) when it was not the backstop either |

`<txdir>/end_snapshots`, `key=value` lines: a supervisor that died took no end
snapshots, so somebody else did. `taken_by` (`watcher` or `rollback`), `at`,
`late` (1: by a watcher started after the supervisor had died; what others
changed since then counts as the session's), `parts` (`units`, `sysctl`,
`network`), `cgroup_empty`; taken again by a rollback, also `after` (`stop`,
`kill`), `rollback`, `replaced`, `replaced_at`, `replaced_parts`
(`docs/try.md` -> The supervisor killed).

The unattended rollback is a transaction of its own: its `meta.json` has
`unattended` (below), `rolls_back` names the `try`.

## Rollback transactions

**What a session left running** (phase 3 step 3). A rollback of a
session whose root has exited while its cgroup still holds processes
(`leftover_pids` in its `meta.json`, the supervisor alive) first creates
its rollback transaction with `"planned": false`, logs the stop as an
`exec` event (`path` the cgroup, `/sys/fs/cgroup/hostgraph/<txid>`;
`argv` `["stop", "<pid>", ...]`; an unattended rollback of a session
whose root still runs: `["stop", "--root", "<root pid>", "<pid>",
...]`, SIGHUP to the root first), synced, writes its pending marker and
the session's `stopped` file, and only then signals (SIGTERM by pidfd,
`cgroup.kill` after 10 s). Once the supervisor has ended the session it
plans from the finished log and continues as that same transaction
(`planned` gone, `resumes` 0). A rollback of
a crashed session (supervisor dead) logs the same `exec` event before
it stops what is left in the cgroup, then removes the cgroup. An
unattended rollback gives the supervisor 30 s after the stop to leave
`running`; then it kills it and plans the session as a crashed one
(`"supervisor_killed": true` in the rollback's `meta.json`, kept on
resume; `docs/try.md` -> How late a deadline rollback can be).

**A partial end.** A transaction whose `meta.json` still says
`running` has no complete end, whatever `final` events its log holds
(the supervisor died, or was killed, while writing them): rollback
ignores them and judges the session by its end E (`docs/rollback.md` ->
The session's end), recorded in its `end_state` (see The session's end
state). The rollback's meta.json says which E it judged by:
`session_end: {case, at, boot}` (`case` also `finals`, then without `at` and
`boot`; absent when
`end_state.unread` says that neither tells what the session left).

`hostgraph rollback TX` is itself a transaction (phase 2, D3) in the same
state dir, with the same files (`debs/` and `members/` included, D24),
so it can be shown, resumed and rolled back; one that `rollback.sh`
finished (`completed`) cannot be rolled back: the script keeps no log.
Its `meta.json` has `kind: "rollback"`, `mode: "rollback"`,
`rolls_back` (the full txid), `to_checkpoint` (`{"n", "label",
"seq"}` of `--to N`, the checkpoint event's number, label and seq in TX;
null for a full rollback; `command` then ends in `--to N`),
`conflicts` (`stop`, `skip_conflicts` or `force`), `rollback_data`,
`user`, `host` (with `boot_id`), `supervisor` (`pid`, `version`, `state_dir`,
`state_dir_canonical`), `filesystems` (rewritten when a new device is
seen), `status` (`running`, then `finished`: done and verified,
`incomplete`: steps skipped or verification failed, `interrupted`: an
error stopped it, rerun to resume) with `end` and `exit_code`,
`summary` (`steps`, `ran`, `done` (found already done), `skipped`,
`failed`, `verified`, `mismatches`), `from_package` (package files the
rollback put back from a kept .deb's member, D24: `path`, `package`,
`version`, `sha256` of the member; what `show` lists as "restored from
the package archive"; written by the binary only), `links` (files
that had several names before the session whose names are not all one
inode after the rollback: `names` (the names one inode holds, the first
put back first), `separate` (names put back as separate copies: a link
could not be made), `nlink_before` (names before the session: the
original's `nlink` less links the session made before it was recorded),
`nlink_now`; `show` lists them as `links`; written by the binary only;
`--json` has the same key), `packages` (a rollback of package
changes, after its file steps: `changes` as in the session,
`not_saved`: one object per package with files whose original was not
saved that no step took from a kept .deb, with `name`, `arch`,
`version`, `paths` (every such path), `detail`
(e.g. "no .deb kept") and `command` (the repair, by hand); `debs` (D24:
the rollback's end kept the `.debs` of the versions it took away whose
files it could not save, in its own `debs/`, for a rollback of it; the
same objects as a session's `packages.debs`, members included: `version`
is the version the rollback removed or replaced; written after the
rollback's summary, its locks released, while `keeping` in its
directory holds its pid, with downloads of 120 s for all; absent if it crashed meanwhile); `skipped`: one
object per package with files the rollback skipped (conflicts), with
`name`, `arch`, `version` (before the session), `paths` and `command`;
`dpkg_query`
(`as before`, or the differences from the saved state), `dpkg_audit`
(`clean` or its output), `dpkg_verify_problems` (lines on paths the
rollback did not put back), `dpkg_verify_as_before` (a count: lines on
paths put back as they were, which differed from the package before the
session already), `processes` (processes that still
map or hold a file the rollback removed or replaced) and, only for an
unattended rollback, `left` (why the package part was left, e.g. dpkg was
running), `db_conflict` (it went on past a conflict on the package database: its
path; no dpkg checks) and, with either,
`access_forced` (the package's access files put back anyway: the
package database and they now disagree)), `app_data` (one object per application data directory with paths the session
made, changed or deleted, left as they are: `dir`, `paths`, a count; also in
`--json`, a dry run's included), `units` (always:
`not_handled`, only when units were not rolled back, says why, e.g. "PID
1 is not systemd" or a missing snapshot;
`same_boot`, `actions`: one object per action with `action` (`stop`,
`start`, `restart`, `enable`, `disable`, `mask`, `unmask`,
`daemon-reload`, `reset-failed`, `reload` of the ssh service), `unit`, `reason`, `outcome` (`done`, `failed`,
`not_needed`, `skipped`, `listed`: not done, `--no-units`;
`unfinished`: the late part's call limit passed; `per_connection`: a
restart not done, the unit an instance of an `Accept=yes` socket, named
in `detail`) and `detail`;
`left`: unit changes left as they are, with `unit`, `what`, `why`),
`sysctl` (only when the range has kernel parameters to write back,
report or not cover: `not_handled` after a reboot, `same_boot`,
`actions`: one object per key with `key`, `value` (to write), `reason`,
`external` (changed outside the session's tree), `outcome` (`done`,
`already`, `forced`, `conflict`, `skipped`, `failed`; in a dry run or a
stop `todo`, or `after_stop`: judged after what the session left running is
stopped) and `detail`; `left`: outside changes left as they are,
with `key`, `why`), `network` (only when the range has network
snapshots: `not_handled`, with why: after a reboot, in another network
namespace, for a rollback, when the live state cannot be read, or, in a dry run,
while what the session left still runs; `same_boot`, `objects`: one per changed object with `object`,
`source`, `change`, `outcome` (`done`, `already`, `todo`, `conflict`,
`left`: left whole with a conflict in its table or its link not put
back, `cannot`: not supported, `failed`: not as before after the
rollback) and `detail`, `forced` (true: it changed after the session
and was put back anyway, `--force` or unattended), `unexplained` (true: no
commit in the log explains it, Network state); `unknown`: keys of objects that
what the session left running changed, so what the session left is not known:
left; `actions`: per action run, `backend` (`nft`,
`iptables_nft`, `ip6tables_nft`, `netlink`, `iptables_legacy`,
`ip6tables_legacy`, `ipset_before`, `ipset_after`, `ip`), `label`,
`outcome` (`done`, `failed`), `detail`; `not_compared`: snapshot parts
missing on one side), `unattended` (phase 3 step 4: `reason`
`expired`, `check-failed`, `boot` or `requested`; `at`, the first run's start;
`accounts`, per forced account file its `path` and the `names` whose
lines differed, never a hash, `unread` true when what was there could
not be read: no names, no copy of it; absent for a user-run rollback),
`resumes` (how many times a later run continued it; `start` stays the first run's), `test` (hidden
test options a run used: `early_steps` of `recover --test-crash-at early-steps:N`
(`early-judged:N` leaves none: nothing was begun),
`early_slow_ms`, `early_hang` and `passphrase` of the failpoints `early-slow:MS`,
`early-hang:N`, `boot-passphrase`, `boot_crash` and `ext_err` of
`boot-crash:...` and `boot-ext-eio|enospc`, `ssh_units`
(`SOCKET,SERVICE`) and `sshd_config` of `rollback --test-ssh-units`, `--test-sshd-config`;
absent otherwise), `reboot` (phase 3 step 5, the boot split's reboots,
R2' and R5: `state` `wanted` (it changed something in this boot, its
file plan finished; also after a request that failed: `needs_person` says why),
`not_made` (a passphrase, R5, or a failed step, with `why`),
`made` (the last reboot was requested in an earlier boot), `limit` (it
changed something again after both reboots); `boot` this run's boot,
`boots` the `rebooted` mark's; absent when no boot part asked), `planned`
(`false` while the rollback has only stopped what its session left
running: phase 3 step 3, below; else absent), `end_state` (the objects this
run judged into the session's `end_state`: `judged`, how many, and `ms`,
how long that took; kept by a resume; `unread`: the file could not be
read and this rollback goes without it, the file and why; from the
rollback's first change on it stays as it is, there or not, whatever a
later run finds: `docs/rollback.md` -> Hostgraph's own files), and `clock` as in a session.

### The session's end state

`<session txdir>/end_state` (`docs/rollback.md` -> The session's end): one
file per session, lines of fields split by `|`, the last field `.`:

```
v=1
E|stopped|1797412147123456789|5123456789012|<boot id>|.
O|<key>|s|file|420|0|0|5|2026-12-21 20:29:17.123456789 +0000|<xattrs_sha256>|<flags>|<project id>|<sha256>|.
O|<key>|c|left|2026-12-21 20:29:18.000000001 +0000|.
O|<key>|m|.
O|<key>|f|session|ok|.
O|<key>|f|<rollback txid>|kept|2026-12-21 20:29:18.000000001 +0000|.
```

- `E`: the session's end, only without `final` events: `stopped`, `boot`
  or `last_event`, CLOCK_REALTIME and CLOCK_BOOTTIME in ns, the boot.
- `O`: an object; the key is its identity in the session's log: `dev` as
  `major:minor`, `ino`, and the birth time (`sec.nsec`), `g` and the inode
  generation, or `-`, split by blanks.
  - `s`: what the session left, the fields of a `final` event: kind, mode,
    uid, gid, size, mtime (as `stat -c %y` prints it with TZ=UTC0), the
    xattrs hash (empty: not read), the flags rollback compares as `lsattr`
    letters (`-`: not read), the project id, the content's hash (regular
    files up to the session's `--max-copy-size`, not of a class never
    restored; else empty: the size is compared). `l`: the same, and it
    changed after the session's last event on it: counted as the
    session's, and listed.
  - `c`: a change that is not the session's: why (`left`: after L, by
    nothing it left running; `end`: after E; `last`: after its last
    recorded event, nobody can tell by whom; `running`: a process of it
    that the stop could not end may still write) and the ctime it was
    judged by.
  - `m`: not found where the session left it.
  - `f`: a directory's times against its `final` event in the log named
    (`session`, or the rollback whose state it is): they go back (`ok`), or
    are kept, with the ctime found.

The first `E` and an object's first line (per log, for `f`) stand. Added
to only: in one write under `flock` (LOCK_EX) on the file, then the file
and its directory are synced. A line without its last field was cut by a
crash and says nothing; whoever adds next ends it first. A file with
another version, or a whole line of an unknown form, is refused.
v0.1.0-alpha.1 kept a rollback's directory-times decision in its own transaction
(`dir_times` in its `meta.json`): such a rollback is not gone on with, nor is one
made after it (docs/rollback.md -> The session's end).

Its `events.jsonl` is the rollback's write-ahead log. Each plan step logs
its mutation in the ops a session uses, before the action, with `rb_step`
(the step's index in the plan) and `rb_of` (the seq in TX of the event
it inverts):

- putting an original back (`recreate`, `replace`, an atomic `restore`):
  `create` (or `mkdir`, `symlink` with `target`, `create` with `node`) of a
  temp name `.hostgraph-rb-<step>-<hex>` in the target's directory, then
  `rename` of the temp name over the target with `to_before` and `to_id`
  (what it replaces, its content saved in this transaction's `undo/`) or
  `to_before: null`, both written and synced before the temp exists (the
  rename has no `id`), then `identity` of the new object with `of` (the
  create) and `rb_obj` (the plan's object number in TX). The one
  exception to the identity rule above: this rename comes between the
  create and its identity. When the file itself still has another name,
  the temp name is a `link` of it instead (`target`: that
  name, `id`: the file's, as for a session's `link`; no content to save), group-committed like a create, with the
  same rename and `identity` (the original's own identity). The same
  holds for a name that an earlier step of the rollback put back for the
  same file (a file that had several names; `target`: that name, any
  directory): its `identity` is the inode that step made. A file that the
  rollback reaches by its `handle` has no name that it knows: that `link` has
  `id` and no `target`. If the session had changed the file, a `write` of the temp
  name follows it, before the `rename`: `id` and `before`, the session's content
  saved in `undo/`, synced with them before the temp name exists;
- a restore in place (metadata only, or content when other hard links
  share the inode): `setattr` or `write` with `id` and `before` (content
  saved);
- moving a name back: `rename` with `id` (the moved object keeps content
  and metadata) and `to_before`/`to_id` if it replaces something;
- `exchange` back: `rename` with `exchange: true`, `id`, `to_id`,
  `to_before`;
- removing a session object: `unlink` or `rmdir` with `id` and `before`
  (content saved);
- a recreated directory: like any original put back, `mkdir` of a temp
  name, `rename` into place, `identity`;
- clearing or setting immutable/append-only (`clear +i`, `set +i` plan
  steps): `setattr` with `id`, `before` (captured) and
  `flags_before`/`flags_new`;
- putting a directory's times back (`times` plan step): `utimes` with
  `id` and `before`.

Unit actions (`docs/rollback.md` -> Units) are logged as `exec` events
with `step: 0`, the `systemctl` path and its `argv`, synced before the
command runs; they carry no `rb_step`. `is-active` is not logged, and
`daemon-reload` only before the unattended reload of a socket-activated sshd.

Network actions (`docs/rollback.md` -> Network) run after the unit
stops, before the file steps: each is an `exec` event with `step: 0`,
`path` the tool's path (`netlink` for a delete over netlink), `argv`
(the tool and its arguments, `<net/action-N.txt` for its input) and
`objects` (the keys of the objects it puts back), synced before it runs.
A resumed rollback reads them: an object an earlier run acted on is not
a conflict.

Kernel parameters (`docs/rollback.md` -> Sysctl) are written after the
units (`net.*` keys after the network actions): each write is an op `sysctl` event (`key`, `value_before` the
live value, `value` the one written, `step: 0`, no `rb_step`), synced
before the write. So in a rollback transaction the file `final` events
are followed by the unit `exec` events, the `sysctl` events, and then
one `final` per key written (`key`, `value`: the value read back).

Its own entry changes carry `parent_before`/`to_parent_before` like a
session's, but durably: the times record is on the step's write-ahead
event or on a create synced with it (the temp's create and its rename's
WAL event), so it is on disk before the directory changes. After the last entry change, every directory recorded that
way and not restored by a `times` step gets the times it had then (a
restore through a temp file changes its directory too): a `utimes` event
without `rb_step`, group-committed. Recreated directories get their
original times in the same pass.

Mutations of names that existed are synced before the action (invariant
1); creates of new names are group-committed. After the action is
durable, `rb_done`; a step not run, or one that failed in its action, gets
`rb_skipped` with the reason; one found done that no earlier run of the
rollback did, neither. If what a step replaces cannot be saved, an `uncaptured`
event (`for`, `rb_step`, `rb_of`) comes first, and the mutation has its `seq` as
`prior` or `to_prior`.
Steps run in batches of up to 256 independent steps (none touches a path
at, above or beneath another's): the batch's blobs are made durable
(`syncfs` of the state dir's filesystem), then its events are written
and synced together, all before the batch's first action; the temp
files of originals are written and their filesystems synced before any
is renamed into place; after the actions those filesystems are synced
again, then come the `rb_done` events. So within a batch a step's events
may precede the actions of steps logged after it, and a crash can leave
several logged steps without their action; a resumed run redoes them. At the end come `final` events for every
path the rollback touched (every directory whose times it put back as
they were before its first entry change counts, also when they were
already back) and a sync, then `meta.json`.

**Resuming.** While a rollback runs, `/var/lib/hostgraph/pending/<its
txid>` exists (`key=value` lines: `v`, `rollback`, `rolls_back`,
`state_dir`, `conflicts`, `rollback_sh`, and `to` for `--to N`); it is
removed after verification. `rollback_sh` is the rollback's own
`rollback.sh`, written from its plan into its transaction directory
before the marker names it. The transaction's scripts refuse to run while a
marker names its transaction, unless given `--pending MARKER` (the boot
unit's fallback when the binary is gone), and then only the script the
marker names (same device and inode). Then it takes the conflict
choice from the marker (unless given), goes by the session's `end_state`
as every run, keeps
the times of the directories the binary's run changed entries in as that
run recorded them (the first `parent_before` or `to_parent_before` per
device and inode in the rollback's `events.jsonl`, matched to the
directories of the plan's steps; it relies on the writer's field order
`"id":{"dev":"MAJ:MIN","ino":N,...},"atime":"S.N","mtime":"S.N"`), so
its end puts those back as the binary's would, removes the binary's leftover
temps (`.hostgraph-rb-<step>-<hex>` next to a step's path), and when it
finishes (exit 0 or 4) writes `completed` into the rollback's transaction
directory (the marker's `rollback`; never the session's), synced and
renamed into place, then removes the marker. `completed` is `key=value`
lines: `v=1`, `by=rollback.sh`, `status` (`finished` or `incomplete`),
`exit_code`, `end` (UTC, seconds), `end_ns` (the same moment in
nanoseconds since the epoch, from `date +%s%N`; empty when `date` has no
`%N`), `done`, `already`, `skipped`, `verified`. Both are taken after the
script's last change: a later rollback of the session trusts a path's
state only if its ctime is earlier than `end_ns` minus the coarse clock's
window (3 ticks + 1 ms, the coarser of the session's, the rollback's and
the running kernel's tick); without `end_ns`, the start of `end`'s
second stands for it. The script appends nothing to `events.jsonl`, and
`meta.json` keeps the binary's `running` or `interrupted`; `list`,
`show` (`finished by rollback.sh`, JSON `finished_by`), `recover` and
`rollback TX` take `completed` as the rollback's end.

**The boot split** (phase 3 step 5, docs/rollback.md -> The boot
split): a rollback resumed at boot runs its early part (`recover
--boot`) and its late part (`recover --late`) in the same transaction,
the late one a resume of the early one. Marks in its transaction
directory, `key=value` lines, synced and renamed into place
(`src/rollback/bootsplit.zig`):

- `early`: `v=1`, `boot` (the boot id), `starts` (consecutive boots
  that started the early part without an outcome), `outcome` (`none`
  while it runs, `done`, `timeout`), `at` (UTC); written before the
  early part acts and again with its outcome.
- `files_done`: `v=1`, `boot`, `mono_ns` (CLOCK_MONOTONIC), `at`;
  written when the early part's file plan ran to its end.
- `stepped`: `v=1`, `boot`, `by` (`hostgraph`, `rollback.sh`), `at`;
  written before the first change of a boot (a plan step that runs, a
  package file taken from a kept .deb included, an enablement link; not
  a directory's times alone). R2''s
  "did the rollback change anything in this boot" is `boot` = this boot.
- `rebooted`: `v=2`, `boots` (the boots the reboots were requested in,
  oldest first, space-separated, at most two), `boot` (the last of
  them), `by`, `at`; durable before each request. `v=1` (one reboot,
  `boot` only) is read as one boot.

After the early part `meta.json` says `interrupted`; it has no `final`
events (the late part of the clean boot writes them). An enablement
link put back or removed as a file is a `symlink` or `unlink` event
without `rb_step` and `rb_of` (`before` with the link's target,
`parent_before`), synced before the change, with an `identity` event for a new
link and a `mkdir` and its `identity` for a `.wants` directory that was missing;
the late part gives it a
`final`, and a rollback of the rollback puts it back as for any such
event.

A pending run that **stops** (`rollback.sh --pending` exiting 1, 2 or 3:
a failed step, a refusal, conflicts; `recover --boot` or `--late` with a
resume exiting 2 or 3, `--late` also 1) would stop the same way at every boot: it writes
`needs_person` into the rollback's transaction directory (`key=value`
lines: `v=1`, `by` (`rollback.sh` or `hostgraph`), `exit_code`, `at`
(UTC); the boot parts' own stops have `reason` (`failed`: a step
failed; `limit`: it changed something again after its two
reboots; `reboot`: the reboot was not made, a passphrase or a failed
request, and the marker stays), `boot` and `why` instead of
`exit_code`), synced and renamed into place, then removes the marker
(not for `reason=reboot`: a reboot by a person finishes it). The
rollback stays unfinished, and `hostgraph rollback TX` (or the script without
`--pending`) continues it; but `reason=limit` ends it (`meta.json` says
`incomplete`). `list` and `show` give its status as `needs_person` (for
`reason=reboot` only in the boot it names, then as `interrupted`). A marker of a rollback started unattended
has the line `unattended=REASON` (`expired`, `check-failed`, `boot`, `requested`):
`rollback.sh --pending` then forces access objects and leaves the
package part as the binary does (docs/rollback.md -> Unattended
rollback). A resumed run (`hostgraph recover`, the boot unit, or
`rollback TX` again) appends to the same log: `seq` continues after the
last complete line (a torn last line is cut off). It first removes
leftover temp names (a logged create whose name still exists) with
`unlink`/`rmdir` events of that step. A step that an earlier run acted on
and that is found done gets its `rb_done` if the crash lost it, so every
step with actions has exactly one `rb_done`. A step interrupted between
its WAL event and the syscall logs its action again when it is redone.

A resumed run's `final` events cover the paths of every earlier run of
the same rollback too, so the last run's log describes the state the
rollback left. The paths of steps the last run left out (a conflict,
a failure) get none: an earlier run may have changed one, and somebody
after that.

**Chained rollbacks.** After `rollback TX --to N`, a rollback of
TX to an earlier checkpoint (or a full one) replays TX's events up to the
session's end, none left out; where each object is now, which file it is and
what of it is back comes from its own `from.jsonl` (`docs/rollback.md` ->
Chains, with the format). Refused (exit 2): a rollback of TX to a later point than an
earlier one went to, and one to another point than an unfinished one
(`docs/phases/phase-2.md` step 7 has every rule).

A later `hostgraph rollback TX` reads earlier rollbacks of TX (their
`identity` events with `rb_obj`) to recognise objects they created (a
temp's identity counts only if its `rename` was logged, the temp name is
gone and no resume removed it), and
rollbacks of other transactions (`rename` events with `to_id`, and the
temp's `identity`, or the rename's `id` in older logs) to follow an
object that a rollback replaced with a restored copy.

## Derived views (`hostgraph show --json`, `hostgraph list --json`, `blame`)

Computed from `meta.json`, `events.jsonl`, the undo blobs and the current
files; not part of the log and not a stable contract yet (phase 1). Strings
use the same escaping as the log (`\udc80`–`\udcff` for non-UTF-8 bytes).

`show TX --json` is one object:

| Field | Meaning |
|---|---|
| `v`, `view` | `1`, `"show"` |
| `txid`, `status` | `status` is meta's, except `crashed`: meta says `running` (or `arming`) but the supervisor pid no longer runs a `hostgraph` binary |
| `lines_against` | `"current files"`: line counts compare the saved original with the file as it is now; `changed_since_session` on a change says the file differs from its `final` state |
| `log_partial_tail`, `log_bad_lines` | the log ended without a newline (ignored); lines that did not parse (skipped) |
| `meta` | `meta.json` as is |
| `checkpoints` | `n`, `label`, `seq`, `ts`, `step` |
| `steps` | per step: `step`, `label` (the typed line, `(line not in history)`, or the argv of the step's top process), `typed`, `line` (typed steps), `first_seq`, `duration_ms`, `ended`, `processes` (`pid`, `ppid`, `name`, `argv`, `daemon_client`; Hostgraph's own processes left out), `changes` (net within the step) |
| `originals_saved` | how many of `paths` have `original_saved` (below, Originals saved) |
| `paths` | net changes over the whole session |
| `network` | the `netstate` events: `object`, `source`, `change`, `by`, `steps`, `outside` |
| `outside` | the `external` events not attributed to the session: `path`, `change`, `found`, `reason`, `copied`; not those of unit links |
| `finished_by` | a rollback that `rollback.sh` finished |

A change: `path`, `to` (renames), `change` (`created`, `changed`,
`removed`, `renamed`, `denied`), `detail` (the text `show` prints), `sysctl`
(a kernel parameter: `key`, `before`, `end`),
`class` (path class of the final name, see `docs/path-classes.md`),
`unchanged_now` (opened for writing, but byte for byte the saved original
now: lock files, `touch`), `changed_since_session` (the file now differs
from the content its `final` event recorded: it was edited after the
session, and the line counts include that; false without a `final`
event), `lines_against` (what the line counts in `lines` or `detail`
compare the original with: `"session end"` when the file now has the
content its `final` event recorded, `"current file"` when it differs or
there is no `final` hash; null without counts), `hidden_by_default` (unchanged now or in a
hidden class; text output leaves it out unless `--all`),
`original_saved`, `uncaptured` (reason or null), `lines` (`added`,
`removed`, `approximate`, or null when not computed: not text, over 1 MiB,
no original, file gone), `fate` (step changes only: what a later step did
to the path, `kind` `removed`, `renamed` (with `to`) or `changed_again`,
and `step`; null when nothing did; the first later removal or rename wins
over a later change), `pid` (the process that left the path this way),
`first_seq`.

Net change of a path over a set of events: existence before the first event
and after the last. Not there before and not after (a temp file, a
`*.dpkg-new` name) is no change; there before and after with any mutation is
`changed`; a removal by rename whose destination did not exist before and
exists after (through any temporary names) is one `renamed` change. Over the
whole session a file created and then renamed is simply `created` under its
final name. Directory renames are recorded as one path (see
`docs/notes.md`, known gaps).

`list --json` is an array of `txid`, `kind`, `status` (as in `show`; for a
session that was rolled back what became of it instead, e.g. `rolled back`,
`rolled back to checkpoint N`, `rolled back, with exceptions`, `rollback
interrupted`; `unreadable`, with `kind` `?`, for a transaction that cannot be
read), `try` (a `try` only: `waiting`, its decision, `aborted`, `not armed`,
`decision unreadable`), `user` (the login
name, else login uid, else `SUDO_USER`, else the effective user),
`steps_with_changes` (a rollback's: the session steps it undid),
`actions` (rollback transactions only: the plan's action count, meta
`summary.steps`, else the highest `rb_step` + 1 so far; the text table's
STEPS column shows it), `paths_changed`, `command` (a rollback:
`rollback <short id>[ --to N]`), `start`, `end`, newest first.

**Originals saved.** One count, one function (`originalsSaved` in
`src/view/model.zig`), wherever it is shown: a shell session's end line, the
`changes` row of `show`, `originals_saved` here. It counts the session's net
changes (`paths`) whose original a rollback has: of a file, directory or link
the state before the session, with its content; of a kernel parameter its value before. Not counted: what the session created
(there is none), what was not saved (`uncaptured`), a record-only path, a
denied call, a path that is in the end as if never touched (a temp file). The
end line leaves the count out if the log is over 64 MiB or cannot be read.

**The summary** (`show TX` without an option) counts what it does not list.
Nothing a decision needs is only in another view: units, packages, kernel
parameters, network objects, what a rollback does not cover (`not covered by
a rollback`, as its dry run says), changes outside the session, originals not
saved, application data and the counts per class and top directory each have
their row, and what is cut has its count and the option that lists it. The
units are those a rollback of the session would act on (`systemd.plan`, from
the two snapshots); a crashed or running session has no end snapshot, and the
row says so. The paths come last, those first that no other row explains: what
a rollback cannot put back, then `system` paths whose last event was not made
under dpkg (its `chain`), then those dpkg left (the row `packages`), each with
the paths that existed before first; 10 of them, fewer (never under 3) when
the rest needs the rows of a 24-row terminal. A kernel
parameter written with the value it had is counted, here and with `--files`;
`--all` and `--tree` list it.

In a rollback transaction's log a move back is a `rename` without a
`before` (no state is saved for a move): a `rename`'s source with no
earlier event and no `prior` counts as existing, so the move is one
`renamed` change (`show`: "moved back").

**`blame PATH`** is text only. Every transaction is read, newest first; per step
(a rollback: once, whatever steps it undid) the net change as above whose path
or new name is PATH is a row: the time and the process (`chain`; for an
attributed `external` event its `by`) of its `last_seq`, the person as in
`list`, and the step's label. A rename of PATH, or of a directory above it, is a
row too, and what is older is looked for under the older name. The row of a
kernel parameter has the value before it and after it: known are the one before
the session's first write (`value_before`) and the one at its end (`final`);
`?` is one between two writes of the same session. An `external` event that is not attributed is
"outside the session", with its reason; its time is when it was found. A denied
call is no change. Rows are sorted by the time of the change: sessions overlap.
PATH is taken as the log has paths: its directory resolved as far as it
exists, its last name not followed.

The last line compares the path now with its `final` event in the transaction of
the newest row, by the function that judges conflicts (`differs` in
`src/rollback/live.zig`): type, mode, owner, content (without a hash: size and
mtime), xattrs, flags. Without that event (the session runs or crashed, or
another name was recorded, as for a file in a renamed directory) it is not
compared. Limits:

- A write through another name of the file (a hard link) is recorded under
  that name: no row, "not as left by".
- `rollback.sh` writes no events: what it put back has no row, "not as left by".
- A file opened for writing and not changed counts as changed, as in `show`.
- Of two sessions that ran at once, one renames PATH: what the other did to the
  other name after or before that may be missing. The rename has its row; ask
  for that name.
- Two directories exchanged with each other (`RENAME_EXCHANGE`) are not
  followed.
