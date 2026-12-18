# Handoff

## Phase

Phase 2 (rollback) is done and accepted: part 2a (steps 1–8, file
rollback) and part 2b (steps 9–15 and the supervised reinstall).
v0.1.0-alpha.1 is published on GitHub (github.com/hostgraph/hostgraph)
with its binary, by the maintainer; its tag stays where it is. The
history was rewritten before the first push (provider name, a test
machine's host name, author e-mail: the GitHub noreply address, also
this clone's `user.email`); `.git/filter-repo/commit-map` maps old
hashes to new.

Phase 3 is specified in `docs/phases/phase-3.md`, revised after the
maintainer's first review; status draft, not approved. Decided: D12,
D15 and D16 (with the review's changes), D18–D23. Open until step 1's
spikes: D13, D14, D17's remaining details. Phase 3 is parts 3a and 3b
(v0.2.0 at the end); kernel modules, mounts and tc are out of it
(`docs/notes.md` -> Kernel modules, mounts and tc: a proposal). No
phase 3 code exists.

## Works

The last full `test/remote.sh all` passed with clean leak checks on all
four targets (85 scenarios; skips: `file_setattr`, `setxattrat`,
Landlock ABI 1 on the kernels that lack them). It ran on the code of the
commit "Rollback keeps a created directory at its final name"
(inferred from the logs' times; the logs record no commit). Since then
`src/` and `test/` changed only for `--version` and a usage line break,
checked by `show-list` on hg-sandbox. `zig build test` passes.

- Phase 1 (`trace`, `begin`/`end`/`checkpoint`, `list`, `show`;
  `docs/events.md`) and part 2a, file rollback (`docs/rollback.md`).
- Steps 9–13: path classes (`docs/path-classes.md`), packages with the
  supervised reinstall (`src/pkg/`), units incl. `reset-failed` of the
  failed states the session left (`src/units/`), kernel parameters
  (`src/sysctl/`), network (`src/net/`; `rb-net-ufw` behind the safety
  net). Details: `docs/rollback.md`.
- Step 14: risk zone (`src/risk/zone.zig`; `docs/events.md` -> Risk
  zone) and directories the session created (daemon entries are
  `external` `created`, removed when attributed; `rb-external`,
  `rb-daemon-dir`). A created directory stays at its final name
  (`/var/log/nginx`, not `.dpkg-new`).
- Step 15: the full crash test passes on all four targets
  (`docs/notes.md` -> Rollback crash test); after the directory rule it
  ran on hg-sandbox only (full run and `CRASH_TO=1`).
- The 2b Goal (`test/goal/apache2.sh`) and the lockout Goal
  (`test/goal/lockout.sh`) pass on all four targets.
- **Release tooling.** `zig build -Dversion=X` (`src/version.zig`;
  `hostgraph --version`, meta.json `supervisor.version`, `rollback.sh`'s
  header). `scripts/release.sh vX.Y.Z[-PRE]` (clean tree, tag at HEAD,
  reproducible tarball + `SHA256SUMS` in `zig-out/release/`): two
  clones gave the same sha256; the static binary ran `--version` and
  `probe` on all four targets.
- **README.md** (short, the demo GIF) and **`docs/guide.md`** (status,
  install, uninstall, tutorial, commands, FAQ; split out of the
  README). Checked against the code while it was one README: install,
  uninstall and the tutorial ran verbatim on hg-sandbox against the
  rehearsal tarball, `fingerprint.sh` identical before and after;
  output blocks are from that run. The split was not re-run.
- `LICENSE` (Apache-2.0, full text), `NOTICE`, `SECURITY.md` (private
  vulnerability reporting), `.github/ISSUE_TEMPLATE/bug_report.md`.

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Kernel modules, mounts and tc qdiscs are not rolled back (listed as
  not covered); background processes a session leaves running are not
  stopped (and keep the session open); `docker run` containers are
  dockerd's, outside the session.
- Risk zone: a daemon's changes outside it (default `/etc`) have no
  original; a crash before the first rescan loses its `external` events.
- Network: physical links, multipath, encap and nhid routes, and
  redefined ipset sets are reported, not put back. A crashed session's
  network changes are not known, and nothing is done after a reboot. A
  rollback of a rollback does not put network changes back.
- `rollback.sh` runs the reinstall unsupervised and cannot hold dpkg's
  locks; `rollback.sh --to N` then a full `rollback.sh` is a dead end
  without the binary. A hard link's unnamed other names are not restored.
- `syncfs` barriers flush whole filesystems (D10); one barrier per
  removed directory makes the apache2 rollback 10.9 s on Debian 13.
  `rollback.sh` is slow on big plans (70–165 s for the crash workload).
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing in the code. The tag v0.1.0-alpha.1 points at a commit beside
`main` (same title as `main`'s "Usage: line break after hostgraph end;
build.zig.zon version 0.1.0-alpha.1", with the long README); `main`
moved most of the README into `docs/guide.md` and shows the demo as a
GIF (`docs/assets/hostgraph-demo.gif`). Published as it is; not to be
re-tagged (maintainer).

## Next

1. Phase 3 step 1 (no product code; test scripts in `test/spike/`):
   - `test/remote.sh all` on HEAD; the crash test (full and
     `CRASH_TO=1`) on hg-u24@default, hg-u24@5.15 and hg-deb13 (only
     hg-sandbox ran it after the directory rule); the lockout run with
     SSH cut showing the outside table surviving (agreed window);
   - spikes 1a (sshd and a silent peer, TCP_INFO, keepalive on the
     login socket), 1b (a fresh rollback at boot; reboots, agreed time
     for the first), 1c (`systemd-run` with `NetworkNamespacePath`),
     1d (`/var/lib/hostgraph/**` under another `--state-dir`).
   Then the review stop: numbers for D13, D14, D17.
2. Phase 3 from step 2 as approved.
3. On GitHub, if not done yet: private vulnerability reporting
   (SECURITY.md relies on it), `docs/assets/social-preview.png` as the
   social preview.

## Questions

- D13, D14 and D17's remaining details (`docs/phases/phase-3.md` ->
  Decisions -> Open until step 1), after step 1's numbers.
- D23's remaining point: a step running `docker run|start|compose up`
  or `podman run` listed as not covered (recommended).
- `CLAUDE.md` still says nothing is pushed anywhere and the clone has no
  remote; the alpha is on GitHub. Fix the wording, and add the remote?
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main copy (no
remote configured in it; the alpha was published to GitHub by the
maintainer):

```
zig build                     # zig-out/bin/{hostgraph,hgr,hg-testhelper}; -Dversion=X
zig build test                # unit tests (on the driver, no root)
test/remote.sh hg-sandbox     # full e2e suite + leak check, live output
test/remote.sh hg-deb13 rb-external rb-pkg-upgrade   # selected scenarios
test/remote.sh all            # whole matrix, summary table
test/crash/rollback-crash.sh all       # crash test (crashes the machines, ~3 h)
REHEARSAL=1 test/goal/lockout.sh hg-deb13   # the lockout Goal's script, nothing cut
scripts/release.sh v0.1.0-alpha.1      # after the tag: zig-out/release/
```

On a test machine, as root (PATH including /root/hostgraph/zig-out/bin):

```
bash /root/hostgraph/test/goal/apache2.sh   # the 2b Goal: apache2 install + rollback, checked
hostgraph begin               # [hgr abc123] prompt; `hostgraph checkpoint LABEL`; exit
hostgraph show abc123 --tree  # files, packages, sysctl, network, outside changes
hostgraph rollback abc123 [--to LABEL] [--dry-run] [--no-units]
hostgraph recover             # resume interrupted rollbacks
```

The guide's tutorial (`docs/guide.md`) is a quick end-to-end check of a release binary
(`fingerprint.sh` before and after; then `recover --install-unit` from
`/root/hostgraph/zig-out/bin` to point the boot unit back).
