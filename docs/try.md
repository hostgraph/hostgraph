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

### Session end does not delay the deadline

Session end keeps the `.deb` of a package whose files were not all
saved, fetching it with `apt-get download` when apt's archive cache
lacks it (`docs/rollback.md` -> Packages). The `try` clock starts when
the session's root exits, before that; at the deadline, the unattended
rollback finds the supervisor still in session end and writes
`rollback-started` in the session's directory: the download is
cancelled, session end records why and finishes, and the rollback goes
on after 10 s at most (measured: the whole rollback 1.3 s with a
hanging mirror, scenario `pkg-fetch-cancel`). The package's unsaved
files then have no `.deb`: "original not saved".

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
