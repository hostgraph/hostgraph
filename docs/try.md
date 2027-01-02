# `hostgraph try`

`try` runs a shell or one command as `begin` and `trace` do, and rolls
everything back unless somebody confirms in time from a new SSH login. A
change that locks everybody out is undone without anybody. The design and
its history: `docs/phases/phase-3.md` (steps 4 to 8); the formats:
`docs/events.md` -> The record of a `try`.

## Commands

```
hostgraph try --confirm DUR [trace options] [--idle DUR] [--max-duration DUR]
              [--no-keepalive] [--check CMD]... [--checks ssh,units|none]
              [--check-failures N] [-- CMD...]
hostgraph confirm [TX] [--wait | --end] [--from-any] [--state-dir DIR]
```

Without CMD, `try` opens a supervised shell with the same prompt marker,
`checkpoint` and `end` as `begin`. The trace options are those of `trace`
(`--state-dir`, `--max-copy-size`, `--fsync`, `--fsync-interval`,
`--risk-zone`, `--landlock`). DUR is `90s`, `5m`, `1h`, `1h30m`.

| Option | Meaning | Default |
|---|---|---|
| `--confirm DUR` | how long the clock runs before the rollback; 30 s to 24 h | none: required |
| `--idle DUR` | a shell at its prompt this long counts as a lost connection; at least 1 m | 30 m for a shell |
| `--max-duration DUR` | the clock starts this long after the start, whatever runs; at least 1 m | 1 h with CMD; 4 h for a shell without the keepalive signal; else none |
| `--no-keepalive` | leave the login socket's keepalive settings alone | set (Loss signals) |
| `--check`, `--checks`, `--check-failures` | Health checks | `ssh` and `units` where they apply, 3 failures |

`try` refuses (exit 2, nothing was run):
- inside a session, and when PID 1 is not systemd (the watcher is a unit);
- while another `try` of the host waits for its confirmation: one at a time,
  so two deadlines never run into each other's changes;
- when a check fails before the session;
- a shell that is not bash, or has no terminal, without `--max-duration`:
  nothing would show that it was left alone;
- when its watcher does not answer within 10 s ("no watcher within 10 s
  (UNIT): nothing was run").

`confirm` without TX takes the only `try` that waits. It exits 0 when it
confirmed, 2 when it refused (nothing changed, the clock keeps running, or it
was too late), 1 on an error. `list` shows a `try` as `(waiting)` while it is
armed, then its decision, `(confirmed)`, `(expired)`, `(requested)` or
`(check_failed)`; `(aborted)` when its command never ran, `(not armed)` when
its marker was removed by hand. `show` has a line `try: ...`.

A confirmed `try` is a session like any other: `hostgraph rollback TX` undoes
it later. `hostgraph rollback TX` of one that still waits rolls it back now.

## The deadline

One deadline per `try`: the start of its clock plus `--confirm`. Nothing is
ended or rolled back before it, but by a health check (Health checks), a
person's `rollback`, or `confirm`, which ends an idle old shell.

| Clock | Starts when | Cancelled by |
|---|---|---|
| `exit` | the shell or CMD exits, a hangup included | nothing |
| `crash` | the supervisor died without ending the session | nothing |
| `loss` | a loss signal while the shell or CMD runs | life on the connection |
| `max` | the maximum duration is reached | nothing |

- The earliest start holds. A shell that exits while a `loss` clock runs
  keeps that deadline, and the clock becomes an `exit` clock.
- The clock starts at the exit of the shell or CMD, not when the session
  ends. What it left running goes on, supervised, until it ends or the
  rollback stops it; its changes are rolled back too.
- Before the clock starts there is nothing to confirm: "TX is still running;
  end it, then confirm".
- Times are CLOCK_BOOTTIME: setting the wall clock moves no deadline.
- 60 s before the deadline a line goes to the session's terminal and to every
  other one (`wall`): "TX is not confirmed: it rolls back in 59s (...)".
- The deadline does not outlive a reboot: a `try` that still waits is rolled
  back at boot (The decision, At boot).
- **An outage longer than `--confirm`** ends a running command, perhaps in
  the middle of dpkg, and rolls it back. Choose DUR with that in mind.

At the deadline the watcher runs `hostgraph rollback TX --unattended expired`
(`docs/rollback.md` -> Unattended rollback): no conflict stops it, what
decides about access (sshd, accounts, the firewall, the network; the table in
`docs/path-classes.md` -> Access objects) goes back even if somebody changed
it after the session. How late it can be: Limits.

## The watcher and the backstop

Three things see to it that the deadline is kept, each if the one before it
fails:

1. **The watcher**, `hostgraph-try-<short id>.service`, a transient systemd
   service outside the session and outside the login, started before the
   command. It keeps the clock, sees the loss signals, runs the checks and the
   rollback. It runs `/var/lib/hostgraph/bin/hostgraph`, the copy a session
   cannot change. If another version replaces that file meanwhile, the
   watcher's rollback still runs with the version that armed the `try`
   (`try-copy-replaced`); for the file the rule of every rollback holds
   (`docs/rollback.md` -> Recovery at boot: a newer one stays, an older one or
   a rebuild is replaced, and the journal says so). systemd restarts it 1 s after a failure, without a limit;
   the kernel's OOM killer takes it last (`OOMScoreAdjust=-900`). All it
   decided is in `try.jsonl`: a new one goes on with the same deadline. After
   the replay it draws the consequences in one place: the command has ended
   (`root_exit`, written by the supervisor; where that record is missing and
   `meta.json` has the session's end, the watcher writes it with the time of that end,
   `by_session_end`, `try-exit-unrecorded`) and no clock runs: the `exit` clock
   starts, at the recorded time; a `loss` clock runs: the signal that started
   it counts as seen, so life cancels it. `confirm` and the backstop read the
   records the same way (`try-watcher-restart`).
2. **The backstop**, `hostgraph-try.timer`, every 30 s while a `try` is armed
   (`hostgraph recover --armed`): starts a watcher that is gone, and rolls an
   expired `try` back itself when that fails (The backstop units).
3. **The boot units** (`docs/rollback.md` -> Recovery at boot): a `try` still
   armed at a boot is rolled back there, before sshd starts.

What says that a `try` waits is its marker, `/var/lib/hostgraph/armed/<txid>`,
durable before the command starts and removed when it is confirmed or rolled
back.

## Loss signals

A lost SSH connection often ends nothing: sshd noticed a silent peer after
2 h at an idle prompt on Ubuntu, after 8 min on Debian 13's image, and after
16 min with output pending on both (`docs/phases/phase-3.md` -> D13: sshd and a
silent peer). So the watcher looks itself, every 5 s, at the login's TCP
socket, that of the per-connection sshd above the `try`. A signal starts a
`loss` clock and ends nothing; life cancels it (`clock_cancelled`).

| Signal | Loss | Life |
|---|---|---|
| `keepalive`: probes on the login socket | 3 unanswered probes, about 40 s after a cut | the count is 0 again |
| `unacked`: output sent and not acknowledged | no ACK for 90 s | an ACK |
| `idle`: a shell at its prompt (bash only) | no line typed for `--idle` | a typed line |

For `keepalive` the watcher takes a copy of the socket (`pidfd_getfd`) and
sets `SO_KEEPALIVE` with 30 s, 10 s and 127 probes. The old values are in
the record and go back when the shell exits, at `confirm`, or at the end of
the rollback. Refused (Yama's `ptrace_scope` 3), it says so, and so it does
without an SSH login above it (tmux, screen, a console).

From the cut to the start of the rollback, at the latest, when nothing comes
back before (60 s more: Limits, How late):

| Situation | Seen by | Time |
|---|---|---|
| the connection is closed (a reset, sshd gives up) | the exit of the shell or CMD: the hangup ends it, also through `sudo` | DUR |
| shell at its prompt, cut silently | `keepalive` | about 45 s + DUR |
| a command that writes | `unacked` | until its next output + about 95 s + DUR |
| a command that writes nothing (`vim`, a hanging `systemctl`) | `keepalive` | about 45 s + DUR (where sshd sends its own `ClientAlive` messages, as on Debian 13's image, one of them may be pending: then `unacked`, about 95 s + DUR; the same at the prompt) |
| `try -- CMD`, CMD exits | the exit | DUR |
| a shell in tmux or screen, on a console | `idle` at the prompt; the maximum duration while a command runs | 30 m + DUR; 4 h after the start + DUR |
| behind a proxy or bastion that ends the TCP connection itself | `idle`; with CMD the maximum duration | 30 m + DUR; 1 h after the start + DUR |

In the last row a shell's running command has no signal and no maximum
duration unless `--max-duration` is given: the proxy answers the probes.

Measured with a real SSH connection cut by the firewall on all four targets:
`unacked` fired 93.3 to 93.5 s after the last ACK (`docs/notes.md` ->
Step 8).

## Confirmation

`hostgraph confirm TX` (`last`: the newest session) is accepted from **a new SSH login that came from
outside, made after the last change**. That login is the proof that the host
can still be reached. The host cannot test that itself: a connection to its
own address goes over the loopback and never meets the firewall, and a
connection that was open before a deny rule stays open under it.

- **New**: the sshd process of the connection started after the session's
  last change, and is not the one that ran the `try`. A channel multiplexed
  over an older connection (`ControlMaster`) is refused.
- **From outside**: the client's address, read from the socket, is not the
  host's own: `ssh localhost` is refused.
- **An SSH login at all**: a console is refused; in a tmux or screen pane,
  "run `ssh HOST hostgraph confirm TX` from your machine".

It need not be made after the exit: log in from a second terminal once the
change is made, leave the first shell, confirm from the second. What the
shell writes to its history at its exit does not count (Limits, What a shell
writes at its exit).

`--from-any` accepts any of these all the same, says so, and records which
(`old`, `close`, `local`, `console`, `none`). It gives up the proof.

With the old shell still open (a `loss` or `max` clock), `confirm` ends it if
it is idle and refuses if a command runs there: `--wait` waits for the
command, `--end` ends it now. Then the checks run, and the login is judged
again, last. The rules in full: The decision, below.

What a new login does not prove: a change that takes effect later without an
event of the session (a timer or `at` job, a service that reads its
configuration at its next start, the next boot).

## Disarming by hand

`confirm --from-any` is the way to keep a change without a new login. Only if
that does not work: stop what would roll it back, then remove the marker, in
this order (the backstop starts a stopped watcher again while the marker is
there):

    systemctl stop hostgraph-try.timer
    systemctl stop hostgraph-try-SHORTID.service
    rm /var/lib/hostgraph/armed/TXID
    sync

Nothing rolls it back then, now or at a boot. It stays a recorded session
(`list` says `(not armed)`) and `hostgraph rollback TX` undoes it. The login
socket keeps the watcher's keepalive values until it closes.

## Arming

A `try`'s transaction appears with its meta.json, status `arming`
(the directory is renamed into `tx/` once that is durable;
`docs/events.md` -> meta.json). Then come try.jsonl's `armed` record
and the armed marker, the backstop's timer, the watcher and its record,
and the snapshots; meta.json says `running` before the command starts.
So `list`, `show`, `confirm`, `rollback` and the boot never meet a `try`
without its meta.json. While its supervisor runs, `list` says `arming`,
and `confirm` and a person's `rollback` refuse ("still arming": nothing
has run, nothing is decided). With its supervisor gone it is `crashed`:
the boot rolls it back as any armed `try` (an empty session).
`try-no-watcher` leg 2.

**Room for the records.** Before anything runs, `try` makes
`<state dir>/reserve` (64 MiB, kept from then on; `docs/rollback.md` -> The
reserve), so that its rollback also works on a full disk. Without room for it:
exit 2, nothing was run, the message names the file and its size.

## The decision: confirmed, expired, requested or check_failed

Exactly one of `confirm`, the deadline, a person's rollback and the
health checks wins, and
the record says which: `<txdir>/decision`, one per `try`, made by one exclusive
operation (`src/try/decision.zig`):

1. a temp file `.decision.<pid>.tmp` (created `O_EXCL`, a stale one
   removed first) with the whole content, fsynced;
2. `link(2)` to `decision`: `EEXIST` means someone decided first;
3. the directory fsynced.

Content: `kind=confirmed|expired|requested|check_failed`, `ts` (UTC), `by`
(`confirm`, `watcher`, `backstop`, `rollback --unattended REASON`,
`recover (boot)`, `hostgraph rollback (NAME, uid N)`), `pid`,
`start_ticks` (the decider's start, `/proc/PID/stat` field 22), `boot`
(the decider's boot id: a decider of another boot is gone, whatever runs
under its pid now).

**Nothing acts before the decision is durable**: no rollback step, no
removal of the armed marker, the watcher or the timer, no `confirmed` or
`expired` record in try.jsonl (those describe; they do not decide). A
side that finds a decision it did not make syncs the directory before
it acts on it (`decision.follow`), so nobody acts on a decision a power
loss could take back.

Who takes it:
- `confirm`, as `confirmed`, after its checks (the login, the last
  change, the root at its prompt ended). If the deadline won it prints
  "too late: rolled back at TS, rollback X (the deadline passed at TS)"
  (or "too late: rolling back since TS" while the rollback runs) and
  exits 2. `confirm TX --state-dir DIR` of a `try` that is no longer
  armed says the same from the decision.
- the watcher at the deadline, as `expired`, before it runs the
  rollback. If `confirm` won it logs "was confirmed at TS (confirm);
  nothing to roll back" and stops.
- the watcher, as `check_failed`, when a health check failed
  `--check-failures` times in a row (see Health checks), before the
  deadline; the backstop and `rollback --unattended` that find it roll
  back as `check-failed`.
- the backstop, as `expired`, when it rolls back a `try` whose watcher
  does not start; `rollback --unattended` itself (the boot, the
  backstop), as `expired`, before anything else. A dry run only reads it.
- a person's `hostgraph rollback TX` of an armed, undecided `try`, as
  `requested` (the login account, `NAME, uid N`): the deadline's
  rollback started early. It writes a `requested` record (`by`, `pid`),
  says "TX is a try waiting for confirmation: rolled back now, as at its
  deadline", and runs as `rollback --unattended requested` would, on the
  person's terminal: the same code path and policy (D17: access objects
  forced, the other conflicts skipped; meta.json `unattended.reason:
  requested`). At its end (exit 0, 3, 4) it writes `rolled_back` (`by:
  hostgraph rollback`, `rollback`), removes the marker and stops the
  timer with the last one. If `confirm` won it refuses: "TX was
  confirmed at TS (confirm) first: it is kept; nothing was rolled back".
  `confirm` after it: "too late: rolled back by hostgraph rollback (NAME,
  uid N) at TS, rollback TX"
  ("rolling back since TS (requested by ...)" while it runs). The
  safety net stays: the watcher (and the backstop) find `requested`,
  wait while the decider runs and the marker is there, and if the
  decider is gone with the marker still there (killed, or its rollback
  did not finish: deferred, failed) finish it as `rollback --unattended
  requested`, which resumes the person's rollback. `list` shows
  `(requested)` after the status (`--json`: `"try": "requested"`), `show`
  a line `try: rollback requested before the deadline at TS by ...`.
  Tested by `try-request` (to its end; killed after its first file, the
  watcher finishes it) and `try-race` (100 rounds of a person's
  rollback against `confirm`).

A `confirm` killed after its decision leaves the rest to whoever comes
next: the watcher (at its next wake, at most 5 s), the backstop or the
boot's rollback finds `confirmed`, writes the `confirmed` record if
try.jsonl lacks it (`recovered`: who), removes the marker and stops the
timer with the last one; nothing is rolled back. A follower that finds
the decider still running (its pid and start time are in the decision)
leaves all of that to it: the watcher waits until the marker is gone
(the decider finished) or the decider is (then it follows). Without that,
the watcher and a slow `confirm` both wrote `confirmed` (`try-race`,
round 13 of the first run). A watcher killed after
its decision is restarted by systemd (1 s); the new one finds `expired`
and rolls back. Tested by `try-decision-kill`; `try-race` runs 200
rounds of `confirm` started at the deadline.

**At boot.** A `try` armed in an earlier boot (cut by a crash or a
reboot: its marker's `boot` is not this one) is the boot units'
(`hostgraph recover --boot`, `--late`; both start when
`/var/lib/hostgraph/armed` is not empty, as for `pending/`). Under the
state dir's rollback lock, recover takes the decision (`expired`, by
"recover (boot)") or follows the one it finds: `confirmed` is followed
as above (nothing rolled back); `expired` gets its record if try.jsonl
lacks it, then a rollback (`--unattended boot`) is created with its
pending marker, durable, and the armed marker removed; the pending
loop runs it like any interrupted rollback (the boot split, R2'). Its
end writes `rolled_back` (by recover). A decider of another boot is
never taken for alive (the decision names its boot). Limit: without
the binary (neither `/var/lib/hostgraph/bin/hostgraph` nor the
installed one runs) the late unit's fallback runs `rollback.sh
--pending` for `pending/` markers only: an armed `try` is then not
rolled back at boot; its marker stays for `hostgraph recover`. Tested by
`try-boot` (the marker's boot changed to stand for an earlier one);
at a real boot by `test/boot/split.sh arm try` (a `try` cut by sysrq b
after its last write: B1 decides `expired`, E is case 3, the file goes
back, a reboot, B2 clean); the crash test's `try` case is step 7's.

### Files of a `try` that cannot be read

Only `ENOENT` means that a file is not there (`src/own.zig`; the whole
table for Hostgraph's own files: `docs/notes.md`). An error or damaged
content is tried again for 30 s by whoever runs unattended (the watcher,
the backstop, the boot parts), then:

- **`decision`**: someone decided, what is not known. All the evidence is
  read again, in this order: a pending marker of its rollback (roll
  back); a record in try.jsonl (`confirmed`: keep; `requested`,
  `check_failed`, `expired`, `rolled_back`: roll back); the armed marker
  (roll back). None of them: nothing runs unattended, said on the
  terminals. By hand `confirm` and `rollback` refuse and name the file.
- **`try.jsonl`**: no clock can be seen or remembered. The deadline goes
  into the armed marker (`deadline_boot_ns`, CLOCK_BOOTTIME; written as
  the marker is: temp file, sync, rename, directory synced): that of a
  clock the running watcher already knows, else one full `--confirm`
  period from now. Once: the first one stands, over every restart, and
  nothing cancels it, also if the file can be read again. It is announced
  on the terminals. The watcher, the backstop and `confirm` read it
  there. Rolled back at once instead, when the marker cannot be written,
  or when the session's log cannot be read either: `confirm` could not
  judge a login, and a period nobody can use only prolongs the outage.
- `confirm` in that state takes the deadline from the marker, judges the
  login by the last change in events.jsonl, and the root's end by its
  process. A session whose supervisor died with an incomplete log needs
  `--from-any`: when it died is only in try.jsonl. No health check runs in
  the watcher (the root's end is not known), unless it knew the end already
  or the supervisor dies then; `confirm` runs them.
- **`checks`**: the clock and its deadline stand, the watcher runs no
  checks and says so once (a `notice` record, `checks_unreadable`);
  `confirm` refuses, names the file and says when it is rolled back, also
  with `--from-any`.
- **The armed marker**: its name is the txid, the `armed` record has the
  times, meta.json the boot and the supervisor (looked for in the default
  state dir, the marker alone names another one). Neither can be read:
  rolled back at once.

`confirm` says "it will not be rolled back" only when its `confirmed`
record or the removal of the marker is durable, so that the evidence
above says `confirmed` too. Neither: "the decision is written ... but
could not be secured ... may still be rolled back", exit 1.
Tested by `try-unread-decision`, `try-unread-records`,
`try-unread-marker`.

`confirm --end` (and a root at its prompt) ends the session's root
before the decision: if the deadline wins meanwhile, the rollback would
end it the same way (SIGHUP to the root first), so a lost `confirm` has
done nothing the winner does not do. Every refusal that does not depend
on the session having ended (the login rules, a wrong TX, a decided
`try`) comes first. The health checks run after the root ended, so a
check that fails then refuses with the session already ended; the
refusal says so and when it is rolled back: "a check fails (...):
nothing was confirmed. The session has ended (this confirm ended its
root, pid N); it is rolled back at HH:MM:SS UTC (in N s) unless
confirmed, or sooner if CHECK keeps failing (K of N in a row): confirm
again once the check passes". The deadline does not move: the root's
exit keeps the earliest start. "Or sooner": the watcher keeps running
the checks, and N failures in a row of its runs (`--check-failures`)
roll the `try` back before the deadline; K is its count so far, from
try.jsonl (`try-check-fail` leg 4: the refusal, then the watcher's
`check_failed` before the deadline).

**The login is judged last.** The judgment that counts is made after the
session has ended (its root by this `confirm`, or before) and after the
health checks, right before the decision is taken: whatever changed until
then counts, a shell's EXIT trap, what a command writes on SIGTERM, what
a daemon wrote while a check ran. The judgment at the start only refuses
sooner.

It judges by a complete log or not at all. What a process of the session
does is in the log before the call goes on; what the session's end adds
(changes by others in the risk zone) is there only once the end is
written. So with nothing of the session left running, `confirm` waits
for the end, up to 5 s. Not written by then:
- the supervisor lives: "nothing was confirmed: TX is ending and its log
  is not complete after 5 s, so its last change is not known",
  exit 2, no decision, the clock keeps running;
- the supervisor died, so the end never comes: the login must be newer
  than its death, as the watcher recorded it (`notice` with
  `supervisor_gone` in `try.jsonl`; no such record yet: refused). What
  the log lacks was there by then. Nobody records the root's exit then
  either: it has exited when no process of the session has its pid, asked
  once at the start of `confirm` and again after `--end`
  (`try-confirm-crashed`).

`--from-any` skips this too. Tested by `try-confirm-incomplete`. Limit:
while something of the session still runs there is no end yet, and what
others changed in the risk zone since the last checkpoint is not in the
log and not judged.

Refused by the last judgment:
"nothing was confirmed: the session has ended (this confirm ended its
root, pid N), and its last change (step N, OP PATH, HH:MM:SS UTC) is not
older than this SSH connection, which proves nothing about it. It is
rolled back at HH:MM:SS UTC (in N s) unless confirmed: confirm from a new
connection"; a process that made the change and still runs is named, as
below. No decision is written, the clock keeps running, and a new
connection confirms. `--from-any` skips both judgments' refusals and
records what the last one said. Tested by `try-confirm-late`.

The last-change rule of the login (D15) has three outcomes
(`src/try/login.zig` `order`). The connection's per-connection sshd
started in a 10 ms tick, so its real start lies in [start, start +
10 ms); the window is 20 ms.
- **Newer**: it started more than 20 ms after the last change. Accepted.
- **Older**: even its latest possible start lies more than 20 ms before
  the change. "this SSH connection is older than the last change (step
  N, OP PATH, HH:MM:SS UTC): confirm from a new one. A login made after
  the old shell or command has exited is accepted; a channel of an older
  connection (ControlMaster) is no new login".
- **Too close** (the rest): "this connection started within N ms of the
  last change (step N, OP PATH, HH:MM:SS UTC): too close to tell which
  came first; open a new connection and confirm again".

`--from-any` records `old` or `close`. Timing cannot force the middle
case in a scenario: the unit tests cover the three.

When the last change comes from a process of the session that still runs
(a daemon it left behind), "confirm from a new one" would be false advice: while
that process keeps changing files, a new connection is refused too. The
refusal (older and too close alike) then states facts, and gives no
advice about the process (it may be a daemon, or dpkg): "this SSH
connection is not newer than the last change (step N, OP PATH, HH:MM:SS
UTC), which comes from COMM, pid P, a process of the session that is
still running. A login made after its last write is accepted; while it
goes on writing, none is. --from-any accepts this login, and gives up the
proof that a login still works after the last change". The process is the one that made the change or,
when that one is gone (a shell loop's `date > FILE` writes through a
child), its nearest ancestor by the log that still runs in the session's
cgroup. The session's root is never named here: a shell at its prompt
changes nothing more. An `external` change names no process.

**When the old shell is idle.** `confirm` ends an idle shell, and only
an idle one. The kernel says which: a shell is idle only if no other
process in the session's cgroup has the shell's session id (field 6 of
`/proc/PID/stat`; zombies do not count). A foreground command, a
background job (`apt &`) and a stopped one have it, in any shell; a
daemon that called `setsid` has left, does not count, and goes on. What
is seen is looked at again 300 ms later, so a prompt's own helper does
not count. bash's step marker adds the typed line to the message, and a
line open with no other process (a loop of builtins) is running too. A
root that is no shell is CMD, running until it ends.

- **Not idle**: refused, naming the typed line or the processes: "sleep
  (pid N) is still running in the old shell, pid P: --wait waits for it,
  --end ends it now". If it also made the last change, the refusal says
  that this connection is not newer than it, to let it finish and confirm
  from a new connection, and what `--from-any` gives up; never to kill it
  (`try-confirm-running` leg 5).
- **Keeping a program started with `nohup` after a lost connection.**
  It has the old shell's session id, so the shell counts as busy, and
  `--end` would end the program too. End the shell alone: `kill -HUP P`,
  P the shell's pid that `confirm` names, then a plain `confirm`. The
  hangup goes to the shell and its jobs, which `nohup` ignores; without
  the shell nothing is asked about the program any more, and it goes on
  after the confirm (bash and sh: `try-confirm-idle`, legs h and i).
- **`--wait`** waits until the shell is idle, then judges the login
  again, before the root is ended (and once more before the decision, as
  always). If what ran changed something, the login is too old now:
  refused, the change named, nothing ended or confirmed; a new connection
  confirms. A login already too old before the wait is refused at once:
  it cannot become newer.
- **`--end`** ends the root, then every process that still has its
  session id (an sh may die and leave its command running): SIGTERM,
  SIGKILL after 10 s. What runs even then is named in the output.

Tested by `try-confirm-idle` (sh, bash; a silent command, a background
job, a setsid daemon, a write at the command's end).

The last change is the newest event that changes state on a path the
rollback would put back (phase 3, D15), or a command through which a daemon
changes it (`systemctl` with a verb that changes something, `hostnamectl
set-*`), a kernel parameter or a network change: one rule, no exception. A
record-only event never counts: logs, runtime state in `/run`, shell
history (the shell's history write at its exit), caches, application
data. A daemon the session started keeps writing under `/run` and into
its logs while the clock runs; if those writes counted, no login could
ever be newer than the last change (scenario `try-confirm-daemon`).
What a login reads in `/run` is not runtime: `/run/nologin` (pam_nologin)
and `/run/sshd` (sshd's privilege separation directory) are `run-config`
and access objects (`docs/path-classes.md`), restored within the
session's boot, forced by an unattended rollback, and they count like
`/etc/nologin`.

## The supervisor killed

A supervisor that dies without ending the session (killed, out of
memory) leaves no `final` events and no end snapshots. One rule decides
who takes them: **whoever establishes the session's end E takes the end
snapshots at E** (`docs/rollback.md` -> The session's end).

- **The watcher** sees the pidfd become readable with no `root_exit`
  record and no end in `meta.json`. It takes the snapshots the supervisor could not:
  `systemd-after.txt`, `sysctl-after.txt` and `net/after.txt` (only in
  the session's network namespace, by its cookie, `docs/rollback.md` ->
  Network; a `try` in a named namespace has its watcher there), each only where
  its start snapshot exists and its end one is missing, through a temp
  name. Then it writes `<txdir>/end_snapshots` (`taken_by=watcher`,
  `at`, `late`, `parts`, `cgroup_empty`) and starts the `crash` clock. A
  watcher restarted by the backstop after the supervisor died takes them
  late (`late=1`): what others changed since counts as the session's.
- **The watcher's stand only if the session's cgroup was already empty
  then** (`cgroup_empty=1`): no process of the session could change
  anything after them. Otherwise the session's processes still ran.
  What they can still change is little (their filtered calls fail with
  ENOSYS), but it includes a unit through systemd's D-Bus and a write
  through a file already open.
- **The rollback that empties the cgroup** (E case 2: the deadline's,
  the boot's, a person's) takes them again at E. It retakes every part
  the watcher took while processes ran, right after E is durable and
  before it acts. `end_snapshots` then says `taken_by=rollback`,
  `after=stop`, `rollback`, `replaced=watcher`, `replaced_at` and
  `replaced_parts`. The report: "its end snapshots (PARTS) were taken
  again by rollback R at TS, its end (it emptied the session's cgroup);
  its watcher's, at TS0, came while processes of the session still ran".
  A session with no watcher's snapshots (a crashed `trace` whose
  leftovers a person's rollback stops) gets them the same way ("were
  taken by rollback R at TS, its end (...; the supervisor was gone)").
- **The deadline's rollback that kills a supervisor itself** (it did not
  finish the session's end within 30 s, How late a deadline rollback can
  be) takes them the same way (`after=kill`), right after the kill and
  only when its stop emptied the session's cgroup: at E, with nothing of
  the session left to change anything. The watcher cannot (it is
  waiting for that rollback). The report: "its end snapshots (PARTS)
  were taken by rollback R at TS, after it stopped the session and
  killed its supervisor".
- **Snapshots the supervisor took in its own session end stand.** It
  takes them after the cgroup emptied (a session end cut short after
  them, `--test-hang-end before-finals`).
- **When no rollback empties the cgroup** (it did not empty in its time,
  or its processes ended on their own before any rollback), the
  watcher's stand. The report then says "... while processes of the
  session still ran; no rollback emptied its cgroup, so they were not
  taken again". A unit those processes changed after them is in no diff.
- **Not in the session's network namespace** (a person's rollback from
  another namespace): the network part is not taken again (said on
  stderr). The watcher's, taken in the session's namespace, stands.

The rollback reads these snapshots as it reads a session end's (the
network's changes are known, D18 for `try`). Scenarios:
- `try-crash`: legs 1 and 2 retake at E; in leg 3 a leftover starts a
  unit the session named through D-Bus after the watcher's snapshots,
  and the rollback stops it.
- `try-bound` leg 6 (`--test-hang-end before-snapshots`, an nft table in
  a namespace of the try's own).

## Health checks

`try` runs health checks (phase 3 step 6, D16; `src/try/checks.zig`):

- `ssh` (built in; on when the ssh service or socket is enabled or
  active): `sshd -T` succeeds; the service or `ssh.socket` is active;
  every listener of the effective configuration (the socket's `Listen=`
  when the socket is active, else `sshd -T`'s `listenaddress`, or its
  `port`s on every address) has a listening socket (sock_diag in the
  checker's network namespace, no connection; a `[::]` socket takes
  IPv4 only when it is dual-stack, as sock_diag's `IPV6_V6ONLY` says:
  sshd's own are not; a bare port is taken by either family; on a
  kernel without IPv6, `ipv6.disable=1`, where sshd cannot bind `[::]`
  and goes on without it, the IPv6 listeners are not checked, and the
  record says so: A host without IPv6, below). A port set other than
  the start's is a notice, not a failure: "ssh now listens on 2299 (was
  22): confirm from a new login on 2299". The banner probe (a TCP
  connect to the first listener, loopback of its family for a wildcard,
  both for a bare port, that reads `SSH-` within 5 s; sshd logs a line
  for it) runs only when the clock
  starts and at `confirm`.
- `units` (built in, with systemd): no unit is failed that was not
  failed in `systemd-before.txt`; Hostgraph's own units
  (`hostgraph-try*`, `hostgraph-recover*`) do not count.
- `--check CMD` (repeatable, one line): `/bin/sh -c CMD`, stdin
  `/dev/null`, cwd `/`, a minimal environment, 10 s (its process group
  killed after), as root, unsupervised (no event: not the session's
  change); exit 0 passes.

`--checks ssh|units|ssh,units|none` picks the built-ins (default: both
where they apply). `--check-failures N` (default 3, from 1).

When they run:
1. **Before the session**, each once, by `try`: one that fails refuses
   the start (exit 2, "a check fails before the session (NAME (exit N):
   OUTPUT); nothing was run", for `ssh` and `units` what is wrong instead
   of the exit code); no transaction is made. Passing: "checks
   before the session: ssh, units, CMD: passed." The configuration goes
   to `<txdir>/checks` (synced, before the marker) and these runs to
   try.jsonl (`phase: before`).
2. **By the watcher**, while an `exit` or `crash` clock runs (the root
   has exited, or the supervisor died): at the clock's start (`start`,
   with the banner probe), then every 10 s (`interval`). Never during
   a `loss` or `max` clock while the root runs. A check that fails
   `--check-failures` times in a row (the clock's start counts) takes the
   decision `check_failed`, writes a `check_failed` record (`check`,
   `output`, `failures`) and runs `rollback --unattended check-failed`
   (D17, as at the deadline). Each failure before that is said on the
   session's terminal, in the journal and on wall: "check failed: CMD
   (exit 7), 1 of 3"; the last: "..., 3 of 3: rolling back TX
   (unattended)". A run that passes resets its count. A service that failed
   with the session's configuration runs again after that rollback, also
   when it failed after the session's end (`docs/rollback.md` -> Units,
   items 7 and 9; `rb-units-failed` leg 4).
3. **At `confirm`**, after the root ended, before the decision: every
   check must pass, the banner probe included; one that fails refuses
   ("a check fails (...): nothing was confirmed; the clock keeps
   running: rolled back at HH:MM:SS UTC (in N s) unless confirmed, or
   sooner if CHECK keeps failing (K of N in a row)", exit 2; CHECK is
   the first failing check, K the watcher's failures of it in a row;
   after `confirm --end`, see above). These runs do not count toward the watcher's
   failures. `confirm` runs them in the session's network namespace (it
   joins the marker's `netns`; one that is gone leaves its own, and it
   says so).

Every run is a `check` record in try.jsonl: `name`, `phase` (`before`,
`start`, `interval`, `confirm`), `ok`, `exit` (-1: killed or not run),
`ms`, `ports` (`ssh`), `output` (the first 4 KiB). A notice is a `notice`
record (`check`, `text`), said once per change. `list` shows
`(check_failed)`, `show` a line "try: a health check failed: rolled
back before the deadline at TS by watcher".

The banner probe is a connection that closes without authenticating:
OpenSSH 9.8 and later count it in `PerSourcePenalties` (`noauth`, 1 s
each, enforced past 15 s) for 127.0.0.1 (or the listener's address).
Two per `try` (the clock's start and `confirm`) stay far below that;
`--checks none` (or `units`) turns the ssh built-in off.

What a check cannot show: that a new connection gets through the
firewall from outside (the confirmation does, D15), or that a service
answers correctly (validators are phase 4). Tested by `try-check-pre`,
`try-check-fail` (hostgraph-testpkgd: `--check`, `units`,
`--check-failures 1`, confirm refused while a check fails) and
`try-check-ssh` (a test sshd in a network namespace: a broken config,
a port move; the banner probes counted in sshd's log).

**A host without IPv6.** On a kernel booted with `ipv6.disable=1` the
`ssh` check leaves out the IPv6 listeners; its records say "no IPv6 in this
kernel: IPv6 listeners not checked". The stock Ubuntu `ssh.socket`
(`ListenStream=[::]:22` beside `0.0.0.0:22`) then listens on IPv4 alone:
systemd drops the other one. Seen at a real boot of hg-u24 (Ubuntu 24.04,
6.8): the check passed before the session, at the clock's start and at
`confirm` (`test/goal/noipv6.sh`; `docs/notes.md` -> Step 8).

## The backstop units

`hostgraph-try.timer` and `hostgraph-try.service` in
`/etc/systemd/system` (the baseline: they stay installed): written when
a `try` is armed and by `hostgraph recover --install-unit`, never
enabled; the timer is started only while a `try` is armed and stopped
with the last marker. `try` prints one line the first time it installs
them ("installed hostgraph-try.timer and hostgraph-try.service in
/etc/systemd/system ..."). To remove them, with no `try` armed
(`ls /var/lib/hostgraph/armed` empty):

    systemctl stop hostgraph-try.timer
    rm /etc/systemd/system/hostgraph-try.timer /etc/systemd/system/hostgraph-try.service
    systemctl daemon-reload

The next `try` installs them again.

**Deferred.** An unattended rollback that cannot run yet (another
rollback holds the state dir's lock; the session's supervisor survived
SIGKILL, B; an error of the machine before anything changed) exits 5 and
writes why to `<txdir>/deferred` (a message, not synced) and the journal.
The watcher says it on wall ("the rollback of TX is deferred (WHY);
retrying every 10 s"), the backstop at each run ("... the backstop
retries in 30 s").

The watcher's retries have no limit, so it says the same reason once, then
every 5 min, in the journal and on wall; a new reason at once. A retry within
5 min of the last word (`deferred`'s mtime) keeps its output back: it is
dropped when the retry ends with the same reason, and comes out in full
before the retry's first change or when it ends in any other way. Tested
by `try-deferred` and `rb-marker-unchanged` leg 3 (an `end_state` that
cannot be written; one that cannot be read defers nothing,
`docs/rollback.md` -> The session's end).

## Limits

### What a shell writes at its exit

bash saves its history when it exits, also when `confirm` ends it. That is no
change of the session's for the last-change rule: the history files of
`docs/path-classes.md` -> `shell-history` and the temp names readline writes
them through are never put back, so they do not count. Not known, and
counted as a change:

- a history elsewhere (`HISTFILE` set to a path that is not in that list,
  or outside a home directory);
- temp names other programs write their own files through (an editor's, zsh's
  or `less`'s), and whatever else a shell does at its exit (an `EXIT` trap,
  `~/.bash_logout`).

`confirm` then refuses a login made before the shell's exit, names the
change, and nothing is lost: a login made after the exit confirms.

### Files the boot reads outside the access table

An unattended rollback (`rollback --unattended`: the watcher's expiry or
failed check, the boot unit) forces a conflict only on an access object
(`docs/path-classes.md` -> Access objects). The table is complete within
its categories (sshd, authorized keys, PAM, accounts, sudo, login
control, network configuration, the firewall's configuration, scripts
run when a link comes up, kernel parameters at boot, mounts and
encrypted disks at boot, the ssh and firewall units); it does not hold
everything a boot reads before sshd accepts a login.

A conflict on a file the boot reads that is outside the table (another
writer changed it after the session) is skipped like any conflict: the
file is left as that writer made it. If that file is what cut access,
the unattended rollback does not restore access, and the host stays
unreachable until a person reaches it (the provider's console, or a
recreate).

Files a boot reads before sshd that the table does not hold (derived on
Ubuntu 24.04 and Debian 13; not exhaustive):

- `/etc/ld.so.preload`, `/etc/ld.so.conf`, `/etc/ld.so.conf.d/**`
  (and the cache built from them): every program, sshd included;
- `/etc/modprobe.d/**`, `/etc/modules`, `/etc/modules-load.d/**`: a
  blacklisted or missing network driver;
- `/etc/udev/rules.d/**`, `/etc/udev/hwdb.d/**`: interface names (the
  network configuration matches them);
- `/etc/cloud/**`, `/var/lib/cloud/**`: cloud-init renders the network
  configuration and the host keys at boot;
- `/etc/machine-id`: networkd's DHCP client identifier derives from it
  (another address);
- `/etc/systemd/system.conf`, `/etc/systemd/system.conf.d/**`,
  `/etc/systemd/system-generators/**`, `/usr/local/lib/systemd/system/**`
  (a unit directory: units other than the ssh and firewall ones);
- `/etc/systemd/resolved.conf`: name resolution (sshd's `UseDNS`, PAM
  modules that resolve);
- `/etc/apparmor.d/**`: a profile that confines sshd;
- `/etc/tmpfiles.d/**`, `/etc/binfmt.d/**`;
- `/etc/rc.local`, `/etc/init.d/**` (read by systemd's generators);
- `/etc/hostname`, `/etc/hosts`, `/etc/resolv.conf`;
- `/etc/environment`, `/etc/login.defs` (read at login);
- `/boot/**` (the kernel, the initramfs, `grub.cfg`), `/etc/default/grub`,
  `/etc/kernel/cmdline`, `/etc/initramfs-tools/**`, `/etc/lvm/**`,
  `/etc/mdadm/**`: what the initramfs and the boot loader read. Kernel
  and boot changes are phase 6.

### An armed `try` at boot without its binary

The boot units roll back an armed `try` of an earlier boot through the
binary (`recover --boot`, `--late`). When no binary runs at boot, the
late unit's `rollback.sh --pending` finishes only what has a pending
marker. A `try` cut by a crash has no `rollback.sh` (its session never
ended) and no pending marker, so it is not rolled back. Its armed marker
stays, and `list` shows it as crashed.

Accepted for 3a: the boot units run `/var/lib/hostgraph/bin/hostgraph`
first, the copy every rollback and `recover --install-unit` write
durably. The session cannot change it: `/var/lib/hostgraph/**` is
Hostgraph's own whatever `--state-dir` is, guarded at capture.
`recover-bin` leg 6 shows a session under another state dir denied when
it overwrites the copy, moves it away and removes it. So "no binary at
boot" needs a cause outside the session: a person or a process outside
it, a disk error, a binary that no longer runs on the kernel. The guard
is a safety guard, not enforcement (invariant 7). A unit the session
asks PID 1 to start runs outside the session and outside the guard. So
does anything the session leaves for a later boot (a timer, cloud-init).
Decided: it stays a limit (`docs/notes.md`).

### How late a deadline rollback can be

**60 s.** An unattended rollback (`rollback --unattended expired`, also
`check-failed` and `boot`) makes its first change at most 60 s after the
deadline, plus the time to read the log and plan (1.7 s for 36 000
steps, see below). The waits, in order:

1. **What the session left running** (its root, leftovers): SIGHUP to
   the root, 5 s; SIGTERM to the cgroup, `cgroup.kill` after 10 s, then
   5 s for it to empty. 20 s.
2. **The supervisor's record**: 30 s (`SESSION_END_MS`) for meta.json to
   leave `running` (the `final` events and what they describe durable,
   `finished` written). The sync is part of it: much data on a slow disk can
   take longer than the 30 s. Then as below: killed and rolled back as a
   crashed session; or, while the kernel is still writing and the supervisor
   cannot die, deferred (Outside the bound) until it can (`rb-reset`, leg s:
   exit 5, then 0).
   - Not done by then: the supervisor is **killed** (SIGKILL through its
     pidfd, 5 s to be gone) and the session is rolled back without an
     end state: `final` events it wrote before it was killed are ignored
     (a transaction whose meta.json still says `running` has a partial
     end), and the session's end E is the instant the stop emptied its
     cgroup (`docs/rollback.md` -> The session's end, case `stopped`):
     the session's last writes go back, a change after E is a conflict
     (D17). The rollback's meta.json says `supervisor_killed: true`; its
     output: "the supervisor (pid N) did not finish session X's end
     within 30 s: killed; rolled back without its end state, judged by its
     end (this stop)".
   - Done: 10 s more for what comes after `finished` (`endSessionEnd`
     writes `rollback-started`: the `.deb` downloads stop; the local
     package work gets 8 s, below), then the rollback goes on either way.
   So 30 + max(5, 10) = 40 s.

20 s + 40 s = 60 s. What the 30 s covers, measured: the sync of a
package install and of 500 MB of new files (`docs/notes.md` -> A reset right
after a session), the `final` pass of an apache2 install 320-360 ms (it hashes the 72-76 MB it touched), the
snapshots after (units 17-24 ms, sysctl, network), the risk-zone rescan
(5-9 ms for `/etc`), meta.json. A session end that takes longer than
30 s for its record is a session that touched far more than a package
install; it is then rolled back without its end state, judged by E
(the stop), which is a complete rollback with less precise conflict
checks (ctimes instead of the end state), not a partial one.

**Outside the bound**, named:
- **A health-check run in progress at the deadline** (Health checks):
  the watcher runs the checks in its own loop, so the deadline, a
  `confirm`'s decision and the supervisor's death are seen when the run
  ends: at most `sshd -T` (10 s) plus the ssh unit queries (2 x 10 s),
  the banner probe (5 s, for a bare port 2 x 5 s), `list-jobs` and
  `list-units` (20 s each) and 10 s per `--check`; a
  few hundred ms when nothing hangs (sock_diag and the unit queries).
- **Another rollback holding the state dir's lock** (`rollback.lock`):
  the deadline's rollback defers (exit 5) and the watcher retries every
  10 s, saying so on the terminals every 5 minutes. A rollback of
  another transaction run by a person in that minute is the case; one
  `try` at a time means no other deadline.
- **A supervisor that SIGKILL does not end within 5 s** (uninterruptible
  sleep: a hung disk, a long sync): the rollback defers the same way,
  nothing changed, and goes on once the supervisor is gone; a disk that does not answer would stop the rollback as well.
- **The rollback's own work**: grows with the plan (1.2-1.6 s for the
  test package's upgrade, `pkg-fetch-cancel`). Its own end then keeps
  the `.debs` of the versions it took away, **after** its summary, the
  pending marker's removal and the release of its locks (the state
  dir's and dpkg's): 60 s per download, 120 s for all of it, one clock
  (`docs/rollback.md` -> Packages). Nothing a person needs waits for
  it: `list`, `show`, a rollback of another transaction and dpkg's
  lock work meanwhile (`pkg-fetch-cancel` part 2); only `--script` of
  that rollback refuses until it ends, and a rollback of it cuts the
  download short (part 3: 1.1 s).

A rollback a person runs (`hostgraph rollback TX`) keeps its 120 s for
a stopped session's supervisor and then refuses (nothing changed); it
never kills the supervisor.

Inside session end, after `finished`:
- **The packages** (`debs.keep`, one clock for all of it): once the
  rollback is seen, downloads stop at once; the local work (`dpkg-deb
  -f`, the copy or hard link of each `.deb` from apt's cache, its
  sha256, the member passes) gets **8 s in all**, then stops: what is
  left has no members, its unsaved files stay as the session left
  them (exit 4, the repair command named). Measured on hg-sandbox: a
  298 MB `.deb` hashed in 0.3 s, copied and synced in 0.3 s, its
  whole tar (395 MB, 3124 entries) passed in 0.65-0.9 s.
- **`rollback.sh`**: written after the packages, **no clock of its
  own**; it is linear in the plan (188 / 555 / 1668 ms for 4005 / 12003
  / 36003 steps, `docs/notes.md`). The rollback does not need it. A
  rollback that starts before the script exists (session end still
  before it, or a supervisor killed or crashed before it) writes it
  itself, from the same plan, before its pending marker names it (the
  boot's fallback without the binary); both writers use temp names of
  their own process and rename, so either text is whole.

**Why 8 s.** It buys the member hashes: without them a package file
whose original was not saved cannot be put back from its `.deb`. At the
measured speed 8 s covers about 2.5 GB of `.debs`, more than one session
upgrades in practice. Not more, because the rollback waits 10 s for a
session end that has already finished its command (`endSessionEnd`): 8 s
leaves 2 s for `meta.json` and `rollback.sh`, and every second of grace
is a second of lateness for the deadline.

### A `.deb` that could not be fetched at session end

When session end could not keep a package's `.deb` (the mirror did not
answer, or the deadline cancelled the download), the rollback reports
the package's unsaved files as "original not saved" with the repair
command (`apt-get install --reinstall P=V`). It does not fetch that
`.deb` again at its own end, when access may be back (in a lockout, the
network works again after the file and unit steps): putting those files
back then would be a second file pass after the units, outside the file
plan that the restarts and the boot split are built around. A person
runs the repair command once the host is reachable.
