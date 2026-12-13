# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9–13 are accepted. The supervised reinstall is
implemented and green on the matrix. Step 14 (risk zone) is measured and
a proposal waits for the maintainer's OK; nothing of it is implemented.
Step 15 is not started.

## Works

`test/remote.sh all` passes with clean leak checks. The skips are kernel
features missing on that target (`file_setattr`, `setxattrat`, Landlock
ABI 1). `zig build test` passes. The rollback crash test passed on every
target (step 11 and 12 runs: `docs/notes.md`).

- Phase 1 (`trace`, `begin`/`end`/`checkpoint`, `list`, `show`;
  `docs/events.md`) and part 2a, file rollback (`docs/rollback.md`).
- Step 9: path classes drive capture (`docs/path-classes.md`).
- Step 10, packages (`src/pkg/`, `docs/rollback.md` -> Packages).
- Supervised reinstall (`docs/rollback.md` -> Packages, item 4): the
  binary runs the fallback `dpkg -i` from `debs/` as `hostgraph trace
  --part-of <rollback> -- dpkg -i ...`, a transaction of its own
  (`meta.json` `part_of`, listed in the rollback's `parts`). A rollback of
  that rollback checks its refusals and conflicts first, rolls the parts
  back newest first, then plans itself again (objects a part's rollback
  put back as copies count as the rollback left them). `show` prints
  `part of` / `parts`. Verified by `rb-pkg-upgrade` (refusals before the
  parts, a blocking conflict, a second part, a part's conflict stopping
  the rollback, `--force`, the session's end state back, a rerun).
- Step 11, units (`src/units/`, `docs/rollback.md` -> Units).
- Step 12, kernel parameters (`src/sysctl/`, `docs/rollback.md` -> Sysctl).
- Step 13, network (`src/net/`; `docs/events.md` -> Network state;
  `docs/rollback.md` -> Network): snapshots (nft, iptables-nft and legacy,
  ipset, `ip -j`), attribution (`net` events incl. SIOC* ioctls, the
  nf_tables NEWGEN listener, steps by tool), `netstate` events, rollback
  after the unit stops and before the files (three-way check per object,
  per-table `nft -f` / `iptables-restore --noflush`, ipset, `ip` in
  dependency order, netlink deletes, then `net.*` keys), the same in
  `rollback.sh` per object it can read back. Verified by `rb-net`,
  `rb-net-route`, `rb-net-iptables`, `rb-net-concurrent`, `rb-net-ipset`,
  `net-state`, `net-events` (incl. SIOCADDRT, SIOCDELRT, SIOCSIFFLAGS via
  `hg-testhelper net-ioctls`) in private network namespaces, and
  `rb-net-ufw` on the host firewall of every target in
  `test/e2e/net-allowed` (on the provider's Ubuntu images the session
  also deletes their `allow 22/tcp` rule). `rb-net-ufw` may run in the
  full matrix unattended, behind the safety net.
- The lockout Goal (`test/goal/lockout.sh`) passed on hg-deb13. On
  hg-sandbox and hg-u24 only rehearsals ran (`REHEARSAL=1`, rule deletion
  included).
- Safety net for host firewall tests (`net_host_setup` in
  `test/e2e/lib.sh`, `lockout.sh`): heal at +3 min (ufw disabled,
  `/etc/ufw` put back, ruleset, ufw's sysctl keys), heal and reboot at +8
  min. `net_host_setup`'s timers were fired on hg-sandbox and left the
  host as before; `lockout.sh`'s were armed and checked, not fired.
- Step 14 measurements (`test/bench/risk-zone.sh`, `hg-testhelper
  risk-bench`) on hg-sandbox, hg-u24 6.8, hg-deb13, with and without
  apache2; numbers and the proposal in `docs/notes.md` -> Risk-zone
  pre-copy.

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Network: physical links, multipath, encap and nhid routes, and
  redefined ipset sets are reported, not put back; ipset is attributed by
  step only; `rollback.sh` cannot delete an iptables-nft table without
  `nft` (exits 4) and checks only the presence of addresses, routes and
  rules; a crashed session's network changes are not known; nothing is
  done after a reboot; `ip` commands run one by one.
- Supervised reinstall limits: `rollback.sh` runs the reinstall
  unsupervised, and a `rollback.sh` of a rollback does not know its parts
  (their changes are conflicts). `recover` resumes an interrupted part's
  rollback, not the rollback of the rollback that started it (run it
  again). A reinstall killed by its 10-minute timeout leaves a crashed
  part (untested).
- Changes made in `/etc` by daemons for the session (hostnamed,
  timedated, ...) have no original until step 14 is implemented.
- Every session pays six snapshots: units, sysctl and network, at start
  and end.
- `rollback.sh` cannot hold dpkg's locks.
- A hard link's other names the session never named are not restored.
- Without the binary, `rollback.sh --to N` followed by a full
  `rollback.sh` is a dead end (conflicts).
- `syncfs` barriers flush whole filesystems (D10). `rollback.sh` is slow
  on big plans.
- The leak check lets the conntrack modules' sysctl keys appear (not
  change); it ignores `nf_log.N`. Modules are never unloaded.
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing. Step 14 stops at the proposal by agreement.

## Next

1. Maintainer's decision on the step 14 proposal (`docs/notes.md` ->
   Risk-zone pre-copy); then implement it with `rb-external`.
2. Step 15: crash tests part 2 (testpkg install and upgrade, its unit,
   nft rules and routes in test tables; the `before-net` and
   `after-net-action` failpoints under sysrq). Crashes the machines: tell
   the maintainer before starting.
3. After steps 14 and 15: ask the maintainer for a time for the lockout
   Goal on hg-sandbox, hg-u24 6.8 and hg-u24 5.15 (always at an agreed
   time); then the 2b Goal (apache2) on all four targets.
4. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; a copy of the binary for the boot
   unit; one batch barrier per removed tree; the session snapshots in
   parallel (`docs/notes.md` → For phase 2). For phase 3: network access
   after a crashed session (`docs/notes.md` → For phase 3).

## Questions

- Step 14: the proposal as a whole; on by default; durable tar at start
  (crashed sessions keep originals) vs unsynced blobs (4–13 ms cheaper);
  unit files under `/etc/systemd/` left to the unit step.
- A rollback of a rollback interrupted between its parts and its own
  steps is not resumed at boot (invariant 5 covers each rollback, not the
  sequence): acceptable as documented, or a pending marker for the
  sequence?
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-deb13 rb-net rb-pkg-upgrade   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test (crashes the machines, ~3 h)
REHEARSAL=1 test/goal/lockout.sh hg-deb13   # the lockout Goal's script, nothing cut; without REHEARSAL only at an agreed time
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # files, packages, units, sysctl, network per step
hostgraph rollback abc123 [--to LABEL] [--dry-run] [--no-units]
hostgraph recover             # resume interrupted rollbacks
test/bench/risk-zone.sh 5     # risk-zone pre-copy cost (writes /var/tmp/hg-risk-bench only)
test/bench/apt-install.sh apache2 3                    # overhead (changes the host)
```
