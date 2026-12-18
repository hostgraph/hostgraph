# Phase 3: try, confirm, health checks, blame

Read `CLAUDE.md` and `docs/HANDOFF.md` first. Phase 2 put the host back
when a person asked. Phase 3 does it when no one can: a change made with
`hostgraph try --confirm 5m` rolls back unless someone confirms it in
time from a working login, or when a health check keeps failing. That
includes the case the project exists for: the change cut the SSH
connection. Phase 3 also adds `hostgraph blame`, and it closes what
phase 2 deferred (`docs/notes.md` -> Deferred to phase 3, items 1–9).

The unattended path is held to the same standard as the attended one:
an unattended rollback that is unsure says why, in the journal and on
the console, and never guesses. What differs is what comes first:
**getting the operator back in comes before completeness** (phase 2, D4
and the deferred list), so conflicts are handled differently (D17).

The phase has three parts, each with its own "Done when":

- **3a, try and confirm**: the deadline and who enforces it, unattended
  rollback, health checks, leftover processes, the boot unit's own
  binary. It is the promise in the README's "Coming next".
- **3b, blame and the deferred work**: `blame`, the `show` changes
  the demo asked for, network rollback of crashed sessions, parallel
  snapshots, fewer `syncfs` barriers, `final` beneath renamed
  directories, conflict wording, crash tests part 3, the release.
- **3c, kernel state** (scope to be decided, D23): kernel modules,
  mounts and tc qdiscs, recorded and rolled back like sysctl and the
  firewall.

3b starts after 3a is done and reviewed; 3c after 3b.

Out of scope: `dry` mode and config validators (`nginx -t`, `sshd -t` as
a plan check: phase 4), agents, policies and MCP (phase 5), kernel and
boot changes and a deadline that survives a planned reboot (phase 6),
host-wide recording (phase 7). Containers that dockerd starts stay
outside the session (D23). If one of these looks necessary, write it
down in `docs/notes.md` and ask.

**Status: draft, not approved.** The decisions D12–D23 at the end are
open questions with a recommendation each. Phase 2's D1–D11 stand; D17
changes D4 for unattended rollbacks only, and D14 adds a write-ahead
rule, so both need the maintainer's OK before code.

**Review stops.** Stop and report after step 1 (the baseline runs),
after step 6 (real output of `try` confirmed, expired, cut off
silently and failing a check, on hg-sandbox, in a network namespace), and after the first run
of the 3a lockout Goal (step 8, on hg-deb13 only). Continue after the
maintainer's OK.

## Goal

The sessions below are **proposed output**, written for this spec; none
of it has run. Step 8 replaces them with real output, as phase 2 did.

### 3a

A change confirmed from a new connection:

```
$ ssh root@web1
# hostgraph try --confirm 5m -- apt-get install -y nginx
hostgraph: session 20270111T101502.114Z-a1b2c3 started (short id a1b2c3).
hostgraph: when it ends, confirm it within 5m from a new login, or it is rolled back.
...
hostgraph: session a1b2c3 ended: 1 step with changes, 16 originals saved.
hostgraph: checks passed: ssh, units.
hostgraph: a1b2c3 rolls back at 11:21:41 unless confirmed. From a NEW login, run:
hostgraph:   hostgraph confirm a1b2c3

$ ssh root@web1                       # a second connection: this is the test
# hostgraph confirm a1b2c3
hostgraph: checks passed: ssh, units.
hostgraph: a1b2c3 confirmed (login from 203.0.113.7, newer than the change).
hostgraph: it stays as it is; 'hostgraph rollback a1b2c3' still undoes it.
```

The lockout, over SSH:

```
# hostgraph try --confirm 3m
hostgraph: session 20270111T102230.008Z-c4d5e6 started (short id c4d5e6).
hostgraph: when it ends, confirm it within 3m from a new login, or it is rolled back.
[hgr c4d5e6] # ufw default deny incoming && ufw --force enable
[hgr c4d5e6] # exit
hostgraph: session c4d5e6 ended: 1 step with changes, 3 originals saved.
hostgraph: checks passed: ssh, units.
hostgraph: c4d5e6 rolls back at 11:26:02 unless confirmed. From a NEW login, run:
hostgraph:   hostgraph confirm c4d5e6
```

The local checks pass: the host cannot see its own firewall from outside
(D15). A new connection times out, so nobody confirms. One minute before
the deadline every terminal gets a `wall` message. At 11:26:02, in the
journal and on the console:

```
hostgraph: c4d5e6 was not confirmed by 11:26:02: rolling back (unattended)
rolling back c4d5e6 (try, root, started 2027-01-11 11:22:30 CET): 18 actions
rolled back c4d5e6: 18 steps done, 0 already done, 0 skipped, 0 failed; 3 paths verified
rollback transaction 20270111T102602.311Z-7a8b9c (hostgraph show 7a8b9c)
```

A new SSH connection works again. `hostgraph list` shows `c4d5e6` as
`expired, rolled back (7a8b9c)`, and `show c4d5e6` says why, when, and
which checks ran.

The current connection cut off silently (no FIN, no RST), with the
shell still open:

```
# hostgraph try --confirm 3m
[hgr d0e1f2] # iptables -P INPUT DROP          # no rule for established connections
                                               (the terminal freezes)
```

Nothing ends the session: sshd may not notice a silent peer for a
long time (to be measured, step 5). The shell's idle limit (D13) runs
out after no line has been typed for `--idle` (default 10m, warned in
the terminal 60 s before). The session is then ended and rolled back
unattended, and a new connection works.

A health check fails before the deadline:

```
# hostgraph try --confirm 10m --check 'curl -fsS http://localhost/' -- \
    sh -c "sed -i 's/listen 80/listen 8080/' /etc/nginx/sites-enabled/default && systemctl reload nginx"
...
hostgraph: session e7f8a9 ended: 1 step with changes, 1 original saved.
hostgraph: check failed: curl -fsS http://localhost/ (exit 7), 1 of 3
hostgraph: check failed: curl -fsS http://localhost/ (exit 7), 3 of 3: rolling back e7f8a9 (unattended)
rolled back e7f8a9: 2 steps done, 0 already done, 0 skipped, 0 failed; 1 path verified
  units: reloaded nginx.service (a restored file belongs to it)
```

Afterwards nginx listens on 80 again. If the machine reboots while a
transaction waits for its confirmation (crash, power loss, or the
operator resetting a locked-out machine from the provider's console),
the boot unit rolls it back before networking and sshd start.

### 3b

```
# hostgraph blame /etc/nginx/nginx.conf
/etc/nginx/nginx.conf  now: sha256 9c1e…, 1481 bytes, changed 2027-01-11 12:02:17 CET
2027-01-11 12:02:17  f00d12  step 3  sed -i 's/worker_connections 768/4096/' nginx.conf   (sed, by bash)  modified
2027-01-11 11:15:02  a1b2c3  step 1  apt-get install -y nginx   (dpkg, by apt-get)  created (as nginx.conf.dpkg-new, renamed)
                     a1b2c3  confirmed 11:17:12
now: as f00d12 left it
```

The newest first: the transaction, step, typed line or command, the
process that did it, what it did and under which name. Then whether the
live file is as the last transaction left it, and if not, that it was
changed since, by no recorded session (ctime). Changes made outside the
session but noticed by its risk zone are named too ("changed outside
f00d12 during step 2, attributed to `systemctl enable`").

`hostgraph show last` is the newest session; `show` starts with a
summary that fits a 24-row terminal (D22).

## Part 3a: try and confirm

### 1. Phase 2's open runs (no code)

These ran only on part of the matrix after the last capture and plan
changes. A failure here is fixed before anything else.

- `test/remote.sh all` on the current HEAD (the last full run predates
  `--version`; HANDOFF says so).
- The crash test, full and `CRASH_TO=1`, on hg-u24@default,
  hg-u24@5.15 and hg-deb13. Since the directory rule (a created
  directory stays at its final name) and the daemon-entries change, it
  has run only on hg-sandbox. Sysrq crashes: approval as in phase 2.
- The lockout run with SSH really cut, showing that a table added
  outside the session survives on a real host (HANDOFF Next 4). Agreed
  time, console.

Record the results in `docs/notes.md`.

### 2. The boot unit owns its binary (deferred item 5)

Unattended rollbacks (steps 4–6) run when nobody is there to notice a
missing binary, so this comes first.

- `recover --install-unit`, and every rollback or `try` that installs
  the unit, copies the running binary to `/var/lib/hostgraph/bin/hostgraph`
  and points `hostgraph-recover.service` (and step 5's units) there.
  The copy is replaced atomically, through a temp name and `rename`,
  fsynced. A newer version replaces an older one. An older binary never
  replaces a newer copy, except with an explicit `recover
  --install-unit`.
- `/var/lib/hostgraph/bin` is Hostgraph's own state. Invariant 10 says
  it is never rolled back; check that `src/pathclass.zig` and the
  state-dir guard treat it so when `--state-dir` is elsewhere (verify;
  the guard follows `--state-dir` today).
- `rollback.sh` stays the fallback when the copy is missing or does not
  run.

Scenario `recover-bin`: the binary that ran the rollback is deleted, a
pending rollback is finished by the unit's copy (not `rollback.sh`); an
older binary does not replace the copy.

### 3. Rollback stops what the session left running (deferred item 9)

Today a process the session left running (`nohup foo &`) keeps the
session open. The supervisor waits for the cgroup to empty
(`session.zig`, `leftover_pids`). A rollback then refuses: "still
running (pid N); end it first". An expired `try` must not be stuck
behind a stray `sleep`.

- A session whose root has exited and whose cgroup still holds
  processes can be rolled back. The plan lists them ("stop pid 1234
  `foo` (left running by step 3)"), and so does the dry run. The
  rollback sends SIGTERM to the cgroup, waits up to 10 s, then
  `cgroup.kill` (5.14, below our floor). The supervisor then ends the
  session normally (`final` events, end snapshots; `end_reason:
  leftovers_stopped`), and the rollback plans from the finished log.
- The stop is logged in the rollback transaction as an `exec` event, as
  unit actions are, before the signal. A resumed rollback sees that the
  session has ended and continues.
- A session whose root still runs (an open shell) is still refused for
  a user-run rollback. An unattended rollback (step 4) ends the whole
  session the same way: SIGHUP to the root first, then as above.
- What is not in the cgroup is not touched: units (stopped by Units, as
  today), `systemd-run`, at and cron jobs. `docker run` containers are
  dockerd's (D23).

Default per D20. Scenarios `rb-leftover` (a background writer keeps
writing until stopped; its writes are recorded and rolled back) and
`rb-leftover-resume` (crash between the stop and the plan).

### 4. Unattended rollback (deferred item 1)

`hostgraph rollback TX --unattended REASON` (REASON: `expired`,
`check-failed`, `boot`; used by step 5's watcher and the boot unit,
documented, not meant for people). It differs from a user-run rollback
only where D17 says:

- **Conflicts never stop it.** Access objects are forced; the rest is
  skipped and reported. Access objects are the network objects the
  session changed (firewall, ipset, routes, addresses, links, the `net.*`
  keys) and the access files: `/etc/ssh/**`, `/etc/pam.d/**`,
  `/etc/passwd`, `shadow`, `group`, `gshadow`, `/etc/sudoers*`,
  `/etc/hosts.allow`, `/etc/hosts.deny`, `/etc/nsswitch.conf`, and the
  ssh units. What a forced step overwrites is saved in the rollback's
  `undo/`, as with `--force`.
- **A package database conflict does not stop the network.** Today it
  stops every mode before anything changes. Unattended, the package
  steps and the files they cover are skipped and reported, and the
  rest runs.
- **Order unchanged** (`docs/rollback.md`): unit stops, network, files,
  units. A unit the session started can re-add rules, so its stop stays
  first. Each unit stop gets a time limit (30 s, then `kill`), so a
  hanging stop cannot hold the network back.
- **Output** goes to stdout, the journal and the console. It starts with
  a `wall` line ("hostgraph: rolling back c4d5e6: not confirmed by
  11:26:02") and ends with the summary. `meta.json` records
  `unattended: {reason, at}`; exit codes as today (4 when anything was
  skipped).
- **Network after a reboot**: as today, nothing (the boot set the
  network up from the files the rollback restores before network-pre).

Scenarios `rb-unattended` (a conflict on a file and on a firewall chain
in a namespace: the chain is forced, the file skipped, exit 4) and
`rb-unattended-dpkg` (a package changed after the session; the network
still goes back).

### 5. `try`, `confirm`, the deadline and the watcher

Commands (D12):

```
hostgraph try --confirm DUR [trace options] [--check CMD]... [--checks LIST] [--max-duration DUR] [-- CMD...]
hostgraph confirm [TX] [--from-any]
```

Without CMD, `try` opens a shell as `begin` does (same prompt marker,
`checkpoint`, `end`). DUR is `90s`, `5m`, `1h`. `try` refuses inside a
session, when systemd is not PID 1, and while another transaction of the
host is waiting for confirmation or running under `try` (one at a time,
so expiries never chain into each other's conflicts).

**The deadline** (D13, D14):

- Before the session command starts, `try` writes
  `/var/lib/hostgraph/armed/<txid>` (txid, state dir, DUR, the session's
  boot id and network namespace) and fsyncs it and its directory. This
  is the new write-ahead rule (D14): no change can happen before the
  marker is durable.
- It starts a **watcher**, a transient system service (`systemd-run
  --unit hostgraph-try-<short id>`, `Restart=on-failure`, the session's
  network namespace through `NetworkNamespacePath`). The watcher runs
  `/var/lib/hostgraph/bin/hostgraph _watch TXID`. It is outside the
  login's scope, so it survives logout, `KillUserProcesses=yes` and the
  SSH connection.
- The watcher follows the supervisor through a pidfd. When the session
  ends normally, it runs the checks (step 6) and starts the clock: the
  deadline is the session's end plus DUR, measured on `CLOCK_BOOTTIME`
  within the boot. If the supervisor dies without ending the session,
  the watcher takes the end snapshots the supervisor could not (units,
  sysctl, `net/after.txt`, marked `taken_by: watcher`), so the rollback
  knows the session's network changes (deferred item 2 for `try`). It
  then starts the clock.
- At deadline minus 60 s: `wall`. At the deadline: step 4's unattended
  rollback, ending the session first if it still runs (step 3).
- **Backstop**: `hostgraph-try.timer` (every minute,
  `ConditionDirectoryNotEmpty=/var/lib/hostgraph/armed`) runs `hostgraph
  recover --armed`. It rolls back every expired marker whose watcher is
  gone (OOM, `systemctl stop`).
- **Reboot while armed**: `hostgraph-recover.service` also runs at boot
  for armed markers. Any armed transaction is rolled back at boot
  (`--unattended boot`), before `sysinit.target`, so before networking
  and sshd. Its `ConditionDirectoryNotEmpty` covers both directories.
  This is new: today the boot unit only *resumes* rollbacks. Verify
  what a fresh rollback needs that early: the package reinstall (dpkg
  before `sysinit.target`), the unit actions (systemctl before
  `basic.target`), and a session with no `final` events (crashed with
  the machine). Whatever cannot run at boot is done after
  `multi-user.target` by a second pass, or reported.
- **A connection can die without anyone noticing.** A rule that drops
  the current connection's packets (`iptables -P INPUT DROP` with no
  rule for established connections, a link down, a deleted route)
  leaves the shell open. Expected but unverified: with the targets'
  default `sshd_config` (no `ClientAliveInterval`), sshd sees such a
  peer only through TCP keepalive (about 2 h) or retransmission
  timeouts when output is pending (about 15 min). Measure both on
  every target first, in a namespace. Until then nothing here assumes
  a hangup arrives. D13 adds two deadlines that do not depend on it:
  - an **idle limit** for shells (`--idle DUR`, default 10m): no line
    typed for that long (the `PS0` hook; a labeling aid, enough for
    the phase 0–4 threat model). A `wall` and a line in the session's
    terminal 60 s before. It then ends the session (step 3) and rolls
    back unattended;
  - a **maximum duration** (`--max-duration DUR`, default 1h for
    `try -- CMD`, none for shells, which have the idle limit). Counted
    from the start, it covers a CMD that hangs after cutting the
    network.
- **Terminals without a typed-line hook** (tmux, screen, nohup, no
  controlling terminal, a shell other than bash): `try` refuses unless
  `--max-duration` is given.

**Confirmation** (D15):

- `hostgraph confirm` refuses inside any session. It runs the checks,
  which must all pass, then takes the rollback lock. If a rollback has
  already started, it says so ("too late: rolling back since 11:26:02,
  rollback 7a8b9c") and exits 2.
- It must come from a login newer than the change: the sshd session
  process (or the console login) of the confirming shell started after
  the session ended. That process is found by walking the parents to
  `sshd` and reading `SSH_CONNECTION`. A confirmation from an older
  login (the one that ran `try`) is refused with the reason: "this
  login is older than the change: it proves nothing about new ones; log
  in again, or use --from-any". `--from-any` confirms anyway, and the
  record says so.
- It removes the marker durably, stops the watcher, and records who
  confirmed, from where, and when.

**The record** (D19): `try.jsonl` in the transaction directory, JSON
lines like `events.jsonl` (`v`, `seq`, `ts`): `armed`, `watcher`,
`clock`, `check`, `warned`, `confirmed`, `expired`, `rolled_back` (the
rollback txid). `meta.json` gets `kind: "try"` and a `try` summary.
`list`, `show` and `--json` read both. `docs/events.md` gets the
format.

Scenarios, run in a network namespace (`ip netns`, the watcher joins it
through `NetworkNamespacePath`), so nothing on the host's own network
changes:

- `try-confirm`: a confirmation from a new login (a second sshd on a
  test port inside the namespace) and the refusal from the old one.
- `try-expire`: the deadline passes; a firewall chain and a file go
  back; `wall` and the journal lines are there.
- `try-leftover`: the deadline passes with a background process and an
  open shell; both are stopped.
- `try-crash`: `kill -9` of the supervisor. The watcher takes the end
  snapshots and the network goes back.
- `try-watcher-gone`: `systemctl stop` of the watcher; the backstop
  timer rolls back.
- `try-silent`: the session's own SSH connection (a client outside the
  namespace) is dropped silently mid-session. The idle limit ends and
  rolls it back; how long sshd took to notice, if it noticed, is
  recorded.
- `try-tmux`: refused without `--max-duration`; with it, ended and
  rolled back.
- `try-refusals`: nested, a second `try`, no systemd (simulated).

### 6. Health checks

(D16.) Checks run when the session ends, every 10 s while the clock
runs, and at `confirm`. A check that fails 3 times in a row (`--check-
failures N`) triggers the unattended rollback (`check-failed`) before
the deadline. At `confirm`, every check must pass.

- `ssh` (built in; on when an ssh unit is enabled or active): `sshd -t`
  passes, the ssh service or socket is active, and every TCP port sshd
  listened on at the session's start still listens and answers with an
  SSH banner on each listening address. It does not, and cannot, show
  that a new connection gets through the firewall from outside: that is
  what the confirmation is for (D15).
- `units` (built in): no unit is failed that was not failed at the
  start (the session's unit snapshots).
- `--check CMD` (repeatable): run with `sh -c`, a 10 s time limit,
  outside the session (unsupervised, not recorded as a change), as root,
  in the session's network namespace. Exit 0 passes.
- `--checks LIST` picks the built-ins (`--checks none` turns them off).

Each run is a `check` line in `try.jsonl` (name, exit, duration, the
first 4 KiB of output). Scenarios `try-check-fail` (the nginx example
with `hostgraph-testpkgd` instead of nginx) and `try-check-ssh` (sshd on
a test port in the namespace, made to fail `sshd -t`).

### 7. Crash tests, part 3a

Extend `test/crash/rollback-crash.sh` (sysrq b, as in phase 2):

- a crash inside the confirmation window: the boot unit rolls the `try`
  back before `sysinit.target`, and the host is identical to an
  unattended rollback that did not crash;
- a crash during the unattended rollback: resumed at boot, identical;
- a crash between the armed marker and the session's first change.

Same counts as phase 2 per target (each failpoint once, 20 random,
3 without the binary).

### 8. The 3a Goal on the matrix (risky)

`test/goal/try-lockout.sh` from the driver, in the style of
`test/goal/lockout.sh`: the safety net is armed, a `try --confirm 3m`
session over SSH runs `ufw default deny incoming && ufw --force enable`,
then `exit`. The driver then checks that a new connection fails, that
it works again after the deadline without anyone touching the host,
that `/etc/ufw` hashes match the ones before, and that `list` says
`expired`. A second run confirms from a new connection, and the state
stays. A third run reboots the machine inside the window (`systemctl
reboot` from the driver's first connection); after the boot, SSH works
and the transaction is rolled back. A fourth runs `iptables -P INPUT
DROP` in a shell `try`, cutting the driver's own connection silently;
the idle limit rolls it back. First on hg-deb13 at an agreed time
with the maintainer at the console, then the other three targets.

### 9. Docs for 3a

`docs/try.md` (new: commands, the deadline, the watcher, the checks,
confirmation, unattended rollback, what it cannot see, how to
disarm by hand: remove the marker, stop the unit), `docs/events.md`
(`try.jsonl`, meta.json `try`, `unattended`, `taken_by`),
`docs/rollback.md` (unattended, leftovers, the boot unit's copy),
`README.md` and `docs/guide.md` (checked against real output),
`CLAUDE.md` (listed at the end), HANDOFF.

### Done when (3a)

- `test/remote.sh all` passes on all four targets with clean leak checks,
  including every scenario of 3a. The leak check also covers
  `/var/lib/hostgraph/armed`, the transient units and the backstop
  timer.
- The 3a Goal (step 8) works on all four targets: the lockout rolls back
  by itself, a confirmation keeps the change, a reboot inside the window
  rolls back at boot, a silently cut connection is rolled back by the
  idle limit. How long sshd takes to notice a silent peer is in
  `docs/notes.md`. Times from the deadline to a working SSH
  connection are recorded.
- Crash tests part 3a pass on all four targets.
- The cost of `try` over `trace` is measured (watcher start, checks)
  and recorded in `docs/notes.md`.
- Docs as in step 9.

## Part 3b: blame and the deferred work

### 10. `hostgraph blame`

(D21.)

```
hostgraph blame PATH [--all] [--json] [--state-dir DIR]
hostgraph blame --sysctl KEY
```

- It reads every transaction's `events.jsonl`, `meta.json` and (for
  `try`) `try.jsonl`. No index and no database. A byte prefilter skips
  lines that cannot name the path, then the matching transactions are
  replayed with the rollback model (`src/rollback/model.zig`).
- It follows the object, not the path: a rename into or out of PATH
  names the earlier name ("as nginx.conf.dpkg-new"). A rollback that put
  back an original is listed as one ("put back by rollback 7a8b9c of
  a1b2c3").
- Every kind of event on the path: changes, `external` (with its
  attribution or reason), record-only, `uncaptured` (with the reason).
- The last line compares the live path with the newest `final`:
  unchanged since that transaction, or changed after it by no recorded
  session (its ctime).
- `--sysctl KEY` does the same for a kernel parameter: the transactions
  whose `sysctl` events wrote it and whose snapshots saw it change.
- Pure code in `src/view/blame.zig` with unit tests; `--json` as `show`.

Measure the scan on a state dir with 500 transactions (the e2e suite
twice plus apt runs). Target: under 1 s warm. An index (a derived cache,
deletable) only if that fails, and only after asking.

Scenario `blame`: create, edit, rename, a rollback, a chain, an outside
change, a record-only path, a sysctl key.

### 11. `show` for people (the demo's list)

(D22.)

- **Summary first.** `show TX` prints the header, packages, units,
  sysctl, network, outside changes, then the file changes as counts per
  class and top directory, with the 10 changed `system` paths
  first. Whole: `show TX --files` (today's list) and `--tree` (as
  today). The nginx session of the demo must fit 24 rows at 80 columns.
- **sysctl writes that changed nothing** (`sysctl --system` rewriting
  every key) are counted, not listed ("17 keys written with their
  current value"); `--all` lists them. Rollback is unchanged (it
  already writes only keys whose value differs).
- **`last`**: wherever a TX is accepted (`show`, `rollback`, `confirm`,
  `blame`'s filters), `last` is the newest session (never a rollback
  transaction). The rollback's header already names the full id it
  resolved to.

`show-list` and the README's outputs change with it.

### 12. Network rollback of a crashed session (deferred item 2)

For `try`, step 5's watcher takes the end snapshot. For a plain session
whose supervisor died (no `net/after.txt`), D18:

- The firewall tables the session's log names (`net` events with
  `nf_tables` `tables`, legacy replaces with their table) are put back
  to `net/before.txt` whole. Under `--force` only for a user-run
  rollback, always for an unattended one. Each is reported as "the end
  state is not known: put back to the start; what others changed in it
  since is lost (saved in undo)".
- Routes, addresses and links stay reported, not put back (the log has
  no object identity for them).
- Same in `rollback.sh`.

Scenario `rb-net-crashed` (a namespace; `kill -9` of the supervisor after
an nft commit and a route change).

### 13. The session's snapshots in parallel (deferred item 3)

`trace -- true` costs 141–165 ms, mostly six snapshots in sequence.
Take each end's units, sysctl and network snapshots concurrently. That
means threads or forked workers: measure both, and keep the supervisor's
notification loop free while they run. Record before and after on the
four targets.

### 14. One barrier per removed tree (deferred item 4)

Order the removal of a tree the session created and that goes entirely:
its files, then its directories bottom-up, one level per batch. That
cuts the `syncfs` barriers to the tree's depth. Measure the apache2
rollback on hg-deb13 (10.9 s, 9.3 s of it barriers) and hg-u24, before
and after. This changes the plan order, so it needs the crash tests
again (step 17).

### 15. `final` beneath a later-renamed directory (deferred item 7)

At session end, find the end path of a directory whose ancestor was
renamed after its last touch by replaying the ancestors' later renames,
and record its `final` there. That changes capture and the crash
workload's expected counts (`no_final`, `no_final_to` in
`test/crash/workload.py`). Crash tests again (step 17).

### 16. Conflict wording (deferred item 6)

"CONFLICT, cannot be forced: depends on the conflict at …" becomes
"follows the conflict at …" when `--force` would run it after its root
is forced, in the binary and in `rollback.sh`. The scenarios that grep
for it and `docs/rollback.md` change with it.

### 17. Crash tests part 3b, matrix

After steps 14 and 15, the full crash test and `CRASH_TO=1` on all four
targets, plus step 7's `try` cases. `test/remote.sh all`.

### 18. Docs and release

Docs as in step 9 for 3b (`docs/blame.md` or a section of the guide,
`docs/events.md` for `final` beneath renamed directories), the README's
status lists, HANDOFF. Then the release that closes 3a and 3b (D23):
tag, `scripts/release.sh`, the GitHub release, all by the maintainer or
with their OK.

### Done when (3b)

- `test/remote.sh all` passes on all four targets with clean leak checks,
  including every scenario of 3a and 3b.
- Crash tests part 3b pass on all four targets (same counts as phase 2,
  plus the `try` cases).
- `blame` meets its target on the 500-transaction state dir, or the
  measurements and a proposal are in `docs/notes.md`.
- The apache2 rollback on hg-deb13 and `trace -- true` are measured
  before and after steps 13 and 14.
- The demo's nginx session's `show` fits 24 rows; the README's outputs
  are real.
- Docs as in step 18; HANDOFF rewritten.

## Part 3c: kernel modules, mounts, tc (deferred item 8; scope: D23)

### 19. Measure first

On each target: what `/proc/modules` (and `/sys/module/*/parameters`),
`/proc/self/mountinfo` and `tc -j qdisc|class|filter show` cost to
snapshot, and what an apt run, a `docker` start and a `mount` of a test
image add. Proposal in `docs/notes.md`, with the numbers, before code.

### 20. Capture and snapshots

- Notify `init_module`, `finit_module`, `delete_module` (attribution
  events, like `net`), and the mount family: `mount`, `umount2`,
  `fsmount`, `move_mount`, `open_tree`, `mount_setattr`, `fsconfig`.
  Today none of these is notified. Every new notified syscall gets an
  e2e scenario and a measured cost (CLAUDE.md). Anything newer than
  5.15 is detected at runtime.
- tc changes already arrive as `net` events (netlink route); add `tc` to
  the network snapshot (`net/*.txt`), per link.
- Modules the kernel autoloads for the session (an nft expression, a
  filesystem) are in the snapshots' diff and attributed to the session's
  step by time, like D6.

### 21. Rollback

- Modules the session loaded: `modprobe -r` after the network and file
  steps when nothing uses them (refcount 0), else reported. Modules it
  removed: loaded again with their parameters, before the network steps
  (a firewall may need them).
- Mounts the session added: unmounted after the file steps beneath them
  (those steps need the mount). If the mount is busy, it is a conflict;
  the rollback never forces a lazy unmount. Mounts it removed: mounted
  again from the snapshot (source, type, options) before the file steps,
  only in the session's boot. Persistent ones come back through
  `/etc/fstab`, which is a file.
- tc: with the network (Network, as one more object kind), only in the
  session's boot.
- `not_covered_cmds` (`src/rollback/model.zig`) shrinks accordingly; what
  is still not covered stays listed.
- `rollback.sh` mirrors it (`modprobe`, `mount`, `umount`, `tc`).

Scenarios on test-only objects: `rb-module` (a module no target loads by
default, e.g. `nlmon` or `dummy`, checked on each), `rb-mount` (a loop
image and a tmpfs under `/var/tmp/hg-e2e`), `rb-tc` (qdiscs on a dummy
link in a namespace).

### Done when (3c)

Matrix and crash tests as in 3b, with modules, mounts and tc in the
crash workload; numbers in `docs/notes.md`; docs; the README moves them
out of Limits.

## Code layout (proposal)

```
src/cmd/try.zig          try (supervise + arm), confirm, _watch
src/try/arm.zig          armed markers: write (durable), read, remove; one-at-a-time rule
src/try/watch.zig        the watcher: pidfd, clock (CLOCK_BOOTTIME), wall, expiry, end snapshots
src/try/units.zig        systemd-run arguments, the backstop timer and service (text)
src/try/record.zig       try.jsonl writer and reader
src/try/login.zig        the confirming login: sshd ancestor, SSH_CONNECTION, start time
src/check/check.zig      check runner: built-ins (ssh, units), --check CMD, limits, results
src/rollback/unattended.zig  D17 policy over a plan (pure, unit-tested)
src/rollback/leftover.zig    stop the session's leftover processes (signal, cgroup.kill)
src/view/blame.zig       pure: transactions -> a path's history
src/cmd/blame.zig        blame: read transactions, prefilter, render
src/kstate/modules.zig   3c: module snapshots, diff, plan
src/kstate/mounts.zig    3c: mountinfo snapshots, diff, plan
src/net/tc.zig           3c: tc snapshot part and actions
```

## Decisions to make

Each one is a question with a recommendation. Numbering continues from
phase 2 (D1–D11), because the docs cite decisions by number.

- **D12. Command surface.** `try --confirm DUR [-- CMD]` with a shell
  when there is no CMD, and `confirm [TX]` to accept.
  Alternatives: `begin --confirm`; `commit` instead of `confirm` (MCP's
  word in phase 5).
  *Recommendation:* `try` only, with no `--confirm` on `begin` or
  `trace`: one entry point with one set of rules. The verb is
  `confirm`, because it matches the flag and the prompt text; phase 5's
  MCP `commit` can map to it.

- **D13. When the clock starts, and connections that die silently.**
  A hangup does not reliably reach the shell: a silently dropped
  connection may stay open for minutes or hours (step 5, to be
  measured). Options:
  - (a) the clock starts at the session's end;
  - (b) (a) plus deadlines that need no hangup: an idle limit for
    shells (no line typed for `--idle`, default 10m, warned 60 s ahead
    in the terminal), and a maximum duration from the start for `try
    -- CMD` (default 1h);
  - (c) a deadline from the start only;
  - (d) the watcher judges the operator's connection (TCP state of the
    login's socket, pending output): it sees nothing on an idle
    prompt, so it is not enough alone.

  *Recommendation:* (b), with the measurement of step 5 deciding the
  defaults. Open: does the idle limit annoy more than it protects?
  Someone reading a man page in another window for 10 minutes gets a
  warning, and a rollback if they ignore it.

- **D14. Who enforces the deadline** (touches invariants 1 and 5).
  - The armed marker is durable before the session's first change. This
    is a new write-ahead clause for invariant 1.
  - A transient watcher service per `try` runs outside the login scope
    and in the session's network namespace.
  - A backstop timer covers a watcher that is gone.
  - The boot unit rolls back any armed transaction at boot.
  - A deadline that survives a planned reboot (`--across-reboot`) waits
    for phase 6.

  The alternatives each lose a case:
  - The supervisor alone holds the deadline: it is lost with the
    supervisor.
  - A persistent timer alone: no end snapshots after a crash.
  - Nothing at boot: a locked-out operator who resets the machine stays
    locked out.

  *Recommendation:* all four, as in step 5.

- **D15. What a confirmation proves.** The lockout Goal showed that the
  existing connection survives a deny rule, and the host cannot test
  inbound SSH through its own firewall (loopback skips it). The options:
  - (a) any confirmation;
  - (b) only from a login newer than the change;
  - (c) an outside prober (a second machine runs `hostgraph` or `ssh`
    against the host);
  - (d) user `--check` commands that reach out (a monitoring URL).

  *Recommendation:* (b) by default, with `--from-any` as a recorded
  override. (d) always available. (c) only in the test harness
  (the driver) for now; a real prober is a later question.

- **D16. Health checks.** Built-ins `ssh` and `units`, plus `--check
  CMD`. They run at the end, every 10 s, and at confirm; 3 failures in
  a row roll back. Checks run unsupervised, as root.
  *Recommendation:* as in step 6. No HTTP or TCP built-ins (`--check
  'curl ...'` covers them). Config validators (`nginx -t`) wait for
  phase 4. Open: should a check failing *at the session's end* (the
  person is often still at the terminal) roll back at once, or wait for
  the third failure like the rest? Recommended: the same rule
  everywhere.

- **D17. Unattended conflict policy** (changes D4 for unattended runs).
  Already decided with the maintainer in phase 2 (`docs/notes.md` ->
  Deferred to phase 3): an unattended rollback skips conflicts and
  reports them, and network and firewall steps are never blocked by
  conflicts elsewhere. **New here, to decide:**
  - access objects (network state and the access files of step 4,
    `/etc/passwd` and `shadow` included) are *forced*, not skipped;
  - a package database conflict skips the package part instead of
    stopping everything;
  - the order is not changed; unit stops get a time limit.
  *Recommendation:* as in step 4. The access file list is part of the
  decision. Should `/etc/netplan`, `/etc/network/interfaces` and
  `/etc/systemd/network` be on it? Recommended yes: after a reboot,
  access comes from those files.

- **D18. Network of a crashed plain session.** The notes list two
  candidates:
  - a live snapshot at rollback start stands in for the end;
  - the firewall goes back to `net/before.txt`.

  *Recommendation:* for `try`, neither: the watcher takes the real end
  snapshot. For plain sessions, the tables the log names go back to the
  start whole, under `--force` (user-run) or always (unattended).
  Routes, addresses and links stay reported. The live-snapshot
  candidate would attribute everything changed since (docker,
  fail2ban) to the session.

- **D19. Where `try`'s record lives.** Appending `armed` or `confirmed`
  events to `events.jsonl` after its `final` events would reopen a
  closed log. Hence a separate `try.jsonl` (same conventions), plus a
  `meta.json` summary.
  *Recommendation:* `try.jsonl`. It is still an event log, so the rule
  "every feature reads events" holds.

- **D20. Leftover processes.** Rollback stops what the session left in
  its cgroup by default: listed in the plan, SIGTERM, 10 s, then
  `cgroup.kill`. Units are already stopped without a flag, and a
  leftover may be running code the rollback is about to remove.
  Alternative: only with `--stop-processes`.
  *Recommendation:* by default, listed in the dry run.

- **D21. `blame`'s scope and cost.**
  - Paths and sysctl keys.
  - Following objects through renames and rollbacks.
  - A full scan with a byte prefilter, no index.

  Units, packages and network objects are left to `show` for now.
  *Recommendation:* as in step 10, with an index only after measuring
  and asking.

- **D22. `show`'s default.** Today `show TX` lists every path (114 lines
  for the demo's nginx session).
  *Recommendation:* the summary becomes the default and `--files` gives
  the full list. It is an alpha, and the README and guide outputs
  change with it. `last` means the newest session, accepted everywhere
  a TX is.

- **D23. Scope and release.**
  - Item 8 (modules, mounts, tc) and item 9 (leftover processes) are in
    the notes' phase 3 list, but the README lists them under "Later".
  - The roadmap row says phase 3 ends in the "first public release", yet
    v0.1.0-alpha.1 is tagged (not yet pushed).
  - Docker containers are an open question.

  *Recommendation:*
  - Item 9 goes in 3a, because `try` needs it.
  - Item 8 becomes part 3c, still phase 3, released separately so it
    does not hold back `try`.
  - The README's "Coming next" gains 3a and 3b, and 3c moves there from
    "Later".
  - Release v0.2.0 at the end of 3b and v0.3.0 at the end of 3c. The
    roadmap row's "First public release" becomes "first release with
    `try`".
  - Containers: report only. A step that ran `docker run|start|compose
    up` or `podman run` is listed as not covered (`not_covered_cmds`);
    their rollback is not in phase 3.

## Risky work: approvals and console slots

Agreed time, with the maintainer at the provider's console, safety net
armed (`docs/notes.md`, network test safety net):

- Step 1's lockout run with SSH cut.
- Step 8, the 3a Goal: it cuts SSH by design, on every target (hg-deb13
  first). The reboot-in-window run reboots each machine; if the boot
  unit fails there, the machine may come up without SSH.
- Step 6's `try-check-ssh` runs a second sshd in a namespace and never
  touches the host's sshd. Any test that touched the real sshd would
  need a slot; none is planned.

Approval before running (crashes the machines; no slot needed unless
the maintainer wants one):

- The sysrq crash tests: step 1 (three targets), step 7 (try cases),
  step 17 (after the plan-order and capture changes).

Approval before landing (no machine risk):

- D14's write-ahead clause (invariant 1) and the watcher's recovery
  path (invariant 5); D17's change to D4; the event schema
  (`try.jsonl`, `taken_by`, `unattended`, `final` beneath renamed
  directories); `CLAUDE.md`'s edits listed below.
- New units installed on the hosts (`hostgraph-try-*.service`
  transient, `hostgraph-try.timer`), and any `provision.sh` change
  (none expected beyond `curl` for the check scenarios, if missing).

3c (when it starts): module unload and mount tests on the matrix hosts
use test-only modules and test images under `/var/tmp/hg-e2e`; tc only
on dummy links in a namespace. First runs on hg-deb13 at an agreed time
(a wrong `modprobe -r` or `umount` can take the machine down).

Outward-facing, maintainer only: push, tags, GitHub releases.

## `CLAUDE.md` changes this phase will need (not made yet)

- Roadmap row 3: `try --confirm`, unattended rollback, health checks,
  `blame`, plus the deferred items; the release wording (D23).
- Invariant 1: the armed marker is durable before the session's first
  change (D14). Invariant 5: unattended rollbacks and armed markers at
  boot. Invariant 10: `/var/lib/hostgraph/bin` and `armed/`.
- Phase 2 direction / a new "Phase 3 direction" section: D17's policy,
  D18, D20.
- Transaction directory: `try.jsonl`; `/var/lib/hostgraph/armed/`,
  `/var/lib/hostgraph/bin/`.
- Event model: `final` beneath renamed directories (step 15),
  `taken_by` on snapshots.
- Code layout and Commands: `try`, `confirm`, `blame`, `recover --armed`,
  the new scripts.
- Pitfalls, likely: `KillUserProcesses`, `systemd-run` in a network
  namespace, `CLOCK_BOOTTIME` vs wall time for deadlines (verify each).

## Report back

For each part:

- what works, with the matrix table and the crash test table;
- for 3a: real transcripts of the Goal (confirmed, expired, check
  failed, reboot), the time from the deadline to a working SSH
  connection per target, the cost of `try` over `trace`;
- for 3b: `blame`'s scan time, the apache2 rollback and `trace -- true`
  before and after steps 13 and 14;
- for 3c: the snapshot costs and the proposal;
- what surprised you: systemd (transient units, timers, logind),
  sshd, kernels, dpkg;
- anything in `CLAUDE.md` that is now wrong.
