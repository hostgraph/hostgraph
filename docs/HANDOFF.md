# Handoff

## Phase

Phase 2 (rollback). Part 2a (steps 1–8, file rollback) is done and
accepted. Part 2b: steps 9–12 are accepted. Step 13 (network) is
implemented and green on the matrix. The lockout Goal and the first host
firewall run on hg-sandbox and hg-u24 are still to come, each at a time
agreed with the maintainer. Steps 14–15 and the supervised reinstall are
not started.

## Works

`test/remote.sh all` passes with clean leak checks. The skips are kernel
features missing on that target (`file_setattr`, `setxattrat`, Landlock
ABI 1) and `rb-net-ufw` on targets not in `test/e2e/net-allowed`.
`zig build test` passes. The rollback crash test passed on every target
(step 11 and 12 runs: `docs/notes.md`).

- Phase 1 (`trace`, `begin`/`end`/`checkpoint`, `list`, `show`;
  `docs/events.md`) and part 2a, file rollback (`docs/rollback.md`).
- Step 9: path classes drive capture (`docs/path-classes.md`).
- Step 10, packages (`src/pkg/`, `docs/rollback.md` -> Packages).
- Step 11, units (`src/units/`, `docs/rollback.md` -> Units).
- Step 12, kernel parameters (`src/sysctl/`, `docs/rollback.md` -> Sysctl).
- Step 13, network (`src/net/`; `docs/events.md` -> Network state;
  `docs/rollback.md` -> Network):
  - Snapshots `net/before.txt`, `after.txt` and `cp-N.txt`: nft, the
    iptables-nft and legacy saves, ipset, and `ip -j`
    link/addr/route/rule. A part is taken only when its kernel side is
    loaded. `after.txt` is written through a temp name.
  - Attribution: `net` events (netlink sockets, legacy replaces, SIOC*
    ioctls), the nf_tables NEWGEN listener (exact per process), and
    steps by tool. `netstate` events per changed object at session end.
    `show` prints them per step.
  - Rollback, after the unit stops and before the files:
    - a three-way check per object (start, end, live); a table with a
      conflict is left whole;
    - one `nft -f` per table, `iptables-*-restore --noflush` per table,
      ipset per set, then `ip` commands in dependency order;
    - netlink deletes of the tables and builtin chains iptables-nft
      created;
    - then the `net.*` keys.
    Every action is logged (synced) with its objects, and its input is
    kept in the rollback transaction's `net/`. The live state is read
    again at the end. Nothing is done after a reboot. A crashed session
    puts nothing back.
  - `rollback.sh` does the same per object it can read back: chain,
    block, ipset element; a whole table or set only when the session
    created or removed it.
  - The boot unit is ordered before `network-pre.target` and the
    firewall loaders.
  - `/run/systemd/network` is `run-config`.
  - Verified by `rb-net`, `rb-net-route` (dependency order, `--to`,
    binary and script), `rb-net-iptables` (nft hidden from PATH; a
    crash after the first network action; a path-less session; a
    crashed session), `rb-net-concurrent` (outside rules in the same
    tables, binary and script), `rb-net-ipset`, `net-state`, and
    `rb-net-ufw` (the host firewall, binary and script, hg-deb13 only,
    behind the safety net). Except `rb-net-ufw`, they run in a private network namespace.
  - `test/goal/lockout.sh` was rehearsed on hg-deb13 with `REHEARSAL=1`
    (nothing cut).

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Network:
  - Physical links the session added or removed, multipath, encap and
    nhid routes, and ipset sets the session redefined are reported, not
    put back.
  - ipset changes are attributed by step only (ipset sends no
    notifications).
  - `rollback.sh` cannot delete an iptables-nft table without `nft`
    (Debian 13 default): it empties the chains and exits 4.
  - `rollback.sh` checks only the presence of addresses, routes and
    rules.
  - A crashed session's network changes are not known.
  - After a reboot nothing is done: the state comes back from the
    restored files. netplan's generator runs before the boot unit.
  - `ip` commands run one by one; rtnetlink has no transactions.
- Every session pays six snapshots: units, sysctl and network, at start
  and end.
- The fallback `dpkg -i` runs maintainer scripts outside a session. They
  are not recorded, and a rollback of the rollback does not undo them.
- `rollback.sh` cannot hold dpkg's locks.
- A hard link's other names the session never named are not restored.
- Without the binary, `rollback.sh --to N` followed by a full
  `rollback.sh` is a dead end (conflicts).
- `syncfs` barriers flush whole filesystems (D10). `rollback.sh` is slow
  on big plans.
- The leak check ignores the `nf_conntrack_*` and `nf_log.N` sysctl
  keys. They change when a module loads (ufw, nat or LOG rules), and
  modules are never unloaded. This is a blind spot.
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing in code. Step 13's remaining runs are listed in Next.

## Next

1. Maintainer review of step 13.
2. The lockout Goal (`test/goal/lockout.sh hg-deb13`) at an agreed time.
   The first host firewall run (`rb-net-ufw`) on hg-sandbox and hg-u24
   (6.8, 5.15), each at an agreed time; then add those targets to
   `test/e2e/net-allowed`.
3. Supervised reinstall: must be done before 2b is done (approved). The
   fallback reinstall from `debs/` runs inside a supervised transaction
   of the rollback. For `rollback.sh` it stays a documented limit.
4. Step 14 (risk zone: measure and propose only), step 15 (crash tests
   part 2, with the `before-net` and `after-net-action` failpoints under
   sysrq; e2e covers them without a reboot).
5. When convenient: `final` for directories moved by an ancestor; a
   record from `rollback-to-N.sh`; a copy of the binary for the boot
   unit; one batch barrier per removed tree (`docs/notes.md` → For
   phase 2).

## Questions

- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.
- Step 13: times for the lockout Goal and for the first host firewall
  runs on hg-sandbox and hg-u24.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-deb13 rb-net rb-net-concurrent   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all                      # crash test (crashes the machines, ~3 h)
ssh hg-u24 bash /root/hostgraph/test/crash/reboot-units.sh arm bin early   # units over a reboot; then `check`, `cleanup`
REHEARSAL=1 test/goal/lockout.sh hg-deb13   # the lockout Goal's script, nothing cut; without REHEARSAL only at an agreed time
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
python3 /root/hostgraph/test/e2e/goal-2a.py /root/hostgraph   # the 2a Goal, real output
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # files, packages, units, sysctl, network per step
hostgraph rollback abc123 [--to LABEL] [--dry-run] [--no-units]
hostgraph recover             # resume interrupted rollbacks
test/bench/apt-install.sh apache2 3                    # overhead (changes the host)
test/bench/net-snapshot.sh    # network snapshot cost (namespaces only)
```
