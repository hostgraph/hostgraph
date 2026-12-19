# Handoff

## Phase

Phase 3: steps 1–4 are done. Step 5's first half, the boot split, is
committed in its first form. The maintainer then decided a redesign:
R1–R5, a full reboot after the file plan. That redesign is implemented,
uncommitted, and stopped at a finding at a real boot (see Questions).
Step 5's second half (`try`) is partly written (see Half-done). Phase 2
is done. v0.1.0-alpha.1 is published on GitHub by the maintainer, and
its tag stays where it is.

## Works

- Phases 1 and 2 as documented (`docs/events.md`, `docs/rollback.md`,
  `docs/path-classes.md`). Steps 2–4: the class `hostgraph`, the boot
  unit's binary, leftovers stopped, `--unattended` (D17).
- **Boot split, redesigned (uncommitted)**. `docs/rollback.md` does not
  describe it yet.
  - The early part (`recover --boot`) runs the file plan, with the
    enablement links put back as files (`units.rb.linkFiles`). It makes
    no systemd call except the reboot request.
  - If a file, link or reinstall changed in a boot (the `stepped` mark),
    the machine reboots once when the file plan is done. The `rebooted`
    mark carries the boot id and is synced before
    `systemctl --no-block start reboot.target`.
  - After that reboot, the late part runs only the reinstall, the dpkg
    checks and the report: no unit phase at boot.
  - R5: no reboot if not every file is back, a reinstall failed, or
    `/etc/crypttab` or the kernel command line may need a passphrase
    (`bootsplit.needsPassphrase`, with 26 shared cases in
    `src/rollback/crypttab_cases.txt`). Instead `needs_person`
    `reason=reboot` is written, plus wall and the journal, and the
    marker stays.
  - `.second` (a file changed again after the one reboot): the file is
    put back, there is no second reboot, the rollback ends with exit 4,
    the marker is removed, and `needs_person` is written.
  - `rollback.sh --pending --at-boot` follows the same rules: exit 6
    asks the late unit to reboot.
  - `try` prints one line when a disk may wait for a passphrase.
  - On a resume, paths that the rollback's own finished reinstalls
    changed count as done: the parts' logs for the binary; the
    `reinstalled` mark and its ctime window for rollback.sh (see
    Questions).
- Verified:
  - `zig build test`.
  - e2e on hg-deb13: rb-bootsplit (9 cases), rb-units, rb-pkg-upgrade
    (incl. rollback.sh at boot with a reinstall), rb-crypttab,
    rb-recover-live, recover-bin, rb-resume, rb-unattended, rb-script,
    rb-sysctl, rb-checkpoint.
  - rb-bootsplit (10 cases, incl. `.second`) on hg-sandbox.
  - Real boots on hg-sandbox, all PASS: ssh, fw, mask, netplan (no
    hgtdummy0 after the reboot), netplan-slow, hang-slow, hang-kill,
    hang-held (three boots). Each case takes about 40 s from crash to
    ready.
- Spikes, already run (to go into `docs/notes.md`):
  - A full reboot requested from a unit ordered like the early unit
    cancels the queued multi-user starts.
  - `Before=systemd-tmpfiles-setup.service` makes no ordering cycle on
    systemd 255, 257 or 259.
  - `journalctl -b` rejects a dashed boot id on all three. The harnesses
    strip the dashes.

## Does not work

Full list: `docs/notes.md` -> Known gaps; `docs/rollback.md` -> Limits.

- `split.sh recheck-session` FAILs at a real boot: exit 4 instead of 0
  (see Questions).
- Not rolled back: kernel modules, mounts, tc qdiscs.

## Half-done

- **Boot split redesign**, uncommitted. The code builds and its tests
  pass. Not done yet:
  - docs: rollback.md, events.md (the marks `stepped`, `rebooted`,
    `reinstalled`; meta.json `reboot`; `needs_person` `reason=reboot`),
    docs/try.md limits, CLAUDE.md (invariant 5, Phase 2 direction, the
    hidden options `recover --test-no-reboot` and `_crypttab`), notes.md,
    releases/v0.2.0.md;
  - real boots not run: recheck-other, reload, `reboot-units.sh` (bin
    and nobin, early and late);
  - `test/remote.sh all` and the crash test on the four targets
    (`test/crash/node.sh` and `rollback-crash.sh` now wait for `ready`
    and check both boots; not run yet).
- **`try`** (step 5, second half), not committed:
  - written: `src/try/*`, `src/linux/sockdiag.zig`;
  - wired: `hostgraph try` (supervise.zig), arming in session.zig,
    `_watch`, `recover --armed`;
  - tried by hand on hg-deb13 (an expiry, a backstop restart);
  - not written: `hostgraph confirm`, the boot units for `armed/`, the
    watcher's end snapshots, e2e scenarios, docs, step 6.

## Next

1. The maintainer's answers (Questions).
2. Finish the redesign: docs, the remaining real boots, `test/remote.sh
   all`, the crash test on four targets, commit.
3. `try` through step 6; stop with real output on hg-sandbox.

## Questions

- **A write after the early part's verify, before the reboot.** Seen in
  `recheck-session`: a unit of the session, started at boot from its
  link before the early part removed it, rewrote the restored sshd
  config about 0.1 s after the verify. B2 started from the rewritten
  file. B2's boot part forced it back, which is `.second`: no reboot,
  exit 4. A write at shutdown (ExecStop) has the same effect. Options:
  keep exactly one reboot (a person decides), or allow a second reboot
  only for changes made before B2 started, with a cap of two.
- **Resume after the rollback's own reinstall.** The paths of its
  finished parts count as done. For rollback.sh, so does a ctime window.
  That window is a rule about when a file was written, which R4
  excludes, and it applies before D17 forces access objects. Keep,
  change, or finish before the reboot?
- **The R5 reading.** "Every file is back" is read strictly: a skipped
  conflict also prevents the reboot.
- Invariant 5's new text is waiting for the maintainer's OK.
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server (no remote; the
maintainer pushes):

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check
test/remote.sh all                        # whole matrix
test/crash/rollback-crash.sh hg-deb13 [RANDOM [NOBIN]]   # crashes the machine
ssh hg-sandbox bash /root/hostgraph/test/boot/split.sh arm CASE   # then: ready (poll), check, cleanup
ssh hg-sandbox bash /root/hostgraph/test/crash/reboot-units.sh arm bin|nobin early|late   # then: ready, check, cleanup
```

Risky runs must be recoverable by a power cycle (no console):
`docs/phases/phase-3.md` -> Risky work.
