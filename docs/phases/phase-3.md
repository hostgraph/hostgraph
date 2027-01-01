# Phase 3: try, confirm, health checks, blame

Read `CLAUDE.md` and `docs/HANDOFF.md` first. Phase 2 put the host back
when a person asked. Phase 3 does it when no one can: a change made with
`hostgraph try --confirm 5m` rolls back unless someone confirms it in
time from a new SSH login, or when a health check keeps failing. That
includes the case the project exists for: the change cut the SSH
connection. Phase 3 also adds `hostgraph blame`, and it closes what
phase 2 deferred (`docs/notes.md` -> Deferred to phase 3, items 1–7 and
9; item 8, kernel modules, mounts and tc, is not in this phase).

The unattended path is held to the same standard as the attended one:
an unattended rollback that is unsure says why, in the journal and on
the console, and never guesses. What differs is what comes first:
**getting the operator back in comes before completeness** (phase 2, D4
and the deferred list), so conflicts are handled differently (D17).

The phase has two parts, each with its own "Done when":

- **3a, try and confirm**: the deadline and who enforces it, detecting
  a lost connection, unattended rollback, health checks, leftover
  processes, the boot unit's own binary. It is the promise in the
  README's "Coming next".
- **3b, blame and the deferred work**: a closed connection under sudo,
  network rollback of crashed sessions, restarts in the dry run, the
  `show` changes the demo asked for, `blame`, crash tests part 3,
  release v0.2.0 (the scope: Part 3b).

3b starts after 3a is done and reviewed.

Out of scope:
- `dry` mode and config validators (`nginx -t`, `sshd -t` as a plan
  check: phase 4);
- agents, policies and MCP (phase 5);
- kernel and boot changes, and a deadline that survives a planned
  reboot (phase 6);
- host-wide recording (phase 7);
- kernel modules, mounts and tc qdiscs: not in the roadmap row. The
  proposal is in `docs/notes.md` -> Kernel modules, mounts and tc;
- containers that dockerd starts (D23).

If one of these looks necessary, write it down in `docs/notes.md` and
ask.

**Status: draft; step 1 approved and running.** Decided by the
maintainer at the first two reviews:
- approved: D12, D18, D19, D20, D21, D22;
- approved with changes, worked in below: D15 and D16;
- decided: D23.

The second review settled the loss-clock rule (D13), the start timeout
of the boot unit (D14), the firewall's configuration in the access
table and the last-change rule for confirmation (D15). Open until
step 1's numbers: the rest of D13 (whether to adopt (e), the idle
default), D14, and D17's remaining details. Phase
2's D1–D11 stand. D17 changes D4 for unattended rollbacks only, and D14
adds a write-ahead rule, so neither lands without the maintainer's OK.

**Review stops.** Stop and report:
- after step 1: the baseline runs and the four spikes, whose numbers
  decide D13, D14 and D17 (done, accepted);
- after step 5's first half: the boot split (early and late parts,
  marks, limits, the forcing rule, `rollback.sh` late), phase 2's
  resumes moved onto it (its own commit), the two boot scenarios,
  `test/remote.sh all` and the rollback crash test on hg-deb13. The
  watcher, `try`, `confirm` and the loss signals come after the OK;
- after step 6: real output of `try` confirmed, expired, cut off
  silently and failing a check, on hg-sandbox, in a network namespace;
- after the first run of the 3a lockout Goal (step 8, on hg-deb13
  only).

Continue after the maintainer's OK.

## Goal

The sessions below are **proposed output**, written for this spec; none
of it has run. Step 8 replaces them with real output, as phase 2 did.
Times are local (CET); txids are UTC.

### 3a

A change confirmed from a new connection:

```
$ ssh root@web1
# hostgraph try --confirm 5m -- apt-get install -y nginx
hostgraph: checks before the session: ssh, units: passed.
hostgraph: session 20270111T101502.114Z-a1b2c3 started (short id a1b2c3).
hostgraph: when it ends, confirm it within 5m from a new SSH login, or it is rolled back.
...
hostgraph: session a1b2c3 ended: 1 step with changes, 16 originals saved.
hostgraph: checks passed: ssh, units.
hostgraph: a1b2c3 rolls back at 11:21:41 unless confirmed. From a NEW SSH login, run:
hostgraph:   hostgraph confirm a1b2c3

$ ssh root@web1                       # a second connection: this is the test
# hostgraph confirm a1b2c3
hostgraph: checks passed: ssh, units.
hostgraph: a1b2c3 confirmed (SSH login from 203.0.113.7, newer than the change).
hostgraph: it stays as it is; 'hostgraph rollback a1b2c3' still undoes it.
```

From the old connection, from the host itself, or over a ControlMaster
connection opened before the change, `confirm` refuses and says why
(D15).

The lockout, over SSH:

```
# hostgraph try --confirm 3m
hostgraph: checks before the session: ssh, units: passed.
hostgraph: session 20270111T102230.008Z-c4d5e6 started (short id c4d5e6).
hostgraph: when it ends, confirm it within 3m from a new SSH login, or it is rolled back.
[hgr c4d5e6] # ufw default deny incoming && ufw --force enable
[hgr c4d5e6] # exit
hostgraph: session c4d5e6 ended: 1 step with changes, 3 originals saved.
hostgraph: checks passed: ssh, units.
hostgraph: c4d5e6 rolls back at 11:26:02 unless confirmed. From a NEW SSH login, run:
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

sshd may not notice a silent peer for a long time (spike 1a measures
it). Hostgraph notices it itself, by one of the signals of step 5
(D13): here the idle limit, since the shell is at its prompt. That
starts the clock and ends nothing; had the connection come back before
the deadline, the clock would have been cancelled. Three minutes later
the unattended rollback ends the session and rolls it back, and a new
connection works.

A health check fails before the deadline:

```
# hostgraph try --confirm 10m --check 'curl -fsS http://localhost/' -- \
    sh -c "sed -i 's/listen 80/listen 8080/' /etc/nginx/sites-enabled/default && systemctl reload nginx"
hostgraph: checks before the session: ssh, units, curl -fsS http://localhost/: passed.
...
hostgraph: session e7f8a9 ended: 1 step with changes, 1 original saved.
hostgraph: check failed: curl -fsS http://localhost/ (exit 7), 1 of 3
hostgraph: check failed: curl -fsS http://localhost/ (exit 7), 3 of 3: rolling back e7f8a9 (unattended)
rolled back e7f8a9: 2 steps done, 0 already done, 0 skipped, 0 failed; 1 path verified
  units: reloaded nginx.service (a restored file belongs to it)
```

Afterwards nginx listens on 80 again. If the machine reboots while a
transaction waits for its confirmation, the boot unit rolls it back,
the parts that need access first (spike 1b decides the split). The
reboot can be a crash, a power loss, or the operator power-cycling a
locked-out machine from the provider's panel.

### 3b

Real output (hg-sandbox; nginx installed in one session, edited in a second,
that one rolled back; older rows left out):

```
# hostgraph blame /etc/nginx/nginx.conf
/etc/nginx/nginx.conf
2026-12-27 06:25 UTC  ca576c  root  changed
    rollback b06dff
2026-12-27 06:25 UTC  b06dff  root  changed by sed
    step 1: sed -i 's/worker_connections 768/worker_connections 65535/' /etc/nginx/nginx.conf
2026-12-27 06:25 UTC  46cd6a  root  created by dpkg
    step 1: apt-get install -y nginx
now: as left by ca576c
```

Newest first, one row per step that changed the path: when, the transaction,
the person, what happened and by which process; then the typed line or the
command, or for a rollback what it rolled back. The last line compares the file
now with what the newest of them left. Changes outside a session that its risk
zone noticed have a row with the reason.

`hostgraph show last` is the newest session; `show` starts with a
summary that fits a 24-row terminal, the prompt included (D22). Real output
(hg-sandbox; the tutorial's session, `docs/guide.md`):

```
# hostgraph show last
session  20261227T035346.641Z-2c2323  shell, finished (exit), status 1
user     root
host     ..., Ubuntu 26.04.1 LTS, kernel 7.0.0-38-generic
command  bash --rcfile …/shellrc -i
started  2026-12-27 03:53:46 UTC, ran 5.9s
changes  166 paths in 5 steps, 44 originals saved, 1 checkpoint
packages 2 installed (nginx 1.28.3-2ubuntu1.16, nginx-common 1.28.3-2ubuntu1.16)
units    nginx.service failed enabled
sysctl   kernel.core_pattern "|/usr/share/ap…s -c%c -d%d -P%P -u%u -..." → core,
         net.core.somaxconn 4096 → 65535
         32 keys written with their current value (--all)
  M  /var/lib/update-notifier/updates-available  +2 -1 lines
  +  /etc/nginx/nginx.conf  new, 84 lines
  +  /etc/sysctl.d/99-tuning.conf  new, 1 line
  +  /var/lib/nginx/body  new dir
  +  /var/lib/nginx/fastcgi  new dir
  +  /var/lib/nginx/proxy  new dir
  +  /var/lib/nginx/scgi  new dir
  +  /var/lib/nginx/uwsgi  new dir
files    63 new, 2 changed: 34 in /etc, 22 in /usr, 9 in /var
others   dpkg-db 25 in /var, log 5 in /var, runtime 5 (3 in /var; 2 in /run),
         cache 32 in /var
hostgraph show 2c2323 --files: every path, --tree: by command, --all: all
```

## Part 3a: try and confirm

### 1. Phase 2's open runs and four spikes (no product code)

Test scripts only (`test/spike/*.sh`, kept in the repository); nothing
in `src/`. A failure in the runs is fixed before anything else. The
spikes' numbers and proposals go to `docs/notes.md`, and the review
stop after this step decides D13, D14 and D17's remaining details on
them.

**Runs.** These ran only on part of the matrix after the last capture
and plan changes.

- `test/remote.sh all` on the current HEAD (the last full run predates
  `--version`; HANDOFF says so).
- The crash test, full and `CRASH_TO=1`, on hg-u24@default,
  hg-u24@5.15 and hg-deb13. Since the directory rule (a created
  directory stays at its final name) and the daemon-entries change, it
  has run only on hg-sandbox. Sysrq crashes: approval as in phase 2.
- The lockout run with SSH really cut, showing that a table added
  outside the session survives on a real host (HANDOFF Next). Agreed
  time, the maintainer available to reboot from the panel.

**Spike 1a: sshd and a silent peer (for D13 and D15).** On every
target, in a network namespace. A second sshd runs in the namespace,
on a test port, with the target's own `sshd_config` and drop-ins; the
client runs in the host namespace, across a veth. Nothing touches the
host's sshd or network.

- *Survey:*
  - the OpenSSH version;
  - the per-connection process: its name (`sshd` up to 9.7,
    `sshd-session` from 9.8, `sshd: root@pts/0`, ...) and its place
    between the listener and the shell;
  - where a new channel over a ControlMaster connection lands;
  - `sshd -T`'s `clientaliveinterval`, `clientalivecountmax` and
    `tcpkeepalive`, and the kernel's `tcp_keepalive_*` and
    `tcp_retries2`;
  - whether `ssh.socket` activation is on, and whether a generator
    derives its port from `sshd_config` (Ubuntu 24.04+: verify).
- *Timing:* after an nft rule in the namespace drops the client's
  packets both ways, how long until sshd closes the connection and the
  shell gets SIGHUP:
  - at an idle prompt;
  - with output pending (`while sleep 1; do date; done`).

  Cap 150 min per case; the targets run in parallel.
- *Signals for option (d):* the login socket's `TCP_INFO`
  (`tcpi_unacked`, `tcpi_last_ack_recv`, `tcpi_retransmits`,
  `tcpi_backoff`), read every 5 s through `sock_diag`, from outside
  sshd, in both cases. Report how soon "unacked output, no ACK for N s"
  is certain, and whether it ever fires on a healthy but slow link
  (`tc netem` delay and loss on the veth).
- *Option (e):* `pidfd_getfd` of the login socket, then
  `SO_KEEPALIVE`, `TCP_KEEPIDLE` 30, `TCP_KEEPINTVL` 10 and a *high*
  `TCP_KEEPCNT` (127, the maximum). The signal is the unanswered probe
  count read from `TCP_INFO` (`tcpi_probes`), never the kernel's reset,
  so a loss does not close the connection (step 5). Report:
  - the time to "3 probes unanswered" at an idle prompt and during a
    silent command, and that the count goes back to 0 when the peer
    answers again;
  - when the kernel itself resets (about 30 + 127 × 10 s), and whether
    stretching `TCP_KEEPINTVL` on the watcher's copy after a loss keeps
    that reset beyond any deadline;
  - that nothing changes on a healthy connection;
  - that the old values can be read first and put back;
  - whether `pidfd_getfd` works on each target's `ptrace_scope` (1 on
    Ubuntu, 0 on Debian) and fails cleanly with 3.
- *Short outages on a healthy link:* the client's packets dropped for
  60 s and for 5 min, then let through again, with a command running
  (output, and silent). What (d) and (e) report during and after, that
  the connection survives, and that the command is untouched.

**Spike 1b: a fresh rollback at boot, and a boot unit that cannot hang
(for D14, D17).** Today the boot unit only *resumes* rollbacks; an armed
`try` at boot needs a fresh one. And today the boot unit has no start
timeout: a hung rollback would block the boot for good. First on
hg-deb13 (hg-sandbox was busy with spike 1a's idle case when 1b was
ready), then the other targets. Each reboot follows a stop and the
maintainer's "go" for that run on that machine; the safety net is armed
first. Each run is one-shot, so that a power cycle from the panel
always recovers (Risky work): the spike unit removes its arm file,
synced, before it starts the rollback; the late unit acts only in that
same boot; while a run is prepared, a drop-in bounds
`hostgraph-recover.service` to 180 s too (phase 2's
`TimeoutStartSec=infinity` would hang every boot again if the resume
hangs).

- A session changes a file in `/etc/hostgraph-test/`, an
  `/etc/sysctl.d` file and an `/etc/ssh/sshd_config.d` file that sets
  nothing the host uses (a comment). It also installs
  `hostgraph-testpkgd`, whose postinst starts its unit, and a package
  whose rollback needs the `.deb` reinstall.
- A spike unit, ordered as `hostgraph-recover.service` (before
  `sysinit.target`, no default dependencies) but with
  `TimeoutStartSec=180`, runs `hostgraph rollback TX --skip-conflicts -v`
  at the next boot. Today's binary has no "late part" mode, so the
  spike observes each part at boot and proposes the split; it does not
  run one.
- Record which parts work there: files, the dpkg database as files,
  the `.deb` reinstall (its maintainer scripts call `systemctl` and
  `deb-systemd-invoke`), and the unit actions. A stop or `daemon-reload`
  may work; a `systemctl start` of a unit ordered after
  `sysinit.target` waits for a job that waits for us. Record also what
  `--no-block` changes, and the boot's delay.
- **A hang on purpose.** In a second run, the spike unit's wrapper
  sends SIGSTOP to the rollback once its pending marker exists. At
  `TimeoutStartSec` systemd kills it, and the boot must go on. After
  `multi-user.target`, a second spike unit runs `hostgraph recover`,
  which must finish the rollback from its WAL. Record the boot's delay,
  what the services that started in between saw (a half-restored
  `/etc`), and the recovered end state against an uninterrupted
  rollback.
- Propose the split and the production timeout (step 5, Reboot while
  armed). The expectation, to be confirmed: files early (the access
  files, firewall and network configuration, `sysctl.d`), before
  networking and sshd; packages and unit actions late. Propose also
  what the late part does when the early part had conflicts.
- **Putting the machine back after each run**, in this order:
  1. if the boot left the rollback pending, `hostgraph recover`;
  2. if `dpkg --audit` is not empty (the 180 s timeout can kill the
     `.deb` reinstall mid-way), `dpkg --configure -a`, then `apt-get -f
     install`;
  3. purge the test packages, remove the spike units (then
     `daemon-reload`), `/etc/hostgraph-test/spike1b` and the state dir;
  4. `dpkg --audit` must be empty, and `test/e2e/fingerprint.sh` must
     equal its output before the session (the leak check). Both are
     printed at the end of every run.

  If the machine cannot be made clean, stop and tell the maintainer;
  it is then recreated and provisioned (cattle).

**Spike 1c: the watcher's unit (for D14).** On every target (systemd
255, 257, 259):
- `systemd-run --unit hostgraph-spike-<n>` with
  `-p NetworkNamespacePath=/run/netns/X` and `-p Restart=on-failure`:
  it runs in the namespace (`ip -j addr`), and it restarts after
  `kill -9`;
- it survives the end of the SSH login that started it, also with
  `KillUserProcesses=yes` (a logind drop-in, removed after);
- after `systemctl stop`, the unit name can be used again (transient
  units stay loaded when failed: `--collect` or `reset-failed`);
- `systemctl is-active` from the backstop sees it.

**Spike 1d: Hostgraph's own fixed paths (for D14).** Rollback leaves
only the session's state dir alone (`Model.underStateDir` in
`src/rollback/model.zig`). The state-dir guard follows `--state-dir`,
and `src/pathclass.zig` has no entry for `/var/lib/hostgraph`. So with
`--state-dir` elsewhere, `/var/lib/hostgraph/pending/` (and the new
`bin/` and `armed/`) are probably ordinary `system` paths: recorded,
copied and rolled back. The spike shows it with a session under
`--state-dir /var/tmp/hg-spike` that writes beneath each, then `show`
and `rollback --dry-run`. It then proposes a fixed rule, whatever the
state dir:
- `/var/lib/hostgraph/**` is guarded;
- it is never restored (invariant 10);
- it is record-only.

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
- `/var/lib/hostgraph/**` follows spike 1d's rule.
- `rollback.sh` stays the fallback when the copy is missing or does not
  run.

Scenario `recover-bin`: the binary that ran the rollback is deleted, a
pending rollback is finished by the unit's copy (not `rollback.sh`); an
older binary does not replace the copy; a session under another
`--state-dir` cannot write beneath `/var/lib/hostgraph`.

### 3. Rollback stops what the session left running (deferred item 9; D20)

Today a process the session left running (`nohup foo &`) keeps the
session open. The supervisor waits for the cgroup to empty
(`session.zig`, `leftover_pids`). A rollback then refuses: "still
running (pid N); end it first". An expired `try` must not be stuck
behind a stray `sleep`.

- A session whose root has exited and whose cgroup still holds
  processes can be rolled back. The plan lists them ("stop pid 1234
  `foo` (left running by step 3)"), and so does the dry run.
  - The rollback sends SIGTERM to the cgroup, waits up to 10 s, then
    `cgroup.kill` (5.14, below our floor).
  - The supervisor then ends the session normally (`final` events, end
    snapshots; `end_reason: leftovers_stopped`).
  - The rollback plans from the finished log.
- The stop is logged in the rollback transaction as an `exec` event, as
  unit actions are, before the signal. A resumed rollback sees that the
  session has ended and continues.
- A user-run rollback still refuses a session whose root still runs
  (an open shell). An unattended rollback (expiry, a failed check)
  stops the whole session: SIGHUP to the root first, then as above.
  Step 5's loss signals end only the root, as a real hangup does
  (step 5, The clock).
- **The cgroup a killed supervisor leaves** (`/sys/fs/cgroup/hostgraph/<txid>`,
  empty; `docs/notes.md` -> Known gaps, seen in spike 1b when systemd
  killed a rollback's supervised reinstall at the start timeout): the
  rollback of that session removes it (`rmdir`) once it treats the
  session as crashed; one that still holds processes is stopped as
  above first. Step 5 relies on it: after a `try` whose supervisor was
  killed, the unattended rollback (watcher, backstop or boot unit)
  does the same, and `try-crash` and step 7's crash test check that no
  `hostgraph/<txid>` cgroup is left (after a reboot there is none to
  remove).
- What is not in the cgroup is not touched: units (stopped by Units, as
  today), `systemd-run`, at and cron jobs. `docker run` containers are
  dockerd's (D23).

**How** (the plan of record for step 3):
- **Order.** The stop is logged in the rollback transaction before the
  signal, but the plan is made from the finished log, after it. So a
  rollback of a session with leftovers (root exited: `leftover_pids` in
  its `meta.json`, supervisor alive) first takes the lock, creates its
  rollback transaction (`kind` rollback, `status` running, `to_checkpoint`
  and the mode as given), writes its pending marker, logs the stop (an
  `exec` event, synced: `argv` `["stop", "<pid>", ...]`, the processes'
  names in the report), and only then signals. Once the session has
  ended it reads the session's meta, log, checkpoints and chain again and
  continues as a resume of that same rollback transaction (the existing
  resume path: every step conditional). A crash in between leaves a
  pending marker whose rollback has no plan step yet; `recover` resumes
  it from the session's finished log (the supervisor ends the session
  whether the rollback lives or not).
- **Signals by pidfd.** For each pid in the session cgroup's
  `cgroup.procs`: `pidfd_open`, then its `/proc/<pid>/cgroup` checked to
  be `hostgraph/<txid>`, then `pidfd_send_signal(SIGTERM)`; no raw pid is
  signalled. Then up to 10 s for `cgroup.events` `populated 0`, then
  `cgroup.kill` (by membership, no pid race).
- **How the supervisor learns why.** Its control socket admits only
  peers in the session cgroup, so the rollback writes
  `<session txdir>/stopped` (its rollback txid, synced) before the
  signal. At the end, the supervisor sets `end_reason`
  `leftovers_stopped` when the file is there. The rollback waits for the
  supervisor to exit (pidfd, up to 120 s: `final` events, snapshots,
  `rollback.sh`); a supervisor that does not exit by then ends this
  rollback (its marker removed, `interrupted`), nothing rolled back, and
  the refusal says so. The rollback transaction says `"planned": false`
  until its first plan: the run after the stop
  decides directory times as a first run does, `resumes` stays 0, and a
  refusal of that run (conflicts, dpkg running) ends the rollback with
  the stop (marker removed, `interrupted`, the refusal's exit code); a
  later `rollback` continues it.
- **Conflicts** are judged after the stop, from the finished log: a
  process still writing makes its files look changed after the session's
  last event until it is stopped (a check before the stop refused every
  such rollback in the first run of `rb-leftover-resume`). Conflicts in
  the default mode then exit 3; the report says the processes were
  stopped and the session ended, and that nothing else was changed.
- **`--dry-run` stops nothing.** It lists what would be stopped ("stop
  pid 1234 `foo` (left running by step 3)") and the plan from the
  unfinished log, and says that the plan is made again from the finished
  log after the stop.
- **A crashed supervisor's cgroup**: in the rollback, after its marker
  and before the first plan step, the same stop (logged) for anything
  still in `/sys/fs/cgroup/hostgraph/<txid>`, then `rmdir`.
- Failpoint `after-stop` (after the session ended, before the plan) for
  `rb-leftover-resume`.

Scenarios:
- `rb-leftover`: a background writer keeps writing until stopped; its
  writes are recorded and rolled back.
- `rb-leftover-resume`: a crash between the stop and the plan.

### 4. Unattended rollback (deferred item 1; D17)

`hostgraph rollback TX --unattended REASON`. REASON is `expired`,
`check-failed` or `boot`. The watcher and the boot unit use it; it is
documented, not meant for people. It differs from a user-run rollback
only where D17 says.

**Access objects** are one documented table: an `access` flag in
`src/pathclass.zig`, separate from the class (the class still decides
restore), listed in `docs/path-classes.md`. They are:
- the network objects the session changed: firewall, ipset, routes,
  addresses, links, the `net.*` keys;
- `/etc/ssh/**`;
- `/root/.ssh/authorized_keys*` and `/home/*/.ssh/authorized_keys*`.
  Other `AuthorizedKeysFile` locations from the effective config are
  not in the static table: a documented limit;
- `/etc/pam.d/**` and `/etc/security/**`;
- `/etc/passwd`, `shadow`, `group`, `gshadow`;
- `/etc/sudoers` and `/etc/sudoers.d/**`;
- `/etc/nologin`, `/etc/hosts.allow`, `/etc/hosts.deny`,
  `/etc/nsswitch.conf`;
- `/etc/netplan/**`, `/etc/network/interfaces`,
  `/etc/network/interfaces.d/**` and `/etc/systemd/network/**`;
- the firewall's own configuration, which the boot loads before the
  network: `/etc/ufw/**` (rules and ufw's `sysctl.conf`),
  `/etc/default/ufw`, `/etc/nftables.conf`, `/etc/nftables.d/**`,
  `/etc/iptables/**` (netfilter-persistent's `rules.v4`, `rules.v6`,
  `ipsets`);
- scripts run when a link comes up, which can load rules:
  `/etc/network/if-pre-up.d/**`, `/etc/network/if-up.d/**`,
  `/etc/networkd-dispatcher/**`;
- the units that load these at boot (`ufw.service`, `nftables.service`,
  `netfilter-persistent.service`), and the ssh units (`ssh.service`,
  `ssh.socket`), with their drop-ins and links;
- `/etc/sysctl.conf` and `/etc/sysctl.d/**` (`net.*` keys decide access
  after a reboot; added at the step 1 review).

Checked on the targets (read only): all three enable `ufw.service`
(`ufw-init`, before `network-pre.target`; ufw itself inactive on the
test machines) and ship `nftables.service` disabled (`nft -f
/etc/nftables.conf`). None has netfilter-persistent, `iptables` or
firewalld units. `/etc/network/if-pre-up.d` and `if-up.d` exist on
all three (only `ethtool` in `if-pre-up.d`); `/etc/networkd-dispatcher`
exists on the Ubuntu targets. Two more candidates, for the maintainer
(D17): `/etc/sysctl.conf` and `/etc/sysctl.d/**` (`net.*` keys such as
`rp_filter`, `accept_ra` or `disable_ipv6` decide access after a
reboot), and `/etc/cloud/cloud.cfg.d/**` (cloud-init can regenerate
the network configuration at boot).

**Rules:**
- **Conflicts never stop it.** Already decided in phase 2: conflicts
  are skipped and reported, and network steps are never blocked by
  conflicts elsewhere.
- **Access objects are forced, not skipped.** What a forced step
  overwrites is saved in the rollback's `undo/`, as with `--force`.
  This holds even when the step belongs to a package step that is
  skipped (precedence: access before package).
- **The account files are forced too** (`passwd`, `shadow`, `group`,
  `gshadow`; approved). The report names what was overwritten: the
  account and group names whose lines differed, never a password
  hash.
- **A package database conflict does not stop the rest.** Today it
  stops every mode before anything changes. Unattended, the package
  steps and the files they cover are skipped and reported, except
  access files (above). The report says that the package database and
  those files now disagree.
- **A forced sshd or PAM file is followed by the ssh reload**
  (`reload-or-restart` of the ssh service), even when other unit steps
  were skipped. With `ssh.socket` activation and a port generator,
  spike 1a says what is needed instead (likely `daemon-reload` and a
  restart of `ssh.socket`).
- **Order unchanged** (`docs/rollback.md`): unit stops, network, files,
  units. A unit the session started can re-add rules, so its stop stays
  first. Each unit stop gets a time limit (30 s, then `kill`), so a
  hanging stop cannot hold the network back.
- **Output** goes to stdout, the journal and the console. It starts with
  a `wall` line ("hostgraph: rolling back c4d5e6: not confirmed by
  11:26:02") and ends with the summary. `meta.json` records
  `unattended: {reason, at}`; exit codes as today (4 when anything was
  skipped).
- **Network after a reboot**: as today, nothing. The boot set the
  network up from the files the rollback restored before network-pre.
- **At boot** (`boot`): the split from spike 1b.

Scenarios:
- `rb-unattended`: a conflict on a file and on a firewall chain, in a
  namespace. The chain is forced, the file skipped; exit 4.
- `rb-unattended-dpkg`: a package changed after the session; the
  network still goes back.
- `rb-unattended-access-pkg`: `hostgraph-testpkg` gains a file under
  `/etc/security/` (no effect on the host). A later package change
  makes the package steps conflict. That file is forced back anyway,
  and the report names the disagreement with the package database.
- `rb-unattended-accounts`: `useradd` in the session, then `usermod`
  outside it. `passwd` and `shadow` are forced; the report names the
  user, not the hash.

### 5. `try`, `confirm`, the deadline and the watcher

Commands (D12, approved):

```
hostgraph try --confirm DUR [trace options] [--check CMD]... [--checks LIST]
              [--idle DUR] [--max-duration DUR] [--no-keepalive] [-- CMD...]
hostgraph confirm [TX] [--from-any] [--wait | --end]
```

Without CMD, `try` opens a shell as `begin` does (same prompt marker,
`checkpoint`, `end`). DUR is `90s`, `5m`, `1h`. `try` refuses:
- inside a session;
- when systemd is not PID 1;
- while another transaction of the host is waiting for confirmation or
  running under `try` (one at a time, so expiries never chain into
  each other's conflicts);
- when a check fails before the session (step 6).

**Arming** (D14), in this order. No watcher, no change:

1. `try` writes `/var/lib/hostgraph/armed/<txid>` (txid, state dir,
   DUR, the supervisor's pid and start time, boot id, the session's
   network namespace) and fsyncs it and its directory. This is the new
   write-ahead rule: nothing can change before the marker is durable.
2. It starts the **watcher**, a transient system service
   (`systemd-run --unit hostgraph-try-<short id>`, `Restart=on-failure`,
   `--collect`, the session's network namespace through
   `NetworkNamespacePath`, as spike 1c settles it; accepted at the step
   1 review). To decide in step 5's second half, with a check: an
   `OOMScoreAdjust` (proposed -900: the kernel kills it last, never
   exempt), and what systemd's start limit does after repeated
   failures (`StartLimitBurst` 5 in 10 s by default: the unit fails
   with `start-limit-hit` and refuses `start` until `reset-failed` or
   the interval passes; with `--collect` it may be unloaded instead).
   The backstop must always be able to start it again: it runs
   `reset-failed` on the unit before `start`, and the spec records what
   the check shows. The service runs
   `/var/lib/hostgraph/bin/hostgraph _watch TXID`. It is outside the
   login's scope, so it survives logout and `KillUserProcesses=yes`.
3. The watcher opens a pidfd of the supervisor and checks its start
   time. It then writes a synced `watcher` record to `try.jsonl`. The
   supervisor waits for that record (inotify on the transaction
   directory, with a poll as fallback). The session's control socket is
   not used: it admits only peers in the session's cgroup, and the
   watcher is outside it.
4. Only then does the supervisor start the session command. Without
   the record within 10 s, `try` stops: the command never starts, the
   marker is removed, and the transaction is recorded as aborted ("no
   watcher: nothing was run").

**The watcher:**
- When the session's root exits, it runs the checks (step 6) and
  starts the clock (below), unless a clock already runs.
- If the supervisor dies without ending the session, the watcher takes
  the end snapshots the supervisor could not (units, sysctl,
  `net/after.txt`, marked `taken_by: watcher`). The rollback then knows
  the session's network changes (deferred item 2 for `try`). It then
  starts the clock.
- It watches for a lost connection (below). A loss starts the clock and
  **touches nothing**.
- At deadline minus 60 s it sends a `wall` and writes a line to the
  session's terminal. At the deadline it runs step 4's unattended
  rollback, which ends the whole session (step 3).

**The clock.** One clock per `try`, with a source recorded in its
synced `clock` record (with `CLOCK_BOOTTIME` and the wall time read
together), so a restarted watcher keeps the deadline. The deadline is
the start plus DUR.

| Source | Starts when | Cancelled by |
|---|---|---|
| `exit` | the session's root exits (the shell, or CMD) | nothing |
| `crash` | the supervisor dies without ending the session | nothing |
| `loss` | a loss signal fires while the root runs (below) | life on the connection before the deadline: an ACK of the outstanding output (d), the probe count back to 0 (e), a typed line (idle limit). The record says which (`clock_cancelled`) |
| `max` | the maximum duration is reached | nothing |

- The earliest start holds. A root that exits while a `loss` clock
  runs keeps that deadline, and the clock becomes an `exit` clock that
  life no longer cancels.
- **Nothing is ended before the deadline**, except by `confirm` (below).
  A real hangup still ends the shell as in plain SSH; that is sshd and
  the kernel, not Hostgraph.
- The clock starts at the root's exit, not when the session ends. Today
  a session ends only when its cgroup is empty, so `try -- sh -c 'ufw
  ...; nohup x &'` would otherwise never start a clock. Leftover
  processes keep running under supervision while the clock runs, and
  their changes are recorded. At expiry, or after a failed check, the
  unattended rollback stops them (step 3) and rolls everything back,
  theirs included.

Compared with the previous design, in which a loss signal ended the
root: that killed a running command after a one-minute outage on the
operator's side, the very thing the idle limit's pause avoids. Now a
running command survives any outage shorter than DUR plus the time to
detect it. What this design changes or breaks:
- **The outage tolerance is DUR.** An outage longer than DUR ends a
  running command at the deadline, possibly mid-dpkg, and rolls back.
  The rollback handles a dpkg killed mid-way: packages are files plus
  the database, and the crash tests interrupt it. Plain SSH is not
  more tolerant: its connection dies after about 15 min with pending
  output (`tcp_retries2` 15 on every target), and after 6 min on Debian
  13, whose image sets `ClientAliveInterval 120`. `try` prints the
  tolerance at the start.
- **A TCP-terminating middlebox** (a bastion, a proxy) answers for the
  far side: (d) and (e) see it alive and never fire. Only the idle
  limit at the prompt and the maximum duration remain. Documented as a
  limit.
- **Life from another path.** In tmux, a typed line from a new attach
  cancels a `loss` clock. That attach is itself proof of access.
- **`confirm` while the root still runs** needs its own rule (below).
- **Checks** run only once the root has exited (an `exit` or `crash`
  clock), never mid-session during a `loss` or `max` clock, where a
  change in progress would fail them spuriously.

**The backstop**: `hostgraph-try.timer` (every 30 s, `AccuracySec=1s`,
`ConditionDirectoryNotEmpty=/var/lib/hostgraph/armed`) runs `hostgraph
recover --armed`. **It is active only while a marker is armed**
(decided at the step 5 review): the unit files are installed with the
boot units, the timer is never enabled; `try` starts it once its marker
is durable, before it starts the watcher; whatever removes the last
marker (`confirm`, the rollback, `recover`) stops it, and the backstop
stops it itself when it finds nothing armed (a stop that a crash
skipped). A reboot leaves it inactive: armed markers are rolled back at
boot by the boot units. On a host with nothing armed, neither `systemctl
list-timers` nor `systemctl list-timers --all` lists it (an inactive
timer nothing references is not loaded; verified on systemd 257, a
never-enabled timer after `start` and `stop`); `systemctl status
hostgraph-try.timer` shows it `inactive (dead)`. For every armed marker whose watcher is not active,
it **restarts the watcher**, whatever the state:
- with the session still open and no clock, the new watcher follows the
  supervisor again;
- with the supervisor gone without an end, it takes the end snapshots
  late (`taken_by: watcher`, with the time, reported: changes by others
  since the crash may be attributed to the session);
- with the clock running, it keeps the deadline;
- past the deadline, it rolls back.

If the restart fails, the backstop rolls back an expired marker itself.
For one not yet expired, it reports in the journal and with `wall`, and
tries again on the next run.

**Reboot while armed**: `hostgraph-recover.service` also runs at boot
for armed markers. Its `ConditionDirectoryNotEmpty` covers both
directories. Any armed transaction is rolled back (`--unattended
boot`) in two parts (D14, direction accepted at the step 1 review;
details from spike 1b, `docs/notes.md` -> Boot split):

- **One rollback transaction, two parts, split by kind of action.**
  The early part is the rollback's first run (its WAL, its marker);
  the late part resumes the same transaction. Not two rollbacks.
- **Early** (in `hostgraph-recover.service`, before `sysinit.target`):
  1. the whole file plan, in the plan's own order, package files and
     the dpkg database included, with D17's unattended policy;
  2. then, and only then, calls to systemd that never wait for a job
     (option (b)): `daemon-reload` when a unit file, a drop-in or a link
     went back; for units whose enablement goes back or whose unit file
     went, the enablement calls (`enable`, `disable`, `mask`, `unmask`)
     and `stop --no-block` / `start --no-block`. Which units: from the
     session's snapshots, never from `list-units`. Every call has its
     own time limit; on a timeout or an error the early part skips it,
     records it and leaves it to the late part. A call to systemd never
     fails or delays the file plan.
     *Measured* (spike 1b runs 3-5, systemd 255, 257 and 259, before
     `sysinit.target`): enablement calls with `--no-reload` 7-31 ms,
     `daemon-reload` 200-277 ms, `stop`/`start --no-block` 9-31 ms; on running
     systems `daemon-reload` 0.22-0.31 s with 294-456 units (all three
     targets). *Proposed limit:* 5 s per call, 10 s for `daemon-reload`
     (25-50 times the measured values, room for hosts with thousands of
     units), and 30 s for all of the early part's calls together; within
     the 90 s start timeout, after the file plan.
  No dpkg, no maintainer script, no `rollback.sh`, no other program.
  The access files are back before anything talks to systemd.
- **Marks** in the rollback's transaction directory, durable: the
  attempt (boot id) before the first action; at the end, `files done`
  with the early part's end (boot id and `CLOCK_MONOTONIC`, the clock
  of systemd's `*Monotonic` timestamps). The pending marker stays.
- **Start timeout 90 s** for the early part. At the timeout systemd
  sends SIGTERM: the early part records "timeout" in the attempt
  mark, and the late part of the same boot records the unit's result
  too. **Next boot** (accepted): an attempt recorded as timed out is not retried
  early (a hang repeats); an attempt without an outcome (a power loss
  or a crash during the early part) is retried once, and skipped the
  second time (two boots in a row that never reached the late part).
  A skipped early part is reported (journal, `list`) and the late part
  resumes the rollback.
- **Late** (accepted as a proposal, checked at the dummy-unit boot
  below): unit actions in a unit that
  nothing waits for: `DefaultDependencies=no` with explicit
  `After=basic.target`, `Conflicts=` and `Before=shutdown.target`,
  wanted by `multi-user.target` (a target orders itself after the units
  it wants unless they set `DefaultDependencies=no`, `systemd.target(5)`).
  Then a waiting `systemctl start` of a unit ordered after
  `multi-user.target` only waits for the boot; with default
  dependencies it would deadlock until the call's limit. The `.deb`
  reinstall and the dpkg checks after `multi-user.target` is reached.
  Access first: `daemon-reload`, then the ssh units and the units behind
  restored access files, each call with its time limit, before anything
  else. Then the rest of the units, the reinstall, the dpkg checks, the
  reports.
  *Measured* (runs 3-5; the probe unit had default dependencies and was
  wanted by `multi-user.target`, so the target waited for it: "nothing
  ordered after it" is **not** what it tested): started after
  `basic.target` with the system still "starting"; its waiting
  `systemctl restart` of an sshd unit took 35-104 ms and a waiting
  `systemctl start` of another unit 23-68 ms, no deadlock. The window
  between the parts: 1.8-2.8 s from the early part's end to
  `basic.target`, 2.8-3.5 s to the late unit after `multi-user.target`
  (run 3: 2.6 / 2.9 s, every boot job had waited behind the hang).
  *Limits for the late part's calls* (accepted): 30 s per waiting call
  (an ordinary unit's start can take seconds), 10 s for
  `daemon-reload`. A limit ends our wait, not the job: the report says
  "not finished in 30 s", it does not count as failed, and the late
  part goes on.
  **Before the late part is written**, one boot on hg-sandbox with
  dummy units checks the two untested proposals: that nothing waits for
  the late unit, that a waiting start of a unit ordered after
  `multi-user.target` does not deadlock from it, and that links removed
  as files before the reload leave no job and no failed unit.
  **Checked** (hg-sandbox, systemd 259, one boot; `docs/notes.md` -> The
  dummy-unit boot check): A and B hold; C held, with a deviation. The
  reload fails the start job the boot queued for the removed unit (a
  "Failed to start" journal line, `JOB_RESULT=failed`, nothing ran), and
  `stop --no-block` of it then exits 5 (not loaded), which the early
  part counts as nothing to stop. The check script exited 1 on its own
  too-strict test (any journal line), since fixed. **Decided order** of
  the early part's calls: the file plan (links included), then `stop
  --no-block` of the units to cancel while PID 1 still has them loaded,
  then one `daemon-reload`, then the enablement calls and `start
  --no-block`; "not loaded" counts as nothing to stop. Checked again on
  hg-u24 (systemd 255, the version the link fallback exists for): A, B
  and C hold, and the stop before the reload cancels the queued job (no
  journal line), where reload-then-stop fails it. Boot scenario 1 checks
  the same with Hostgraph's own early part. **Changed** (a live check,
  `docs/notes.md` -> unmask --no-reload, then start): an `unmask
  --no-reload` after the reload leaves the unit masked for PID 1 and
  `start --no-block` is refused, so the enablement calls (`--no-reload`)
  come before the one `daemon-reload`: files, stops, enablement, reload,
  starts.
- **A unit whose file the early part removed** (systemd 255 refuses
  `disable` once the file is gone, and the file plan runs first): the
  early part removes the unit's links named in the session's snapshot
  as file operations, before its `daemon-reload`, and stops the unit
  `--no-block`; the late part resets its failed state. The link
  removals are steps in the rollback's log, like any file step.
  Accepted as a proposal; checked at the dummy-unit boot above.
- **What the late part finds** (re-evaluation of every step, as any
  resume):
  - a step the early part did that still holds: done;
  - a step the early part did whose path changed since: a new verdict,
    "changed after the rollback put it back", left as it is and
    reported. Exception (accepted, the narrower form): a unit the session
    enabled, started or changed **ran with the session's state in this
    boot**: its `InactiveExitTimestampMonotonic` is set and earlier than
    the early part's end (recorded in `CLOCK_MONOTONIC`, the clock of
    systemd's timestamps), e.g. a unit without default dependencies
    that started before the boot unit; or the early part recorded a
    failed cancel or enablement call for it and it ran. Then the change
    may be the session's: D17 applies (access files forced, the
    overwritten version saved in `undo/`, reported). Not "active before
    the late part": that would match the ssh unit the early part itself
    started, and every unit enabled before the session that the session
    only restarted;
  - the same content rewritten after the early part (cloud-init writing
    a file again): today a new file with the same content and the same
    metadata, times included, is "already done", and one with new times
    (a new file or the same inode) is a conflict (measured, notes ->
    Boot split). Decided: **only in the late part's recheck of steps the
    early part did**, the same content, mode, owner, xattrs and flags
    with only the times different count as done ("rewritten with the
    same content after the rollback"), times left as they are. A
    rollback a user runs keeps phase 2's rule (new times: a conflict);
    not global (decided at the step 1 review);
  - a step the early part skipped (a conflict, a filesystem not
    mounted): evaluated again; a conflict reported once.
- **Without the binary**, the late part runs `rollback.sh --pending`
  (not the early part: it calls `systemctl` and `dpkg`, and needs
  140-228 s for the crash workload). So without the binary, access
  comes back only after the late part, and the script must restart the
  units behind the files it restored, so that a firewall the boot loaded
  from the session's files is loaded again from the old ones. The
  no-binary crash iterations (step 7) must show it. Invariant 5's new
  wording needs the maintainer's OK on the text (draft in Decisions,
  D14).
- **The same rule for phase 2's resumed rollbacks**: `recover --boot`
  becomes the early part, the rest moves late, one code path, one
  timeout. It lands as its own commit; step 7's crash tests on all four
  targets are its gate.
- This reverses a phase 2 choice (`docs/rollback.md` -> Recovery at
  boot): no time limit, so that no service reads a half-restored
  `/etc`. After a timeout, services may.

**Implemented** (`docs/rollback.md` -> The boot split; pure parts in
`src/rollback/bootsplit.zig`). Early part: the file plan with its own
deadline (75 s from `recover`'s start, `CLOCK_MONOTONIC`); the unit's
`TimeoutStartSec=90` is the outer bound. Calls that never wait: 5 s
each, `daemon-reload` 10 s, 30 s in all. Marks `early` (boot, starts,
outcome) and `files_done` (boot, monotonic ns). Retry rule: an early
part that ran out of time is not run early again; one killed (no
outcome, e.g. SIGTERM at 90 s) is retried once, then left to the late
part. Late part: waiting calls within 30 s (`daemon-reload` 10 s; past
the limit "not finished in 30 s", not a failure), an unattended stop
keeps D17's 30 s and SIGKILL; the ssh units first when a restart of
them is due; restarts for files an earlier run put back only of units
that ran before `files_done` of this boot. The same-content rule above
(verified without times). Every rollback resumed at boot is split
(phase 2's resumes too, their own commit). The no-binary fallback
(`rollback.sh --pending`) is the late unit's. An early unit written by
an older binary gets the late unit installed and queued (`start
--no-block`) by the early part. Hidden test options: `recover
--test-crash-at early-steps:N` (a failpoint since the step 5 review); `rollback --test-ssh-units SOCKET,SERVICE
--test-sshd-config PATH` (CLAUDE.md -> Testing).

Scenarios for the boot split (with this step's e2e scenarios, run with
a reboot on hg-sandbox). Reboots for step 5's first half on hg-sandbox
(the dummy-unit check and these two scenarios) are approved without a
separate go, on three conditions: one-shot armed and recoverable by a
power cycle; the host's own sshd, its units and its network are never
the subject (a second sshd on a test port, a harmless table); stop at
the first surprise. SSH not back after 20 minutes: leave the machine
and tell the maintainer. Any other reboot or SSH cut needs its go.
1. a session moves a test SSH (a second sshd behind its own socket
   unit, on a test port) with a socket drop-in, or masks it; the
   machine reboots inside the window; the test SSH is back without
   anyone's help. It also shows the ssh reload under socket activation
   (D17) on a running system: it works while the service is active
   (restarting a socket unit whose service runs can be refused), and
   connections already open survive it;
2. a session enables a unit that loads a harmless firewall table and
   whose stop leaves it; reboot inside the window; the table is not
   there after the boot.

**Run** (`test/boot/split.sh`, hg-sandbox, one reboot each, SSH back
in about 20 s each time; `docs/notes.md` -> The boot split across real
reboots): 1 (the socket drop-in; the early part's unmask is covered without a
reboot by rb-units, case 4) and 2 pass, both parts `Result=success`, no
failed start in the boot's journal. The ssh reload under socket
activation (`split.sh reload`, no reboot) passes: the open connection
survives, `MainPID` unchanged, no socket restart.

**A lost connection** (D13, open). Spike 1a measures how long sshd takes
to notice a silent peer; nothing here assumes that a hangup arrives.
Each signal below starts a `loss` clock (or, for the maximum duration,
a `max` clock) and ends nothing:

- **Hangup.** sshd closes the connection (a FIN or RST, or its own
  timeouts): the shell gets SIGHUP and exits, as in plain SSH. That
  starts an `exit` clock.
- **Idle limit** (`--idle DUR`, shells; default from spike 1a, 10m
  proposed). It runs **only while the shell is at its prompt**: from
  the end of a typed command (`PROMPT_COMMAND`) to the next typed line
  (`PS0`). It is paused while a typed command runs. A line goes to the
  terminal and a `wall` 60 s before. The hooks are a labeling aid, not
  security: enough for the phase 0–4 threat model.
- **(d) Output that is not acknowledged.** The watcher finds the login
  socket (that of the per-connection sshd process above the shell that
  ran `try`). It reads the socket's `TCP_INFO` every 5 s through
  `sock_diag`, read-only, without touching sshd. Unacked output with no
  ACK for 60 s (threshold from spike 1a) is a loss; an ACK is life. It
  covers a running command that writes. It sees nothing when nothing is
  sent.
- **(e) Keepalive on the login socket** (candidate, spike 1a).
  - The watcher takes a copy of the socket (`pidfd_getfd`), reads its
    keepalive settings, and sets `SO_KEEPALIVE`, `TCP_KEEPIDLE` 30,
    `TCP_KEEPINTVL` 10, and a high `TCP_KEEPCNT` (127).
  - The signal is `TCP_INFO`'s unanswered probe count (3 = loss, back
    to 0 = life), never the kernel's reset. The kernel's own reset
    after 127 probes (about 21 min) is the outer bound; the watcher may
    stretch the interval on its copy after a loss so that the reset
    comes after the deadline (spike 1a).
  - A `keepalive` record in `try.jsonl` holds the old and new values.
  - The old values go back when the root exits, on `confirm`, on abort,
    and at the end of the unattended rollback. A watcher that dies
    before that leaves them changed; the record has the old values, and
    the restarted watcher (or the next confirm or rollback) puts them
    back.
  - Where `pidfd_getfd` is refused (Yama `ptrace_scope` 3, an LSM), the
    record says so (`keepalive: refused`, the errno), and the session
    falls back to (d) and the idle limit. `try` says so at the start.
  - `--no-keepalive` opts out; the same fallback applies.
  - It worked on every target (spike 1a). **Decided** (step 1 review):
    (e) with (d) at 90 s, and the idle limit stays for every shell,
    30m by default, also where (e) is set: (e) does not see a loss
    behind a middlebox that answers the probes (a bastion), and without
    it a `try` shell someone walked away from never expires. It only
    starts a `loss` clock, which a typed line cancels.
- **Maximum duration** (`--max-duration DUR`), counted from the start.
  It starts a `max` clock. **Nothing cancels a `max` clock**: not life
  on the connection, not a typed line. Only `confirm` (from a new
  login, with the rule for a running root below) or an abort ends the
  session before the clock's deadline. For `try -- CMD` its default is
  1h. For shells it has a default of **4h** (decided at the step 1
  review) where (e) is refused or no login socket is found (tmux,
  screen, console), printed at the start. `try` says at the start
  which signals cover the session.

The silent command is what the idle limit cannot catch: a command that
cuts the network and then never returns (`tail -f` once its output is
gone, `vim`, a hanging `systemctl restart`). Option (e) covers it, if
adopted. Without (e), only the maximum duration does.

Worst case locked out, from the cut to the start of the unattended
rollback (its own time comes on top). In every `loss` row, an outage
that ends before the deadline cancels the clock and leaves the session
running, untouched.

| Situation | Caught by | Worst case |
|---|---|---|
| Connection closed visibly (FIN or RST, or sshd's own timeouts) | hangup (`exit` clock) | DUR |
| Shell at its prompt, cut silently | idle limit; (e) if adopted | idle + DUR; with (e) about 1 min + DUR |
| Typed command running, writing output (`apt`, `tail -f`) | (d) | gap to its next output + 60 s + DUR |
| Typed command running, silent (`vim`, `sleep`, a hanging `systemctl restart`) | (e) if adopted, else nothing but a maximum duration given by hand | about 1 min + DUR; without (e) and no `--max-duration`: until sshd notices (spike 1a), then DUR |
| `try -- CMD`, CMD exits | `exit` clock | DUR |
| `try -- CMD` hangs, writing output | (d) | output gap + 60 s + DUR |
| `try -- CMD` hangs, silent | (e) if adopted, else `--max-duration` (default 1h) | about 1 min + DUR; else 1h + DUR |
| Shell in tmux or screen | idle limit at the prompt (bash keeps `PS0` there); no login socket, so not (d) or (e) | prompt: idle + DUR; running command: the shell's default maximum duration (4h) + DUR |
| `try` started without an SSH login (console, a script) | idle limit for a bash shell; maximum duration | as above |

The silent-command row without (e) is the reason (e) is a spike and not
a footnote. If (e) fails, D13 must choose between a default maximum
duration for every shell and accepting that row.

**Refusals for a weak shell** apply to shells only. `try -- CMD` is
never refused on these grounds; it has its maximum duration. A `try`
shell is refused unless `--max-duration` is given when:
- it has no typed-line hook: not bash, since the hooks are bash-only
  (`src/supervisor/shellrc.zig`);
- it has no controlling terminal.

tmux and screen are not refused: bash keeps `PS0` there and the idle
limit works. What they lose, (d) and (e), is covered by the default
maximum duration above, and `try` says so.

**Confirmation** (D15, approved with these rules):

- `hostgraph confirm` refuses inside any session, and before any clock
  has started (the session is still being made: "a1b2c3 is still
  running; end it, then confirm"). It runs the checks, which must all
  pass, then takes the rollback lock. If a rollback has already
  started, it says so ("too late: rolling back since 11:26:02, rollback
  7a8b9c") and exits 2.
- It walks its ancestors up to the **per-connection sshd process**, the
  one whose parent is the listening sshd: `sshd-session` on OpenSSH
  10.0 and 10.2 (hg-deb13, hg-sandbox), `sshd: root@...` on 9.6
  (hg-u24); spike 1a confirms. The confirmation counts only when that
  process:
  - **started after the session's last recorded change** (the
    maintainer's rule; it replaces "after the clock's start"). The
    natural flow is accepted: change the firewall, log in from a second
    terminal to test, exit the first shell, confirm from the second.
    The last recorded change is the newest event that changes state:
    any mutation, `net`, `sysctl`, an `exec` of a daemon client
    (`isDaemonClient`: `systemctl`, `service`, ...), an `external`
    event at its change's ctime (not at its detection): the last event
    on a path the rollback would put back. Other `exec`s, record-only
    events (a daemon's writes under `/run` and into logs while the clock
    runs; `/run/nologin` and `/run/sshd` are `run-config`, so they count;
    `docs/try.md`) and markers do not count. The process's start
    time (`/proc/PID/stat`, boot-time ticks of 10 ms) is compared with
    the event's time through the `clock` record's pair of readings,
    with a 20 ms window that errs toward refusal. A new channel over a
    ControlMaster connection opened before that change lives under the
    old process, so it is refused: "this SSH connection is older than
    the last change (step 3, `ufw enable`, 11:23:01; multiplexed?):
    open a new one";
  - **has a client address that is not the host's own**: read from the
    process's TCP socket through `sock_diag`, not from
    `SSH_CONNECTION`, which a tmux pane may carry stale. Loopback and
    every address of the network namespace sshd runs in are refused:
    "this login comes from the host itself (10.0.0.5): it never
    crossed the firewall". `ssh localhost`, and `ssh <own address>`
    from the old shell, are new sshd processes, but they prove nothing.

  What the last-change rule breaks:
  - **Delayed effects with no event**: a timer or `at` job the session
    set, `shutdown -r +5`, a service that rereads its configuration
    later, cloud-init at the next boot, a DHCP renewal. A login before
    the effect proves nothing about it. This is documented, and
    `confirm` prints the change it compared with.
  - **A leftover that keeps changing restorable files** makes every
    login older than the last change, so confirm refuses until it stops
    (`--from-any` records `old`). The refusal states facts: the process,
    the path, the time, that a login made after its last write is
    accepted, and what `--from-any` gives up; no advice to stop the
    process, and not "open a new one" (`docs/try.md`). Log
    writers do not count, being record-only.
- **The root still running** (a `loss` or `max` clock). Ending the
  root first, then confirming, would kill a running command (perhaps
  `apt` mid-dpkg) and confirm its half-done state. So:
  - if the old shell is idle, `confirm` ends the root (SIGHUP, SIGKILL
    after 10 s), then confirms. Idle, by the kernel: no other process in
    the session's cgroup has the shell's session id. bash's step marker
    only adds the typed line to the message (`docs/try.md`);
  - if a typed command or CMD is running, `confirm` refuses and names
    it ("step 4 `apt full-upgrade` is still running in the old shell,
    pid 2231"), or the processes. `--wait` waits for them to end, judges
    the login again (a command that changed files makes it too old: a
    new connection is asked for), then ends the root and confirms; the
    clock keeps running, so a hang still rolls back at the deadline.
    `--end` ends the root and those processes now and confirms, recorded
    as `ended_running`.
- **A console login** (no sshd ancestor, the controlling terminal a
  virtual or serial console: `/dev/ttyN`, `ttyS*`, `hvc*`) is refused
  unless `--from-any`, and is then recorded as `console`.
- **No sshd ancestor and no console** (a tmux or screen pane, no
  terminal) is refused: "no SSH login found above this shell (a tmux
  or screen pane?): run `ssh HOST hostgraph confirm c4d5e6` from your
  machine".
- `--from-any` is the one override. It accepts an older connection, a
  local one, the console, or none, and records which (`old`, `local`,
  `console`, `none`) with the address and the process.
- It removes the marker durably, puts the login socket's keepalive
  values back, stops the watcher, and records who confirmed, how, from
  where, and when.

This replaces the roadmap's "SSH from outside" (D15): the confirmation
over a new, non-local SSH connection *is* the outside check.

**The record** (D19, approved): `try.jsonl` in the transaction
directory, JSON lines like `events.jsonl` (`v`, `seq`, `ts`). Record
types:
- `armed`, `watcher`, `keepalive` (old and new values, or refused),
  `clock` (source), `clock_cancelled` (the evidence of life), `check`,
  `notice`, `loss` (which signal), `warned`;
- `confirmed` (kind, address, process, the change compared with,
  `ended_running`), `expired`, `aborted`;
- `rolled_back` (the rollback txid).

`meta.json` gets `kind: "try"` and a `try` summary. `list`, `show` and
`--json` read both, and `docs/events.md` gets the format.

Scenarios, run in a network namespace, so nothing on the host's own
network changes. The watcher joins the namespace through
`NetworkNamespacePath`; sshd runs on a test port inside it, and clients
run in the host namespace across a veth:

- `try-confirm`:
  - the natural flow: a second connection across the veth is opened
    after the change and before the first shell exits; after the exit,
    `confirm` from it is accepted;
  - a change made after that second login makes it refused;
  - the connection that ran `try` is refused;
  - `confirm` before any clock is refused.
- `try-confirm-local`: `ssh localhost` and `ssh <the namespace's own
  address>` from inside are refused; `--from-any` records `local`.
- `try-confirm-mux`: a ControlMaster connection opened before the
  change; a new channel over it is refused; a fresh connection is
  accepted.
- `try-confirm-console`: `confirm` on a spare virtual console
  (`openvt`, or a helper that makes `/dev/tty63` its controlling
  terminal) is refused, and `--from-any` records `console`. SKIP where
  no VT exists (check each target).
- `try-confirm-pane`: `confirm` from a tmux pane (or a `setsid` shell
  where tmux is missing) is refused with the `ssh HOST` hint, and
  `--from-any` records `none`.
- `try-expire`: the deadline passes; a firewall chain and a file go
  back; the `wall` and journal lines are there.
- `try-leftover`:
  - `try -- sh -c '...; nohup writer &'`: the clock starts when `sh`
    exits; at the deadline the writer is stopped and its writes are
    rolled back too;
  - a confirmation while the writer runs is accepted, and the session
    ends when it exits;
  - a shell `try` whose maximum duration passes with the shell open and
    a `nohup` job: a `max` clock starts and nothing is ended; at the
    deadline both are gone and rolled back.
- `try-crash`: `kill -9` of the supervisor. The watcher takes the end
  snapshots and the network goes back.
- `try-no-watcher`: the watcher fails to start (a test failpoint). The
  command never runs, and the transaction is `aborted` with no events.
- `try-watcher-gone`:
  - (1) the watcher is stopped while the session is open: the backstop
    restarts it and a later expiry works;
  - (2) stopped after the clock started: restarted, it rolls back at
    the deadline;
  - (3) the restart fails: the backstop rolls back at expiry.
- `try-silent`: the session's own SSH connection is dropped silently,
  in three runs: at the prompt (the idle limit), during a command with
  output ((d)), and during a silent command ((e), or the maximum
  duration). Each run records which signal started the clock and when;
  nothing is ended before the deadline.
- `try-outage`: the connection is dropped for 60 s during a command
  with output, and again during a silent one, then let through. The
  `loss` clock starts and is cancelled (`clock_cancelled` names the
  evidence), and the command finishes untouched. A drop longer than
  DUR rolls back at the deadline.
- `try-confirm-running`: during a `loss` clock, `confirm` from a new
  login with the old shell at its prompt ends it and confirms; with a
  command running it refuses and names it; `--wait` confirms after the
  command ends; `--end` ends it and records `ended_running`.
- `try-keepalive`: the `keepalive` record holds the old and new values,
  and they are back after the root's exit, after a confirm and after
  an abort. With `--no-keepalive`, and with `pidfd_getfd` refused
  (simulated by a test failpoint: Yama `ptrace_scope` 3 cannot be
  lowered again without a reboot), the fallback is (d) plus the idle limit, and `try` says so.
- `try-weak-shell`: a non-bash shell and a shell without a terminal
  are refused without `--max-duration`; `try -- CMD` is not; tmux is
  allowed and `try` says what covers it.
- `try-refusals`: nested, a second `try`, no systemd (simulated), a
  failing check before the session.

### 6. Health checks (D16, approved with these rules)

- **Before the session** every check runs once. If one fails, `try`
  refuses to start: a check that already fails can judge nothing.
  `--checks` drops a built-in.
- **When the root exits** (an `exit` or `crash` clock), every 10 s
  while that clock runs, and at `confirm`. Never during a `loss` or
  `max` clock while the root still runs (step 5). A check that fails 3 times in a row (`--check-failures N`)
  triggers the unattended rollback (`check-failed`) before the
  deadline. At `confirm`, every check must pass.
- `ssh` (built in; on when an ssh unit is enabled or active):
  - `sshd -T` succeeds (the config parses, as `sshd -t` checks);
  - the ssh service, or `ssh.socket`, is active;
  - every port and address of the *effective* configuration (`sshd
    -T`'s `port` and `listenaddress`, or `ssh.socket`'s listeners when
    socket-activated) has a listening socket. This is read through
    `sock_diag`, with no connection.

  A port set that differs from the session's start is a **notice**, not
  a failure: "ssh now listens on 2222 (was 22): confirm from a new
  login on 2222". An intended port move is left to the confirmation.
  The banner probe, a TCP connect that reads the SSH banner and leaves
  a line in `auth.log`, runs only when the clock starts and at
  `confirm`, never every 10 s. The check does not, and cannot, show
  that a new connection gets through the firewall from outside: the
  confirmation does (D15).
- `units` (built in): no unit is failed that was not failed at the
  start (the session's unit snapshots).
- `--check CMD` (repeatable): run with `sh -c`, a 10 s time limit,
  outside the session (unsupervised, not recorded as a change), as root,
  in the session's network namespace. Exit 0 passes.
- `--checks LIST` picks the built-ins (`--checks none` turns them off).

Each run is a `check` record in `try.jsonl` (name, exit, duration, the
first 4 KiB of output); a notice is a `notice` record.

Scenarios:
- `try-check-fail`: the nginx example, with `hostgraph-testpkgd`
  instead of nginx.
- `try-check-pre`: a `--check` that fails before the session; `try`
  refuses and nothing runs.
- `try-check-ssh`: sshd on a test port in the namespace. One run breaks
  its config, so `sshd -T` fails: rolled back. Another moves its port:
  a notice, the clock runs, and a confirmation on the new port keeps
  the change. In both, `auth.log` gets no probe lines between the end
  and the confirmation.

### 7. Crash tests, part 3a

Extend `test/crash/rollback-crash.sh` (sysrq b, as in phase 2):

- a crash inside the confirmation window: the boot unit rolls the `try`
  back (split as in spike 1b), and the host is identical to an
  unattended rollback that did not crash;
- a crash during the unattended rollback: resumed at boot, identical;
- a crash between the armed marker and the session's first change;
- a crash in each part of the boot split: during the early part's file
  plan, during its systemd calls, between the parts, during the late
  part; a timed-out early part (the attempt mark: skipped at the next
  boot);
- the no-binary iterations: `rollback.sh --pending` runs in the late
  part, and the units behind the restored files are restarted (a
  firewall loaded from the session's files is loaded again from the
  old ones).

Same counts as phase 2 per target (each failpoint once, 20 random,
3 without the binary). These runs, on all four targets, are also the
gate of the commit that moves phase 2's resumed rollbacks to the boot
split (step 5).

Run in full on the four targets: 223 crashes, none failed
(`step-7-transcript.txt`; `docs/notes.md` -> The runs that close step 7).

### 8. The 3a Goal on the matrix (risky)

`test/goal/try-lockout.sh` from the driver, in the style of
`test/goal/lockout.sh`. Each run ends with the driver checking that a
new connection works, that `/etc/ufw` (or the changed files) hash as
before, and what `list` says.

1. **Expire.** A `try --confirm 3m` session over SSH runs `ufw default
   deny incoming && ufw --force enable`, then `exit`. A new connection
   fails, and works again after the deadline without anyone touching
   the host. `list` says `expired`.
2. **Confirm.** The same, confirmed from a new connection from the
   driver; the state stays.
3. **Reboot.** The machine reboots inside the window (`systemctl
   reboot` from the driver's first connection). After the boot, SSH
   works and the transaction is rolled back.
4. **Silent cut.** `iptables -P INPUT DROP` in a shell `try` cuts the
   driver's own connection silently. Step 5's signals catch it, and
   the rollback follows.

**The safety net.** As in phase 2 (heal, then heal and reboot), with
two changes:
- It fires only after the run's own deadline plus a margin (5 min): for
  runs 1 and 2, DUR plus the margin; for run 4, the idle limit or
  maximum duration, plus DUR, plus the margin. **A run where it fired
  counts as failed**, whatever the end state.
- For run 3 it must survive the reboot, because the transient units
  are gone exactly when the boot unit is under test. It is a persistent
  unit and timer: a unit file in `/etc/systemd/system`, installed
  outside and before the session, `OnCalendar=` at the absolute deadline
  plus the margin with `Persistent=true`, ordered after
  `hostgraph-recover.service` so that it never races the early part of
  the boot rollback.
  It is removed after the run.
- Its two stages may start at once (a boot after both times). One lock:
  they never work at the same time, and once the second has begun the first
  does nothing; the second goes on whatever the first one does. Neither
  waits for the late boot part: the last resort must not depend on the
  product it protects against, and a rollback its reboot cuts short goes on
  at the next boot (step 7). `disarm` takes the same lock before it stops or
  removes anything (not got in 150 s: refused, all left as it is); a stage
  that then finds no saved state does nothing. The gap between the stages
  is a parameter of `arm` (300 s; the test of both at once uses 2 s).
- A hang of `hostgraph-recover.service` itself. Every timer waits for
  `sysinit.target`, which waits for that unit. With step 5's start
  timeout in the product, the hang only delays the boot by that
  timeout; the timers then run and the persistent net can heal. A
  power cycle from the panel during that boot lands in the same boot
  unit with the same timeout, and the next boot skips a recovery that
  hung (the attempt mark, step 5, as the step 1 report proposes it):
  every boot ends with timers and SSH
  running. Run 3 needs nothing else. `hostgraph.norecover` is no way
  out on the test machines (no console, no GRUB menu: Risky work);
  step 8 runs only after the timeout and the attempt mark have landed
  and spike 1b has tested them.
- **Every run's net is persistent**, not only run 3's: a power cycle
  from the panel during run 1, 2 or 4 kills transient timers, and the
  boot then loads the session's ufw configuration if nothing rolled it
  back. Runs 1, 2 and 4 use run 3's unit and timer (removed after the
  run), so a power cycle at any point ends, at the latest at the net's
  time, with SSH back.

First on hg-deb13 at an agreed time with the maintainer available to
reboot from the panel, then the other three targets.

**The scripts** (all four runs OK on all four targets, no net fired; real
output in `docs/phases/step-8-transcript.txt`, numbers in `docs/notes.md` ->
Step 8):
`test/goal/try-lockout.sh ALIAS RUN`, one run per call, started only with `GO="ALIAS RUN"`;
`test/goal/healnet.sh`, the net; `test/goal/noipv6.sh`. Times from the
session's command, at DUR 3m:

| Run | SSH is cut | For how long, if it works | The net fires, after it was armed |
|---|---|---|---|
| expire | new connections | 3 min, at most 60 s more | 9 min; with a reboot 14 min |
| confirm | nothing (SSH stays allowed: a login that cannot get in cannot confirm) | - | 9 and 14 min |
| reboot | new connections, then the reboot | until sshd runs again: the early part reboots before sshd starts, so the second boot (31 to 47 s); at most two reboots by the rollback | 9 and 14 min |
| silent | everything, the driver's connection included | 90 s until the unacknowledged output is a loss (at worst the idle limit, 5 min), 3 min, at most 60 s more | 14 and 19 min |

What brings SSH back, in this order: the `try` itself; the net's first
timer (the firewall's files and rules as before the run); its second one
(the same, then a reboot, once). No SSH 10 min after the net's time (the
script prints it): a reboot from the panel, once. That boot rolls an armed
`try` back, and a net whose time has passed fires as soon as timers run.
Still no SSH 10 min after that: recreate the machine from the provider's
image and run `test/machines/provision.sh`. The machine's console is not
needed for any of it.

**The no-IPv6 boot (Q3, decided).** The `ssh` health check's path for a
kernel without IPv6 (`docs/try.md` -> A host without IPv6) is verified
by a unit test only. It gets one real boot on hg-u24, as part of this
step, with the maintainer at the panel:
- one additive GRUB entry with `ipv6.disable=1`, booted once
  (`grub-reboot`); the saved default stays untouched, so a power cycle
  boots the normal kernel command line;
- before the boot, the diff of `grub.cfg` and `grub-editenv list` are
  shown to the maintainer;
- the entry is removed afterwards, and `grub.cfg` compared with the copy
  from before.
Run on hg-u24, 2026-12-24: OK (`docs/notes.md` -> Step 8).

### 9. Docs for 3a

- `docs/try.md` (new): commands, the deadline, the watcher and the
  backstop, the loss signals and their table, the checks,
  confirmation, unattended rollback, what it cannot see, how to disarm
  by hand (remove the marker, stop the unit).
- `docs/events.md`: `try.jsonl`, meta.json `try`, `unattended`,
  `taken_by`.
- `docs/rollback.md`: unattended rollback, leftovers, the boot unit's
  copy, the boot split.
- `docs/path-classes.md`: the access table and `/var/lib/hostgraph`.
- `README.md` and `docs/guide.md`, checked against real output. The
  published README promises "Health checks after a change, including
  SSH from outside" (`README.md`, Coming next). It becomes
  "confirmation from a new SSH login", with a word on why the host
  cannot test its own firewall (D15). `docs/guide.md`'s phase 3 line
  ("including when your SSH connection is gone") stays true.
- `CLAUDE.md` (listed at the end), HANDOFF.

Written, checked against the source and real output (step 8's for `try`). In
`CLAUDE.md` only facts: the roadmap row (D15), the marker's directory, code
layout, commands, and invariant 1's clause on the armed marker (approved by
the maintainer). "Disarming by hand" (`docs/try.md`) was run as written on hg-deb13:
nothing rolled back past the deadline, `list` says `(not armed)`, and
`rollback` undid it.

### Done when (3a)

- `test/remote.sh all` passes on all four targets with clean leak checks,
  including every scenario of 3a. The leak check also covers
  `/var/lib/hostgraph/armed`, the transient units and the backstop
  timer.
- The 3a Goal (step 8) works on all four targets, with no safety net
  firing. The time from the cut to a working SSH connection is
  recorded per run and target.
- Crash tests part 3a pass on all four targets.
- Spike results and the cost of `try` over `trace` (watcher start,
  checks) are in `docs/notes.md`.
- Docs as in step 9.

**3a is closed.** The proofs (numbers in `docs/notes.md`):

- The matrix, by two runs with the same `src/`. At 64181a8, all 168
  scenarios on all four targets, leak checks clean, one red:
  `try-confirm-idle` on hg-u24@5.15, whose own login came too close to a
  change ("too close to tell which came first", D15). At eedc09e, with that
  fixed in the test (`tn_later`, `test/e2e/trynet.sh`), all 22 scenarios that
  use `trynet.sh`, that one included, green on all four targets, leak checks
  clean. Skipped where the kernel lacks the call or the ABI: `file-setattr`
  and `xattrat` (all but hg-sandbox), `landlock` (5.15).
- The leak check covers the marker, the transient units and the timer, each
  shown with one planted leak ("The leak check sees what a `try` leaves").
- The Goal: all four targets, no safety net fired, the times per run in
  "Step 8". hg-sandbox and hg-u24 (both kernels) at 6d86062, hg-deb13 at
  dc28793.
- Crash tests: 156 crashes at 6d86062, none failed.
- Spikes and the cost of `try` over `trace`: in the notes; the cost was not
  measured on 5.15.
- Docs: step 9, `CLAUDE.md`'s clause in invariant 1 included.

The Goal and the crash tests were not run again after the history fix (the
path class of readline's temp names, and the text of one refusal).

## Part 3b: blame and the deferred work

**Scope, decided by the maintainer at the start of 3b.** In this order: 9a,
12, 16a, 11, 10, 17, 18. Out: 13 and 14 (speed only, after v0.2.0), 15 (stays
in Known gaps), 16 (goes to the cleanup after 3b). Steps 10 and 11 do what
D21 and D22 say and no more. The code should shrink after 3b: before each
step the lines expected in `src/` are said, afterwards the lines it took.

### 9a. A closed connection under sudo-rs (first item, the maintainer's decision)

Ubuntu 26.04 (sudo-rs): after `sudo hostgraph try`, a closed SSH connection
does not end the shell. sudo-rs keeps its own terminal open and sends SIGHUP
only to the supervisor, which ignores it. So the clock starts only at
--idle, or never while a command runs, and `begin` and `trace` stay open.
Reproduced with hostgraph itself on hg-sandbox; sudo 1.9 ends the shell.

**Done.** The supervisor passes a SIGHUP on to the session's root and goes on
itself; one that was ignored when hostgraph started (nohup) stays ignored, for
the session's command too: it starts with the signal dispositions and mask
hostgraph was started with (the maintainer's rule; the child reset them
before). Not chosen: a closed socket as a loss signal, which would cover only
`try` and start a clock for `nohup hostgraph try -- CMD`. Scenario
`try-sudo`, an ordinary user's login through sudo; `sighup` has the supervisor
alone, nohup and the command's signals, `try-expire` nohup with `try`.
Numbers: `docs/notes.md` -> A closed connection under sudo.

### 10. `hostgraph blame` (D21, approved; made smaller by the maintainer)

```
hostgraph blame PATH [--state-dir DIR]
```

It is `show`, asked about one file: the net change per step that `show --tree`
computes (`changes` in `src/view/model.zig`), over all transactions. As built
(`docs/events.md` -> Derived views, `blame`):

- Every transaction is read, newest first, and freed; no filter before it.
- The name follows a rename back to the older name, also one of a directory
  above it. A rollback is one change.
- A kernel parameter is a path: `blame /proc/sys/net/core/somaxconn`.
- The last line says "as left by", "not as left by" or "not compared", and no
  reason: it knows none (a write through a hard link is recorded under the
  other name).
- **The invariant**: "no recorded change" is said only when every transaction
  was read, with their number. What cannot be read is named, exit 1.

Cut, because the simplest form answers the question (the first design was
estimated at 485 lines in `src/`, this one is 150):

| Cut | Why |
|---|---|
| a replay with the rollback model | `show`'s net changes are enough |
| the byte prefilter and its test hook, an index | as fast as `list` without: `docs/notes.md` -> The scan of `blame` |
| `--sysctl KEY` | the path does it |
| `--json`, `--all` | nobody needs them yet |
| `try.jsonl` | `list` says confirmed or expired |

Scenario `blame`.

### 11. `show` for people (the demo's list; D22, approved)

- **Summary first.** `show TX` prints the header, packages, units,
  sysctl, network and outside changes. The file changes follow as
  counts per class and top directory, with at most 10 `system` paths:
  those no package explains first. For everything: `show TX --files` (today's list) and
  `--tree` (as today). The nginx session of the demo must fit 24 rows
  at 80 columns.
- **One count of originals.** The session's end line and `show`
  disagree for the same session: "6 originals saved" at the end,
  "15 originals saved" in `show` (the step 1 lockout run on
  hg-sandbox; probably the 9 kernel parameters, which `show` counts
  and the end line does not). Define the count once (`docs/events.md`)
  and use it in both, with a test.
- **sysctl writes that changed nothing** (`sysctl --system` rewriting
  every key) are counted, not listed ("17 keys written with their
  current value"); `--all` lists them. Rollback is unchanged (it
  already writes only keys whose value differs).
- **`last`**: wherever a TX is accepted (`show`, `rollback`, `confirm`),
  `last` is the newest session (never a rollback
  transaction). The rollback's header already names the full id it
  resolved to.

`show-list` and the README's outputs change with it.

As built (`docs/events.md` -> Derived views): the 10 paths are fewer, never
under 3, when the other rows need the screen (7 and 9 for the nginx session
on Ubuntu and Debian); what a rollback cannot put back comes first, then
paths that existed before, then new ones. The end line lacked the kernel
parameters, as supposed. `last` is resolved in one place (`resolve` in
`src/cmd/view.zig`); a newest transaction that cannot be read is an error,
never an older session. The scenarios are `show-summary` and `show-nginx`.

### 12. Network rollback of a crashed session (deferred item 2; D18, approved with changes)

A session whose supervisor died has no `net/after.txt` (a `try`'s watcher
takes one). As built (`docs/rollback.md` -> Network: The generation, No end
snapshot):

- The live state stands for the missing end snapshot, in the session's boot
  and network namespace only.
- The nf_tables generation says whether the log has every commit. Complete:
  nf_tables objects are as the session left them and go back without
  `--force`. Not complete: conflicts, and every object that no commit of the
  session explains may be the session's if it opened a netfilter socket, also
  one that others changed (by hand a conflict, unattended put back).
- What has no clock (legacy iptables, ipset, links, addresses, routes,
  rules) is a conflict there: by hand `--force`, unattended forced.
- Single objects; a table goes or comes back whole only if the session
  created or deleted it.
- The namespace is recorded by its cookie, and one check covers every
  rollback, the `net.*` kernel parameters included.
- A command that only reads is no cause of a change.
- One function decides the exit code at both ends of a run (`leaves`).
- `rollback.sh` does none of it: it says that the network was not put back
  and ends with 4 (also where a process left running changed it after L,
  which ended with 0).
- `nf_tables_listener` in `meta.json` is gone: a listener that was off,
  failed or lost messages shows as a gap in the generations.
- No commit made before the session opened its first netfilter socket is the
  session's (that event has the generation). A finished record without
  generations: what no commit explains is external.
- nf_tables and ip_set built into the kernel are not "not loaded".

Scenario `rb-net-crashed` (18 legs, in network namespaces); `rb-end-gen`'s
rule P5 now holds for a link's MTU after a crash too.

### 12a. A reset right after a session, and late in a rollback

Found by the maintainer with a microVM; it blocked v0.2.0. As built
(`docs/rollback.md` -> On disk first; `docs/notes.md` -> A reset right after a
session):

- `finished` says that the `final` events and the content they describe are on
  disk; the same for `end_state` and a rollback's own `final` events. One
  function, `onDisk` in `src/tx/fsmap.zig`, also for a rollback's batches.
- A sync that fails: the end is not recorded, the session says why, and it is
  judged as a crashed one.
- A sync longer than an unattended rollback's 30 s: the supervisor is killed;
  while it cannot die the rollback defers (exit 5) and goes on afterwards.
- The final verification of directory times asks the same question as the
  step (`timesDir`): a new `/tmp` after a boot is not the session's.
- The crash test no longer syncs what the session wrote.

Scenario `rb-reset`; `test/crash/reset-session.sh` (real resets).

### 13. The session's snapshots in parallel (deferred item 3)

**Not in 3b: after v0.2.0.**

`trace -- true` costs 141–165 ms, mostly six snapshots in sequence.
Take each end's units, sysctl and network snapshots concurrently. That
means threads or forked workers: measure both, and keep the supervisor's
notification loop free while they run. Record before and after on the
four targets.

### 14. One barrier per removed tree (deferred item 4)

**Not in 3b: after v0.2.0.**

Order the removal of a tree the session created and that goes entirely:
its files, then its directories bottom-up, one level per batch. That
cuts the `syncfs` barriers to the tree's depth. Measure the apache2
rollback on hg-deb13 (10.9 s, 9.3 s of it barriers) and hg-u24, before
and after. This changes the plan order, so it needs the crash tests
again (step 17).

### 15. `final` beneath a later-renamed directory (deferred item 7)

**In 3b after all, before the last matrix.** It had been put off because the known gap
spoke of directory times only. The same missing line made a rollback overwrite
somebody's edit with exit 0: `echo a > d/f; mv d d2`, somebody writes to `d2/f`.

As built: before it writes the `final` events, the supervisor of a session that renamed
a directory or exchanged two names loads its own log with the rollback's replay
(`endNames` in `src/supervisor/session.zig`) and gives every name at the end its line.
If that fails, the session's end is not recorded (`docs/events.md` -> End state). The
crash test no longer exempts any directory's time. Scenarios `rb-moved-edit`,
`rb-to-moved`.

Random sessions on few names (`test/e2e/rbrandom.py`) then showed sessions whose
plain rollback was refused, stopped with exit 1, or ended with exit 0 and a wrong tree,
although nobody had edited anything. Most had one cause: the plan went back through
every place an object had been in. It goes straight from the end to the start now, and
keeps four rules (`docs/rollback.md` -> The plan). Scenarios `rb-names`, `rb-to-link`,
`rb-random`.

Several rollbacks in a row (`--to 2`, `--to 1`, the full one) then still ended with exit 0
and a wrong tree where files have several names. Two causes, two rules: a name whose
file is still on disk comes back as a hard link to it, not as a copy; and a rollback
tells the next one where every object is now (`from.jsonl`, a state), not which events of
the session's log still hold. Scenarios `rb-chain`, `rb-chain-host`, `rb-random`.

### 16. Conflict wording (deferred item 6)

**Not in 3b: goes to the cleanup after it.**

"CONFLICT, cannot be forced: depends on the conflict at …" becomes
"follows the conflict at …" when `--force` would run it after its root
is forced, in the binary and in `rollback.sh`. The scenarios that grep
for it and `docs/rollback.md` change with it.

### 16a. The dry run names the restarts (recorded at step 7's review)

`rollback --dry-run` did not name the services the rollback would
restart ("decided after the files"). A preview that leaves out a restart
is incomplete. As built (`docs/rollback.md` -> Units, "The dry run names the
restarts"):

- The dry run names, with the reason, the units that the run, started now
  with the same options, would restart; the same function decides both.
  Nothing but reading `systemctl` calls.
- What a path is once the steps are done (a file, a directory, gone) comes
  from the plan, not from the disk, so it is the same before and after.
- The run decides the restarts before its starts: what a start pulls in
  reads the files that are back, and is not restarted again.
- `rollback.sh --dry-run` follows its own, narrower rule in the same way.
- What can still differ is listed there.

`same_restarts` in `test/e2e/lib.sh` compares a dry run with the run right
after it (`rb-units`, `rb-accept-instance`, `rb-pkg-upgrade`).

### 16b. A database installed in a session keeps its data

Found by the demo's package tests, before v0.2.0: the rollback of a session
that installed PostgreSQL deleted the cluster (invariant 6). A name is mapped
back only through a rename the rollback undoes; a directory the session
created has the class of the place where it stays, also in a crashed session.
The database servers of the three supported releases are in the `app-data`
list. `docs/notes.md` -> A database installed in a session; `rb-app-data`,
`test/goal/databases.sh`.

### 17. Crash tests part 3b, matrix

`test/remote.sh all`, and the short crash test on all four targets with step
7's `try` cases. `CRASH_TO=1` and `CRASH_MAXCOPY` run once, after the cleanup,
which changes the rollback again.

### 18. Docs and release v0.2.0

Docs as in step 9 for 3b (`docs/blame.md` or a section of the guide,
`docs/events.md`), the README's
status lists, HANDOFF, the release notes (`docs/releases/v0.2.0.md`,
collected during the phase). Then v0.2.0 (D23): tag, `scripts/release.sh`,
the GitHub release, all by the maintainer or with their OK.

Release rule (test hooks, decided at the step 5 review):
`scripts/release.sh` builds without test hooks (no `-Dtest-hooks`:
the binary refuses every `--test-*` option and test command with exit
2). Before the tag, that exact binary, the one in the tarball, runs
every scenario that needs no hook on the four targets; the hooks build
(`test/remote.sh`'s) runs the rest. For this the runner learns which
scenarios need hooks (they use a `--test-*` option or a test command)
and `test/remote.sh` takes a given binary instead of building one.

**What step 18 became.** Trying the README's claims for the release showed more
ways to lose application data, so its rule was made one about objects
(invariant 6, as the maintainer wrote it), with a limit of 150 net lines in
`src/`, all of them used. `docs/notes.md` -> Application data as an object,
Application data as a property of the object, A change directly in `/`.
Scenarios `rb-app-object`, `rb-app-property`, `rb-root`;
`test/goal/moved-installed.sh`.

### The cleanup after 3b

Done, after all of `src/` was read. First the faults that the reading found, each
with a scenario that was red before it; then the cleanup, one commit per kind of
repeat, about 1,200 lines fewer in `src/`. No behaviour changed but the wording of a
conflict that follows another and `hostgraph end`, which kills a shell that ignores
the hangup after 10 s. `CRASH_TO=1` and `CRASH_MAXCOPY` once, afterwards: open.

- **How it was shown**: after each commit `show`, `list`, `blame`, the dry runs of
  `rollback` and the generated `rollback.sh` were compared byte for byte with those
  of the binary before the cleanup, on 255 transactions that the scenarios left.
- `appData` and `lastCopies` (`src/rollback/plan.zig`) stay two rules: they ask
  different questions.
- A `needs_person` that cannot be written at `reason=limit` stays an error on stderr
  (`docs/rollback.md` describes it).
- Left for after v0.2.0: `docs/later.md` -> Two parts of the cleanup.

### Done when (3b)

- `test/remote.sh all` passes on all four targets with clean leak checks,
  including every scenario of 3a and 3b.
- The short crash test passes on all four targets, with the `try` cases.
- `blame` answers from every transaction, or says what it could not read; its
  time on a state dir with hundreds of transactions is in `docs/notes.md`
  (over 1 s warm: reported, nothing changed).
- The demo's nginx session's `show` fits 24 rows; the README's outputs
  are real.
- Docs as in step 18; HANDOFF rewritten.

Where each stands:

- **Done: the matrix.** At 01c6d99 all 214 scenarios on all four targets, leak checks
  clean; the one red was a fault of `rb-end-gen` itself, repaired in 480ddbd and green
  on all four (`docs/notes.md` -> The matrix and the crash tests of the plan from the
  end to the start). `src/` has not changed since.
- **Done: the crash test.** At 01c6d99 the short one, `try` cases included, then with
  `CRASH_TO=1` and with `CRASH_MAXCOPY=1048576`: 401 crashes on the four targets, none
  failed (the same place).
- **Done: `blame`** reads every transaction or names what it could not read and
  ends with 1 (scenario `blame`). With 480 transactions, 266 MB: 1.9 s warm,
  over 1 s, so reported and nothing changed (`docs/notes.md` -> The scan of
  `blame`).
- **Done: `show` in 24 rows** (scenario `show-nginx`, on all four targets at
  3629779). The README's outputs are real: `show last` of 2026-12-28 at 3629779,
  `blame` of 2026-12-27, run again at 3629779 with the same form.
- **Done: the docs.** `blame` is in the guide and in `docs/events.md`; the
  guide's commands were run (`docs/notes.md` -> The guide and the README run);
  the release notes are complete and marked as not released; HANDOFF is
  rewritten.
- **Open: the release itself** (step 18), with the freeze and the review before
  it: `docs/HANDOFF.md` -> Next.

## Code layout (proposal)

```
src/cmd/try.zig          try (supervise + arm + watcher handshake), confirm, _watch
src/try/arm.zig          armed markers: write (durable), read, remove; one-at-a-time rule
src/try/watch.zig        the watcher: pidfd, clock (CLOCK_BOOTTIME), wall, expiry, end snapshots
src/try/loss.zig         loss signals: idle (from the step hooks), sock_diag TCP_INFO, keepalive (if D13 adopts it)
src/try/units.zig        systemd-run arguments, the backstop timer and service (text)
src/try/record.zig       try.jsonl writer and reader
src/try/login.zig        the confirming login: per-connection sshd, start time, peer address, console
src/check/check.zig      check runner: built-ins (ssh, units), --check CMD, limits, results, notices
src/linux/sockdiag.zig   NETLINK_SOCK_DIAG: listening sockets, a socket's peer and TCP_INFO by inode
src/rollback/unattended.zig  D17 policy over a plan (pure, unit-tested)
src/rollback/leftover.zig    stop the session's leftover processes (signal, cgroup.kill)
src/pathclass.zig        + the access table, + /var/lib/hostgraph (spike 1d)
src/view/render.zig      + `Blame`: a path's rows from one transaction after the other
src/cmd/view.zig         + `blame`: PATH as the log has it, every transaction read, the file now
test/spike/              step 1's spikes (sshd-silent, boot-rollback, run-netns, own-paths)
```

## Decisions

Numbering continues from phase 2 (D1–D11), because the docs cite
decisions by number.

### Approved

- **D12. Command surface.** `try --confirm DUR [-- CMD]`, a shell when
  there is no CMD; `confirm [TX]` to accept. No `--confirm` on `begin`
  or `trace`. Phase 5's MCP `commit` maps to `confirm`.
- **D18. Network of a crashed plain session.** The live state stands for
  the missing end snapshot, and the nf_tables generation says whether the
  log has every commit (step 12). Changed by the maintainer at step 12:
  single objects go back instead of whole tables, and routes, addresses,
  links and rules go back too. What the session left is not known: a
  conflict, by hand `--force`, unattended forced. For `try`, the watcher
  takes the real end snapshot.
- **D19. `try`'s record** is `try.jsonl`, a separate event log, plus a
  `meta.json` summary; `events.jsonl` stays closed at the session end.
- **D20. Leftover processes** are stopped by rollback by default, and
  listed in the plan and the dry run: SIGTERM, 10 s, `cgroup.kill`.
- **D21. `blame`**: `show`'s net change per step for one path, over every
  transaction, following renames; a kernel parameter by its path. A full scan,
  no prefilter, no index. Changed by the maintainer at step 10: the first
  version also had `--sysctl`, `--json`, `--all`, a prefilter and a replay with
  the rollback model.
- **D22. `show`**: the summary is the default, `--files` gives the full
  list, no-op sysctl writes are counted. `last` means the newest
  session.

### Approved with changes (worked into steps 5 and 6)

- **D15. What a confirmation proves.** Confirmation comes from a new,
  non-local SSH login, once a clock runs. Its per-connection sshd
  process must have started after the session's last recorded change
  (the maintainer's rule, after the second review), which also refuses
  multiplexed channels opened earlier, and its client address, read
  from its socket, must not belong to the host. That judgment is made
  last: after the root has ended and the health checks passed, right
  before the decision (an earlier one only refuses sooner). While the
  root still runs, `confirm` ends an idle old shell, but refuses one
  running a command unless `--wait` or `--end`. A console login counts only with `--from-any`,
  recorded as `console`. A shell with no sshd above it is refused, with
  the hint to run `ssh HOST hostgraph confirm TX`. `--from-any` is the
  one recorded override.

  **This replaces the roadmap's "health checks (incl. SSH from
  outside)".** The host cannot test inbound SSH through its own
  firewall (loopback skips it), and the lockout Goal showed that the
  old connection survives a deny rule. A new connection from outside,
  made by the operator, is the outside check. An outside prober (a
  second machine) stays in the test harness only. `CLAUDE.md`'s
  roadmap row changes with it.
- **D16. Health checks.** Built-ins `ssh` and `units`, plus `--check
  CMD`:
  - every check runs once before the session, and a failing one
    refuses the start;
  - then when the root exits, every 10 s, and at confirm (never during
    a `loss` or `max` clock while the root runs); 3 failures in a row
    roll back;
  - the ssh built-in checks the effective config's ports through
    listening sockets: a changed port set is a notice, and the banner
    probe runs only at the end and at confirm.

  No HTTP or TCP built-ins; validators stay in phase 4. The same
  failure rule applies at every point, the clock's start included.

### Open until step 1

- **D13. Detecting a lost connection, and the idle default.** Settled
  at the second review: a loss signal starts a `loss` clock and ends
  nothing; life before the deadline cancels it; the deadline's
  unattended rollback ends the whole session; `confirm` during such a
  clock follows step 5's rule for a running root. Step 5's signals and
  table:
  - the idle limit runs only at the prompt;
  - (d) watches a running command that writes;
  - (e), keepalive on the login socket with a high probe count, read as
    a probe count and never as a reset, would cover the silent command
    and the idle prompt within about a minute. It is recorded, falls
    back to (d) and the idle limit where refused, and can be turned off
    (`--no-keepalive`).

  To decide on spike 1a's numbers:
  - whether (e) is adopted: it changes a socket option on sshd's socket
    for the session's lifetime and puts it back;
  - the idle default, or no idle limit if (e) covers the prompt;
  - (d)'s threshold;
  - the shells' default maximum duration where no login socket is
    found;
  - without (e), whether the silent-command row is accepted or every
    shell gets a default maximum duration.

  *Recommendation:* adopt (e) if it holds on all four targets. Then
  keep a long idle limit (30m) only as a backstop for shells without a
  login socket.
  **Decided at the step 1 review:** (e) adopted, with (d) at 90 s; the
  idle limit stays for every shell, 30m by default, also where (e) is
  set (a middlebox that answers probes; a shell walked away from); a
  4h default maximum duration where (e) is refused or no login socket
  is found, printed at the start; nothing cancels a `max` clock.
- **D14. Who enforces the deadline** (touches invariants 1 and 5). The
  marker is durable before the session's first change. The supervisor
  starts the command only after the watcher has answered. The backstop
  restarts a missing watcher in every state. The boot unit rolls back
  armed transactions, split as spike 1b proposes, and gets a start
  timeout so that a hang delays the boot and never blocks it (this
  reverses phase 2's "no time limit", for every rollback the unit
  runs). `/var/lib/hostgraph/**` is protected as spike 1d proposes. A
  deadline that survives a planned reboot (`--across-reboot`) waits for
  phase 6.
  To decide on spikes 1b–1d: the boot split, the timeout's value, the
  watcher's unit properties, the rule for Hostgraph's own fixed paths.
  **Decided at the step 1 review:** the retry rule, the call limits
  (a late wait that ends is "not finished in 30 s", not a failure), the
  narrower forcing exception; the late unit's position and the link
  fallback as proposals, checked at one boot on hg-sandbox before the
  late part is written; the watcher's unit as spike 1c proposed
  (`OOMScoreAdjust` and the start limit to settle in step 5's second
  half); the fixed-path rule for `/var/lib/hostgraph/**` approved
  (invariant 10).
  **Boot split, accepted at the step 1 review** (step 5 -> Reboot while
  armed): one rollback transaction in two parts split by kind, the
  whole file plan early, then systemd calls that never wait for a job
  (option (b)), everything that runs a program late; the attempt mark;
  90 s; the verdict "changed after the rollback put it back";
  `rollback.sh --pending` late; the same rule for phase 2's resumes.
  Open: the per-call time limit and the late part's ordering (spike 1b
  runs 3-5), the invariant 5 text below.
  *Invariant 5, draft* (the maintainer's OK with two additions, made
  here; the final text goes with step 5's first report; replaces the
  invariant's last two sentences): "A pending marker
  (`/var/lib/hostgraph/pending/`) is durable before the first action.
  At boot the boot units resume it in two parts: early
  (`hostgraph-recover.service`, before `sysinit.target`, within a start
  timeout) the file steps, then only calls to systemd that never wait
  for a job; late (a second unit, after `basic.target`) everything that
  runs a program (units, dpkg). An armed `try` that was not confirmed
  is rolled back at boot by the same two parts. A recovery that hangs
  delays the boot and never blocks it: the early part's timeout ends
  it, the late part resumes it, and one that hung is not retried early
  at the next boot. When the binary is gone, the late part runs
  `rollback.sh --pending`. `rollback.sh` itself keeps no log:
  idempotence alone."
- **D17. Unattended conflict policy, remaining details.** Settled:
  - skip and report, network never blocked (phase 2);
  - the access table (step 4, with the maintainer's additions and the
    firewall's own configuration);
  - access before package;
  - the ssh reload after a forced sshd or PAM file;
  - the account files forced, with the names reported.

  To decide:
  - the 30 s unit-stop limit;
  - what the late boot part does when the early part had conflicts
    (spike 1b);
  - the ssh reload under `ssh.socket` activation (spike 1a; both Ubuntu
    targets use `ssh.socket` with `sshd-socket-generator`);
  - two more access candidates: `/etc/sysctl.conf` with `/etc/sysctl.d/**`
    (`net.*` keys decide access after a reboot), and
    `/etc/cloud/cloud.cfg.d/**`. Recommended: yes to the sysctl files,
    no to cloud-init (its network configuration is rendered into netplan
    or `/etc/network`, which are already on the table; verify in 1b).

  **Decided at the step 1 review:** the 30 s unit-stop limit stays; the
  late part with early conflicts as proposed (evaluated again, a
  conflict reported once); `/etc/sysctl.conf` and `/etc/sysctl.d/**`
  are access objects, `/etc/cloud/cloud.cfg.d/**` is not; the ssh
  reload under `ssh.socket` (`daemon-reload`, then `restart ssh.socket`
  only when its `Listen` changed, else `reload ssh.service` when
  active) as a proposal that step 5's scenario 1 checks; the forcing
  exception in its narrower form (step 5).

### Decided

- **D23. Scope and release.**
  - Phase 3 is 3a and 3b. v0.2.0 is released at the end of 3b.
    v0.1.0-alpha.1 is already published on GitHub with its binary, so
    the roadmap row's "First public release" becomes "release v0.2.0".
  - Item 9 (leftover processes) is in 3a.
  - Item 8 (kernel modules, mounts, tc) is not in phase 3, nor in the
    roadmap. The proposal is in `docs/notes.md`, and the README keeps
    it under "Later".
  - Containers that `docker run` starts: not rolled back in phase 3. A
    step that ran `docker run|start|compose up` or `podman run` is
    listed as not covered (`not_covered_cmds`; maintainer, second
    review). It lands with 3a's rollback changes (step 4).

## Risky work: approvals and panel reboots

The test machines (Verda) have no console: the only actions out of
band are a reboot (a power cycle) and a recreate from the provider's
panel. The GRUB menu is not reachable either (timeout 0; Debian's
`timeout_style=menu`, Ubuntu's `hidden`) and root's password is locked,
so `hostgraph.norecover` and a console login are not options. No
target ever had a usable console: every earlier run "with the
maintainer at the console" was protected by its safety net alone.

**Rule: every risky run must be recoverable by a power cycle from the
panel.** A recreate stays the last resort (cattle), never the plan.

Agreed time, the maintainer available to reboot from the panel, safety
net armed (step 8's rules):

- **Step 1's lockout run with SSH cut** (`test/goal/lockout.sh`). Its
  timers (heal at 4 min, heal and reboot at 10 min) are transient: a
  power cycle kills them, and ufw, enabled by the session, would then
  load its deny rules at boot. **Persistent since the step 1 review**
  (`test/e2e/bootheal.sh`): a oneshot unit in
  `/usr/local/lib/systemd/system`, linked into `sysinit.target.wants`
  there, installed before the session, `DefaultDependencies=no`,
  after `local-fs.target` and `hostgraph-recover.service`, before
  `ufw.service`, `nftables.service`, `netfilter-persistent.service` and
  `network-pre.target`. At the next boot it puts `/etc/ufw` back from
  the copy taken before the run (file operations only) and removes
  itself; the disarm step removes it. A power cycle then boots with
  `/etc/ufw` as before and ufw disabled. Checked on hg-sandbox by
  starting the unit by hand (ordering, `/etc/ufw` unchanged, unit
  gone) and by a `REHEARSAL=1` lockout run (armed, disarmed, nothing
  left); not yet at a real boot, which needs its go (it rewrites the
  host's ufw configuration at boot). The leak check lists armed units
  (`fingerprint.sh`), so a run killed before its disarm is a leak, not
  a stale `/etc/ufw` waiting for the next boot. It heals at every boot
  it sees and is no deadline: it is not step 8's net, where a net that
  fired means the run failed.
- **Every test that changes the host's own firewall, checked for an
  unplanned reboot in the middle** (step 1 review):
  - `rb-net-ufw` (through `net_host_setup` in `test/e2e/lib.sh`): the
    same lockout on the host, with the same transient net. Fixed by
    the same unit (`net_host_setup` installs it, `net_host_exit`
    removes it); it covers any later scenario that uses
    `net_host_setup`. Passes on hg-sandbox with it, leak check clean.
  - The crash test (`test/crash/node.sh`): its session adds `inet
    hgcrash` (an input chain, policy accept, dropping only TCP port 9)
    and a blackhole route in table 177. Kernel state only, nothing in
    a file a boot loads, harmless to SSH: reachable after any reboot.
  - `reboot-units.sh`, `rb-sysctl`: `vm.*` keys in `/etc/sysctl.d`
    (not network): reachable; an interrupted run leaves its file
    (the next run's cleanup removes it).
  - `net-events`, `net-state`, `rb-net`, `rb-net-concurrent`,
    `rb-net-ipset`, `rb-net-iptables`, `rb-net-route`: in a private
    network namespace, the host's network is never touched.
    `test/bench/net-snapshot.sh` reads the host's state only.
  - `test/spike/sshd-silent.sh` (spike 1a): veths and nft tables in
    namespaces only; `test/spike/boot-rollback.sh` (1b) only reads
    ufw's state; `test/machines/provision.sh` disables ufw; `demo/`
    has no network commands. Nothing else touches the host's
    firewall.
- **Spike 1b, every boot on every target**: everything prepared and
  the safety net armed, then a stop and the maintainer's "go" for that
  run on that machine (one "go" per run). The run is one-shot (spike
  1b): the spike unit removes its arm file, synced, before the
  rollback starts, and `hostgraph-recover.service` is bounded to 180 s
  by a drop-in while the run is prepared. A deadlocked boot is released
  by the 180 s limits; a power cycle at any point boots into a machine
  where neither spike unit acts and a pending resume takes at most 180
  s. Its session changes nothing SSH or the network uses.
- **Step 8, the 3a Goal**: it cuts SSH by design, on every target
  (hg-deb13 first). Runs 1 and 2 (expire, confirm) and run 4 (silent
  cut): a power cycle while armed boots into the boot unit's rollback
  of the armed transaction (step 5, Reboot while armed), which restores
  the access files before ufw and sshd load them; if that fails, the
  persistent net (step 8) heals at its time. Run 3 (reboot) is that
  case by design; the boot unit's start timeout and attempt mark (step
  5, as the step 1 report proposes them) make sure the boot always
  finishes. Nothing else is needed.

Approval before running (crashes the machines; no slot needed unless
the maintainer wants one):

- The sysrq crash tests: step 1 (three targets), step 7 (try cases),
  step 17 (after the plan-order and capture changes). A crash is a
  reboot; the boot unit resumes the rollback. Step 1's runs had
  phase 2's unit, with no start timeout: a resume that hung would have
  hung every boot, and a power cycle would not have recovered the
  machine (none did hang; every iteration ended `ok`). Steps 7 and 17
  run with step 5's timeout and attempt mark, so a power cycle recovers
  them.

No machine risk (namespaces only, the host's sshd and network
untouched): spikes 1a, 1c and 1d. Spike 1c changes logind's
`KillUserProcesses` for one test, through a drop-in removed after it
(covered by the leak check).

Approval before landing:

- D14's write-ahead clause (invariant 1) and the watcher's recovery
  path (invariant 5); D17's change to D4.
- The event schema: `try.jsonl`, `taken_by`, `unattended`.
- The rule for `/var/lib/hostgraph/**` (invariant 10, spike 1d):
  approved at the step 1 review; `CLAUDE.md` changes with step 2.
- `CLAUDE.md`'s edits listed below.
- New units installed on the hosts (`hostgraph-try-*.service`
  transient, `hostgraph-try.timer`).
- `provision.sh` installs `curl`, `tmux` and `kbd` (`openvt`): approved
  and done (step 1).

Outward-facing, maintainer only: push, tags, GitHub releases.

## `CLAUDE.md` changes this phase will need

Made: the roadmap row, invariants 5 and 10, the transaction directory, code
layout and commands of 3a, testing, invariant 1's clause on the armed marker
(approved). Not made: the direction section, the pitfalls, `blame` (3b).

- Roadmap row 3: `try --confirm` with confirmation from a new, non-local
  SSH login, which **replaces "health checks (incl. SSH from outside)"**
  (D15). Then: health checks, unattended rollback, `blame`, deferred
  items 1–7 and 9. "First public release" becomes "release v0.2.0"
  (D23).
- Invariant 1: the armed marker is durable before the session's first
  change, and the command starts only after the watcher has answered
  (D14). Invariant 5: unattended rollbacks, armed markers at boot, the
  boot split, and the boot unit's start timeout (the late part resumes
  what the early part did not finish). Invariant 10: `/var/lib/hostgraph/**` whatever the state
  dir.
- A "Phase 3 direction" section: D13's loss signals, D17's policy, D18,
  D20.
- Transaction directory: `try.jsonl`; `/var/lib/hostgraph/armed/`,
  `/var/lib/hostgraph/bin/`.
- Event model: `taken_by` on snapshots.
- Code layout and Commands: `try`, `confirm`, `blame`, `recover --armed`,
  `test/spike/`, the new Goal script.
- Pitfalls, from the spikes:
  - the per-connection sshd process's name by OpenSSH version;
  - `SSH_CONNECTION` going stale in tmux panes;
  - `KillUserProcesses`;
  - transient unit names after a stop;
  - `systemctl start` before `sysinit.target`;
  - `CLOCK_BOOTTIME` against wall time.
- Testing: done with the second review: the repository and
  v0.1.0-alpha.1 are on GitHub, and the maintainer pushes from another
  clone.

## Report back

For each part:

- what works, with the matrix table and the crash test table;
- after step 1: the spike numbers and proposals (sshd's detection times
  per target and case, (d)'s and (e)'s behaviour, the boot split, the
  unit properties, the fixed-path rule);
- for 3a: real transcripts of the Goal (expired, confirmed, reboot,
  silent cut), the time from the cut to a working SSH connection per
  run and target, the cost of `try` over `trace`;
- for 3b: `blame`'s scan time, the apache2 rollback and `trace -- true`
  before and after steps 13 and 14;
- what surprised you: systemd (transient units, timers, logind),
  sshd, kernels, dpkg;
- anything in `CLAUDE.md` that is now wrong.

## Report (step 1)

Step 1 ran on 2026-12-18 (times Europe/Helsinki). Every number below
comes from `docs/notes.md` -> "Phase 3 step 1: runs and spikes", which
also has the per-run timeline. Test scripts only, plus one phase 2 bug
fix (approved): no phase 3 product code.

### Runs

`test/remote.sh all`, leak checks clean on every target:

| Target | before the fix (pass/fail/skip) | with the recover fix |
|---|---|---|
| hg-sandbox (7.0) | 85 / 0 / 0 | 86 / 0 / 0 |
| hg-u24 (6.8) | 83 / 0 / 2 | 84 / 0 / 2 |
| hg-u24 (5.15) | 82 / 0 / 3 | 83 / 0 / 3 |
| hg-deb13 (6.12) | 83 / 0 / 2 | 84 / 0 / 2 |

The one new scenario is `rb-recover-live`.

Rollback crash test (sysrq b, phase 2's boot unit, no start timeout),
every iteration `ok`, every end state identical to an uninterrupted
rollback:

| Target | full | `CRASH_TO=1` | with the fix |
|---|---|---|---|
| hg-u24 6.8 | 37 | 21 | |
| hg-u24 5.15 | 39 | 19 | |
| hg-deb13 | 40 | 19 | 36 (full) |

175 iterations before the fix; the counts per kind (failpoints 13 each,
random, reruns, ended first, no binary, chained) are explained in
notes. The lockout run with SSH really cut (hg-sandbox, 18:31): ok,
neither stage of the safety net fired, the table added outside the
session survived.

### What surprised

- **A phase 2 bug: `hostgraph recover` removed a live rollback's
  pending marker** (spike 1b run 1). It decided without the rollback
  lock. Reachable by a manual `recover` during a rollback, or at boot
  by a reused pid after a power loss during a boot-time resume (about
  6% of such boots). Fixed (recover takes the lock first), scenario
  `rb-recover-live`; no alpha.2 (maintainer), listed for v0.2.0.
- **`systemctl restart` before `sysinit.target` deadlocks**, as the
  spec expected: run 1's `.deb` reinstall (postinst,
  `deb-systemd-invoke`) waited for `sysinit.target`, which waited for
  the boot unit, until the 180 s timeout. And a start job before
  `sysinit.target` pulls `sysinit.target`'s wants in again: that is how
  recover was started a second time.
- **The boot's start jobs are queued at PID 1's startup**, before any
  boot unit runs: a link removed early cancels nothing, even after a
  `daemon-reload` (a disabled unit started); a unit file or drop-in put
  back early is not in effect until a `daemon-reload`. Only `stop
  --no-block` cancels a queued start (runs 3 and 4).
- **The split's own effect** (runs 2 and 4): with the early part
  making no unit calls, the boot started the session's daemon from its
  link, and the daemon wrote into a directory the late part then had to
  keep (exit 4). Decided: option (b).
- **Kernel values differ between plain boots**: `kernel.threads-max`,
  `user.max_*_namespaces`, `net.ipv4.tcp_mem` and `udp_mem` (derived
  from the memory available at boot, which varies by about 100 KB),
  and `nf_conntrack`'s keys on a long-running machine (the module
  loaded by earlier ufw tests, gone after a reboot). In the spike's
  per-boot ignore list.
- **sshd**: the Verda image appends `ClientAliveInterval 120` to
  Debian 13's `sshd_config` (Debian's default is 0); stock Ubuntu 24.04
  and 26.04 and Debian 13 never notice a silent peer by themselves. A
  channel over a ControlMaster connection runs under the master's
  per-connection process (its start time is the master's).
- **Kernels**: a netfilter drop in the sender's output hook is not a
  loss (the stack retransmits, keepalive sees nothing): spike 1a drops
  at the receiver on both ends (notes -> Kernel quirks).
- **logind**: `KillUserProcesses=yes` never kills root's processes
  while `KillExcludeUsers` is empty; it must be non-empty without root.
- **No console on the test machines** (Verda), no GRUB menu: every
  risky run is now built to recover by a power cycle from the panel;
  `hostgraph.norecover` is no way out there.
- **Boot pids repeat** (hg-deb13: recover's pid 545-578 in most of 97
  boots): a pid alone never identifies a process across boots.
- Not a surprise but recorded: cloud-init did not rewrite
  `/etc/netplan/50-cloud-init.yaml` at any boot today (dated Dec 8).

### D13: sshd and a silent peer (spike 1a)

| Case | hg-sandbox 7.0 | hg-u24 6.8 | hg-u24 5.15 | hg-deb13 6.12 |
|---|---|---|---|---|
| ClientAlive (interval/count) | 0/3 | 0/3 | 0/3 | 120/3 (image) |
| idle prompt, sshd closes | 8053 s (kernel keepalive) | 8029 s | expected as 6.8 (same sshd, same keepalive; not measured) | 478 s (ClientAlive) |
| output pending, sshd closes | 954 s (`tcp_retries2`) | 956 s | 949 s | 941 s |
| (e) 3 unanswered probes, idle / silent command | 40 / 39 s | 39 / 39 s | 41 / 41 s | 40 / 39 s |
| (e) count back to 0 | 9-10 s | 9-11 s | 10-11 s | 10-11 s |
| (e) kernel reset at 30/10/127 | 1326 s | 1327 s | 1329 s | not reached (ClientAlive first) |
| (e) `KEEPINTVL` stretched after 2 probes | holds the reset off | holds | holds | not measured |
| outages 60 s / 300 s, output and silent | all survived | all survived | all survived | all survived |
| (d) on 300 ms + 20 % loss, healthy | `lastack` up to 71 s | not run | not run | not run |

(e) worked on every target (`pidfd_getfd` on `ptrace_scope` 1 and 0,
`EPERM` cleanly as an unprivileged user), changed nothing on a healthy
connection, and its old values were read and put back exactly. It does
not see a loss while output is pending (keepalive does not run with
data in flight), nor a silent command under sshd's ClientAlive (its
messages are data): (d) sees both. Together they covered every case
on every target.

Proposals:
- **adopt (e)**, with (d), as step 5 describes;
- **idle default**: no idle limit at the prompt where (e) is set (it
  covers the prompt in about 40 s); 30m only for shells without a login
  socket;
- **(d)'s threshold: 90 s** without an ACK for unacked output (it
  reached 71 s on a healthy link with 20 % loss each way; it only
  starts a `loss` clock, which the next ACK cancels);
- **shells where (e) is refused or no login socket is found**: a
  default maximum duration of 4 h, printed at the start, `--max` to
  change it; the silent-command row is otherwise uncovered there.

### D14: the boot split (spike 1b), the watcher's unit (1c), fixed paths (1d)

**Accepted by the maintainer** (step 5 -> Reboot while armed): one
rollback transaction in two parts split by kind; the whole file plan
early, package files and database included; then systemd calls that
never wait for a job (option (b), with its limits: only those calls,
units from the snapshots, each call limited, skipped and left late on a
timeout or error, never failing or delaying the file plan); everything
that runs a program late; the attempt mark; 90 s; the verdict "changed
after the rollback put it back"; the same-content rule only in the late
part's recheck; `rollback.sh --pending` late; the same rule for phase
2's resumes (its own commit, gated by step 7).

**Proposed here, for your OK** (written into step 5 as proposals):
- the attempt mark's retry rule: a timed-out attempt (recorded by the
  SIGTERM handler, as run 3 showed it can, and by the late part) is not
  retried early; an attempt with no outcome (a power loss) is retried
  once, then skipped;
- the per-call limits (below);
- the late unit's position: `DefaultDependencies=no`, explicit
  `After=basic.target`, wanted by `multi-user.target`, so that nothing
  waits for it; the reinstall and dpkg checks once `multi-user.target`
  is reached. The probe did **not** test this: its unit had default
  dependencies, so `multi-user.target` waited for it; it showed only
  that waiting calls after `basic.target` work for units not ordered
  after it;
- the exception that lets D17 force an access file in the late part: a
  unit the session enabled, started or changed ran in this boot before
  the early part's end (`InactiveExitTimestampMonotonic` against the
  early part's recorded end), or after a failed cancel;
- a unit whose file the early part removed: its links (from the
  snapshot) removed as files before the reload, since systemd 255
  refuses `disable` without the file. Not tested at a boot.

The boots (one-shot armed, each with a "go"):

| Run | Target | Mode | Early part | SSH back | Late part |
|---|---|---|---|---|---|
| 1 | hg-deb13 (systemd 257) | plain, 180 s | files in 1.3 s, then the reinstall's deadlock until the timeout (184 s) | 195 s | rollback interrupted (the recover bug) |
| 2 | hg-deb13 | split | 0.5 s (5 actions) | 20 s | exit 4: the session's daemon wrote `main.2` in between |
| 3 | hg-deb13 | hang, 90 s, probes | SIGSTOP at 5.0 s, SIGTERM at 94.5 s (recorded), killed | 104 s | `recover` exit 0, as before the session |
| 4 | hg-sandbox (259) | split, probes | 1.0 s + calls 0.4 s | 21 s | exit 4, as run 2 |
| 5 | hg-u24 6.8 (255) | split, probes | 1.0 s + calls 0.4 s | 21 s | exit 4, as run 2 (`pre.2`) |

Probes (runs 3-5), in the product's order (files, enablement calls with
`--no-reload`, one `daemon-reload`, `--no-block` jobs):

| Check | Result |
|---|---|
| drop-in put back early | not in effect until the reload (`NeedDaemonReload=yes`, the session's `ExecStart`); after it, the restored one ran |
| link removed early | the queued start job stays, even after the reload; the unit started though disabled |
| binary removed early | 203/EXEC, unit left failed |
| `disable` + `stop --no-block` | queued job cancelled, unit never active |
| masked sshd unmasked, enabled, `start --no-block` | up in the same boot, banner answered |
| call times before `sysinit.target` | enablement 7-31 ms, `daemon-reload` 200-277 ms, `--no-block` 9-31 ms |
| waiting calls after `basic.target` | `restart` of an sshd unit 35-104 ms, `start` 23-68 ms, no deadlock |
| window between the parts | to `basic.target` 1.8-2.8 s, to the late unit after `multi-user.target` 2.8-3.5 s |

Proposed limits: 5 s per early call, 10 s for `daemon-reload`, 30 s
for all early calls together (25-50 times the measured values); late:
30 s per waiting call, 10 s for `daemon-reload`.

**Size of step 5's boot work** (replaces the notes' estimate, which was
for option (a)): the early mode (file plan only, no `list-units`), the
marks and the retry rule, option (b)'s calls with limits and the unit
choice from snapshots, the link fallback, the late unit and its two
positions, the new verdict, the scoped same-content rule, the
exception test, `rollback.sh --pending` late with restarts of the units
behind restored files. About 1000-1300 lines with unit tests, the two
scenarios with a reboot, the crash cases of step 7; four to five days.
Moving phase 2's resumes onto it is a further commit, about a day,
gated by step 7's crash tests on all four targets.

**The unit re-trigger** (the recover fix): keep
`hostgraph-recover.service` startable again; with the lock a second
start is harmless, and the early part starts no job that could start
it again.

**The watcher's unit (1c), the same on systemd 255, 257 and 259**
(proposed):
`systemd-run --unit hostgraph-try-<id> -p Restart=on-failure
--collect`. It restarts after `kill -9`, survives the end of the login
that started it (also with `KillUserProcesses=yes`), is seen by
`is-active` from another login, and with `--collect` its name is free
again after a failure (without it: "already loaded" until
`reset-failed`). `NetworkNamespacePath=` works (tests only).

**Fixed paths (1d):** with `--state-dir` elsewhere, a session can
create, change or remove entries under `/var/lib/hostgraph/pending/`,
and its rollback would undo them (every path class `system`). Proposed
rule, whatever the state dir: `/var/lib/hostgraph/**` guarded, never
restored, record-only (needs the OK: invariant 10).

### D17: remaining details (proposals)

- **The 30 s unit-stop limit**: keep 30 s, the same as the late part's
  waiting calls; a stop that times out is reported, the rollback goes
  on.
- **The late part when the early part had conflicts**: it evaluates
  every step again; a step the early part skipped as a conflict is a
  conflict again, reported once (not twice); a step it skipped
  because a filesystem was not mounted is done late; access objects
  were already forced early (D17), so nothing waits for the late part.
- **The ssh reload under `ssh.socket`** (both Ubuntu targets; the
  port comes from `sshd-socket-generator`, which reads `sshd_config`):
  proposed after a forced sshd file: `daemon-reload` (the generator
  runs again), then `restart ssh.socket` only when its `Listen` changed,
  else `reload ssh.service` when active. Not measured in step 1; step
  5's scenario 1 (an `ssh.socket` drop-in, or ssh masked) checks it.
- **Access candidates**: yes to `/etc/sysctl.conf` and
  `/etc/sysctl.d/**` (runs 2 and 4: `systemd-sysctl` became active
  within 0.1 s after the early part, with the files it restored); no to
  `/etc/cloud/cloud.cfg.d/**` (no boot today rewrote the netplan file).

### Questions

1. Invariant 5's new wording (spec, Decisions -> D14): OK on the text?
2. D13: adopt (e) with (d) at 90 s; no idle limit where (e) is set, 30m
   without a login socket; 4 h default maximum where (e) is refused?
3. D14's proposals above: the retry rule, the per-call limits, the late
   unit's position, the exception test, the link fallback?
4. The watcher's unit properties (1c), and the fixed-path rule for
   `/var/lib/hostgraph/**` (1d, invariant 10)?
5. D17: keep the 30 s stop limit; the late part with early conflicts
   as above; the ssh reload under `ssh.socket` as proposed (checked by
   step 5's scenario 1); sysctl files yes, cloud-init no?
6. The same-content rule is scoped to the late part's recheck. Should
   it become global? I would keep phase 2's rule for user-run
   rollbacks: there a rewrite with new times is someone's change after
   the session, and the user can still `--force`.
7. `test/goal/lockout.sh` needs its persistent net before its next run
   (Risky work); I will add it in step 8 unless you want it earlier.

### `CLAUDE.md`

Missing now: `docs/releases/` (release notes collected during a phase)
in Code layout. Wrong now: invariant 5's boot behaviour (after the OK above; today it
still says the unit runs `rollback.sh --pending` and implies no time
limit). To add with step 5: the pitfalls "`systemctl start` before
`sysinit.target`", "the boot's start jobs are queued at PID 1's
startup", "recover takes the rollback lock". For step 11: the session
end line and `show` count originals differently (6 vs 15, spec step
11).
