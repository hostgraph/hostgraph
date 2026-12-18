# Handoff

## Phase

Phase 2 (rollback) is done and accepted: part 2a (steps 1–8, file
rollback) and part 2b (steps 9–15 and the supervised reinstall). Between
phases: v0.1.0-alpha.1 is tagged (annotated tag, not on `main`: see
Half-done) and its artifacts are built by `scripts/release.sh`; the
repository is not pushed yet (no remote; it goes to
github.com/hostgraph/hostgraph). The history was
rewritten before the first push (provider name, a test machine's host
name, author e-mail: the GitHub noreply address, also this clone's
`user.email`); `.git/filter-repo/commit-map` maps old hashes to new.
Phase 3 is drafted in `docs/phases/phase-3.md` (status: draft, not
approved; decisions D12–D23 open). No phase 3 code exists.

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
- **Release tooling.** `zig build -Dversion=X` (default
  `0.1.0-alpha.1-dev`, `src/version.zig`): `hostgraph --version` and
  `hostgraph version` print `hostgraph X (x86_64-linux, zig 0.17.1)`;
  meta.json `supervisor.version` and `rollback.sh`'s header carry the
  bare X. `scripts/release.sh vX.Y.Z[-PRE]` refuses a dirty tree, a
  missing tag or a tag that is not HEAD, builds from `git archive HEAD`
  at a fixed path with its own Zig cache, and writes
  `zig-out/release/hostgraph-vX-x86_64-linux.tar.gz` (hostgraph, hgr,
  LICENSE, NOTICE, README.md) and `SHA256SUMS`. Rehearsed in a scratch
  clone with a local tag: two builds from two clones gave the same
  sha256; the binary is static (`file`), runs `--version` and `probe` as
  root on hg-sandbox (7.0), hg-u24 (6.8 and 5.15) and hg-deb13 (6.12).
- **README.md** (public face, `docs/assets/` logos): every claim checked
  against the code, docs and scenarios. Its Install and Uninstall blocks
  ran verbatim on hg-sandbox against the rehearsal tarball (BASE as a
  `file://` URL), and its tutorial ran as written (nginx, checkpoint,
  sysctl, typo, `--to`, full rollback, a conflict, `rollback.sh`), with
  `fingerprint.sh` identical before and after. Its output blocks are
  from that run.
- `LICENSE` (Apache-2.0, full text), `NOTICE`, `SECURITY.md` (private
  vulnerability reporting), `.github/ISSUE_TEMPLATE/bug_report.md`.

## Does not work

Full list in `docs/notes.md` → Known gaps, and `docs/rollback.md` →
Limits and each section's limits. Relevant now:

- Kernel modules, mounts and tc qdiscs are not rolled back (listed as
  not covered); background processes a session leaves running are not
  stopped (and keep the session open); `docker run` containers are
  dockerd's, outside the session.
- Risk zone: changes a daemon makes outside the zone (default `/etc`)
  have no original. A crash before the session's first rescan leaves its
  `external` events unrecorded. The first session after a boot pays
  about 0.5 s (cold cache).
- Network: physical links, multipath, encap and nhid routes, and
  redefined ipset sets are reported, not put back. A crashed session's
  network changes are not known, and nothing is done after a reboot. A
  rollback of a rollback does not put network changes back.
- Supervised reinstall: `rollback.sh` runs the reinstall unsupervised.
  A rollback of a rollback interrupted between its parts and itself is
  not resumed at boot (`recover` prints the command).
- `rollback.sh` cannot hold dpkg's locks. A hard link's other names that
  the session never named are not restored. `rollback.sh --to N`
  followed by a full `rollback.sh` is a dead end without the binary.
- `syncfs` barriers flush whole filesystems (D10); one barrier per
  removed directory makes the apache2 rollback 10.9 s on Debian 13.
  `rollback.sh` is slow on big plans (70–165 s for the crash workload).
- The boot unit follows the binary that last ran a rollback.

## Half-done

Nothing in the code. Not pushed. **The tag v0.1.0-alpha.1 is not on
`main`**: it points at a commit titled "Usage: line break after hostgraph
end; build.zig.zon version 0.1.0-alpha.1" whose README is the long one,
while `main` holds a different commit with the same title that moved
most of the README into `docs/guide.md`, followed by the commit that
shows the demo as a GIF (`docs/assets/hostgraph-demo.gif`, 3 MB, in
git). The tagged README still has the video placeholder (`REPLACE-ME`).
Re-tag on `main` (and rebuild the release artifacts) before the push.

## Next

1. The maintainer reviews `docs/phases/phase-3.md` and decides D12–D23
   (D14 and D17 touch invariant 1 and D4).
2. Re-tag v0.1.0-alpha.1 on `main` and rebuild `zig-out/release/`
   (Half-done); push `main` and the tag;
   upload the artifacts to the GitHub release v0.1.0-alpha.1;
   enable private vulnerability reporting; upload
   `docs/assets/social-preview.png` as the social preview.
3. Phase 3 step 1, no code: `test/remote.sh all` on HEAD; the crash test
   (full and `CRASH_TO=1`) on hg-u24@default, hg-u24@5.15 and hg-deb13
   (only hg-sandbox ran it after the directory rule); the lockout run
   with SSH cut showing the outside table surviving (agreed window).
4. Then phase 3 from step 2 as approved.

## Questions

- Phase 3's decisions D12–D23 (`docs/phases/phase-3.md` -> Decisions to
  make), including containers a session starts with `docker run`
  (recommended: reported as not covered) and which release closes the
  phase.
- The tag v0.1.0-alpha.1 is off `main` (Half-done): re-tag on `main`?
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server, the main and only copy
(no remote; nothing is pushed anywhere yet):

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

The README's tutorial is a quick end-to-end check of a release binary
(`fingerprint.sh` before and after; then `recover --install-unit` from
`/root/hostgraph/zig-out/bin` to point the boot unit back).
