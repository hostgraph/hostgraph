# Rollback

How `hostgraph rollback` and `rollback.sh` undo a transaction, what they
refuse, and how an interrupted rollback is finished. Part of the rollback
contract, like `docs/events.md` (the formats); the design and its history
are in `docs/phases/phase-2.md` and `phase-3.md`. It covers files,
directories, links and their metadata, packages (as files, with the package
database; Packages), systemd units (Units), kernel parameters (Sysctl) and
the network (Network), what a session left running, and the rollback nobody
is there for (Unattended rollback, Recovery at boot).

## Commands

```
hostgraph rollback TX [--to N|LABEL] [--dry-run] [-v] [--skip-conflicts | --force] [--no-units] [--json]
hostgraph rollback TX --script      # write TX's rollback.sh and rollback-to-N.sh again
hostgraph recover [--boot | --late] [--install-unit]
sh <state dir>/tx/TX/rollback.sh [--to N|LABEL] [--dry-run] [--skip-conflicts | --force] [--no-units]
```

TX is `last` (the newest session, never a rollback), a full txid, the
short id `hostgraph list` shows, or a unique
prefix. `--dry-run` prints the plan with what the check against the host
found, changes nothing and creates no transaction; `-v` prints every step
of a real run (by default only conflicts, skipped and failed steps).
`--json` prints one object (plan, statuses, summary).

| Exit | Meaning |
|---|---|
| 0 | done and verified, or nothing to do and nothing of the session's left |
| 1 | error: the rollback stopped and stays pending, or a step failed (a mount that does not answer: A mount that does not answer); the same command (or `hostgraph recover`) resumes it; or the session's end state could not be written (The session's end): nothing changed |
| 2 | usage, or refused (running session, running or unfinished rollback, a chain rule, damaged files) |
| 3 | conflicts: nothing was changed |
| 4 | finished with exceptions: steps skipped (`--skip-conflicts`), a change of the session stays because its original was not saved, or the log does not have it (by the log: the file is gone, or its size, mtime, mode, owner or group is not what it was before the session or not known, or one of the names it had is not back; every such file is named, but one that is as it was, one in `/proc` or `/sys`, and one held open since before the session, "inherited writable fd", that is still there do not count), verification found a mismatch, packages are not as they were (a package file not put back: not saved and no usable member of a kept `.deb`, or not the package's version; `dpkg --audit` or `dpkg-query` not clean), a unit action failed, or something of the session's stays that this run does not put back (its network in another namespace, a kernel parameter), also when there was nothing else to do. A run that only had conflicts to skip ends with 3. A dry run ends with 0 or 3. Files restored from the package archive alone are not an exception |
| 5 | unattended only: deferred, nothing changed; retried (Unattended rollback) |

A rollback by a person refuses to run inside a session, while a session of
the same state dir runs (it would race the rollback; of a `try` that waits,
`docs/try.md` -> The decision), while another rollback of
the state dir runs (`<state dir>/rollback.lock`), and on a
transaction recorded without rollback data (before phase 2) or with a
newer `rollback_data` than this binary reads, and on a rollback that
`rollback.sh` finished (`completed`: the script keeps no log, so what
it changed is in no event). A rollback whose plan
touches the package database refuses while dpkg or apt runs: it takes
dpkg's locks as apt does (fcntl write locks on
`/var/lib/dpkg/lock-frontend`, then `lock`) before its pending marker and
holds them to the end ("dpkg or apt is running (pid N holds ...)"); exit
2.

## The model

For the files a rollback reads the transaction's `meta.json`, `events.jsonl`
and what is known about the session's end (`end_state`); for units, kernel
parameters and the network also their snapshots, each in its section
(invariant 4: `rollback.sh` carries the same data). `src/rollback/model.zig` replays the log forwards **by object,
not by path**: an object is what an event acted on, identified by (dev,
inode, birth time), or inode generation where the filesystem has no birth
time. The replay keeps name -> object for every path the log mentions and
moves every name beneath a renamed directory with it, so a change made
under a new name still belongs to the object that existed before.

- **Pre-session objects** existed when the session started; their
  original is their first `before` (content in `undo/`, full metadata),
  or, for a file first seen as a `link`'s source, the first `before` (or
  `to_before`) a later event records for it, if nothing changed it in
  between (dpkg: `link status status-old`, then `status-new` renamed
  over `status`; a write through the new name carries the original).
- **Session-created objects** got their identity from the `identity`
  event that follows each create.
- **End state**: each object's `final` event. A session that crashed has
  none; then what changed at or after its end (The session's end; its last
  logged event where no end is known), by ctime within the coarse clock's
  window, counts as changed after the session.
- An object can have several names (hard links): all names the log
  mentions are tracked.

## The plan

`src/rollback/plan.zig` compares the names at the session's end with those at its
start and emits **conditional steps**. A step runs only when the host is in the state the
session left (its precondition); a step whose result is already there is
"already done" (a resumed or repeated rollback, or a logged syscall that
failed); anything else is a conflict.

| Step | Precondition | Done when |
|---|---|---|
| `restore P O` | P holds O, O equals its `final` state | P equals O's original |
| `recreate P O` | P absent | P equals O's original; a link: P holds O |
| `replace P O X` | P holds X (a session object) | the same |
| `move B -> A O` ("move back") | B holds O, A absent (or holds the session object X it displaces, X equal to its `final` state) | A holds O, B absent |
| `exchange A B` | A and B hold the expected objects | swapped back |
| `remove P X` | P holds X, X equals its `final` state (a directory: empty but for what later steps remove) | P absent |
| `unlink P O` | P holds O (a name the session added); its last name: O equals its original or its `final` state | P absent |
| `times P O` | P holds O, unchanged since the session ended | O's mtime is the original |
| `unflag P O f` | P holds O | O lacks i/a flags f |
| `flag P O f` | P holds O (put back or restored) | O has its original i/a flags |
| `keep P` | (never runs) | a path left as it is (reported) |

**A name whose file is still there is a link.** A name of the start that its file has
lost, while the file is still on disk under any name the log knows, comes back as a hard
link to that file. The original is used only when no such name is left. The plan decides
it and names the source (`Step.link`; `JLN` in `rollback.sh`), and both follow it. What
goes with that:

- *A link gives a name, nothing else.* It says nothing about what is in the file, and
  nothing is written through it: content, mode, owner, times, xattrs and flags are for
  the file's own `restore`, at a name that the file itself still has, never at one the
  plan has just given it. So an edit of the file, or another file in its place, is a
  conflict there (`rm o; echo 7 > o2`, then somebody saves `o2` with an editor).
- *The source is a path of the step*: for what the step looks up, for what may run with
  it in one batch, and for what a failed step holds back.
- The source is gone when the step runs (somebody removed or replaced it): a name that
  holds the original as it was, or one put back before, else a copy of the original
  (Putting an original back). If that was not saved: a conflict that cannot be forced.

"Holds O" is by identity: O's recorded identity, or a copy this
rollback (or an earlier run of it) put back in O's place. A step that puts O at one
of its own names is done only if O is at that name, not if it is at another one.
Without a log of what an interrupted run put back (`rollback.sh`, or
the binary resuming a run `rollback.sh` began), a copy equal to O's
original at a name where an earlier step of the plan puts O counts as
that step's copy, so a later `unlink` or `remove` of O there removes it.

**What exit 0 means.** Four rules, for the binary and `rollback.sh` alike:

1. *Whether a call of the session failed is a fact of the session.* It is decided
   once, from its whole log, never from what an earlier rollback left in effect
   (Conflicts: a rename, a `ln` that failed).
2. *What a session or a rollback left is recorded when it ends, where the object is
   then, and later read from the record, never from the disk* (`docs/events.md` ->
   End state). An edit made in between is then a conflict, not taken for the state
   that was left (Chains).
3. *A file's last name goes only when what it holds is known.* An `unlink` that takes
   the last name, counting those that this and later steps take, looks at the content:
   as the original or as the session left it, else a conflict, as for `remove`.
4. *Exit 0 speaks for every name, not for the planned steps.* At the end the binary
   looks at each name in the log: one from before the session holds something, one
   that the session gave does not hold that object any more ("missing", "still
   there": exit 4). Not at the objects of steps that were skipped, failed or are
   conflicts, nor at what the plan leaves. `rollback.sh` looks at the names in its
   steps. A name of the start that the plan does not give its object back, and says
   nothing about, it lists itself: "not put back", exit 4, in both.

   **The unknown name.** A file can have a name that the log never mentions (`echo 11 >
   o; rm o`, with `h/o2` the same file: `nlink` of the original, less the session's own
   links, is more than the names the log gives it at the start, `Plan.known`). The log
   alone decides that, never what is not found on the disk. The binary does not look for that name. It
   opens the file by its handle (`before.handle`, `docs/events.md`; `Run.unnamed` in
   `src/rollback/exec.zig`), gives it its missing name back and, if the session had
   changed it, writes the original into it: right at every name it has, exit 0.
   - *Somebody's change is never overwritten.* The file is written only if it is as the
     session left it. No `final` event tells what that was (the file had no name in the
     log), so its ctime must: not later than the first `final` event, nor than the
     moment the session's command ended if it left processes (the `left` event); in a
     crashed session clearly before the last event, as in The session's end. Or an
     earlier try of the same step began to write it, and what it holds now is what that
     try saved in the rollback's `undo/`, or the first part of the original. It is asked
     again right before the write. Otherwise a copy of the original comes back, and the
     file is left alone.
   - *The content goes in before the name.* The file gets the step's temp name, then the
     content, then the rename. That it will be written is in the log, with what it held,
     before the temp name exists: a kill at any point can be finished.
   - *A file that cannot be written* (a program that runs from it: ETXTBSY), one that is
     immutable, and one whose original comes from a kept `.deb` (never written in place):
     a copy too.
   - *A rollback of that rollback* finds a `link` without `target`: a file that had no
     known name when the rollback started. It puts the content back, then takes the name
     away, in this order, and never the last name of the file (a conflict that cannot be
     forced: "the only name left of a file from before the session").

   A copy is right at the known names only: if the session had changed the file, the
   change can still be at the other one. Exit 4, the report names the file
   and says that another name, which the log never mentions, may still hold what the
   session changed. It is so until somebody looks: every later rollback of the session
   says it too, also one with nothing left to do (`stray` in `from.jsonl`). Also if
   somebody removed the other name since: that the handle finds no file (ESTALE) does not
   prove that it is gone; another filesystem mounted there says the same.

   That is also the answer where there is no handle (Limits), and always that of
   `rollback.sh`: a shell has no such call.

Scenarios `rb-names`, `rb-to-link`, `rb-to-moved`, `rb-moved-edit`, `rb-random`.

The order:

1. **Structure**: every object goes from where it is at the session's end to where
   it was at its start, never through the places in between.
   1. The names at the start are computed: the names at the end, with the log's
      events undone backwards. Names only: no steps, nothing on the host.
   2. For each name of the start, the directory above it first: the object that
      belongs there is moved there from where it is now, or put back from its
      original if it is gone.
   3. If something else is at that name:
      - a file the session made: one rename puts the original over it (`replace`,
        or a move that displaces it), so the name is never missing;
      - an object from before the session: it goes home first, if its own name is
        free. In a ring of names two of them are exchanged;
      - a directory the session made: what the session made in it goes, then the
        directory. If it still holds something from before the session, it is
        exchanged with the object that belongs there, or moved to a name beside it
        (`.hostgraph-rb-hold-N`) until it is empty.
   4. What is left at a name that is not one of the start's was made by the
      session: it goes, deepest first, or is kept, by path class.

   With `--to N` the start is checkpoint N: a directory created before it is an
   original of the range. **The names at a checkpoint**: an object of the range also has
   the names that the whole log gives it and no event after N mentions (`ln s f`, the
   checkpoint, `echo 5 > s; rm s`: the changed file is still there, at `f`;
   `loadRange` in `src/rollback/model.zig`). Two objects from before the session, each at the other's
   name, are exchanged whatever their class, however the session swapped them: both
   go home whole, nothing is removed or put over them. An object that was not saved
   and had several names goes back to one of them; the others are reported.
2. **Content and metadata** of originals still in place (`restore`):
   files by path, then directories deepest first.
3. **Directory times** (`times`), deepest first: after every other change
   to their entries.
4. **Flags**: `unflag` before the first step that changes an object (or
   a directory's entries) the session left immutable or append-only. A file
   put back in its place counts as a change of the entries: it goes through a
   temp name in the directory (`rb-order`, flags). The directory is the one the step
   runs in, at its name then, also when an earlier step moved one above it
   (`mv a q; touch q/s/new; chattr +i q/s`; `rb-names`);
   `flag` at the very end for every original that had them.

Rules:

- **Path classes** (`src/pathclass.zig`, `docs/path-classes.md`): `log`,
  `runtime`, `shell-history`, `cache`, `app-data` and Hostgraph's state
  dir are never restored, judged by an object's original name: the name
  it had before the session's renames (a file in `/etc/app` edited after
  `mv /etc/app /var/cache/app` is an `/etc` file). A name the session
  created is removed if its path, or that path mapped back through the
  session's earlier renames, is restorable (a file created in
  `/var/cache/app` above goes, or it would be left in `/etc/app`), unless it
  is application data (Conflicts). What is
  not restored is listed as "left as they are". Their originals are not
  copied (record-only, `docs/events.md` -> Record-only paths).
- An original whose content was not saved (`uncaptured`: over
  `--max-copy-size`, unreadable, a special file) is left as it is and
  listed; the session's object stays where the original was. Its data can still
  have a name: `ln big c; rm big` is a rename to `c`, and undone like one, `move c
  -> big` (the `link` event's `target`), also when the session put something else at
  `big`. So the last name of such data is never removed: if it cannot go back (the
  old place is never restored), it stays and is listed. The plan notes each name of
  the start that such a file does not get back (`noteExt`): it is the name in the
  report, and makes the exit code 4 (`rb-last-name`).
- A session-created object whose identity was never learned is not
  removed by name alone (listed).
- A step on an object whose filesystem cannot be trusted (not in the
  filesystem map, a btrfs subvolume not identified) is refused (a
  conflict that cannot be forced).
- **Putting an original back** writes it under a temp name
  `.hostgraph-rb-<step>-<hex>` next to the path and renames it into place,
  so a crash never leaves half a file at the path. A `restore` whose
  content is unchanged sets metadata only; one whose inode has other
  names is written in place (they get the content too). A `recreate` or
  `replace` of a file that had other names, when the plan knows no name that the file
  still has (or that one is gone since), is a hard link all the same, not a copy:
  - of the file itself, opened by its handle, at whatever name it still has (The
    unknown name). `rollback.sh` looks for a name that holds the original exactly as
    it was (identity, content, metadata), in the step's directory and in those of the
    file's other names in the plan;
  - else of the name an earlier step of the plan put back for the same
    file (content, metadata, mtime as the original's), in any directory.
    A file that had several names before the session is one object of
    the model (`same_inode_as`), so its names get one step each, the
    first restores the content (from `undo/` or a kept `.deb`) and the
    others are links of it. Package files (D24) are linked the same way.
    The candidates are decided when the plan is made, once per plan
    (rollback.sh: `JLS`, `JSB` per step); the link is checked to be of
    the inode that was checked.

  Names the session added to the file (dpkg's `.dpkg-tmp` backup) do
  not count: "names before the session" is the original's `nlink` less
  the links the session made before the original was recorded. Names of
  one file before the session that are not one file after the rollback
  are listed apart, not an exception (exit 0; but see "The unknown name" above): "names of one file
  before the session, not all one file now (content and metadata are
  back):" with per file its names, the names before the session and now,
  separate copies (a link that could not be made, e.g. another
  filesystem) and the names the log never mentions ("not linked, not
  proven": the content of each name the plan puts back is right, the
  link structure of the others cannot be proven). The same list is in
  `--json` and the rollback's `meta.json` (`links`) and in `show`
  (`links`); rollback.sh prints it too.
- Commands rollback does not cover (`modprobe`, `insmod`, `rmmod`,
  `mount`, `umount`, `tc`; of `docker` and `podman`: `run`, `create`,
  `compose up`; seen in `exec` events) and record-only ioctls are listed as
  "not covered", with their steps. What dockerd did for any other client (the
  API, `docker start`, another tool) is not.

## Conflicts

A conflict is a step whose object is neither as the session left it nor
already as the rollback wants it: something changed after the session.
"Already as the rollback wants it" includes, for every step that puts
an original back (restore, recreate, replace, a move back) and in every
pass, a path that holds the original's content and metadata with other
times (written again after the session or after the rollback put it
back): the step is done, its times are left, and it is not a change
(The boot split).
By default (D4) **nothing is changed** when any step conflicts (exit 3);
`--dry-run` shows every verdict. Then:

- `--skip-conflicts` runs every step that does not depend on a conflict
  (a step at, above or beneath a conflict's path, or on its object, is
  reported as depending on it); exit 4.
- `--force` also runs the conflicts that can be forced: it overwrites
  what changed after the session (the overwritten state is saved in the
  rollback's own `undo/`, so the rollback can be rolled back). Exit 4 if
  anything was still skipped, else 0.

Forceable: content or metadata changed after the session, a file
removed or replaced after it, a destination created after it, another
object equal to what the session left (put back by another rollback?),
application data that the session moved to the step's path, and what may be
its last copy (both next).

**Application data the session moved** (invariant 6) stays application data. It
is a property of the object (`Obj.data` in `src/rollback/model.zig`), not of
its path. One function answers for an object and the path it has now (`appData`
in `src/rollback/plan.zig`):

- The path says what is there (`isKnown` in `src/pathclass.zig`: every class
  other than `system`, the access objects, `/etc`, `/boot`, `/usr` without
  `/usr/local`, `/var/spool/cron`): the object is application data only if that
  class is `app-data`.
- Else the property decides. The replay sets it after each event, and once over
  all names at the end:
  - what was in such a directory before the session: always;
  - what the session made: once a name of it is in such a directory, or beneath
    a directory that is application data, wherever that one is by then. So a
    file made in `/srv/new` after `mv /var/lib/postgresql /srv/new` is one of
    the database's, and so is the directory dpkg makes as
    `/var/lib/postgresql.dpkg-new` and renames;
  - what was somewhere else before the session: only once the session writes to
    it (write, truncate) under such a name. Its old content is then not put
    back, but the file goes back to its place, with what was written to it.
    Not a file whose path before the session says what it is (`/etc`, ...): its
    old content goes back.
- With `--to N`, and after an earlier rollback of the session, the whole log is
  replayed once more, without a range, and the property taken over by identity:
  a database that was moved before the checkpoint is still application data
  after it.

**A rename that failed moved nothing** (`mv` to another filesystem tries one
first; an immutable file), and the log has it all the same: the event is written
before the call. One pass over all events, backwards, before the replay finds
them (`failedMoves`). For each renamed object it keeps the log's next word on
where it is (`id` at `path`, for a link at `target`; `to_id` at `to`; the
`parent_before` identities at the directories; `final`). That path is taken back
through the later renames that did move something; if the result is the old name,
the rename failed. The replay then records both originals and changes no name.
Where the log says nothing more (the machine died before the call), the rename
counts as done, and the host decides (`beforeLastMove`).

**A `ln` that failed is not a name**, for whatever reason it failed. The log has
it too; at the session's end the `final` event of that path says that nothing is
there, or another object (without a `reason`: then we only could not look). The
replay then drops the name, so `ln big /other/fs/c; rm big` is a file that is gone
(exit 4, the rest goes back), not one to move back from `c`. As for a rename this is
decided once, from the whole log; a replay of a part of it (`--to N`, Chains) takes
the answer over. A directory renamed onto one above or beneath it always failed.

What a rollback does with such an object at its new place:

- It is not removed and not moved back, a directory with all that is in it. The
  report counts it under the application's directory ("app-data, never
  restored").
- A link the session added to it goes, unless it is its last name: then it
  stays (exit 0; a conflict, as in the next point, where only the host's link
  count shows that it is the last).
- A step that would put something else in its place (an older file that `mv` or
  `ln -f` replaced) is a conflict if that is its last name: "application data
  that the session moved here is at this path". By hand exit 3, nothing
  changes; `--skip-conflicts` and unattended leave it, exit 4; `--force` puts
  the older file back, and the data is then only in the rollback's own `undo/`
  (`rollback.sh` has none). For a directory (`mv -T db /srv/empty`) it cannot
  be forced.

Whether a name is the last one is asked twice, in the binary and in
`rollback.sh`. The plan counts the names in the log and those its own steps
take, so a dry run says what the run will do. The host's link count is asked at
the step: after an earlier rollback the log may still know a name that is gone
(Chains). Scenarios `rb-app-object`, `rb-app-property`; with the real
PostgreSQL `test/goal/moved-installed.sh`.

**The last copy of application data** (invariant 6: a rollback does not
remove what may be one, nor put older content over it). `mv /var/lib/postgresql /mnt/new/` onto another
filesystem is a copy and a delete, `rsync -a` and `rm -rf` the same. The
deleted originals are application data: recorded, never copied, never
restored; the copy is "new in the session". So the removal of a file the
session created is a conflict when application data with the same base name,
from before the session or made in it, has no name at the session's end: "the
session deleted application data that has no copy: this may be the only one,
or a part of it". By hand: exit 3, nothing changes. `--skip-conflicts` and
unattended: everything else goes back, the copy stays whole, exit 4; it can
then be moved back by hand. `--force` removes it. By name, not by size or
time: a database that ran in the new place has changed its files.

With such a file stays everything the session made beneath the directory that
directly holds it, if that directory is the session's own: a server that was
started on the copy has made new files and directories there, and without them
the copy may not be whole. The same around a last name of application data
(`cp -al` and `rm -rf`). A directory that was there before the session holds
other things too: there only the files with such a name stay. Of a `mv` killed
half way: the directories that hold something it had deleted already; the other
directories of the copy go.

The other disk may have an older copy of the file already (`rsync` yesterday,
again today, then `rm`): the current content is written over it, by rename or
in place, and the older one is the original a rollback would put back. So a
step that puts a file back (restored, put in place of the session's file, or
moved over it: `mv x.db x.bak; cp new x.db`) is the same conflict when it would
change the content: the sha256 of the original against the one at the session's
end, for a link its target; one that is not known counts as different. A mode,
an owner or a time alone is none: a file from before the session counts only
if the session wrote to it, as for a file that was not saved (below). After a
killed supervisor no content at the end is known, and that question is the one
that remains: `chmod 600 t1` goes back, `echo x > t1` and `cat db/t1 > t1` stay
held (`rb-written-copy`).

The name is the step's, or the one the session left the file under: a copy
written into an old `t1.tmp` that was then renamed to `t1` is `t1`. All steps of
such a file are held, its move back too, else the current `t1` would end as
`t1.tmp`. The step that would restore `t1.tmp`'s content then says "follows
the conflict at .../t1.tmp".

A name is the only evidence that a file is a copy, and an image layer below
`/var/lib/docker` holds a whole system, so it has every name: `hosts`, dpkg's
`status`, `authorized_keys`, `root`. So one question comes first, for a removal
and for older content alike: does the path the file has now, or had before the
session, say what the file is? Then it
is no copy, whatever its name, and goes back (`isKnown` in `src/pathclass.zig`):
every class other than `system` (the package database, run-config), the access
objects, and `/etc`, `/boot`, `/usr` (without `/usr/local`) and
`/var/spool/cron`. Other files with such a name (`.profile`,
`/var/lib/shells.state`) stay a conflict: a false one costs one `--force`, a
false removal costs a database. Scenario `rb-app-names`. In a full rollback the path from before the session answers first: `/etc/nginx/sites-available/default`, edited and
moved to `/root`, is configuration, and goes back. A file the session made in
`/etc` and moved out had no path before: it may be the copy.

A directory is part of such a copy, not one by itself: PostgreSQL does not
start without its empty `pg_notify`. So a directory the session created with
the name of a deleted application data directory is the same conflict if one
of the directories above it (not `/`) has such a file somewhere beneath it, or
application data that the rollback leaves (`cp -al` and `rm -rf`: the files are
links of the originals, the directories are new).
Without that it goes: after `pg_dropcluster` and `pg_createcluster`,
`/etc/postgresql/16/main` has the name of the deleted
`/var/lib/postgresql/16/main` and is no copy of it. One function decides
(`lastCopies` in `src/rollback/plan.zig`), per step, for the binary and for
`rollback.sh` (`JLC`: why the step does not run).

No conflict: `cp -a` without a delete (the originals are there), a move
within one filesystem to a free name (a rename: the data stays whole there).
A link the session added to a file counts as a copy only if the file's content
is the session's.
Scenario `rb-app-move`; with the real PostgreSQL
`test/goal/moved-database.sh`.

**The last copy of a file that was not saved** (invariant 3) is the same conflict,
from the same function. `mv big /mnt/other/` onto another filesystem, `gzip big`,
`cp big big.old; echo x >> big`: the original is gone or rewritten (no name at the
session's end, or another size or mtime), it is not in `undo/`, and that other file
is all there is. Which file is a copy can only be guessed, and a file held back
wrongly is a configuration that does not go back, so the rule is narrow. A step is
held when the file it removes, or puts other content over, is as the session left it

- exactly as large as the original, under any name; or
- called like the original with one of these endings: `.gz` `.bz2` `.xz` `.zst`
  `.lz4` `.zip` `.old` `.bak` `.orig` `~`; or
- of unknown size, new in the session, about to be removed, and has the original's
  base name. The size is unknown when the log has no end state for the file: the
  supervisor was killed, or a directory above the file was renamed after the session
  had made it there.

The same for a file the session made and for one that was there before it (an older
`big.old` that the copy was written over), but the latter only if the session wrote to
it or put another file over it: after `chmod 600 big.old` its mode goes back. Nothing
else by name: `big.service` and `big.conf` go back, also after a crash, and so does
another `big` elsewhere whose size is known and different. Only for originals over
1 MiB (what is smaller may use the reserve, so it is rarely left unsaved): two small
files of one size say nothing. Not for content that comes back from a kept `.deb`.

The message: "this may be the only copy of .../big, a file that could not be saved;
--skip-conflicts keeps it". Same exit codes as above, and `big` itself is listed as
left (exit 4 also with `--force`, which takes the copy). While the original is
unchanged, its copies go as always. What the rule does not recognize is in
`docs/notes.md`, Known gaps; `--dry-run` shows beforehand what would be removed.
Scenario `rb-last-copy`.

A conflict on the package database (`dpkg-db` class: `/var/lib/dpkg`,
debconf, apt's `extended_states`; packages changed after the session)
stops the whole rollback in every mode, `--skip-conflicts` and `--force`
included, before anything is changed (exit 3): overwriting the database
would corrupt it for the later change, and maintainer scripts changed
files no package lists (`/etc/passwd`, unit links), so no mode can split
the packages from the rest. The steps on the changed packages' files
(their saved and current `info/*.list`) are reported as depending on it.
Roll the later change back first.

Not forceable: an object moved away (not found where the session left
it), an exchange whose names no longer hold the swapped objects, a
directory to remove that holds entries from outside the session, a
directory on the path replaced by a symlink, a path that cannot be
examined, a refused step, a state a checkpoint did not save, a directory that
the session moved over an empty one, and every step that depends on
a conflict. Such a step says "follows the conflict at X" when `--force` runs it
once X is forced, else "cannot be forced: depends on the conflict at X".

A directory to remove that holds an entry says which kind it is: "made
outside the session and not attributed to it" (an `external` event names
it, unattributed: a pre-session object moved in, a new subtree over the
caps, no daemon client explains it; the report's "changed outside the
session" says why), or "which the session's record does not name" (made
after the session's last rescan, application data, anything no event
names). Rollback never removes such an entry: what it removes is what
the event log names. What this rollback itself takes away does not keep its
directory: `systemctl enable` makes `default.target.wants` when it is the
first link in it, and the disable before the file steps removes that link.
So the links of the planned disables do not count, unless `--no-units`
leaves them (then it is this conflict) or somebody else's link is there
too. Scenario `rb-units-wants`.

A resumed rollback keeps the conflict choice it started with unless the
new run names one. Conflicts name the time of the change (ctime) and, if
a later transaction of this state dir touched the path, that transaction.

## A mount that does not answer

A filesystem whose server or daemon is gone (an NFS server that the session's own
firewall rule cut off, a stopped FUSE daemon) holds every process that looks at it.
Before the plan looks at anything, a child per mount that the session's log names a
path beneath does one `statfs`, all at once, limit 5 s (`findSilent`,
`src/tx/fsmap.zig`). A mount whose child has not answered by then is not touched in
this run.

- Its objects are FAILED steps, "the filesystem at M does not answer", not conflicts:
  everything that does not depend on them goes back, network and services too, and the
  run ends with exit 1 and stays pending.
- So a rerun finishes it: by hand the same command, unattended the watcher's next try.
  Where the rollback gave the network back, the NFS server answers in that next try,
  and everything is back with exit 0.
- No child process is waited for without a limit where nobody sits: `waitEnd`
  (`src/linux/sys.zig`) waits for its time, kills the child's group, waits 2 s more and
  goes on without it (a process that hangs in the kernel does not die of SIGKILL). The
  rollback as a whole has no limit: a long one is not a stuck one.
- `rollback.sh` does the same with `timeout -s KILL`, and syncs only the filesystems it
  wrote to: a `sync` without an argument waits for every mounted one.
  It finds a path's mount in `mountinfo` itself: uutils' `stat -c %m` (Ubuntu 26.04)
  asks every mounted filesystem, whatever file it is for. Like the log it takes the
  mount that shows the device's root, so a file beneath a bind mount is the same one.
- A resumed rollback leaves its own temps and kept directory times on such a mount to
  the next run.
- A mount that stops answering after the check holds the run as before.

Scenarios: `rb-silent-mount` (by hand, unattended, `rollback.sh`), `try-silent-mount`,
`rb-silent-again` (a resumed rollback; a killed supervisor), `rb-bind-mount`.

## Directory times

When the session changed a directory's entries, rollback puts the
directory's atime and mtime back (`times` steps, from the earliest record:
its own `before` or the first `parent_before`), but only if the directory
is unchanged since the session ended (its `final` mtime and ctime); else
it keeps them and says why. Decided once, before the first action, and
kept by every later run (a line of the session's `end_state`, per
`final` event it is compared with). Directories the rollback itself
changes on the way (a restore through a temp file) get, at the end, the
times they had before the rollback's first change to them. Directories
recreated, or restored themselves (`cp -a`, `tar -x`, `rsync -a` onto one
change its mode and time), get their original times. Transactions recorded with
`rollback_data` 1 have no directory times: those directories keep the
time of the rollback.

## The rollback transaction

A rollback is itself a transaction in the same state dir (D3):
`meta.json` with `kind: "rollback"` and `rolls_back`, and an
`events.jsonl` that is its **write-ahead log**: every step logs its
mutation, in the ops a session uses, with `rb_step` and `rb_of`, durable
before the action (invariant 1); what it overwrites is saved in its own
`undo/` first. After the action, `rb_done`; a step not run, `rb_skipped`.
At the end, `final` events for every path it touched, then verification
(every object a step put back is at its path and equals its original;
every removed name is gone). Formats: `docs/events.md` -> Rollback
transactions. `hostgraph show` shows it like a session: moves as "moved
back", counts as actions; `--tree` groups its changes by the session step
they undo.

While it runs, `/var/lib/hostgraph/pending/<rollback txid>` names it
(whatever `--state-dir`), with the script that can finish it without the
binary. The marker is durable before the first action and removed after
verification.

## The session's end

A rollback compares what it finds with where the session left each
object. With `final` events (session end finished) that is exact. Without
them, the rollback needs **the session's end E**: the earliest instant
after which no process of the session could write, as far as it can
prove it (`src/rollback/sessend.zig`). In order:

1. **`finals`**: session end finished; its `final` events are the end
   state, no instant needed.
2. **`stopped`**: a rollback emptied the session's cgroup (the stop
   of what the session left running, also an unattended rollback's stop
   of the whole session): that instant, durable before anything else,
   the supervisor's kill included. E is taken a ctime window after the cgroup emptied, so
   what a process wrote on SIGTERM is before it. With the supervisor gone, the rollback that sets it also
   takes the end snapshots (units, sysctl, network) at E, again where
   a watcher took them while processes of the session still ran
   (`docs/try.md` -> The supervisor killed).
3. **`boot`**: the session's boot is over (its boot id differs): the
   start of the first later boot in which a rollback ran. By hand only if
   that boot is the one right after the session's: the journal is asked for
   the boot before this one (`journalctl -b -1`, its boot id).
4. **`last_event`**: none of these: the session's last event (a crashed
   session in its own boot with nothing left running; by hand also one
   with other boots between, or when the journal gives no answer).

`rollback.sh` establishes E in the same order, also run by hand: it
stops what the session left running first.

A change (ctime) before E is the session's: the object is as the
session left it. A change after E is a conflict, judged as any other
(D17 in the unattended path: access objects forced, the rest skipped;
a person's rollback: refused, `--skip-conflicts`, `--force`). One rule
for both. The rollback's meta.json (`session_end: {case, at, boot}`) and
its report ("its end is TS (what set it); changes after it are
conflicts") say which case set E.

**L: the session's command has ended, some of its processes have not.**
The supervisor then records L in the session's log (op `left`, synced):
the time, the processes left, what they hold open for writing (walked
until two walks in a row find the same). An object is *reachable* after L
if a process left held it open at L, or has an event on it after L (an
event is logged before its syscall runs, so one logged up to 100 ms
before L by a process still there counts too). An older event does not
make it reachable: without an open file, any new write is a new event.

- **Not reachable: the session ended for it at L.** A change clearly after
  L is not the session's, in every row below, in any boot, with processes
  left or not.
- **Reachable: the session ended for it at E**, or at its `final` event.

### On disk first

ext4 and others write a file's content up to 30 s after its name and size:
a record that is synced can say what a file holds while the disk does not
have it yet. After a reset the file is empty, the record names the full
content, and the session's own file looks like somebody's later change
(found with nginx: 104 conflicts, `docs/notes.md` -> A reset right after a
session). So: **a record that says what was left is on disk only after what
it describes.** `onDisk` (`src/tx/fsmap.zig`) does it, one `syncfs` per
filesystem of the objects the record names; what could not be looked at says
so in the record and is not synced. The records it holds for:

| Record | Written by | Synced before |
|---|---|---|
| `final` events and `finished` in meta.json | the supervisor | `finished` (the events may be there earlier: without `finished` they are ignored) |
| `end_state`, an object's `state` | a rollback, `rollback.sh` (`sync -f`) | the line (the supervisor writes only `not the session's`, no content) |
| a rollback's own `final` events | the rollback | its `finished` |
| `rb_done` | the rollback | the event (Batches) |

`rollback.sh`'s own values come from the first two. `from.jsonl` holds no
content: names, identities, and the states an earlier rollback left, from
its `final` events or, after one `rollback.sh` finished, from the host, where
the script synced each of its actions. An original in `undo/` is
synced file by file (invariant 1).

A session that changed nothing syncs nothing. If the sync fails, the
session's end is not recorded: the session says so with the path and the
errno, keeps its exit status, its meta.json stays `running`, and a rollback
judges it as a crashed one. A rollback whose own end cannot be synced stays
pending (exit 1). An `end_state` that cannot be: nothing is changed (exit 1;
`rollback.sh`: the object is not judged, a conflict in that run).
`rb-reset` covers all of it with a copy of a mounted disk image;
`test/crash/reset-session.sh` with a real reset.

### One file per session

What is known about a session's end is in `<session txdir>/end_state`
(`docs/events.md` -> The session's end state; `src/rollback/endstate.zig`),
one file, whoever finds it out: the supervisor (around the `final` events
of a session that left processes), the binary, `rollback.sh`.

- **E**, one line; the first one stands. Only without `final` events.
- **One verdict per object**, keyed by its identity in the session's log
  (device, inode, birth time or generation), so it says the same to every
  plan: `state` (what the session left, the fields of a `final` event, the
  content's hash up to the session's `--max-copy-size`), `not the
  session's` (why, and the ctime it was judged by), `not found`. The first
  line of an object stands.
- **A directory's times**, per `final` event they are compared with: they
  go back, or are kept (Directory times).

It is only added to: under `flock` on the file, synced, never renamed,
changed or deleted. A line cut by a crash says nothing. A rollback judges
**all objects of the session's log at once**, not only its plan's, and
writes that before it refuses, stops a process or changes anything; an
object with a line is never judged by time again. So the rollback's own
steps (a move changes the ctime) are no change after the session, and the
dry run and the real run agree. A dry run reads the file, judges the rest
as a run would and writes nothing. It cannot be written or read: the run
does not start (exit 1, `rollback.sh` 2 when it is malformed; an unattended
one tries again, and after 30 s goes on without a file it cannot read,
Hostgraph's own files that cannot be read).

**An object that cannot be read** (an I/O error, no descriptor; only
`ENOENT` and `ENOTDIR` mean "not there") gets no line, since a line stands
for good. It is a conflict in that run only, and the next run judges it.
Unattended, the read is first tried again for up to 30 s, in the binary
and in `rollback.sh` (`rb-unread`).
Where only its content cannot be read (a bad block), everything else still
says whose file it is. Where the session changed, replaced or removed a
file, `--force` puts the original back over what is there, somebody
else's file too, as it does over one that can be read (unattended: an
access file, D17); no copy of what it replaces can be kept, and the
conflict says so. Where the session created a file and somebody else's is
there now, that one is kept; where only the content could tell it from a
copy of the session's, that is a conflict that `--force` does not
override.

F: a session with `final` events, or whose supervisor is alive and will
write them. K: without. The rows hold for the binary, `rollback.sh` by
hand and `--pending`, for every target.

| # | Session | In the file | Processes left | Boot | The object is judged by | Added |
|---|---|---|---|---|---|---|
| 1 | F, K | a line for it | any | any | **the line**. `state`: compared as with a `final` event. `not the session's`, `not found`: a conflict, only `--force` overwrites it (unattended: D17) | - |
| 2 | F | no line | none | any | its `final` event; with L, the supervisor has judged it by L before it wrote the `final` events (row 3), so an edit after L has a line | - |
| 3 | F, K | no line, no E, L in the log | any | any | not reachable after L: changed clearly after L: `not the session's`; else what is there is the session's (K: a line; F: its `final` event). Reachable: before the stop nothing, after it row 2 (F), 4 to 7 (K) | the object |
| 3a | F | as 3 | the command itself still runs, so no L (unattended, or a person's rollback of a `try`) | the session's | nothing before the stop: any of its processes may have made any change; then row 2 or 4 | - |
| 3b | K | as 3 | running, and the supervisor died before L | the session's | before the stop: changed clearly after the last event, and no process left holds it open: `not the session's`. Without a supervisor a process can only write through what it has open already | `not the session's` |
| 4 | K | no E | ended by the stop | the session's | time against E = the instant the cgroup was empty | E, the object |
| 5 | K | no E | none; or the stop does not end them | the session's | time against E = the last event; what a process still there may write is `not the session's` (`rollback.sh` does not start then) | E, the object |
| 6 | K | no E | none | later | time against E = this boot's start | E, the object |
| 7 | K | E | any | any | time against that E | the object |

Rows 4 to 7: before E (less the clock's window) the change is the
session's, from there on it is not. Without a stop or a later boot (row 5)
nobody can tell who made a change after the last event: "changed after the
session's last recorded event, cannot tell by whom; --force if it was the
session".

**What has no ctime** is judged by a snapshot, not by time. Right before L
the supervisor takes one of units, kernel parameters and network
(`systemd-left.txt`, `sysctl-left.txt`, `net/left.txt`), as at a
checkpoint. What the session left is, per object, that snapshot; for an
object that a process left running changed after it (an event of its), the
end snapshot. The snapshots stand, so every run judges the same, before
the stop and after it, with a supervisor or without, in no file but these;
session end's `netstate` events and `rollback.sh`'s data are made the same
way. After a reboot nothing of the three is put back.

| # | Kind | Changed since by nothing left running | Written after L by a process left running |
|---|---|---|---|
| 10 | kernel parameters | not as at L: a conflict. A key the session did not write is as at L too, unless a process left running started or reloaded a service since | the end value; before the stop: judged after it; no end value (the supervisor dead, the process ended by itself): a conflict, what the session left is unknown |
| 11 | network | the same, per object (a table the session created: everything in it) | the same, by the nf_tables commits and the tools it ran; no end snapshot: the live state stands for it (Network -> No end snapshot); `rollback.sh`: left, said, exit 4 |
| 12 | units | as at L is the session's; another state now is left as it is, reported | those it named to `systemctl`, and those a start or stop was still under way for at L: as at the end |

Without L (the supervisor died first) or without its snapshot they are
judged by the end snapshots, as before L existed: somebody else's change
while the leftover ran counts as the session's (Limits). A file under
`/proc/sys` that a process left running holds open since before L is not
seen: what it writes there then is a conflict.

Two rows need to know which run came before:

| # | Case | Judged by | Why the file is not enough |
|---|---|---|---|
| 8 | an earlier rollback of the session put the object back | that rollback's `final` events, before the line (Chains) | the file says what the session left, not what a rollback made of it since: after `--to 1`, a full rollback would take our own work for somebody's edit |
| 9 | a rollback by v0.1.0-alpha.1 changed something, interrupted or ended | refused, exit 2 | that version wrote no record of what the session left: what it changed cannot be told from an edit made since |

The report says what it goes by ("the session's end state, not recorded by
the session (FILE): N objects judged, K changed after its end, M not found
where it left them") and lists, as "counted as the session's", what
changed after the object's own last event and has no `not the session's`
line; with `final` events only for a session that left processes (else:
Limits).

- **The stop** comes first of the changes. The rollback that empties the
  cgroup also takes the end snapshots (units, sysctl, network) at E
  (`docs/try.md` -> The supervisor killed); `rollback.sh` does not (its
  unit, sysctl and network data are from when it was written).
- **An object that is not where the session left it** is looked for at the
  name before its last rename: one that was logged and never done (a crash
  before the syscall, or it failed) left it there.
- **`rollback.sh` run by hand** is a rollback too: the same file, the same
  lock (`flock` on the state dir's `rollback.lock`; another rollback
  running: refused, `--pending` waits). Without nanoseconds in `stat` or
  `date` it writes nothing: a line stands for good. A rollback's own
  script, run by hand without `--pending` (a pending run stopped, its
  marker removed), goes on with that rollback: the conflict choice it
  started with (an unattended one stays unattended), `completed` at the
  end.
- **A rollback that changed something, and no E** (its log holds an event
  other than the stop): refused, exit 2, nothing changed: what it changed
  cannot be told from a change after the session. This version leaves that
  only if somebody removed the file. The message names the
  version that started it and how to finish it with that version
  (`--dry-run`, then `--force`, with the checkpoint and the state dir of
  that rollback). At boot: A pending run that stops, below.
- **Any rollback by v0.1.0-alpha.1 that changed something**, interrupted or
  ended, also of a session with `final` events, also `--to N`: the same
  refusal, by hand, by `rollback.sh`, unattended and at boot. An alpha
  promised no compatibility: that version finishes what it began. A session
  that alpha.1 recorded and that no rollback of it has touched is rolled
  back like any other. Known by `dir_times` in the rollback's `meta.json`,
  which only that version wrote (`rb-end-record`, case 8).

- **The cgroup does not empty in its time** (processes `cgroup.kill`
  does not end within 5 s: uninterruptible sleep): case 2 does not apply.
  E is case 3 or 4; what those processes may still write (reachable after
  L; without L, what they hold open for writing) is a conflict whatever its ctime ("a process of the
  session that could not be stopped may still change it", `running` in
  the file), so it is not put back; the rest is. The stop is tried once
  per run. `rollback.sh` does not start then (exit 1, the processes
  named, nothing changed): it cannot tell what they hold open
  (`rb-unkillable`). An unattended rollback then kills the supervisor after its 30 s
  as before, the session judged by its last event.
- **Boots in which no rollback ran**, between the session's boot and the
  first rollback's. By hand they are not the session's (case 4): what
  somebody changed since the session's last event is a conflict (exit 3),
  which `--force` takes; so is a last write of the session itself that came
  after its last event. The cost: after a crash within minutes of the boot
  the session's boot may be missing in the journal, and then a person is
  asked about such a change although no boot was between; nothing is
  overwritten. Unattended (the boot units, the watcher) the first rollback
  runs in the next boot, and case 3 holds without asking the journal. What
  case 3 counts as the session's is listed by the dry run and the report:
  "counted as the session's (...): PATHS" (the objects a step compares;
  directories whose times go back are not among them). Scenario:
  `rb-boots-between`.
- **Clock steps.** File times come from CLOCK_REALTIME, which a person
  or NTP can step; E is recorded with its CLOCK_BOOTTIME and boot id.
  Within E's boot, a step back since E (REALTIME - BOOTTIME smaller) moves
  E back by the step; a step forward changes nothing. In a later boot, E
  is at most that boot's start on its own clock (a boot whose clock is
  behind E). So a step makes changes conflicts, never the session's: the
  error falls on the side of a skip. Not seen: a step back and forward
  again within one boot between E and the rollback (only the net offset
  is compared), and a step in a boot between E's and the rollback's.
  `rollback.sh` reads BOOTTIME from `/proc/uptime` (10 ms): it moves E a
  further 10 ms back, and does not see a step under 20 ms. L is moved the
  same way. The ctime comparison keeps its window (a change
  within the coarse clock's resolution before E is a conflict too).

## What the session left running

A session whose command has exited but whose cgroup still holds
processes (`sleep 1000 &`, a daemon started by hand) is still open: its
supervisor waits for the cgroup to empty. Rolling it back used to be
refused ("still running; end it first"); now (phase 3 step 3) the
rollback stops them first. While the command itself runs, it is still
refused.

Conflicts are judged twice (The session's end, rows 3 to 3b). **Before the
stop**, only what the stop cannot change: an object that nothing left
running can reach and that changed after L (without L, the supervisor
dead: after the last event, held open by nobody) is not the session's, and
stops the rollback there (exit 3) with nothing stopped and no rollback
transaction. An object they can reach is judged after the stop; if it
changed since the session's last event its conflict is **provisional**.
Only when the conflicts found are all provisional (or the mode goes on
past conflicts) are the processes stopped:

1. Its rollback transaction is created with `"planned": false`; the stop
   is logged first, as a synced `exec` event (`argv` `stop` and the
   pids); then the pending marker and the session's `stopped` file (the
   rollback's txid). The marker names the rollback's own `rollback.sh`,
   written before it when the supervisor is gone (the log is finished);
   with the supervisor alive there is no plan yet, and the script is
   written after the session's end: a machine that crashes in between
   and has no binary needs a person.
2. Each process gets SIGTERM through a pidfd, after a check that it is
   still in the session's cgroup (pid reuse); after 10 s, `cgroup.kill`.
   In the session's cgroup means in it or in any cgroup beneath it: a process
   of the session can make one (`rb-cgroup-beneath`). One check
   (`inSession` in `src/supervisor/control.zig`) and one list (`listed` in
   `src/rollback/leftovers.zig`) say so for everything.
3. The supervisor sees the cgroup empty and ends the session as usual
   (`final` events, snapshots, `rollback.sh`), with `end_reason`
   `leftovers_stopped`. The rollback waits up to 120 s for it; if it does
   not exit, the rollback ends (`interrupted`) with nothing rolled back.
4. The plan is made from the finished log, so the leftovers' last writes
   go back too, and conflicts are judged **again**. A refusal at this
   point (conflicts, dpkg running, a file that cannot be written) ends
   the rollback with the stop only (`interrupted`, the refusal's exit
   code); the output says plainly that the processes were stopped ("the
   processes left running by TX were stopped and the session ended;
   nothing else was changed (rollback R continues it)"). The next
   `rollback` continues the same transaction. The marker of such a run: A
   pending run that stops -> A run not at boot.

`--dry-run` lists what it would stop and the plan from the log as it is
then, stops nothing, and judges conflicts as the run's first check
does: exit 3 if any is not provisional, else 0; provisional ones are
marked in the plan ("a process the session left running may have done
it") and counted on the last line ("N of the conflicts may be the doing
of a process the session left running"). Any step on an object such a
process changed or holds open for writing, conflict or not, is marked
on its line ("provisional: a process the session left running changed
it or holds it open for writing; judged again after it is stopped"):
the process may write again before the stop, so the preview's verdict
there (to do, done, a conflict) can change; in `--json` the step has
`"provisional": true`. A crash after the stop (failpoint `after-stop`)
leaves the marker: `hostgraph recover` resumes it from the finished log,
deciding directory times then, since no plan was made before. A crash
before the signal (`before-stop`) leaves the processes running and the
marker: `recover` or `rollback` reopens that same transaction (never a
second one), logs the stop again and goes on.

`rollback.sh` of a crashed session stops them too, before it judges
anything: SIGTERM to each process still in the cgroup (membership read
again right before the signal; a shell has no pidfd), `cgroup.kill` after
10 s; not before dpkg or apt running outside the session has refused the
run (`rb-stop-dpkg`). It has no first check: conflicts are judged after the stop only,
and exit 3 then says that the processes were stopped. `--dry-run` names
them and judges as if they were stopped then: what they write while it
runs is the session's too. Run from a shell of the
session itself, it refuses.

What refuses a rollback regardless of the stop refuses it before
anything is stopped: another session of the chain running, dpkg or apt
running. Exit 3 from the first check means nothing was stopped; from
the second, that the processes were stopped and the session ended, and
nothing else was changed. With `--json`, the stop's lines go to stderr; stdout is
the run's JSON document.

A crashed session (its supervisor died) whose cgroup still holds
processes is handled the same way, without the `stopped` file and the
wait: they are stopped, then the plan is made from the log as the crash
left it, and the cgroup is removed.

A session whose root has ended but whose supervisor is still in its
session end (keeping `.deb`s with `apt-get download`, writing
`rollback.sh`) is not waited for: the rollback writes
`rollback-started` in the session's directory, which cancels a download
under way and any not started (session end records "download cancelled:
a rollback of the session started" in `meta.json` `packages.debs` and on
the terminal, and finishes), waits 10 s at most for the supervisor to
exit, and goes on either way. A `stopped` file cancels the downloads the
same way. A `try`'s deadline is not delayed by session end (scenario
`pkg-fetch-cancel`: the whole unattended rollback 1.3 s with the
download hanging).

## Unattended rollback

`hostgraph rollback TX --unattended REASON` (phase 3 step 4, D17).
REASON is `expired`, `check-failed`, `boot` or `requested`. It is what a
`try`'s watcher, the backstop and the boot unit run (`docs/try.md`), and what
a person's rollback of a `try` that still waits becomes (`requested`);
documented, not meant for people. It differs from a user-run rollback only here:

- **Conflicts never stop it.** It runs as `--skip-conflicts` (it does
  not combine with `--skip-conflicts` or `--force`): a conflicting step
  is skipped and reported, exit 4.
- **Access objects are forced** (`docs/path-classes.md` -> Access
  objects): a forceable conflict there is run as with `--force`, what
  it overwrites saved in the rollback's `undo/`. Every network object
  the session changed is one (the network plan runs as `--force`), and
  so are its `net.*` keys. A conflict that cannot be forced (a symlink
  on the path, a missing parent) is skipped.
- **The account files** (`passwd`, `shadow`, `group`, `gshadow`) are
  access objects; when one is forced the report names the accounts or
  groups whose lines differed ("forced back /etc/shadow: the line of
  alice differed"), never a password hash; `meta.json`
  `unattended.accounts` keeps the names.
- **A package database conflict does not stop it.** The package steps
  and the files they cover are skipped (the database is not checked
  against the saved one), except access files:
  those go back, and the report says that the package database and
  those files now disagree (`packages.db_conflict`,
  `packages.access_forced`). Access before package.
- **The ssh reload.** A forced sshd or PAM file (`/etc/ssh/sshd_config`,
  `sshd_config.d/**`, `/etc/pam.d/**`) is followed, after the units, by
  `reload ssh.service` when it is active, unless the run already restarted
  or reloaded it. Not at boot. A port that a socket listens on is no matter
  of this reload: Units, item 9 restarts such a socket in every rollback, by
  hand too. Checked with a test sshd behind
  its own socket unit (`test/boot/split.sh reload`): connections already
  open survive it; no scenario reloads the host's sshd.
- **Unit stops have a limit**: 30 s, then `systemctl kill
  --signal=SIGKILL` (reported as failed, the rollback goes on), so a
  hanging stop cannot hold the network back. The order is unchanged:
  unit stops, network, files, units. Scenario `rb-unattended-hang`: a unit ignoring
  SIGTERM (`TimeoutStopSec=300`) is reported at 30 s ("not stopped
  within 30 s: killed (SIGKILL), now inactive"), the network and the
  files go back, exit 4, about 31 s in all.
- **A session still running is ended**: its root gets SIGHUP first (by
  pidfd, its cgroup checked), up to 5 s, then everything in its cgroup
  as for leftovers (above); `end_reason` `stopped`. A user-run rollback
  still refuses it.
- **Output**: the first line, "hostgraph: c4d5e6 was not confirmed in
  time: rolling back (unattended)" (`check-failed`: "failed its health
  checks"; `boot`: "was not confirmed before the host rebooted"), goes to
  stdout (stderr with `--json`), to every terminal (`wall`) and, unless
  stdout already is the journal (`JOURNAL_STREAM`), to the journal
  (identifier `hostgraph`) and the console; the summary goes to the same
  places but `wall`. `meta.json` records `unattended: {reason, at,
  accounts}`; a resumed run keeps it. Exit codes as for any rollback (4
  when anything was skipped).
- **What a user-run rollback refuses, it does not** (getting the
  operator back in comes first):
  - **dpkg or apt running outside the session** (a lock held by a
    process of the session is not that: the stop ends it): the package
    part is left, as for a package database conflict (the package steps
    and the files they cover skipped, access files excepted, the
    database not checked); the report says "dpkg or apt is running
    (...): the package steps and the files they cover were left;
    `hostgraph rollback TX` finishes the package part once it is done"
    (`packages.left`), exit 4. A later
    user-run `hostgraph rollback TX` does the rest.
  - **Other sessions open in the state dir**: it goes on and names them
    ("other sessions are open (...): what they changed shows up as
    conflicts"); their changes to the same objects are conflicts,
    skipped or, for access objects, forced. What the user-run refusal
    protects, and what goes without it: a session writing while the
    rollback checks and acts (a change made between a step's check and
    its action is overwritten); the open session's later `final`
    events, unit, sysctl and network snapshots take in what the
    rollback put back, so rolling that session back later can bring
    back what this rollback undid where both changed the same object;
    its risk-zone rescan logs this rollback's changes in `/etc` as
    `external` ("transaction R, running at the same time, logged
    this"), reported, not restored.
  - **Another rollback holding the state dir's lock**, a supervisor that
    SIGKILL does not end within 5 s, an error of the machine before
    anything changed: exit 5 ("unattended rollback deferred: ...; it is
    retried", stderr and the journal), with nothing changed. The watcher
    retries every 10 s, the backstop every 30 s (`docs/try.md`,
    "Deferred": what is said, and how often).
- **Without the binary**, `rollback.sh --pending` finishes it as the
  binary would: the marker says `unattended=REASON`, and the script
  forces the access objects (the steps the generator listed as
  `ACCSTEPS`, by `pathclass.isAccess`; every network object; the
  `net.*` keys) and leaves the package part (the steps in `PKGSTEPS`,
  access files excepted) on a package database conflict or a running
  dpkg, exit 4 (scenario `rb-pending-stops`).

## Recovery at boot

A rollback that is interrupted (power loss, crash, kill) leaves its pending
marker `/var/lib/hostgraph/pending/<rollback txid>`. The first rollback on
a machine installs the boot units, `hostgraph-recover.service` (the early
part, enabled for `sysinit.target`) and `hostgraph-recover-late.service`
(the late part, enabled for `multi-user.target`), both in
`/etc/systemd/system`, which finish every pending rollback at the next
boot, in two parts (The boot split, below):

- It runs after the local filesystems are mounted and **before
  `sysinit.target`**, so before networking, sshd and every service. Boot
  waits for it (`TimeoutStartSec=90`): a service that starts while
  recovery runs would read a half-restored `/etc`. A recovery that hangs
  delays the boot and never blocks it: the early part stops itself at
  75 s, systemd stops the unit at 90 s, `sysinit.target` only wants it,
  and the retry rule keeps a hang from repeating at every boot.
- It runs `hostgraph recover --boot` with the first of these that is
  executable and answers `--version`: its own copy of the binary,
  `/var/lib/hostgraph/bin/hostgraph`, then the binary that installed
  the unit. If neither runs, it does nothing and the late unit runs
  each pending rollback's `rollback.sh --pending MARKER` instead
  (invariant 4: the script calls systemctl and dpkg and needs minutes,
  which the early unit cannot wait for).
- **The copy** (phase 3 step 2): every rollback, and `hostgraph recover
  --install-unit`, puts the running binary there before its pending
  marker, durably (a temp name, fsync, `rename`, fsync of the
  directory), so a rollback at boot does not depend on the binary that
  started it. A rollback keeps a copy of a newer version (its version
  is read from the copy's bytes, the `--version` line, without running
  it) and says so; `recover --install-unit` replaces it whatever its
  version. The same version with other bytes (a rebuild) is replaced,
  and so is anything at that path that is not a root-owned regular file
  writable only by root. `bin/` is root's, mode 0755. Sessions cannot
  write beneath `/var/lib/hostgraph` (`docs/path-classes.md`).
  `recover --install-unit` also writes `try`'s backstop units
  (`hostgraph-try.service`, `hostgraph-try.timer`; never enabled, the
  timer started only while a `try` is armed), as arming does.
- Its output goes to the journal and the **console**. Both print
  `step N/M` about every 5 seconds while they work, so a long recovery
  is visible on the console.
- Nothing pending and no `try` armed: the unit does not run
  (`ConditionDirectoryNotEmpty=|` on `pending/` and on `armed/`).
- An armed `try` of an earlier boot (cut by a crash or a reboot) is
  decided first: `expired` (by "recover (boot)"), or a `confirmed` one
  followed; then its rollback (`--unattended boot`) is created with its
  pending marker and runs as any pending one (`docs/try.md` -> At boot).
- `hostgraph recover` (the unit's command, or run by hand) takes each
  marker's state dir rollback lock before it decides anything. A rollback
  that holds the lock is running: its marker stays, recover says so
  ("rollback X of Y is running (pid N); marker kept") and exits 0; once
  that rollback ends or is killed, the next recover finishes it. So the
  unit may be started again at any time (`systemctl start
  hostgraph-recover.service`, or `sysinit.target` started again): it
  never takes a live rollback's marker away. Under the lock, a rollback
  whose `meta.json` still says `running` is taken for interrupted even
  if a hostgraph process has its recorded pid (a pid reused after a
  reboot).
- It is ordered before `systemd-sysctl.service`, so an `/etc/sysctl.d`
  file the rollback restores or removes is in place before systemd-sysctl
  applies the files (Sysctl). The cost: on every boot, systemd-sysctl
  waits for `local-fs.target` (it has no such ordering of its own).
  Checked for ordering cycles on systemd 255, 257 and 259. This holds
  for what the early unit restores: without the binary, `rollback.sh
  --pending` runs in the late unit, after systemd-sysctl and the firewall
  loaders, so what it restores there takes effect at the reboot that
  follows (R2').
- It is also ordered before `network-pre.target` and the services that
  load a firewall early (`ufw`, `nftables`, `netfilter-persistent`,
  `iptables`, `ip6tables`, `ipset`; they have no default dependencies
  and start before `sysinit.target`), so restored firewall and network
  files are what they load (Network: the kernel state itself is not
  touched after a reboot). Generators (netplan's) run before any unit,
  so before the early part: a restored `/etc/netplan` file takes effect
  at the reboot that follows (R2'), as does everything PID 1 read
  before the early part (unit files, links, generator inputs).

### The boot split

A rollback resumed at boot runs in two parts of the same rollback
transaction (D14, phase 3 step 5), whoever started it; an unattended
one stays unattended in both (D17). Phase 2's resumed rollbacks follow
the same rules: one code path. The rules (R1-R5; R2' replaced R2):

- **R1.** The early part (`recover --boot`, before `sysinit.target`)
  does one thing: the file plan without the package files taken from
  kept `.debs` (and their directories' times and i/a flags), the
  enablement links from the unit snapshots included, as files. Its only
  call to systemd is the reboot request.
- **R2'.** A rollback at boot ends only in a **clean boot**: a boot in
  which the rollback changed no file, link or package. A boot in which
  it changed something ends, once the file plan (the package files from
  kept `.debs` included) is finished, in a full reboot (subject to R5). **At most two reboots per
  rollback.** If the boot after the second reboot is not clean either:
  no reboot, a person is needed, the marker is removed, exit 4.
- **R3.** The late part (`recover --late`, after `basic.target`) puts
  back the package files taken from kept `.debs` (with their
  directories' times and flags; counted as changes) and what the early
  part left; in a clean boot it does only what runs a program to check:
  the dpkg checks, the report. No unit is stopped, started, reloaded or
  reset at boot: the enablement came back as files and the boot applied
  it.
- **R4.** Conflicts found on a resume are judged by D17 as it stands:
  access objects are forced, the rest is left and reported. No rule
  about who wrote a file or when.
- **R5.** The reboot is blocked only by a step that failed (an error
  the machine returned to the rollback's own calls, the read of a kept
  `.deb` included), or a disk waiting for a typed passphrase (the
  restored `/etc/crypttab`). A skipped conflict does not block it, nor
  does a package file that cannot be taken from its `.deb` (missing or
  wrong material: the path is left as it is, reported): D17 goes past conflicts, and what the boot needs before sshd
  is in D17's forced table (`docs/path-classes.md` -> Access objects,
  `/etc/fstab` and `/etc/crypttab` included).

**What counts as a change** is what the rollback's log says it did in
this boot: a plan step that ran (a forced access object included, a
package file taken from a kept `.deb` included), an enablement link
made or removed. A skipped
conflict is not a change, nor is a step already as the rollback wants
it (Conflicts: the same content with other times), nor a directory's times put back alone (they
change nothing a boot reads). The first change of a boot writes the
`stepped` mark (this boot's id) durably before it acts (outside a boot
part before the unit stops and the network too); a mark that cannot be
made durable stops the run there, exit 1, nothing changed
(`rb-sync-fail`). The question
"did the rollback change anything in this boot" is that mark. No
timestamps.

**Why two reboots.** Reboot 1 unloads the session's configuration from
PID 1: the boot after it starts from the restored files. Reboot 2
removes what that configuration wrote on its way down: a unit started
from the session's links before the early part removed them, writing
while the files went back, or a unit's `ExecStop` at the shutdown of
reboot 1. A change found after the second reboot comes from something
that survives the restore (a writer the session did not add, enabled
before it): a person's case. The `rebooted` mark holds the boots the
reboots were requested in (at most two), durable before each request.

**The early part:**

1. The file plan, the enablement links as files with it (before the
   plan's one directory-times step: every directory a file step or a
   link touched gets its times there), with its own deadline: 75 s after
   `recover` started (CLOCK_MONOTONIC). At the deadline the steps
   batched so far finish, then it stops; a rollback not started by then
   is left to the late part. The deadline counts from the first object
   looked at: while the session's objects are judged (the lines judged so
   far are added to `end_state`, the late part goes on from them) and
   while the plan is compared with the host. Nothing is changed then.
2. Its mark `files_done` (this boot's id, CLOCK_MONOTONIC now), durable,
   when the plan ran to its end.
3. When the plan finished, changed something (`stepped` is this boot),
   nothing blocks the reboot (R5) and no package file from a kept `.deb`
   is left: the reboot. Otherwise the late part of this boot goes on
   (those package files, the files left at the deadline, a failed
   step).
4. Nothing is finalized: no `final` events, the marker stays,
   `meta.json` says `interrupted`, exit 0.

Its attempt mark `early` (boot id, `starts`, `outcome`: `none`, `done`,
`timeout`) is written, durable, before it acts. **The retry rule**
(`src/rollback/bootsplit.zig`): an attempt that timed out is not run
early again (a hang repeats); one without an outcome (a power loss, a
crash, a SIGKILL) is retried once at the next boot and skipped the
second time; one that finished in this boot is not run again in it.
Timed out is the early part's own deadline (75 s) or the unit's start
timeout: systemd's SIGTERM at 90 s finds a handler that writes
`outcome=timeout` (durably) and ends the process (exit 143), so a hard
hang costs one boot 90 s, not two. A SIGTERM sooner than 80 s after
`recover` started is a shutdown or a person: the mark stays `none`. A
skipped early part is reported; the late part does it all. When the
early unit was written by an older binary and there is no late unit,
the early part installs it (durably), reloads and queues it (`start
--no-block`).

**The late part** (the same resume): the files the early part left
(cut short, skipped, or a step that failed) and the package files from
kept `.debs` with their directories' times, the links as files with
them; then R2': a boot that changed something
reboots (R5 permitting), a clean boot finishes the rollback (the dpkg
checks, `final` events, verification, the report, the marker removed,
exit 0, or 4 with conflicts left: they are named). The late part starts
after `basic.target` and nothing waits for it (`DefaultDependencies=no`,
`Before=` and `Conflicts=shutdown.target`), so nothing there can hold
the boot. The reboot is decided once per `recover` run, after every
pending rollback had its turn; the early part does not reboot while
another rollback needs the late part in this boot.

**The reboot** is a start job for `reboot.target` that replaces the
boot's own jobs (`systemctl --no-block start reboot.target
--job-mode=replace-irreversibly`; logind is not running before
`sysinit.target`), announced with `wall` and in the journal. The boot
units get SIGTERM moments later (they stop with `shutdown.target`).

**Package files from kept `.debs`, reboot, resume.** A plan with such
files runs them in the late part, then reboots (they are changes).
After the reboot they are found done like any file step (content
hashed against the member's sha256, the recorded metadata). A `.deb`
that is damaged or a `dpkg-deb` that fails is "cannot be done": the
path is left, reported, the boot is clean if nothing else changed, and
the rollback ends with exit 4, no person needed (`rb-pkg-damaged`).

**Without the binary** the late unit runs each pending rollback's
`rollback.sh --pending MARKER --at-boot` (the early unit does nothing
then): the same rules, the script's exit 6 asks the unit for the
reboot, which it requests only when no other rollback stopped.

**A boot in which the session ran** (a rollback resumed in it by hand,
or a test) never reboots: that boot did not start from the session's
files.

A rollback a person runs in a later boot (`hostgraph rollback TX`,
`hostgraph recover` by hand) makes no automatic reboot; its report says
which live state may still be the session's (units it would stop or
start, kernel parameters, the network) and that a reboot completes it.

### Skipping recovery for one boot

If recovery must not run at this boot (it fails, or the machine is needed
first), add `hostgraph.norecover` to the kernel command line for one boot:
in the GRUB menu, select the entry, press `e`, append ` hostgraph.norecover`
to the line that starts with `linux`, and boot with Ctrl-X (or F10). The
units are skipped (`ConditionKernelCommandLine=!hostgraph.norecover`), the
marker stays, and nothing is rolled back. The system then runs as the
interrupted rollback left it: partly rolled back. Finish it later with:

```
hostgraph recover
```

or, without the binary, `sh SCRIPT --pending
/var/lib/hostgraph/pending/<rollback txid>`, where SCRIPT is the marker's
`rollback_sh=` line (the rollback's own `rollback.sh`; the session's only when
the session's files could not be read). `hostgraph list` shows the rollback as
interrupted until then.

This needs the GRUB menu, and so a console. Many cloud machines have
neither: the provider's panel offers only a reboot (a power cycle) or a
recreate, and the image boots with a GRUB timeout of 0 (the test
machines of the kernel matrix are such machines). There
`hostgraph.norecover` cannot be used. What makes a power cycle enough
there is the boot split: the early part has its own deadline and the
unit a start timeout, an early part that ran out of time is not run
early again, one killed is retried once, and the late part holds
nothing back.

### Hostgraph's own files that cannot be read

Only `ENOENT` means absent; a failed read, damaged content and a directory
that cannot be listed are errors (`src/own.zig`). By hand they stop the
rollback before it changes anything: exit 2, the file and the errno.
Unattended (`--unattended`, the watcher, the boot parts) they are tried
again for 30 s, then:

- **Another transaction's file** never stops the run. What it would have
  said is unknown: an object that is not as the session left it is a
  conflict (access objects forced, the rest skipped), and the report names
  the file (a dry run in the conflict too).
- **A file of this session or of its own rollback** (`meta.json`,
  `events.jsonl`, `end_snapshots`, the snapshots,
  `from.jsonl`, the list of `tx/`; a line of the session's log that does
  not parse): the plan cannot be made. `rollback.sh`, which holds the plan,
  goes on with `--pending`: the pending marker's, or the session's own
  under a new marker. The early boot part leaves that to the late one. No
  script (a crashed session): a person is needed, exit 2.
- **The session's `end_state`** (a line that does not parse counts as
  unreadable): the script needs it as much, so nothing is handed over. The
  early boot part leaves it to the late one; else the binary goes on
  without the file: a host locked out must not stay so for as long as it is
  bad, and access objects and the network are forced whatever it says.
  Nothing is judged anew and nothing is written to it. Directory times are
  kept, and the report says why.
  - The session has `final` events and left nothing running: the file can
    hold only directory times then (what the supervisor adds to it needs L,
    what a rollback adds a missing `final`). The objects go by the `final`
    events.
  - Else what the session left is not known: an object that is not its
    original is a conflict in this run (access objects forced, the rest
    skipped). Exit 4.

  By the file or without it is chosen once and binds from the rollback's
  first change on (an action in its log, or `stepped`, which is written
  before the first action); until then every run chooses anew. The record is `end_state.unread` in the rollback's
  `meta.json`, there or not; a later run takes it over and never writes what
  it finds itself. Judged by the file after a run without it, that run's own
  changes would be somebody's after the session.

  | Run | The rollback acted by the file | It acted without it |
  |---|---|---|
  | none has acted yet | - | chooses: unattended without the file, if it stays bad for 30 s; by hand refused (exit 1), also a dry run |
  | unattended (the watcher, the late boot part) | reads it; bad for 30 s: this run goes on without it, the next one reads it again | goes on without it, the file is not read |
  | by hand, no mode, a rollback started unattended (also for a `try`) | as unattended | as unattended |
  | by hand, no mode, started by a person | reads it; bad: refused | goes on without it |
  | by hand with `--skip-conflicts` or `--force` | reads it; bad: refused | goes on without it: what is not its original is skipped, or overwritten |
  | the early boot part | reads it; bad: leaves it to the late part | leaves it to the late part |
  | `rollback.sh --pending` | reads it; bad: a person is needed, exit 2 | reads it all the same; bad, or no end recorded in it: a person is needed, exit 2 |

  A refusal says that this run changed nothing, and what goes on without the
  file: `hostgraph rollback TX` without a mode for a rollback started
  unattended, else the next boot, if a marker waits for it.
- **Boot marks**: `early` or `files_done`: no early part, the late one does
  everything. `stepped`: this boot changed something. `rebooted`: as many
  reboots as there may be, so none more (`needs_person`, `limit`).
- **`completed`**: there is enough: a script finished the rollback; `list`
  says `finished, unknown` (with exceptions or not cannot be read).
- **A marker in `pending/`**: its name is the rollback's txid, looked for
  in the default state dir. That, or the list of `pending/`, unreadable: an
  error of the unit (exit 1).

Tested by `rb-own-files`, `rb-end-unread`; a `try`'s files: `docs/try.md`.

### A pending run that stops

**The rule.** A run at boot never repeats the same stop at every boot.
The pending marker stays only when a later boot can finish the
rollback with nothing but a reboot by a person. Otherwise the marker is
removed and `needs_person` in the rollback's transaction directory says
that a person is needed (`hostgraph list` shows `needs_person`). An
interruption (power loss, a crash, a kill) is not a stop: the marker
stays and the next boot resumes.

| Stop | Marker | `needs_person` | Exit | What the person does |
|---|---|---|---|---|
| Conflicts, in a rollback started without `--skip-conflicts` or `--force` (never an unattended one) | removed | `exit_code=3` | 3 | `hostgraph rollback TX --skip-conflicts` or `--force`, as the conflicts call for |
| A refusal (the marker or plan not usable, a usage error) | removed | `exit_code=2` | 2 | reads the refusal, `hostgraph rollback TX` |
| A step that failed (an error, not a skip) in the late part or `rollback.sh --pending`: it is left out with what depends on it, the rest goes back (Batches) | removed | `exit_code=1` | 1 | reads the error, fixes its cause, `hostgraph rollback TX` |
| It changed something and the session's end is not recorded (the file was removed, or v0.1.0-alpha.1 started the rollback; The session's end): nothing changed | removed | `exit_code=2` | 2 | finishes it with the version the message names: `rollback TX --dry-run`, then `--force` |
| The session's end state cannot be written (The session's end): nothing changed | removed | `exit_code=1` | 1 | frees the state dir's disk, `hostgraph rollback TX` |
| A unit action that failed, in a boot that changed something (the rollback ran to its end) | removed | `reason=failed` | 4 | the same |
| A disk waits for a typed passphrase (R5) | **stays** | `reason=reboot` | 4 | reboots and types the passphrase: the boot parts after it finish |
| The reboot request failed, or the `rebooted` mark could not be written | **stays** | `reason=reboot` | 4 | reboots: the boot parts after it finish |
| Changed something again after its two reboots (R2') | removed | `reason=limit`, the boots | 4 | finds the writer the report names (it survives the restore), stops it, `hostgraph rollback TX`, then reboots |

Without the binary, the late unit's loop does not write `needs_person`
when its reboot request fails: it says so with `wall` and in the journal
("not rebooted: ...; a reboot completes it"), the unit fails, and the
marker stays (the `rebooted` mark already names this boot, so the boot
after a person's reboot finishes the rollback).

Not stops: an early part that failed a step, ran out of time or was
killed (the marker stays, the late part of the same boot resumes it);
another rollback holding the state dir's lock (the marker stays,
retried); a clean last boot with conflicts left (the rollback ends, exit
4, the conflicts named, the marker removed, no `needs_person`: the
person decides about them as after any `--skip-conflicts`).

**A run not at boot** ends in one place (`settle`, `src/cmd/rollback.zig`),
whatever return it took, by one question: has this rollback changed
something, in any of its runs? Its log says so (an action: any event but
the stop of the session's processes), or its `stepped` mark
(`rollback.sh --pending` keeps no log); a log that cannot be read counts
as yes.
- **It has**: the marker stays, the run says why it stopped, `recover` or
  the next boot goes on.
- **It has not, a person's run** (`hostgraph rollback TX`, `hostgraph
  recover`): it says that nothing was changed and leaves no marker: the
  next boot must not start a rollback the person was told did not
  happen. `hostgraph rollback TX` goes on with the same transaction. If
  the session's processes were stopped, it says that too.
- **It has not, unattended**: nobody is there to run it again. The marker
  stays, and an error of the machine (a file that cannot be written, a
  supervisor that does not exit after SIGKILL) is deferred: exit 5, the
  reason in `deferred`, the watcher runs it again. Never dropped. The same
  before there is a marker: the marker or the stop's log entry that cannot be
  written (by hand exit 2; `rb-stop-unwritten`).

Tested by `rb-marker-unchanged`.

**What cannot be recorded.** Every file a later run decides by
(`stepped`, `rebooted`, `needs_person`, `completed`, `end_state`) is
written through a temp name, synced, renamed, its directory synced, by
the binary and by `rollback.sh`; a failure of any of the four counts as
not written. `needs_person` not written: the marker stays, so the next
boot says it again (not after the second reboot, `reason=limit`: that
rollback has ended, and the journal, wall and its `meta.json` say so). The script's `sync FILE` is an fsync with GNU
coreutils; uutils' calls `sync()`, which reports no error, so the script
uses its `sync -f` (syncfs) there.

`needs_person` holds `key=value` lines (`docs/events.md` -> Rollback
transactions). With the marker kept, `list` shows `needs_person` only in
the boot that wrote it; the next boot resumes the rollback.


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
  undoes the rest. It starts from what the first rollback left, the
  steps it left out included (see Chains).
- **Never forward.** A rollback to a later point than an earlier
  rollback of the session reached is refused: rollback does not redo
  changes. So is any rollback while one of the session's rollbacks is
  running or did not finish (resume it first: `hostgraph recover`, or
  the same command again).
- **Not saved at the checkpoint.** A path whose state at the checkpoint
  could not be saved (larger than `--max-copy-size`, unreadable) is a
  conflict that cannot be forced: `--to` never guesses it from an
  earlier state. `--skip-conflicts` rolls back the rest (exit 4).
- **Files held open across the checkpoint** are restored from the copy
  made at the checkpoint. A process writing at that moment can have left
  part of a write in it; such steps say "saved while held open for
  writing". A file the session inherited open for writing (a redirect
  of the command that started it) is left as it is.
- **Directories created before the checkpoint**: if the session changed
  their entries after it, `--to` leaves them the rollback's times.

## Chains

A rollback of a session after an earlier one goes straight to its target,
also when the earlier one was incomplete. Rules (exit 2 when refused):

| Earlier rollback of the session | A new rollback to ... |
|---|---|
| running | anything: refused |
| unfinished (crashed, interrupted) | the same point: resumes it; elsewhere: refused, resume it first |
| finished to checkpoint N | N again: a rerun (usually nothing to do); further back: planned from what it left; a later point: refused |
| incomplete to N (steps skipped or failed) | N again, or further back: planned from what it left, the steps it left out included |
| full, incomplete | full again: the same |
| full | anything else: refused |

**Every step of the earlier rollback R is done or not done, and the host
says which.** The new rollback makes R's plan again and checks it as R
did. A step is done if the host is as that step wants it. So R may have
been the binary or `rollback.sh --pending`, which records nothing. Where the log of
the newest rollback says that it did a step, it did it: what differs there now is
somebody's change since. An object with several names is done when all are back.

- *Done*: the object is expected as R left it, and what the step put back is not to be
  undone again.
- *Not done* (skipped, failed, or done and changed since): the object is
  expected as the session left it (its line in `end_state`, or its
  `final` event), and is part of the new plan. If somebody's
  change is still there it is a conflict, as in the first rollback.
- Names follow what R moved: a file it left out in a directory it moved
  back is at the directory's old name now, and is looked for there.
- A directory whose times R did not put back keeps its times, and the
  report says so.
- Application data that R did not move back, and whose new name R gave back to
  the older file there, still has its old name in the events that are left. So
  a step that takes a name of it asks the host how many it has (Conflicts,
  application data the session moved).
- What a checkpoint did not save, `--to` leaves out; a full rollback has
  the session's original and restores it.
- Units, kernel parameters and network objects: one that is now as at R's
  checkpoint was put back there; any other is expected as the session
  left it. After a reboot, as in any rollback.

Only the newest rollback is judged. What was there before it is in its
**`from.jsonl`**, written into the transaction directory of every
rollback that starts from another one, durable before its pending marker
and before the `meta.json` that says the rollback is planned: a resume
reads it, since the host has changed by then.

**`from.jsonl` is a state, not a difference**: where every object of the session's log
is now, which file it is, and what of it is back. It says nothing about events. The
next rollback replays the whole range up to the session's end and leaves no event out (a
name or an identity that only one event mentions would be lost with it); then the names,
identities and final states are those of the record. The names at the session's end
count only for computing the names at the start. `src/rollback/from.zig` writes it: R's
steps that are done, applied to the names there were before R. One JSON object per line;
paths escaped as in `events.jsonl`:

| Line | Meaning |
|---|---|
| `{"v":2,"from":[SEQ,...],"of":TXID}` | the checkpoints (seq) earlier rollbacks went back to, the newest rollback's first (0: a full one); its txid. Another `v` is refused (exit 2) |
| `{"obj":KEY,...}` | one line per object of the session's log, by its identity in that log (`#SEQ`, its first event, if it has none): |
| - `"now":ID` | the file it is now, if a rollback put it back anew |
| - `"names":[PATH,...]` | all its names now; none: it is not there |
| - `"back":BOOL` | its content and metadata are those at the checkpoint R went back to (false too when R left it for somebody's change) |
| - `"times":BOOL` | the same of a directory's times |
| - `"stray":true` | a name the log never mentions may still hold what the session changed (The unknown name) |
| `{"op":"final","rb":TXID,"path","id","state"}` | an object as rollback TXID left it: from its own `final` events (for one that `rollback.sh` finished: from the host, only what is as the plan wants it). No line, and the object is judged by what the session left: a conflict, never the state found now |

- A step that only links a name is no "content put back": by itself it makes no file the
  session changed `back`, and gives it no `final` line of R. Somebody may have changed
  the file, and their change must not pass for ours.
- A `final` line lives on through every later rollback until one does something to the
  object, also for an object that is not in the range: a directory R only put a file
  back in has R's times, which are not somebody's change.

The header of the report names R, and how many of its steps are not done.
A second or later rollback without `from.jsonl` (removed since) is refused,
and so is every one after a rollback by v0.1.0-alpha.1 (The session's end).

A rollback writes no `final` event for the path of a step it left out: an
earlier run of it may have changed that path, and somebody since.

**Can never be resumed**: a rollback that v0.1.0-alpha.1 began (the
message names the version that can finish it), and one whose session cannot
be read any more (`meta.json` or `events.jsonl` damaged or gone).

**A resume keeps its plan.** If a file it left out has meanwhile moved with
its directory, that step is a conflict that names where the file is now.
The next rollback plans from there.

**`rollback.sh` alone knows only the session.** `rollback.sh --to N`
without the binary (no rollback transaction at all) leaves no record; a
later `rollback.sh` further back sees the first run's changes as changed
after the session (conflicts, exit 3), and so does the binary, which
does not know that run happened. The other way round too: after a
`--to N` by the binary, the session's own `rollback.sh` finds that
rollback's changes as conflicts; the script of the new rollback, in its
transaction directory, starts from `from.jsonl` like the binary.

## `rollback.sh`

Every session leaves `rollback.sh` in its transaction directory (and
`rollback-to-N.sh` per checkpoint), written at session end, or with
`hostgraph rollback TX --script` (e.g. for a crashed session). It is
invariant 4: POSIX sh and coreutils (GNU or uutils), sed, grep;
flock (util-linux); getfattr/setfattr and lsattr/chattr when present;
dpkg and systemctl for packages and units; `nft`, `iptables-*-restore`/`-save`, `ipset`
and `ip` for the network parts the session changed. It carries the plan
and the data the checks need (identities, original and end states,
hashes) as shell functions, and the undo blobs stay in `undo/`.

- Pass 1 checks every step as the steps before it would leave the host,
  changing nothing: with a conflict it stops (exit 3) unless
  `--skip-conflicts` or `--force`. Pass 2 runs the steps; pass 3
  verifies. Options and exit codes as the binary's.
- A look has three answers, as in the binary: there, not there (ENOENT, ENOTDIR), or
  could not look ("cannot examine", any other error), a conflict that `--force` does
  not run (`rb-not-looked`).
- **Made from a log with a damaged line** (`log_bad_lines`), it says so, "the session's
  log is damaged (N lines)", and ends with exit 4 at best: what the line says is not
  known, and not put back (`log-half-line`). The binary refuses by hand (exit 2).
- It has no log: a rerun after an interruption finds what is done and
  goes on, by the session's `end_state` as every run; temp names left in the plan's directories are removed first.
- **Package files from kept `.debs`** (D24): the script stages the
  members as the binary does (the `.deb`'s sha256 first, then `dpkg-deb
  --fsys-tarfile | tar -x` of exactly those members, no wildcards,
  anchored names; each member's sha256 checked, synced, renamed into
  `members/`) and lists them apart, "restored from the package
  archive". With `--at-boot` they are changes (exit 6: the reboot).
- `--to N|LABEL` runs `rollback-to-N.sh`. `--pending MARKER` is the boot
  unit's fallback for a rollback the binary started: it runs only if the
  marker names this very script (same device and inode), takes the
  conflict choice from the marker, keeps the times the binary recorded for
  directories it changed, and at the end writes `completed` into the
  rollback's transaction directory and removes the marker.
- Every binary rollback writes its own `rollback.sh`, from its own plan,
  into its transaction directory (`BLOBS=../<session txid>`) before the
  marker, which names it: the session's may be from an older version, or
  missing (a crashed session, a deadline during session end). 0.13 s and
  4 MB for 3000 files. `rollback R --script` of a rollback that has not
  finished is refused: it would replace that script by one that undoes R.
- Same result as the binary in every `rb-script` case, on uutils
  (hg-sandbox) and GNU coreutils; the cost is time (seconds for small
  plans, minutes for thousands of steps: `docs/notes.md` -> Rollback
  timing).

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

**A failed step** (an error the machine returned to the rollback's own
calls: a read-only or full filesystem, an I/O error) has an `rb_skipped`, no
`rb_done`. The rest of the batch, what is not related to it in the plan, the
services, the network and the kernel parameters go on, the report names it, and
the run ends with exit 1, its marker and its rerun as for any run that did not
finish: the watcher tries three times, the late part at boot runs after the early
one, a person runs it again.

**The plan's order holds for it.** Every later step related to a failed one, as
for a batch (the same object or inode, the same path, above or beneath it),
**waits**: it is not looked at, counts as failed ("waits for a step that failed"),
and holds back what is related to it in turn. Otherwise a rerun would judge the
failed step on a host that later steps have changed: a removed name found "done"
because the file's other name is back, a file put into the directory that has
the name now (`rb-order`). So of two names of one file neither is back until both
can be. One exception, for a directory's access rights: putting back its own mode,
owner and xattrs waits for nothing that is in it. A step skipped for a conflict
holds nothing back. `rollback.sh` has the same rule.

**Passes.** Before the first `times` or `flag` step (and, at boot, before the
enablement links), the steps that failed or waited are tried again in the plan's
order, as long as fewer fail than before: a step that found no room has it once
others have given theirs back. Steps that are done or were skipped for a conflict
are not looked at again; a step that was tried and meets a conflict now stays
failed (it may be its own half-done work); each try has its own `rb_skipped`.
`rollback.sh` has no passes: a person runs it again. A failed `syncfs` of a target filesystem fails every step of
the batch that acted, or whose temp file it was for, and **those get no further
pass**: that the file can be read back as wanted does not prove that it is on
disk (invariant 1). So exit 1, and the marker stays; the rerun removes the temp
files (`rb-failed-step`).

**Our own half file.** A file with other names is written in place. If that ends
in the middle (no room, a crash), the file holds the first bytes of its original.
A later try of the step, in the same run or in a resumed one (its `write` is in
the log), takes exactly that for its own work, in the check before the first
action too; anything else at the path is a conflict (`rb-no-room`).
`rollback.sh` keeps no log and cannot tell (`docs/notes.md` -> Known gaps).

A rollback **stops** only when it cannot record what it does:
its log cannot be written, or the state directory's filesystem not synced.

**A copy that cannot be made** (no room, or the file is over
`--max-copy-size`) does not stop a step: a session that filled the disk with
its own files could never be rolled back otherwise. The report names every
file that was overwritten or removed without one ("no copy of PATH was made
(WHY): a rollback of this rollback cannot bring it back"), once, also what an
earlier run or a boot part did, and both boot parts name them; the log has an
`uncaptured` event, the exit code is unchanged. One exception: by hand, with
`--force`, over somebody else's later change, without room for the copy: that
step fails (exit 1), their version stays, and the step runs once there is
room.

**A step an earlier run did is not done again** (`rb_done`): what differs
from it now is somebody's later change, and it is left, also with `--force`
and unattended, and named by the verification. At boot the steps a *boot
part* did (`via` `boot`, `docs/events.md`) are judged by the host as
before: a writer at boot is overwritten again (The boot split, R2').
`rollback.sh` keeps no log, so its rerun judges every step by the host, and
with `--force` it takes such a change.

## Failpoints (tests only)

Failpoints and the other `--test-*` options (and the `_crypttab` and
`_risk-zone` commands) exist only in a binary built with `zig build
-Dtest-hooks` (`test/remote.sh`, the crash and boot tests). A binary
built without them (the default, and `scripts/release.sh`) refuses one
with exit 2 ("a test hook, and this binary was built without them"),
never ignores it: a harness run against a release build fails.

`--test-crash-at POINT[:N]` (and `--test-crash-mode kill|sysrq`) stops
the rollback at POINT of plan step N, as a crash would: `kill` sends
itself SIGKILL (exit 137), `sysrq` triggers an immediate reboot without
sync (`/proc/sysrq-trigger`). Points: `after-wal` (the step's events are
durable, nothing done), `after-temp-write` (an original's temp written),
`after-rename` (the action done, no `rb_done`), `before-rb-done`,
`after-end-times` (the end pass put directory times back),
`before-pending-removal` (verified, marker still there), `before-units`
(the marker and the rollback's snapshot are durable, no unit or file
acted on), `before-net` (units stopped, no network object acted on),
`after-net-action` (the first network action done, the second logged
next), `before-sysctl` (files, packages and units done, no kernel
parameter other than `net.*` written), `before-stop` (the stop of what
the session left running logged, its marker and `stopped` written, no
signal sent), `after-stop` (they are stopped and the session ended, no
plan made), `after-decision` (a person's rollback of an armed `try`: its
`requested` decision and record durable, no pending marker yet),
`after-meta` (its first `meta.json` written, no marker yet).
Boot split failpoints (phase 3 step 5), recorded in `meta.json` `test`
and adopted on resume: `early-slow:MS` (each plan step of the early
part takes MS longer: its own 75 s deadline), `early-hang:N` (the early
part hangs at plan step N until the unit's start timeout sends
SIGTERM), `boot-crash:early-files:N`, `boot-crash:early-reboot`,
`boot-crash:between`, `boot-crash:late:N` (the machine crashes, sysrq
b, once: at plan step N of the early part, before the early part's
reboot request with its `rebooted` marks written, between the parts
with `files_done` written, at plan step N of the late part; N counts
from 1; `<rollback txdir>/test-boot-crash`, synced before the crash,
makes it one-shot), `boot-passphrase` (R5 takes a disk to wait for a typed
passphrase: no reboot), `boot-ext-eio` and `boot-ext-enospc` (in a boot
part only, so a person's run after it finishes: an extraction step
fails with EIO on the read of the kept `.deb`, or ENOSPC on its temp
write; `rb-pkg-failed`, which also runs a real ENOSPC, `members/` on a
full tmpfs, through the binary and `rollback.sh --pending`).
`--test-crash-at` may be given more than once
(a crash point and these). `recover`'s failpoints: `recover
--test-crash-at no-reboot` (everything as for a reboot, its marks
included, but no request: scenarios that stand for another boot) and
`early-steps:N` (the early part runs out of time at plan step N) and
`early-judged:N` (it runs out at the Nth object looked at, before any
step: judged, or compared with the plan);
`recover` accepts no other.
`--test-crash-wait FILE` waits (up to 60 s) at the point until FILE
exists (the crash test removes the binary first). Used by
`rb-resume`, `rb-checkpoint`, the crash test
(`test/crash/rollback-crash.sh`, results in `docs/notes.md`) and the
units reboot test (`test/crash/reboot-units.sh`). Never use
them on a machine you care about.

## Packages

A session that ran dpkg (or apt) changed files: the package's files, the
database in `/var/lib/dpkg` (status, `info/*.list`, ...), debconf, apt's
`extended_states`, and what maintainer scripts wrote (`/etc/passwd` for a
system user, unit links). dpkg renames each new file over the old one, so
every old file is in the undo store, and the rollback puts them all back
as files, the database with them, as one unit (phase 2, D5). No
maintainer script runs, so no package has to support a downgrade.
Services a postinst started are stopped (Units: "started by the
session", or "its unit file goes" for an install).

- **What changed** comes from the saved original of
  `/var/lib/dpkg/status` and its end content (saved at session end):
  `meta.json` `packages.changes`; `show` prints it in the header and per
  step (the step that unpacked or removed each package, by its
  `info/*.list`); the rollback names it in its header ("packages: 1
  upgraded (hostgraph-testpkg 1.0 -> 2.0): back as before the session",
  "as at checkpoint N" with `--to`).
- **Files not saved** (an `uncaptured` original of a path the package
  listed, e.g. over `--max-copy-size`; D24): session end keeps the
  package's `.deb` in the version before the session in the
  transaction's `debs/` (from apt's archive cache, else `apt-get
  download`, `meta.json` `packages.debs`): 60 s per package, 300 s for
  all of them, and a download that timed out ends the fetching (the
  mirror is not answering); a package not kept is said on the terminal
  with its repair command. Session end also records, per unsaved path,
  the member of that `.deb` it comes from (`members`: the member's name,
  sha256, size and mtime), through **one mapping** between a live path
  and a member (`src/pkg/member.zig`): the merged-/usr aliases (a member
  `./lib/x` is captured as `/usr/lib/x`), the diversions before the
  session (a diverted file is at the diversion's target), hard links (a
  member that is a link has its target's bytes; every name of the inode
  gets its entry). The same mapping says which paths a changed package
  owns (one unit with its database).
  - **The size and mtime test.** The rollback puts such a path back
    from its member when the original's recorded `size` and `mtime` are
    the member's: the content is the member's, everything else (mode,
    owner, xattrs including `security.capability`, a statoverride's
    mode, times, flags) is the recorded original's. Otherwise the
    original was not the package's version (an admin edited it): "the
    original was not the package's version; not restored", left as the
    session left it, exit 4. A file put back from a member is listed
    apart, "restored from the package archive (the original's content
    was not recorded; size and mtime matched the package's)", in the
    report, in `--json` (`from_package` per step: package, version,
    `.deb`, member, sha256), in the rollback's `meta.json`
    (`from_package`) and in `show` ("from .deb"); alone, it is no
    exception (exit 0). Whether the original's hash should be recorded
    at capture (a cheaper, exact test) is an open schema question.
  - **The steps.** One step per name the object had before the session
    (dpkg's `.dpkg-tmp` backup links are the session's names), always
    through a temp name and a rename, never in place; after every other
    content step, before the directory times. The member is staged
    first, once per `.deb`: the `.deb`'s sha256 by the rollback's own
    read, then one pass of `dpkg-deb --fsys-tarfile` over it, each
    wanted member hashed while it is written to `members/<sha256>` in
    the transaction directory (synced), so the step itself copies a blob
    like any other. The names of a hard link are one inode again: the
    first is put back from the member, the others are links of it
    (Plan -> hard links, `rb-pkg-hardlink`).
  - **The outcome rule.** A **failed step** blocks the reboot at boot
    (R5): an error the machine returned to the rollback's own calls
    (EIO, ENOSPC, EROFS), the read of the kept `.deb` included. The
    step is left out with what depends on it (Batches; exit 1,
    `needs_person` `exit_code=1`, the marker removed; the path as the session left it, no temp left)
    and `hostgraph rollback TX` finishes it (`rb-pkg-failed`). **Cannot
    be done** leaves the path as the session left it, is reported (exit
    4) and does not block a reboot: the material is missing or wrong:
    no `.deb` kept, its sha256 differs ("the kept .deb is damaged"), the
    member is missing or not a regular file (the same words), the bytes
    taken out differ from the record, `dpkg-deb` is missing or fails
    (its stderr is in the report). `rollback.sh` tells a failed
    `sha256sum` read from a differing hash the same way.
  - **No member recorded** (no `.deb`, or a transaction from before
    D24): the path is left, and the report gives per package the paths
    and the repair, by hand: "packages: P V: PATH[, +N] not put back (its
    original was not saved; no .deb kept); to repair: apt-get install
    --reinstall P=V" (`packages.not_saved`), exit 4. No rollback runs
    dpkg or a maintainer script.
  - **At boot** the early part leaves these steps, and the times and
    i/a flags of their directories, to the late part (D24); the late
    part runs them, counted as changes, then R2'.
  - **The rollback's end keeps the newer `.deb`.** A rollback takes
    away versions whose files it could not save either (the same copy
    limit): once it has finished (after the report, the summary line and
    the pending marker's removal, so a download never delays the
    rollback a deadline waits for) it reads its own log as a
    transaction and keeps those packages' `.debs`, with their members,
    in its own `debs/` (apt's cache, else a download: 60 s per package,
    120 s in all; at boot apt's cache only, in the clean boot that
    finishes it, never in the early part), `meta.json` `packages.debs`.
    What to keep is decided under dpkg's locks; then the rollback
    releases them and the state dir's lock (unless `recover` holds it
    for its other rollbacks) and marks `keeping` (its pid) in its
    directory: a person's apt or dpkg and another rollback run
    meanwhile. One clock bounds the keep (`debs.Clock`): every
    `dpkg-deb`, copy, hash and member pass, and the downloads. A
    rollback of this rollback that starts meanwhile writes
    `rollback-started` there, as for a session end: the download stops,
    the local work gets 8 s, and it waits 10 s at most for the end;
    `--script` of the rollback refuses while `keeping` names a live
    process. A crash during the keep loses only the `.debs`: the
    rollback is complete (`pkg-fetch-cancel` parts 2 and 3: the marker
    gone after 1.2 s, exit after the hanging mirror's 60 s; a rollback
    of it during the download 1.1 s). A rollback of that rollback then puts
    those files back from them, by the binary or by the rollback's own
    `rollback.sh` (`hostgraph rollback R --script`). One it cannot keep
    is said in the report: "packages: P V: no .deb kept (...): a
    rollback of this rollback cannot put PATH back; to repair after
    one: apt-get install --reinstall P=V".
  - **Limits.** Files a maintainer script or a trigger derives from
    package files (`ld.so.cache`, `icon-theme.cache`, compiled schemas)
    are files like any other: saved, or, over the limit, not put back
    (`uncaptured`, reported); the rollback does not run the script that
    would make them again. A rollback finished by `rollback.sh` (no
    binary, `completed`) cannot itself be rolled back: the script keeps
    no log.
- **Checks** after the file steps: `dpkg-query -W` (package, arch,
  version, state) equals the saved state, `dpkg --audit` is clean,
  `dpkg --verify` of the changed packages reports nothing on paths the
  rollback put back (it may report what was already so before the
  session, counted as "as they were"); paths not put back (skipped, or
  not saved and not taken from a member) are listed. A package file
  skipped as a conflict (`--skip-conflicts`) stays as it is: the report
  names it per package with the repair, as for a file without a `.deb` ("packages: P V: 1 file skipped, not put back (PATH);
  to repair: apt-get install --reinstall P=V"; exit 4). `rollback.sh`
  knows the package of each step (decided when it is written) and prints the same line.
- **Reports**: processes that still map or hold open a file the
  rollback removed or replaced, matched by device and inode (the kernel
  names a deleted file by its last name, often dpkg's `.dpkg-new`):
  "pid 812 (apache2): /usr/sbin/apache2". Restart them.
- **Conflicts**: see Conflicts (a database conflict stops everything).
  A conflict on one package file with `--skip-conflicts` leaves that file
  as it is: `dpkg --verify` lists it.
- **`rollback.sh`** does the same: it checks dpkg's locks in
  `/proc/locks` (no `flock(1)`: dpkg's locks are fcntl locks) and
  refuses while they are held (between its check and its first action a
  new dpkg run is not excluded: the script cannot hold the locks), stops
  on a database conflict in every mode, takes unsaved package files from
  the members of the kept `.debs` as the binary does (`dpkg-deb
  --fsys-tarfile | tar -x` of exactly those members, hashed, synced,
  renamed into `members/`; also with `--pending`), and runs `dpkg
  --audit`.

## Units

What the session did to systemd units goes back with the files (phase
2, step 11). `systemctl enable`, `disable`, `mask` and `start` act
through PID 1: the links PID 1 makes are not seen by capture, and
starting a unit is no file change at all. So a session records the
state of the units instead (`docs/events.md` -> Transaction directory):
`systemd-before.txt` at its start, `systemd-after.txt` at its end and
`systemd-cp-N.txt` at each checkpoint, each the output of `systemctl
list-units --all` (a unit that is down with its start queued, by
`list-jobs`, is written as `activating`) and the unit links in `/etc/systemd/system`
and `/run/systemd/system` (top level and `*.wants`, `*.requires`,
`*.upholds`), read as symlinks. Enablement is these links, not
`systemctl list-unit-files` (0.3-0.6 s: PID 1 scans every unit
directory). A snapshot costs 25-29 ms on the matrix machines
(`docs/notes.md` -> Units). Where the live units cannot be listed when the
rollback starts (`systemctl list-units` fails), the units the session named and
those whose files the rollback changes are left as they are, each named, exit 4;
without a unit snapshot in the transaction it is a note.

**Which units (D6).** Only `.service`, `.socket`, `.timer` and `.path`
units are started or stopped. A unit whose active state changed is
acted on when the session named it: an argument of a `systemctl` the
session ran (after the verb; a name without a type is a `.service`; also an
alias, a pattern or a path, question 4 below), or
a unit whose file or drop-in the rollback changes, and what went down with
a unit that the rollback started (question 5). Others (pulled in by
a target the session started, started by socket activation, by a timer
or by another host process) are reported, not touched: "units: U:
started during the session, the session did not name it". Enablement follows
the links: any link of such a unit that changed during the session goes back,
whoever made it. A link that the session's own programs made (a package's
`deb-systemd-helper`) is in the log, and its file step takes it away; but only if the
file there is still that one. PID 1 may have removed it and made it again since, which no
event says (`systemctl disable X; systemctl enable X`, or a rollback to a checkpoint that
enabled X again): then the snapshots judge it, like a link that only PID 1 made
(`rb-units-relink`).

**Order.** In one rollback, after the conflict check (nothing is done to
units when it stops on a conflict) and after the pending marker:

1. stop units the session started (inactive before it; active at its
   end, or failed: started, did not stay up), and units that have no unit
   file left once the plan is done ("its unit file goes", question 1
   below), whoever started them and whenever, also after an earlier
   rollback that left the file. Each such unit is
   planned, whatever its state, and the live state is asked at its turn;
   `rollback.sh`, written at the session's end, asks for every instance of
   a template that goes (`x@*.service`; not where an instance has a file of
   its own from before). **The file steps start only when each of
   them is down**: inactive or failed, and without a job. "Not active" is
   not enough: `systemctl is-active` also says no for a unit that is
   stopping because another one took it along (`PartOf=`), in a long
   `ExecStart=`, in a restart loop, or whose start waits for another unit's
   (`After=`, started with `--no-block`): it would start when that one is
   stopped. Such a one is stopped as well (its start is cancelled);
   `systemctl stop` waits for a stop already under way. What starts others
   is stopped first: sockets, timers and paths before services, else the
   next connection starts the service again. What runs again after that
   ("started again by another unit": `OnSuccess=`, `Upholds=`) is stopped
   once more, before the files, unless a stop failed. A
   server stopped before its files go ends by its own stop command, not
   failed. A connection (question 3 below) is left as it is. Scenarios
   `rb-units-down`, `rb-units-file`;
2. disable what the session enabled (before the files: on systemd 255 a
   disable fails once the unit file is gone, `docs/notes.md`). Its links do
   not keep the directory they are in (Conflicts);
3. the file steps, then the package checks;
4. `daemon-reload` when unit files or links changed;
5. stop again units of 1. that are not down now (something started
   them while the files went back: "active again after the files");
6. the rest of the enablement: enable, unmask, mask, `--runtime`
   variants; each only while the live links are as the session left
   them (as before the session already: nothing to do; otherwise "enablement,
   changed after the session: left as it is", in `rollback.sh` "not
   done: its links changed after the session"). What `systemctl` did is compared,
   not believed: it goes by the unit's `[Install]` section, which need not name the
   links the unit had (`systemctl add-wants`, an `[Install]` edited since), and exits
   0. Links of the snapshot that are missing are made, others that the session or this
   call made are removed, as files, as the boot part does, then a `daemon-reload`; still
   different is "failed: its links are not as they were", exit 4 (`rb-units-links`).
   The same for the disables of item 2;
7. failed units: `systemctl reset-failed U` for a unit that is failed
   now, was not failed in the state rolled back to (`systemd-before.txt`,
   or `systemd-cp-N.txt` for `--to N`), and that the session named or whose
   unit file goes (systemd keeps such a unit as
   `not-found failed`, and the host `degraded`, until a reset). If it was
   active in the state rolled back to, it is started ("active before it
   failed"). In any boot, and whenever it failed: a failed unit is judged
   by what it ran with, not by when it failed. An application reads its
   configuration first and dies seconds later, often after the session's
   end, or at the next boot. "units: reset the failed state of U (WHY)":
   "failed during the session", "named by the session, failed after it" or
   "its unit file goes". Units that only a restored file affects: item 9.
   After item 6, since a masked unit cannot start; before item 8, so a
   start there is not held back by systemd's start rate limit; a start that
   fails is reported. A unit that is inactive, not failed, is not started
   here: somebody stopped it. Scenario `rb-units-failed`;
8. start units the session stopped ("active before the session"), if
   inactive;
9. restart active services a restored file affects, and active sockets
   whose own unit file or drop-in went back (a socket reads its
   `Listen*` only when it starts). A failed one ran with the session's
   files just the same: if it was not failed in the state rolled back to it
   is reset, and restarted if it was active then (without a unit snapshot
   that is not known: only active ones). What affects a service: its unit
   file or a
   drop-in ("its unit file or a drop-in changed"), its `ExecStart*`,
   `ExecReload`, `EnvironmentFiles`, `WorkingDirectory`,
   `RootDirectory`, a file below its `ConfigurationDirectory`,
   `StateDirectory`, `CacheDirectory` or `LogsDirectory` (not
   `RuntimeDirectory=`: systemd makes that directory at the unit's
   start, so putting it back is all a restart would do for it), or a file of
   the package that ships its unit file (`dpkg-query -S`, `info/*.list`;
   also a file ucf manages for that package, such as `sshd_config`, from
   `/var/lib/ucf/registry`).
   One `systemctl show` of every active service gives these (about 4 ms
   per service). Units this run started are not restarted again. A path
   counts when a step of this run (or of an interrupted earlier one)
   put it back: after a reboot, configuration in `/run` was not put
   back and restarts nothing.
   An instance is restarted for its template's files as for its own
   (question 2 below). A connection (question 3; `ssh@….service` under an
   `Accept=yes` `ssh.socket`) is never restarted because a file it read
   was put back: the restart would cut its connection, and the next
   connection reads the restored file. The report names each one:
   "units: U: not restarted (per-connection, spawned by S with
   Accept=yes; new connections use the restored file; why)". The socket
   itself follows the rule above (restarted when its own unit file or a
   drop-in goes back). Scenario `rb-accept-instance`.
   **A socket that listens elsewhere since.** What a socket listens on need
   not be in its unit files: on Ubuntu a generator makes the port of
   `ssh.socket` from `/etc/ssh/sshd_config`, at every `daemon-reload`. So when
   a step put a file in `/etc` back (this run's, or one of an earlier run that was cut
   off; `rollback.sh`, which keeps no log: any that is back), the run takes all `Listen`
   lines of every active socket, does a `daemon-reload` (0.25 to 0.3 s on the
   test machines), takes them again, and restarts each socket whose lines
   changed: "units: restart U: it listens elsewhere since the files are back".
   The reload itself is reported only if it failed or if unit files changed
   (item 7). Not at boot (no unit is called; the reboot starts the
   socket with the port of the restored file) and not with `--no-units`.
   `rollback.sh` does the same. Limit: a run killed between that reload and
   the restart; the next one finds nothing changed. Scenario
   `rb-socket-generator`;
10. start what went down with a unit that 7, 8 or 9 started or restarted
   (question 5 below): "went down with A". In any boot.

**Five questions** about units are each asked in one function, 1 to 4 by the
binary and when `rollback.sh` is written, 5 by the binary and by the script
when it runs:

1. *Has it a unit file once the plan is done?* (`hasFile` in
   `src/units/rb.zig`.) For each path in a unit directory that a step touches
   (its destination and its source): what the steps leave there. For every
   other unit directory: what is on disk. A regular file or a link to one
   counts, a mask (`/dev/null`) does not. For an instance its own name, then
   its template's. A unit that systemd had loaded in the state rolled back to
   (the snapshot's `loaded`) had a file then, whatever is on disk now: a
   generator made it, from an init script (`/etc/init.d/x`) for example, makes
   none while the session's is there, and makes it again after the
   daemon-reload. Only a unit without any goes. One that keeps a file (the
   session wrote a full unit file over the package's, `systemctl edit
   --full x`) is as after a drop-in: the usual rules, then a restart. A link
   the session made to another unit's file (an alias) is a second name of
   that unit and nothing of it goes.
2. *Which files are its own?* (`owns` in `src/units/systemd.zig`.) Its unit
   files and drop-ins and its template's. For the restarts (item 9).
3. *Is it a connection?* (`connectionOf`; asked by `askSockets`.)
   `P@I.service` is one of `P.socket` when that is among the units before
   the session, at its end or now, unless it is loaded and says `Accept=no`
   (`systemd-journald@NS.service` has a socket of that name and is no
   connection). The name says it because systemd does not: it forgets the
   `TriggeredBy=` of a running instance at every `daemon-reload`. The
   rollback may run over such a connection: it is neither stopped for its
   file nor restarted. If systemd cannot be asked, or the socket is gone (a
   resumed run), the name decides.
4. *Which units do the words mean?* (`meant` in `src/units/systemd.zig`.)
   The word in an argv is not always the unit. A path is its file's name
   (`enable --now /root/x.service`). A pattern (`stop 'php*'`) is every unit
   of the snapshots that it matches, sockets too, as `systemctl` does; with a
   verb that only reads it names nothing. An alias is its unit
   (`stop sshd` on Debian and Ubuntu is `ssh.service`): a link makes one when
   it lies directly in a unit directory and its target, resolved against that
   directory, lies directly in one under another name; an alias of an alias is
   followed; an instance goes through its template's link (`y@1`, where
   `y@.service` links to `x@.service`). The links are those on the disk now
   (the first unit directory that has the name), in the snapshots, and those
   that the plan puts back. The unit takes the alias's place in the set.
   The other way too: a name that such a link gives to one of these units is a
   unit of its own if a snapshot has one of that name (not `not-found`).
   `dbus-broker` has `Alias=dbus.service`: enabled in the session, it takes
   `dbus.service`'s name while that runs, whether the session typed `dbus` or
   not. An alias that never was a unit is in no snapshot.
   A unit file that a step touches and that is an alias is no unit: nothing
   goes with it, the service it names runs on. `show` and the capture of what
   a service makes in a directory of the session ask the same function.
   Scenarios `rb-units-names`, `try-units-names`.
5. *What went down with a unit that this rollback started?* (`takenAlong` in
   `src/units/rb.zig`, `units_along` in `script.sh`.) Two sides, A and the
   unit B that has A in `Requires=`, `Requisite=`, `BindsTo=`, `PartOf=` or
   `StopPropagatedFrom=`; repeated until nothing is added:
   - A counts when this run started or restarted it, and when the session
     stopped it and it is up again, whoever started it: a person, or a
     rollback that was killed before it came to B. That alone is something to
     do.
   - B counts when it was up in the state rolled back to and is down now;
     whether it went down in the session, after its end or at a boot does not
     matter. Up is `active`, not `activating`: a job that was running then has
     ended by itself and does not run again; a oneshot with
     `RemainAfterExit=yes` is `active` and comes back. And not when somebody
     stopped it: it was still up at the last known state (what the newest
     finished rollback left, else the session's end), and down when this run
     began, while A was up then. So it did not go down with A.

   One `systemctl show` of the units that are down; none if no A counts.
   Not a connection (question 3). A unit that is down and depends on none of
   them is left and named.

A unit that is failed, was active in the state rolled back to, and that
none of 7, 9 and 10 reaches is left and named, in the run and the dry run:
"units: U: failed, was active before the session; nothing the rollback put
back is known to affect it, left as it is" (exit 0).

Each action is checked against the live state just before it, so a rerun
(or a resume) does what is left and nothing twice. A unit that the newest
finished rollback of the session, whatever its target, had put back, and that
differs now (started, stopped or enabled by hand after it), was changed after
that rollback:
the binary leaves it, unless its file goes now, and says so ("units: U: started after an earlier
rollback of the session, left as it is"), judged from that rollback's
`systemd-after.txt`. `rollback.sh` keeps no unit snapshot and knows no earlier
rollback, one to a checkpoint included: a rerun of it acts on such a unit
again. The rollback logs each
`systemctl` it runs as an `exec` event (synced, step 0) before running it,
and takes its own `systemd-before.txt` and `systemd-after.txt`: a
rollback of the rollback sees what it did (D3). Report lines: "units:
stopped U (reason)", "units: V U failed: ..." (exit 4); `--json`: `units`
(`docs/events.md` -> Rollback transactions); `--dry-run` lists the
actions, the restarts included (next).

**The dry run names the restarts**: "units: restart U (why)" for each unit
that the run, started now with the same options, would restart, and the "not
restarted" line of a per-connection instance. The same function decides both
(`restartCandidates`), from the paths of the steps that are to do: a conflict,
or a step already done, names nothing. A unit the rollback stops or starts is
no restart. With `--no-units` they are listed as not done, without a unit
snapshot they are named all the same. When `systemctl list-units` or `show`
fails: "which services the restored files affect is not known, so not which
are restarted: WHY". `--json` has none of a dry run's unit actions, restarts
included. What starts with a unit (item 10) is named the same way. The run asks
systemd after the files are back, the dry run before; what differs:

- An instance of a template, or a unit with a drop-in for its prefix or type
  (`x@1.service`; `x-.service.d/`, `service.d/`), whose drop-in **the session
  removed**: systemd does not name that file until it is back, so the dry run
  misses the restart.
- A service the session masked with `systemctl` while it ran: systemd has
  none of its settings until the mask is gone, so the dry run misses it.
- A unit that was masked before the session, that the session unmasked by
  writing its file and that runs: masked again, it is not restarted; the dry
  run names it.
- A stop can take other units along (`PartOf=`, `BindsTo=`). One of those that
  a restored file affects is named, but no longer runs when the run asks. Not
  an instance whose template goes: item 1 stops it, it is no restart. One that
  then starts again with a unit it needs (question 5) is not named.
- A socket that listens elsewhere once the files are back (item 9): what a
  generator makes of them is known only after the `daemon-reload`.
- Conflicts without `--skip-conflicts` or `--force`: the run changes nothing
  (exit 3). The dry run shows what is to do besides them, as for files.

**Without a unit snapshot** (the session's `systemd-before.txt` is
missing: taking it failed at the session's start, or the session
predates it) the unit plan is empty ("units: not rolled back: no unit
snapshot in the transaction ...; services the restored files affect
are restarted all the same"): nothing is stopped, started, enabled or
reset. `daemon-reload` and the restarts of item 9 still run: they
need only the live units and the restored paths (`rollback.sh`: its
own candidates, each still checked to be active). So `/etc/default/ssh`
put back restarts `ssh.service` (`EnvironmentFiles`; a reload would
keep the options sshd started with) with or without a snapshot. When
the active services cannot be read (`systemctl list-units` or `show`
fails), the restarts are not decided: "units: restart (the services
the restored files affect) failed: systemctl show failed (exit N)"
(exit 4), never silence. Unattended, the ssh reload (Unattended
rollback) runs only when this run did not restart, reload or start an
ssh unit, so the restart for `/etc/default/ssh` is not followed by it.

**Links the plan does not judge are named.** Every change has one part of the
report that says what becomes of it, and a unit link's is this one. The report
goes over the unit links in the record (`external` events): one whose unit has
the same links at the start and at the end (somebody changed it after the
session's end was taken, while a process it left still ran), and each one when
there is no unit plan (no snapshot, PID 1 is not systemd), gets "units: U: left
as it is, ..." with the reason. A host without such links gets no line
(`rb-external` 8 and 9).

**`--no-units`** does none of 1, 2, 5, 6, 7, 8, 9, 10: the report lists each
("units: not done (--no-units): stop U (reason)"), a stop only of a unit
that is not down. `daemon-reload` still
runs (files changed under PID 1).

**Another boot.** Active states are compared only in the session's boot
(`meta.json` `host.boot_id`); a failed unit is no matter of its boot
(items 7 and 9). After a reboot no other unit is started or
stopped for its state then: only the enablement goes back, and a unit
whose enablement went back follows it (stopped when disabled or masked,
started when enabled: "its enablement went back"). A unit that has no unit
file left after the rollback (the session created it, so it was not active
before) is stopped in any boot ("its unit file goes"): the boot may have
started it from the session's links, and a running unit outlives its
file. Configuration the
session wrote in `/run` (the `run-config` class, `docs/path-classes.md`)
is put back only in the same boot: after a reboot its steps count as
done ("the reboot since the session discarded its changes in /run").

**After a reboot, one rule** for the session's runtime state (network,
kernel parameters, configuration in `/run`, active states of units), in
the binary and `rollback.sh`: nothing of it is left to undo, the boot
made it anew. What differs is reported and left, and is no exception: it
does not make a rollback incomplete (`rb-reboot-state`). In the session's
own boot an object that cannot go back is one (exit 4).

**At boot** no unit is stopped, started, reloaded or reset, by neither part:
the enablement goes back as link files, and the boot after the rollback's
reboot applies it (The boot split, R1 to R3). After a reboot
but not at boot, affected services are restarted: they started with the
session's files.

**`rollback.sh`** does the same with data decided when it is written (at
session end, against the session's end state): the actions in order, the
links each enablement expects (checked with `readlink`), the restart
candidates (each with whether it was active in the state rolled back to:
then a failed one is reset and restarted), the session's boot id and
the `run-config` steps. It restarts only after it ran a file step itself
(any but a directory's times), then every candidate that is active, also one
whose own file it left as a conflict or found done: the data does not say
which step is behind which candidate. Its `--dry-run` names those same units,
and with nothing to do none. It needs `systemctl` and PID 1 to be
systemd, else it says "units: not handled".

Its restart candidates are narrower than the binary's (item 9), so that
writing it at every session end needs no `systemctl show` (about 4 ms
per active service, `docs/notes.md` -> Units): services active at the
session's end, or failed then and active before it, whose own unit file or drop-in it puts back, and services
whose unit file a package ships when it puts back a file of that
package: a package the session changed, the owner of a restored
conffile (dpkg's status, `Conffiles:`), or the package ucf manages a
restored file for (`/var/lib/ucf/registry`). A service whose `ExecStart*`,
`EnvironmentFiles`, `WorkingDirectory` or one of item 9's `*Directory`
settings names a restored path, and that neither rule reaches, is
restarted by the binary only; failed, `rollback.sh` names it as left.
After a reboot it skips restarts that only configuration in `/run`
caused. For a template's files it restarts the instances that were active at
the session's end, not one started later. A connection it leaves alone, as
the binary does, but does not name it.

Limits:

- Somebody else (a person, a D-Bus call) can start a unit in the
  milliseconds between its stop and its files. Item 4 stops it after them.
- A socket whose service runs without requiring it cannot be restarted
  (systemd refuses): exit 4, the socket is named (`docs/notes.md` -> Known
  gaps).
- An instance started during the session that the session did not name is
  reported, not stopped, also when its template's file goes back.
- In a chain (a rollback after an earlier one, `--to` then full) a unit
  that is now as at the earlier rollback's checkpoint counts as put back
  there, whoever did it.
- A reset failed state is not brought back by a rollback of the
  rollback: the unit stays not failed.
- A service that failed because another service did (it connects to one the
  session broke), and that the session neither named nor affects by a
  file, is named and left: nothing in the record ties it to the session.
- What went down with a unit (question 5): a job of another type than
  `oneshot` that ran before the session and ended by itself is started again
  with the unit it needs. A unit that the session stopped and started again,
  with no file of it changed, counts for nothing: what went down with it stays
  down and is named. "Somebody stopped it" is judged by the last snapshot and
  the start of this run: a B that went down with A in between, while A came back
  alone, or that an interrupted run of the rollback took down, stays down
  (`docs/notes.md` -> Known gaps).
- Units named only through `Also=` of an enabled unit, or started as a
  dependency of a named unit, count as not named.
- A drop-in for a prefix or a type (`x-.service.d/`, `service.d/`) that the
  session made restarts nothing when it goes: no unit is named by it.
- A `systemctl daemon-reexec`, `isolate` or a change of the default
  target is not rolled back. User units (`systemctl --user`,
  `--global`, `/etc/systemd/user`) are not covered.
- `systemctl edit` writes its drop-in itself: captured and restored like
  any file (in `/run` as `run-config`), with a restart of the unit.

## Sysctl

Kernel parameters go back with the files (phase 2, step 12). A session
that opens a file under `/proc/sys` for writing (`sysctl -w`, `sysctl
-p`, `echo > /proc/sys/...`) records op `sysctl` with the key and its
value before, synced before the write continues, like a saved original
(`docs/events.md` -> Ops); `final` records each key's value at the end.
A parameter set outside the session's tree (systemd-sysctl, a daemon)
is in no event, so a session also takes snapshots of `/proc/sys`:
`sysctl-before.txt`, `sysctl-after.txt`, `sysctl-cp-N.txt` (7-15 ms
each for about 1000 keys, `docs/notes.md` -> Sysctl). A crashed session
has no `sysctl-after.txt` unless a `try`'s watcher took it.

**What goes back.**

- A key the session wrote: its value in the snapshot of the range's start (the
  session's, or the checkpoint's for `--to`); the `value_before` of its first event only
  where that snapshot lacks the key: an earlier write of the session to another key may
  have changed it by then (`ip_forward` sets every interface's `forwarding`). When the live value is the one the session
  left (its `final`, or the next event's `value_before` for `--to`).
  Already at the value before: done. Any other live value is a conflict,
  as for a file: the rollback stops before changing anything (exit 3),
  `--skip-conflicts` leaves the key (exit 4), `--force` writes it. A
  crashed session left no `final`: the value it left is unknown, a
  conflict that `--force` overrides.
- A key that changed between the start and end snapshots without an
  event (D6, as for units): written back when a step of the range
  started or reloaded a service (`systemctl start`, `restart`, `reload`
  and the like, `enable --now`; `service`, `invoke-rc.d`,
  `deb-systemd-invoke` with such an action; not `systemctl status`,
  `show` or `is-active`), e.g. `systemctl restart systemd-sysctl` after
  a new `/etc/sysctl.d` file; if it changed again after the session, it
  is left and reported. Otherwise it is reported, not touched: "changed
  during the session, not by the session (no step started or reloaded a
  service), left as it is", and only if it is still changed at the end
  of the rollback (a side effect of a key put back, such as
  `net.ipv4.ip_forward` setting `conf.*.forwarding`, is back too). Keys
  that appeared or disappeared (a module loaded, an interface added) are
  ignored.
- Not covered (reported): write-only keys (actions such as
  `vm.drop_caches`, `vm.compact_memory`: nothing to put back), values
  over 4 KiB, and writes of a per-namespace key from another namespace
  than the supervisor's (`unshare -n sysctl -w net.ipv4.ip_forward=1`:
  the value is that namespace's, not the host's; net keys, uts
  `kernel.hostname`/`domainname`, ipc `kernel.shm*`/`msg*`/`sem*` and
  `fs.mqueue.*`, user `user.*`). A host-wide key (`vm.*`) written from
  another namespace is the host's and goes back.

**Order.** Last, after the files, packages and units: a unit started or
restarted may set parameters itself (systemd-sysctl applies every
file). Except `net.*` keys: they go back with the network (Network),
after the unit stops and before the files, because they can cut access
as a firewall rule can (`ip_forward`, `disable_ipv6`, `rp_filter`); at
the end of the rollback they are read again, and one a unit started or
restarted later changed is reported (exit 4). Each write is logged first (op `sysctl` in the rollback's log:
`value_before` the live value, `value` the one written; synced, D3),
then read back: a value the kernel changes or refuses is "setting it
back failed" (exit 4). General keys go first (`ip_forward`, `conf.all`,
`conf.default`, then the interfaces), since writing one sets the others
(`rb-sysctl-general`; what that does not repair: `docs/notes.md` -> Known gaps). Values compare with whitespace collapsed
(`kernel.printk` reads `4\t4\t1\t7`). Keys are written by path, never
through the dotted name (a key with a `.` in a component, such as an
interface name `eth0.100`, is a path).

**After a reboot** (`boot_id` differs from the session's; the rule for
all runtime state: Units, After a reboot) nothing is
written: the reboot reset the runtime values, and the files the rollback
restores apply at boot. At boot (the boot unit, ordered before
systemd-sysctl, Recovery at boot) that is all there is to it. A rollback
run by hand after a reboot says that the restored files apply at the
next boot (or now with `sysctl --system`) and lists each key the session
wrote whose live value is not the one before it ("now X, Y before the
session (not written back)"): typically a value the session's own
`/etc/sysctl.d` file set again at boot. `sysctl --system` does not reset
a key whose file the rollback removed. The exit code stays 0.

`rollback.sh` does the same: its data is the plan as the binary
computes it when the script is written (keys, values, the end values,
whether a change was outside the tree), checked against the live value
before each write; conflicts count in its first pass, the writes come in
the same order. It does not read the `net.*` keys again at its end. A `--to` run of `rollback.sh` leaves no record (Chains):
after it, a full `rollback.sh` sees its values as conflicts.

## The reserve

A full disk is a reason to roll back, and must not be what stops it. Room goes
first to Hostgraph's records, then to a session's small originals, then to what a
rollback puts back, and last to a rollback's own copies.

`<state dir>/reserve` (64 MiB, mode 0600) is room for Hostgraph's own records:
when a write of theirs gets ENOSPC or EDQUOT, 4 MiB are cut off the file's end
and the write is tried again, until the file is empty (`room` in
`src/linux/sys.zig`, the one place, below every write, open, `mkdir` and rename
of ours). For the event log the slice is taken at once (`fallocate`), before
whoever fills the disk takes it.

- **What uses it**: every record of a session, a rollback, the watcher,
  `confirm` and `recover`: the event log (also during the session, or every
  later change would fail, the `rm` that frees the disk included), `end_state`,
  `meta.json`, snapshots, the generated scripts, markers, the decision,
  `needs_person`.
- **A session's small originals**: one of up to 1 MiB may use it too, down to
  half of it (32 MiB); the other half is for records alone (`sys.keep`: what the
  writer must leave).
- **What does not use it**, because it has no fixed size: larger originals
  (`uncaptured`, and named), copies a rollback makes, the files a rollback puts
  back (that step fails and is tried again: Batches), kept `.debs` and their members, the
  risk zone's pre-copy, the boot units' copy of the binary.
- **A rollback's copies** get what is left: before one is written, the free space
  (as `df` counts it, or on ext4 all free blocks but 4096, if that is more: root may
  use its reserved blocks, and ext4 keeps at most 4096 from everybody) must hold it and everything the plan has yet to put back on
  the state directory's filesystem (`Run.to_put`: the originals of `restore`,
  `recreate` and `replace` steps whose content differs from what the session
  left, summed once when the run starts; a step done or skipped leaves the sum,
  a failed one stays in it). Else there is no copy, and the file is named.
- **Made when a session starts**, if the file has less than 64 MiB allocated;
  never after a rollback. No room for it: `try` refuses (exit 2, nothing run)
  and names the space it needs; `trace` and `begin` say so and go on.
- **`rollback.sh`** has no retry: it empties the reserve once it has the state
  dir's lock, not with `--dry-run`; before that only when the lock's file cannot
  be made (a full xfs), so nobody holds it. It writes little of its own, but its
  temp files need room.
- With another `--state-dir`, a record on another filesystem (a marker in
  `/var/lib/hostgraph`, a unit in `/etc`) uses slices that do not help it.
- btrfs gives freed space back only with its next commit: with a program that
  keeps filling the disk, a part of the reserve is lost to it.

Scenarios: `rb-full-disk`, `rb-no-room`.

## Network

The firewall and routing state a session changed goes back (phase 2,
step 13): nf_tables (native nft, iptables-nft, ufw), legacy iptables,
ipset, links, addresses, routes and rules of the namespace the rollback
runs in. What the session changed comes from its snapshots (`net/`,
`docs/events.md` -> Network state): S (the start, or checkpoint N for
`--to`), E (the end, or the checkpoint an earlier rollback went back to),
and L, taken live when the rollback starts. Only objects the session
changed and that are attributed to it (`by` not `external`) are acted
on. A part missing from S or E (a tool not installed, a snapshot that
failed) is not compared, and the plan says so: a note, no exception. A part
missing from L alone (nft fails, hangs or was removed since) is one that could
not be looked at: each object of the session in it is named, "cannot be put
back: its live state cannot be read", exit 4, and the rest goes back. The check
after the run follows the same rule: what cannot be read then is not verified.
In the code the comparison starts as not done (`Prep.compared`) and only its end
says otherwise, so no early return is taken for "nothing to do"; the same in
`src/units/rb.zig` and `src/sysctl/rb.zig`.

**Per object**: L equal to S is done; L equal to E is to do; anything
else is a conflict (another process changed it after the session): the
rollback stops before changing anything (exit 3), `--skip-conflicts`
leaves it, `--force` puts it back. A table the session created goes as a
whole, so it is a conflict if anything in it is not as the session left
it. An interrupted rollback's own half-done work is not a conflict: a
resumed run takes the objects its earlier run logged as to do.

**Somebody else's rule in a chain the session changed too**, made while the
session ran, goes with the rollback: the chain goes back to S. That is no
conflict and does not change the exit code; the dry run and the report say it:
"network: chain INPUT of ip filter: also changed outside the session, by
iptables (docker.service): their rules there go too". The name is the
committing program and, if it could still be asked when its commit arrived,
the service it ran in. Known for nf_tables (nft and iptables-nft); a legacy
table's replaces outside the session are not seen. `rb-net-foreign`.

**Actions**, in this order, each logged first (an `exec` event with the
tool, its arguments and the keys of the objects it puts back in
`objects`; synced), its input kept in the rollback's `net/action-N.txt`:

1. ipset: sets the session destroyed come back with their entries
   (`ipset -exist restore`), so the firewall can refer to them.
2. nf_tables native tables: one `nft -f` per table (one kernel
   transaction): `flush chain` and the chain's rules from S for a
   changed chain, `delete`/`add chain` for chains the session created or
   removed, the base chain's type, hook, priority and policy, `delete`/
   `add element` per set element; a table the session created is
   deleted, one it deleted comes back whole from S.
3. iptables-nft (`ip`, `ip6`): one `iptables-nft-restore --noflush` per
   table (atomic per table), flushing and refilling only the changed
   chains; user chains the session created are flushed and deleted.
4. A table iptables-nft created in the session (and a built-in chain it
   added to an existing table) is deleted over netlink by the binary
   (`src/net/nfdel.zig`): iptables cannot delete tables, and `nft` may
   not be installed (Debian 13's default). The kernel refuses a chain
   that is still in use.
5. Legacy iptables: `ip[6]tables-legacy-restore --noflush` per table.
   A legacy table cannot be removed once used: an empty table whose
   built-in chains accept is treated as absent, so a table the session
   created ends empty and that counts as done.
6. ipset: entries and sets the session added are removed, element by
   element; entries others added stay.
7. Routing, one `ip` command per object, in dependency order: rules,
   routes, addresses and links the session added are deleted (in that
   order), then links, addresses, routes and rules come back (in that
   order). Not atomic: rtnetlink has no transactions. A link the session
   removed comes back only when it is virtual and of a kind created from
   the snapshot (dummy, bridge, vlan, macvlan, ipvlan, ifb, nlmon); a
   physical link that disappeared or appeared (renamed, plugged in) is
   reported, and the addresses and routes on it are left as they are:
   deleting them but not the link could cut access. Multipath,
   encapsulated and nexthop-object routes are reported, not put back.
8. The `net.*` kernel parameters (Sysctl).

**`--skip-conflicts`**: a firewall table is one transaction, so a table
with a conflict is left whole ("inet c has a conflict (chain inet c b)"),
as is an ipset set; the rest goes back.

**Order**: after the units the session started are stopped, before the
file steps and before any unit is started or restarted (Units).

**The rollback's own snapshots**: `net/before.txt` (fsynced before its
first network action; a resumed run keeps the first one) and
`net/after.txt`. After the actions the live state is read again: every
object acted on must equal S, else "not as before the session after the
rollback" (exit 4). `meta.json` and `--json` carry `network`: per object
its outcome (`done`, `already`, `todo`, `conflict`, `left`, `cannot`,
`failed`) and per action its backend and outcome. A rollback of a
rollback does not put network changes back (reported).

**After a reboot** (`boot_id` differs from the session's) nothing is
done: the boot set the network up again from the files it found
(`/etc/nftables.conf`, `/etc/iptables/rules.v*`, `/etc/ufw`, netplan).
The plan lists the objects and says why; the exit code stays 0 (After a
reboot).

**In another network namespace** than the session's nothing is compared or
put back, `net.*` kernel parameters neither; it is said, exit 4. The
namespace is known by its cookie (`meta.json` `net.netns_cookie`), which is
never used again, unlike its inode number. A record without it
(v0.1.0-alpha.1): a finished session is rolled back in the namespace the
rollback runs in, a crashed one's network is not put back (exit 4).

### Who made an nf_tables change: the generation

nf_tables counts its commits per network namespace: the generation goes up
by one with every commit, whoever makes it, and with nothing else (not a
read, `nft -c`, a commit that fails; `docs/notes.md` -> The nf_tables
generation). Every snapshot has it, read before its tools run, and the log
has it for the session's commits and for foreign ones. **No commit made
before the session opened its first netfilter socket is the session's**: the
supervisor is asked before that `socket()` continues, and its event has the
generation of that moment (`gen`). So **the log is complete** when every
generation after the later of the two, the start snapshot's and that one's,
up to the end's is in it. (nf_tables not loaded at the start: nobody listens
until that socket, and by this rule nobody has to.)

- Complete: an object is the session's when a commit of its processes
  touched it, else `external`.
- Not complete (the supervisor died before it logged a commit, or its
  listener failed or lost messages): **an incomplete log proves nothing
  about who changed the firewall**. The last change of any object may be the
  session's. So every object that differs from the start and that no commit
  of the session explains is `unexplained`, also when foreign commits touched
  it, if one of the session's processes opened a netfilter socket. By hand it
  is a conflict and is named; unattended it goes back to the start, the state
  in which the person had access. The report says how many commits are missing
  and per such object "no commit in the log explains it", or "NAME changed it
  too; the last change may be the session's".
- The price: in this rare case an unattended rollback also takes back a table
  that docker or fail2ban made during the session. It is named, and it is in
  the rollback's `net/before.txt`.
- With an end snapshot (an overflow of the listener's buffer, a `try` whose
  watcher took it) what the session left is known, not whose it is: by hand an
  object that a foreign commit touched is a conflict, never put back without
  `--force`; one that no commit in the log explains is put back. `rollback.sh`
  does the same ("what the session left is not known").
- A finished session's record without generations (v0.1.0-alpha.1): what no
  commit explains is external, as that version had it.

"Not loaded (no rules)" is said only of a module that can be loaded and is
not: `/sys/module/nf_tables` (`ip_set`) is missing and the running kernel's
`modules.builtin` does not name it. A kernel without that file: the part is
taken. `rollback.sh` asks the same.

A command that only reads (`ip ... show`, `list`, `get`; `nft list`,
`nft -c`; `iptables -L`, `-S`, `iptables-save`; `ipset list`, `save`,
`test`: the forms named in `src/net/attr.zig` `reading`) is no cause of a
change. Any other form counts as one.

### No end snapshot

`net/after.txt` is written at the session's end only (a `try`'s watcher
writes it when the supervisor died, `docs/try.md` -> The supervisor
killed). For a session that has none, the live state stands for it, in the
session's boot and network namespace:

| Object | Its state now |
|---|---|
| nf_tables, the log complete up to now | as the session left it: put back |
| nf_tables, commits missing | what the session left is not known: a conflict |
| legacy iptables, ipset, links, addresses, routes, rules (they have no clock) | the same: a conflict |
| any, as in the snapshot at L, or as a rollback to a checkpoint put it back | known: put back |
| any, after the rollback stopped what the session left running | it takes the end snapshot itself: put back |

As everywhere: by hand a conflict stops the run (exit 3), `--skip-conflicts`
leaves it, `--force` puts it back, and an unattended rollback forces it. A
table goes or comes back whole only if the session created or deleted it.
Scenario `rb-net-crashed`.

`rollback.sh` does not do this: it says that the network was not put back
and ends with 4.

A session that touched no path has no `final` events but ended cleanly
(`meta.json` `end`).

**`rollback.sh`** runs the same actions; their inputs are files next to
it (`net/rollback.sh-N.txt`). It judges each object it can read back
with the same tools, normalized as the snapshots are:

| Object | Read back as |
|---|---|
| nft chain, set (or map), other block | its block in `nft -s list table F T` |
| iptables chain (nft or legacy backend) | its `:C` and `-A C` lines in `*tables-save`, counters dropped (the whole output cut to the table: `iptables-nft-save -t` prints tables that do not exist) |
| a table or ipset set the session created or removed | the whole table or set |
| ipset element | its `add` line in `ipset save S` (no timeout, counters) |
| link | MTU, up or down, master |
| address, route, rule | present or not |

Equal to the end: to do; equal to the start: done; else a conflict. What cannot be
listed (the tool fails or is gone, while the kernel has such state) is a conflict that
`--force` does not run: exit 3, with `--skip-conflicts` or `--force` the rest goes
back, exit 4 (the binary has no such stop: exit 4 at once).
An action runs when every object it puts back is to do or done: a table
or set with a conflict is left whole, as the binary leaves it. Rules
other processes add to other chains, during or after the session, do
not matter (`rb-net-concurrent`). An address or route whose attributes
the session changed (present at both ends) is put back again on every
run while it is there and reported as not compared. Without `nft`, an
iptables-nft table the session created cannot be deleted: the script
empties its chains and reports the table left (exit 4); the binary
deletes it over netlink. A crashed session (no `net/after.txt`) whose
log shows network activity: the script puts nothing back and says why (the
binary does, No end snapshot). It keeps no log: a rerun finds what is done.

**Limits.** ipset sends no change notifications: an entry another
process adds while the session runs is attributed by step to the
session's ipset steps and removed with them (one added after the session
stays). After an overflow of the nf_tables listener's buffer the log lacks
commits: a rollback of a finished session, by hand too, then also takes what
others changed in nf_tables during it if none of their commits to that object
was logged (one among the missing, or one made before the session's first
netfilter socket with nf_tables not loaded at the start). ARP entries, ebtables and arptables are not snapshotted (their
changes are `uncaptured` events). Only the rollback's network namespace
is restored.

## Changes outside the session

What a daemon writes for the session in the risk zone (`/etc` by
default), and what it makes in a directory the session created
(anywhere), is recorded as `external` events (`docs/events.md` -> Risk
zone, Directories the session created). Rollback treats one as the op it
stands for (`for`) when it is attributed to the session (a daemon client
ran when it was made, or a unit the session started made it in its
package's directory): a `systemctl
set-property` drop-in in `/etc/systemd/system.control` goes (or its
earlier content comes back), and like any unit file or drop-in it is
followed by `daemon-reload` and a restart of the active service it
belongs to (Units). A replace (temp file and
rename by the daemon) is a removal and a creation attributed together:
both go back, or neither. A new entry in a directory the session
created (nginx's `/var/lib/nginx/body`) is removed before the
directory, with the usual identity and `final` checks: changed after
the session, it is a forceable conflict.

Everything else is reported and left: the report's "changed outside the
session, left as it is" lists each path with why (no daemon client of
the session ran then and no unit it started explains it; a removal; a
path another transaction logged meanwhile, which is that transaction's
to roll back; no copy of the original, over the pre-copy's caps; no
birth time, or born before the session: moved in; a new subtree over
the caps), and "in DIR, a directory the session made" when it lies
beneath one. Every change has one part of the report that says what becomes
of it. For a link that the unit snapshots see (`systemctl enable`, `disable`,
`mask`, by the session or by somebody else) that is the unit part, also with
`--no-units`, without snapshots and after a crash: it is not in this list, nor
in `show`'s. A regular unit file is. A directory the session created that holds such an entry
is kept (Conflicts). Transactions recorded before these walks existed
have no events for such entries: their directory conflicts. `show` lists the same under
"changed outside the session", `--json` as `outside`.
`--to N` keeps what was found at or before checkpoint N: the rescan at
the checkpoint saved the state then.

A session that did not end (no `final` events) had no rescan at its
end: rollback compares the zone with the pre-copy the session left
(`risk/n.tar` and the manifest stay) and lists what differs and the
session's events do not explain, restoring none of it. `external`
events already in its log (found at a first touch or a checkpoint
before the crash) are events like the others: an attributed one goes
back, judged as every change of a crashed session is (identity and
ctime).

## Limits

`rollback --dry-run` prints the general ones; the plan lists per path
what it leaves as it is and what it does not cover.

- **Somebody else's edit made while the command runs counts as the
  session's**, if it is to an object the session changed too: nothing in
  the kernel tells the two apart, and the state at the session's end holds
  both. This is so for every session, not only one a rollback stopped. The
  rollback overwrites such an edit. It is listed ("counted as the
  session's") only where the end was not recorded by the session and the
  edit is later than its last event. `hostgraph rollback` saves what it
  overwrites in its own `undo/`, with two exceptions: a file over
  `--max-copy-size` (an `uncaptured` event in the rollback's log, no copy),
  and whatever `rollback.sh` overwrites, by hand or `--pending`: it keeps
  no copies.
- **A replacement right after a create.** An object is the session's by
  proof (`docs/events.md` -> Object identity), but the proof is a window:
  a file that somebody else makes *and* puts over the session's new one
  between the reply to the create and the first look that finds an object
  there is taken for the session's, and removed. How long that is, on a
  real `apt full-upgrade`: hg-u24
  (117 packages, 48 791 objects) half within 0.11 ms, 99 % within 1.2 ms,
  the longest 16 ms; hg-sandbox (159 packages, 70 628 objects) 0.13 ms,
  1.5 ms, 22 ms; hg-deb13 (17 packages, 4 308 objects) 0.12 to
  0.17 ms, 1.7 ms, 16 ms; hg-u24 with 5.15 (117 packages, 48 779
  objects) 0.14 ms, 1.2 ms, 9 ms (`docs/notes.md` -> Identity by proof).
- **A created object without proof stays**: on filesystems without birth
  times (ext4 with 128-byte inodes) or with another machine's or a
  daemon's (NFS, CIFS, FUSE), and when the clock was set back during the
  create. The rollback names it ("created in the session, identity
  unknown: ...").
- What a step puts back is a new inode: inode numbers and ctime change.
  ctime cannot be restored at all.
- Hard links: a file that still has a name which the log never mentions is reached by
  its handle and is one file again (The plan, the unknown name). Not by `rollback.sh`
  (it finds such a name only next to one the plan knows, and only if the file was not
  changed), not on a filesystem without handles (overlayfs, some network filesystems)
  or where the handle does not reach the file (FUSE, when the kernel has forgotten it), not for a session recorded before `before.handle` was: there that name keeps the
  session's file, the names the plan puts back are one file, and the report lists it
  apart ("names the log never mentions: not linked, not proven"), exit 0; if the session
  changed the file in place, exit 4. The same when somebody changed the file after the
  session: the edit stays. Also exit 4 when somebody removed the unknown name after the
  session: the rollback cannot know that.
- Whether somebody changed such a file is told by its ctime, which has the grain of the
  clock's tick (1 to 10 ms) and follows the clock: a write within one tick of the first
  `final` event, or after the clock was set back, counts as the session's.
- A link that
  cannot be made leaves a separate copy with the right content, listed
  the same way.
- Directory times are put back only for directories unchanged since the
  session ended; directories created before a checkpoint keep the
  rollback's times after `--to`.
- Running processes keep the old files open and mapped; a package
  rollback names them (Packages). Services are restarted only when they
  are tied to a restored file (Units).
- Writes through fds opened before the session (inherited) and through
  `mmap` after the fd is closed are not seen; files restored from a
  `held` copy can contain part of a write.
- An object the session only moved goes back by identity: changes made
  to it after the session go back with it (not a conflict, nothing is
  overwritten); the rollback and `--dry-run` say so on its move ("moved
  back with changes made after the session: content, ctime ..."), and so
  does `rollback.sh`. Only objects with a `final` are judged: a file that
  the log does not name, moved only as part of its directory, has none.
- Record-only ioctls (btrfs subvolumes and snapshots, labels, fs-verity,
  encryption policy, ...), kernel modules, mounts and traffic control are
  recorded, not rolled back. Kernel parameters set through a netlink or
  ioctl interface rather than `/proc/sys` (e.g. `ip link set mtu`) are
  network state (step 13).
- A crashed session whose log lacks an nf_tables commit: a forced or an
  unattended rollback also takes back what others changed in nf_tables
  from the session's start to the end snapshot (or, without one, the
  rollback): in an object the session changed, and in one that no commit of
  the session explains, a table docker or fail2ban made included. What was
  overwritten is in the rollback's `net/before.txt`.
- **A crashed session's directory that holds a daemon's files stays.** The
  session makes a directory, a daemon outside the session puts files into it
  (`/var/lib/nginx` after `apt-get install nginx`), and the machine or the
  supervisor dies before the session's end, whose walk would have named them:
  no event says who made them, so the directory is not removed. By hand exit
  3, "cannot be forced"; with `--skip-conflicts`, `--force` or unattended exit
  4: everything else is back, the directory stays with the daemon's files,
  possibly under its first name (`/var/lib/nginx.dpkg-new`). `rollback.sh` does
  the same, with the same exit codes.
- **The state of a program that is not in the `app-data` list is treated as
  ordinary files** (`docs/path-classes.md`), also when others have written to
  it since. fail2ban is such a case: its sqlite file changes while the
  rollback stops the service, so the file and its directory stay, everything
  else is back, exit 4.
- **A dump or an archive the session made is a file like any other** and is
  removed: `pg_dumpall > /root/all.sql`, `tar cf /root/db.tar
  /var/lib/postgresql`, also when the session then deleted the database.
  Only a copy under the original file names is recognized as one
  (Conflicts, the last copy).
- **An unrelated new empty directory can stay beside such a copy**: one with
  the name of a deleted application data directory that shares a directory
  above it with the copy (`/srv/app/data` beside `/srv/pg/data`). It is a
  conflict like the copy; `--force` removes both.
- **Application data stays without its package and its user**: after the
  rollback of a session that installed a database, its files belong to
  numeric owners.
- A `rollback.sh` written by v0.1.0-alpha.1 deletes a database the session
  installed; `hostgraph rollback TX --script` writes it again.
- What is attributed by step (links, addresses, routes, rules, ipset) has
  no process: a change by somebody else in the session's time counts as the
  session's when a command of the session changed objects of that kind.
- `syncfs` barriers make a rollback slow on a host with heavy unrelated
  writes (Batches).
- A rollback begun by a binary before the directory rule above (one that
  moved a session-created directory back to its create-time name) and
  resumed by a later binary: the later plan removes the directory at its
  final name, finds it absent there and counts the step as done; the
  directory stays at its create-time name (e.g. `x.dpkg-new`).
- At boot, a directory of unit links that `systemctl enable` made in the
  session (`default.target.wants`) goes one boot later than the rest: the
  links go after the file steps there, so the directory's removal waits for
  the next boot's pass: two reboots instead of one.
- At boot (The boot split): prompts at boot that the rollback cannot
  see (ZFS native encryption, a firmware or bootloader password, an
  initramfs that holds its own copy of `crypttab`) are not detected by
  R5's check (`bootsplit.needsPassphrase`), which reads the restored
  `/etc/crypttab` and the kernel command line. When in doubt it says a
  passphrase is needed (no reboot): an entry without a key file (`-`,
  `none`), a key file on another device or missing, `keyscript=`, a
  token (`tpm2-device=`, `fido2-device=`, `pkcs11-uri=`: they can fall
  back to a prompt), a line it cannot parse, `luks.*` or `rd.luks.*` on
  the command line. Unattended only: `noauto`, or a key file that
  exists at an absolute path.
- At boot, the reboot needs systemd to take the request; a request that
  fails leaves a person needed (A pending run that stops), never a loop.
  At most two reboots: a writer that survives the restore ends the
  rollback with a person needed after them.
- What a boot read before the early part (generators, unit files and
  links, the kernel command line, the initramfs) is the session's in
  that boot: the reboot that follows is what makes the restored files
  apply. A path that the boot reads before sshd and that is not in
  D17's forced table is skipped on a conflict (`docs/path-classes.md`
  -> Access objects).
- Derived files: a file that a package's maintainer scripts or triggers
  compute from other files, such as `/etc/ld.so.cache` (libc-bin's
  ldconfig trigger) or `/usr/share/info/dir` (install-info's trigger),
  whose original the session could not save, is reported like any
  unsaved system file ("original not saved"). A package file put back
  from the package archive (Packages) runs no script and no trigger, so
  nothing rewrites such a file from the files the rollback put back.
- After a rollback `rollback.sh` finished, a later rollback treats paths
  the script changed in its last few milliseconds (the coarse-clock
  window before its end) as changed after it: conflicts there are
  possible, never an overwrite (Chains). A clock stepped backwards after
  the script ran defeats the ctime comparison.
