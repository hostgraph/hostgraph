# Event log format (schema v1)

`/var/lib/hostgraph/tx/<txid>/events.jsonl`: one JSON object per line,
append-only. This file is part of the rollback contract (invariant 4): a human
with `jq` and coreutils must be able to read it without Hostgraph.

## Transaction directory

```
tx/<txid>/
  meta.json        written at start (status "running"), rewritten atomically at the end
  events.jsonl     mode 0600
  undo/ab/ab3f...  original contents, named by sha256, mode 0600, never hardlinks
```

`txid` is `YYYYMMDDTHHMMSS.mmmZ-xxxxxx` (UTC start time + 6 random hex), so
txids sort by start time.

## Durability

Every event is written with one `write(2)` on an `O_APPEND` fd. Undo blobs
are written to a temp file, fsynced, renamed into place and their directory
fsynced before the event that names them is written.

`--fsync group` (default), invariant 1:

- synced (`fdatasync`) before the syscall continues: every event with a
  non-null `before` or `to_before` (an original), and every `unlink`,
  `rmdir`, `rename`, `setxattr` and `uncaptured` event;
- group-committed: everything else (`exec`, creates, changes to paths whose
  original is already in the log). One `fdatasync` at most
  `--fsync-interval` ms (default 50) after the oldest pending event, and at
  session end.

A crash can lose only group-committed events; their loss can leave new files
behind after rollback, never lose an original. Since any `fdatasync` makes all
earlier lines durable, the log after a crash is always a prefix of what was
written.

`--fsync all`: every event that precedes a mutation is synced before its
syscall continues (slower; `meta.json` records the policy and interval).

A reader must tolerate a final line without a trailing newline (supervisor
killed mid-write): ignore it.

## Common fields

Every event has, in this order:

| Field | Type | Meaning |
|---|---|---|
| `v` | int | schema version, `1` |
| `seq` | int | 0, 1, 2, ... per transaction, no gaps |
| `ts` | string | RFC 3339 UTC with milliseconds |
| `step` | int | top-level command: 0 is the session root itself, each direct child of the root starts a new step, descendants inherit their parent's |
| `pid` | int | thread group id of the acting process |
| `chain` | [string] | process names from the session root to the acting process (`exec` events: up to the parent). An ancestor that was never observed is `"?"` |
| `op` | string | see below |
| `path` | string or null | canonical absolute path (symlinks in directories resolved; the last component is resolved only if the syscall follows it) |
| ... | | op-specific fields |
| `prior` | int | present instead of `before` when the path was already touched in this transaction: the `seq` of the event that holds its original state |
| `before` | object or null | state of `path` before the session first touched it; `null` = did not exist (or not applicable, see op) |
| `after` | null | filled at commit time (phase 2); always `null` in phase 0 |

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
  `uncaptured`.
- `link`: symlinks only, the original target.
- `same_inode_as`: hardlinks. The inode was already captured under another
  name by event `seq` N; the content saved there is the original for this
  path too. Not copied again (its current content may already be modified).

First-touch rule: per canonical path, the first event records `before`
(including `null` for "did not exist"). Every later event on that path carries
`prior` instead. So for rollback, the original state of each path is in
exactly one event.

## Ops

| `op` | When | Extra fields |
|---|---|---|
| `exec` | `execve`, `execveat` | `path` (canonical binary), `argv`, `argv_truncated` (true if over 256 args or 16 KiB). No `before`. Not synced: it mutates nothing |
| `create` | new file via `open*`/`creat` with `O_CREAT`, `mknod*` | `flags`; `node` for `mknod` (`fifo`, `chr`, ...). `before: null` |
| `write` | existing regular file opened for writing without `O_TRUNC` | `flags` |
| `truncate` | `O_TRUNC` open, `truncate(2)` | `flags` for opens |
| `unlink` | `unlink*` | |
| `rename` | `rename*` | `to`; `to_before` (object, or `null` = destination did not exist) or `to_prior`; `exchange: true` for `RENAME_EXCHANGE` |
| `mkdir` / `rmdir` | | |
| `chmod` / `chown` | `chmod`, `fchmod`, `fchmodat`, `fchmodat2`, `chown` family | `new_mode`; `new_uid`, `new_gid` (`-1` = unchanged) |
| `link` / `symlink` | `link*`, `symlink*` | `path` is the new name, `target` what it points to. For `linkat(fd, "", ..., AT_EMPTY_PATH)` of an `O_TMPFILE`, `target` is the fd's description |
| `setxattr` | set or remove an xattr (all variants incl. `setxattrat`) | `xattr` (name), `xattr_remove`, `xattr_before` (base64 of the old value, or null), `xattr_before_state` (`absent`, `too large ...`, `unreadable: errno N`) |
| `setattr` | `file_setattr` (6.17+) | old flags are **not** recorded |
| `denied` | the supervisor refused the syscall with `EACCES` (writes beneath the state dir) | `for` (the op that was refused), `reason` |
| `uncaptured` | the mutation happened (or may happen) but the original could not be saved | `for` (the op), `reason`; `before` with metadata when known |

`uncaptured` reasons include: file over `--max-copy-size`; unreadable; block
device; pseudo-filesystem (`/proc`, `/sys`, `cgroup2`, ...) path; inherited
writable fd (at session start, `seq` 0..n, `chain: []`); open-by-handle that
could not be resolved.

An event is written before the syscall runs, so a syscall that then fails
(e.g. `ENOENT`, `EACCES`) still has an event.

## meta.json

`mode` is `transact` for every supervised session (originals are saved).
Written as `status: "running"` at start, atomically rewritten at the end with
`status: "finished"` (or `"error"`), `end`, `exit_code`, `stats`, and
`leftover_pids` (processes that outlived the session root). Also records the
host (`hostname`, `os`, `kernel`), the full `hostgraph probe` result, and
supervisor settings (`no_new_privs` and why, fsync policy, max copy size,
state dir, Landlock ABI and decision).
