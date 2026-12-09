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
  shellrc          bash sessions only: the rcfile with the prompt marker and step hooks
```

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
  `rename` and `setxattr` event unless every object it touches was created
  in the session (see below); every `uncaptured` and `checkpoint` event (a
  checkpoint the user was told about must survive a crash);
- group-committed: everything else (`exec`, creates, changes to paths whose
  original is already in the log, and removals, renames and xattr changes
  of objects created in the session, e.g. `foo.dpkg-new -> foo` when `foo`
  did not exist). One `fdatasync` at most `--fsync-interval` ms (default
  50) after the oldest pending event, and at session end.

"Created in the session" follows the object, not the path. The supervisor
learns the identity of each object the session creates (dev, ino and birth
time from `statx`, or the inode generation from `FS_IOC_GETVERSION` where
the filesystem has no birth time) at the next notification after the
create; an object born before the session started is never counted. A
rename moves the object, so the property moves with it; a directory created
in the session stops counting once a pre-session object is moved or linked
anywhere beneath it. An object whose last name is removed leaves the set,
so a reused inode number is not mistaken for it. Anything the supervisor
cannot prove to be session-created is synced. `meta.json` `stats` counts
the group-committed ones (`deferred_unlink`, `deferred_rmdir`,
`deferred_rename`, `deferred_setxattr`).

A crash can lose only group-committed events; their loss can leave leftover
objects after rollback, never lose, overwrite or misplace a pre-session
object. Since any `fdatasync` makes all
earlier lines durable, the log after a crash is always a prefix of what was
written.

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
| `exec` | `execve`, `execveat` | `path` (canonical binary), `argv`, `argv_truncated` (true if over 256 args or 16 KiB), `argv_redacted` (the bash step hook's own `hostgraph _step` exec: argv cut to 3 elements, the typed line is only in the `step` event). No `before`. Not synced: it mutates nothing |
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
| `checkpoint` | `hostgraph checkpoint LABEL` inside the session | `n` (1, 2, ... per session), `label` (at most 256 bytes). `path: null`, `pid` and `step` are the caller's. Synced |
| `step` | a typed command line starts (bash sessions with the step hook) | `line` (as in bash history, a multi-line command joined by bash; `null` when the line did not reach history: `HISTCONTROL=ignorespace`/`ignoredups`, `set +o history`), `line_truncated` (over 16 KiB). `step` is the new step's number, `pid` the hook process |
| `step_end` | the shell is back at its prompt after that line | `step` is the step that ended. Missing when the line never returned (`exit`, the hook was removed) |

`uncaptured` reasons include: file over `--max-copy-size`; unreadable; block
device; pseudo-filesystem (`/proc`, `/sys`, `cgroup2`, ...) path; inherited
writable fd (at session start, `seq` 0..n, `chain: []`); open-by-handle that
could not be resolved.

An event is written before the syscall runs, so a syscall that then fails
(e.g. `ENOENT`, `EACCES`) still has an event.

Readers must ignore fields they do not know; new optional fields do not
change `v`.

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
Written as `status: "running"` at start, atomically rewritten at the end with
`status: "finished"` (or `"error"`), `end`, `exit_code`, `stats`, and
`leftover_pids` (processes that outlived the session root). `kind` is
`trace` or `shell` (`hostgraph begin`); `command` is the argv that was
started (for shells, e.g. `bash --rcfile <txdir>/shellrc -i`), `shell` the
canonical path of the session shell (or null), `end_reason` one of `exit`
(the shell or command exited), `end` (`hostgraph end`), `hangup` (the
terminal went away), `signal N` (the root was killed by signal N);
`checkpoints` counts checkpoint events. `stats` holds counters
(`src/tx/stats.zig`): notifications, events, captured and deduplicated
files, bytes copied, `fsyncs` in total and per kind with total nanoseconds
(`fsync_undo_blob`, `fsync_undo_blob_dir`, `fsync_undo_dir`, `fsync_event`,
`fsync_group_commit`, each also `_ns`), synced events by reason
(`synced_original`, `synced_unlink`, `synced_rmdir`, `synced_rename`,
`synced_setxattr`, `synced_uncaptured`, `synced_checkpoint`, and
`synced_policy_all` for events synced only because of `--fsync all`, each
also `_ns`), events group-committed because they touch only session-created
objects (`deferred_*`), session-created objects whose identity was learned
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
supervisor settings (`no_new_privs` and why, fsync policy, max copy size,
state dir, Landlock ABI and decision).

## Derived views (`hostgraph show --json`, `hostgraph list --json`)

Computed from `meta.json`, `events.jsonl`, the undo blobs and the current
files; not part of the log and not a stable contract yet (phase 1). Strings
use the same escaping as the log (`\udc80`–`\udcff` for non-UTF-8 bytes).

`show TX --json` is one object:

| Field | Meaning |
|---|---|
| `v`, `view` | `1`, `"show"` |
| `txid`, `status` | `status` is meta's, except `crashed`: meta says `running` but the supervisor pid no longer runs a `hostgraph` binary |
| `lines_against` | `"current files"`: line counts compare the saved original with the file as it is now (there is no `after` until phase 2) |
| `log_partial_tail`, `log_bad_lines` | the log ended without a newline (ignored); lines that did not parse (skipped) |
| `meta` | `meta.json` as is |
| `checkpoints` | `n`, `label`, `seq`, `ts`, `step` |
| `steps` | per step: `step`, `label` (the typed line, `(line not in history)`, or the argv of the step's top process), `typed`, `line` (typed steps), `first_seq`, `duration_ms`, `ended`, `processes` (`pid`, `ppid`, `name`, `argv`, `daemon_client`; Hostgraph's own processes left out), `changes` (net within the step) |
| `paths` | net changes over the whole session |

A change: `path`, `to` (renames), `change` (`created`, `changed`,
`removed`, `renamed`, `denied`), `detail` (the text `show` prints),
`class` (path class of the final name, see `docs/path-classes.md`),
`unchanged_now` (opened for writing, but byte for byte the saved original
now: lock files, `touch`), `hidden_by_default` (unchanged now or in a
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

`list --json` is an array of `txid`, `kind`, `status`, `user` (the login
name, else login uid, else `SUDO_USER`, else the effective user),
`steps_with_changes`,
`paths_changed`, `command`, `start`, `end`, newest first.
