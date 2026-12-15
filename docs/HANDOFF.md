# Handoff

## Phase

Phase 2 (rollback) is done and accepted: part 2a (steps 1–8, file
rollback) and part 2b (steps 9–15 and the supervised reinstall). Between
phases: the repository is being made public for the alpha announcement,
v0.1.0-alpha.1. Everything for it is committed; the tag, the release
build and the first push wait for the maintainer. Phase 3 waits for the
maintainer's plan.

## Works

The last full `test/remote.sh all` passed with clean leak checks on all
four targets (85 scenarios; skips: `file_setattr`, `setxattrat`,
Landlock ABI 1 on the kernels that lack them). It ran on the code of the
commit "Rollback keeps a created directory at its final name"
(inferred from the logs' times; the logs record no commit). Since then
`src/` and `test/` changed only for `--version` (below), checked by
`show-list` on hg-sandbox. `zig build test` passes.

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
- Usage text: no line break after the `hostgraph end` line (cosmetic;
  left for after the alpha: no code changes beyond `--version`).

## Half-done

Nothing in the code. The release itself: not tagged, not built from a
tag, not pushed (no remote). The README's video line is the placeholder
`https://github.com/user-attachments/assets/REPLACE-ME`, replaced by the
maintainer after uploading the MP4 on GitHub.

## Next

1. Maintainer: decide on the history rewrite proposed in the release
   audit (provider name, a test machine's host name, author e-mail);
   only possible before the first push.
2. Tag and build: `git tag -a v0.1.0-alpha.1 -m "hostgraph
   v0.1.0-alpha.1"`, `scripts/release.sh v0.1.0-alpha.1`; upload the
   tarball and `SHA256SUMS` to the GitHub release.
3. On GitHub: enable private vulnerability reporting (SECURITY.md relies
   on it), upload `docs/assets/social-preview.png` as the social
   preview, replace the README's video URL.
4. Phase 3, from the maintainer's plan (`try --confirm`, health checks,
   `blame`; `docs/phases/` gets its task file), with what phase 2
   deferred (`docs/notes.md` -> Deferred to phase 3, items 1–9).
5. The next lockout run with SSH cut shows the outside table surviving
   on a real host (agreed window only).

## Questions

- History rewrite before the first push (see Next 1).
- Containers a session starts with `docker run` (created by dockerd,
  outside the session): roll them back, and how? Open.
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
