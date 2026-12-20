# `hostgraph try`

Draft: the commands, the deadline, the watcher, the loss signals and
confirmation are written with phase 3 step 9. This file holds, for now,
what an unattended rollback cannot restore.

## Limits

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

### How late a deadline rollback can be

The unattended rollback at the deadline (`rollback --unattended
expired`) waits for at most these, in this order; what has no bound of
its own is named.

1. **What the session left running** (its root, leftovers): SIGHUP to
   the root, 5 s; SIGTERM to the cgroup, `cgroup.kill` after 10 s.
   Bound: 15 s.
2. **The supervisor's session end.** The rollback waits for the
   supervisor to exit: 10 s when the session had already ended
   (`endSessionEnd`: it writes `rollback-started`, waits, and goes on
   either way), 120 s after a stop (then it defers, exit 5, and the
   watcher retries; nothing is rolled back yet). Inside session end:
   - Before the packages, **no clock of its own**: the `final` pass
     (it hashes every touched file: 320-360 ms for an apache2 install,
     72-76 MB), the snapshots after (units 17-24 ms, sysctl, network),
     the risk-zone rescan (5-9 ms for `/etc`), `meta.json`. These grow
     with what the session touched; the rollback's own wait (10 s or
     120 s) is their bound.
   - **The packages** (`debs.keep`, one clock for all of it): once the
     rollback is seen, downloads stop at once; the local work (`dpkg-deb
     -f`, the copy or hard link of each `.deb` from apt's cache, its
     sha256, the member passes) gets **8 s in all**, then stops: what is
     left has no members, its unsaved files stay as the session left
     them (exit 4, the repair command named). Measured on hg-sandbox: a
     298 MB `.deb` hashed in 0.3 s, copied and synced in 0.3 s, its
     whole tar (395 MB, 3124 entries) passed in 0.65-0.9 s.
   - `rollback.sh`: written after the packages, no clock of its own
     (it grows with the plan); the rollback does not need it to run.
3. **The rollback itself**: grows with the plan (1.2-1.6 s for the
   test package's upgrade, `pkg-fetch-cancel`). Its own end then keeps
   the `.debs` of the versions it took away, **after** its summary, the
   pending marker's removal and the release of its locks (the state
   dir's and dpkg's): 60 s per download, 120 s for all of it, one clock
   (`docs/rollback.md` -> Packages). Nothing a person needs waits for
   it: `list`, `show`, a rollback of another transaction and dpkg's
   lock work meanwhile (`pkg-fetch-cancel` part 2); only `--script` of
   that rollback refuses until it ends, and a rollback of it cuts the
   download short (part 3: 1.1 s).

So the hard bounds are 15 s (the stop) and 10 s or 120 s (session end);
inside them the package part is at most 8 s once the rollback is seen.
Beyond those bounds the lateness is the rollback's own work.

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
