# Handoff

## Phase

Phase 3: steps 1–6 are done and accepted. Step 7 (crash tests) is
built. Its blocker, the skipped second step, is fixed and committed (the
end record). Q2 (/run login paths, D15 as one rule) is half-built,
uncommitted, and stopped on a surprise that needs the maintainer
(Questions, first item). v0.1.0-alpha.1 is published on GitHub by the
maintainer; its tag stays where it is. This clone has no remote: never
add one or push.

## Works

- Phases 1 and 2 and phase 3 steps 1–6 as documented (`docs/events.md`,
  `docs/rollback.md`, `docs/path-classes.md`, `docs/try.md`). Test
  hooks only in `-Dtest-hooks` builds (`src/testhooks.zig`).
- **The end record** (committed; `src/rollback/endrec.zig`,
  `docs/events.md` -> The end record, `docs/rollback.md` -> The
  session's end): a session without `final` events gets its end state
  taken once by the rollback before its first change, in
  `<rollback tx>/end_record` (a standalone `rollback.sh`:
  `<script>.end_record`). Per judged object: its state (stat fields,
  xattrs hash, flags; no content hash), or changed after E, or missing.
  Every step is judged by the same function as with `final` events,
  with the record in the final's place: no ctime at run time. A resume,
  `rollback.sh --pending` and a rerun of `rollback.sh` read it; an
  unusable record refuses (exit 2); a failed write: nothing changed,
  exit 1 (stops table row in `docs/rollback.md`). A resume of a rollback
  started without one: objects with a WAL entry count as the session's,
  the rest judged by time, then the record is written (meta.json
  `end_record.at_resume`). Invariant 5 in CLAUDE.md says `rollback.sh`
  may write such judgments.
- Its evidence (`docs/notes.md` -> The end record: first runs):
  `rb-end-record` and the reboot test `test/boot/end-record.sh` (case 3,
  a sysrq crash between the steps, boot units) pass on hg-u24; step 7's
  try-window, try-window-random, try-pre-change, try-dec-* crash modes
  all ok on hg-u24.
- `test/remote.sh` also builds the binary of the commit before the end
  record (`hostgraph-old`, cached in `~/.cache/hostgraph-old/`) for
  rb-end-record's resume leg.
- Step 7 harness: `test/crash/node.sh`, `rollback-crash.sh`
  (`CRASH_STEP7`, `CRASH_MAXCOPY`); the check's result line has
  `endrec=objects/ms`.
- Results of earlier steps: `docs/notes.md` -> `try`, Step 7 sections.

## Does not work

Full lists: `docs/notes.md` -> Known gaps; `docs/rollback.md` ->
Limits; `docs/try.md` -> Limits.

- **The end record's pass time is not measured.** meta.json
  `end_record.ms` is 0 after a boot rollback: the early part takes the
  record, the late part reads it and rewrites meta.json. Fix: put the
  pass's time in the record file's head and keep it.
- **A rollback that puts back /run/sshd restarts the host's
  ssh.service** (only with the uncommitted Q2 change; `docs/notes.md`
  -> /run/sshd put back restarts the host's ssh.service). Cause: the
  restart rule in `src/units/rb.zig` `affected` (`RuntimeDirectory=`).
- In the committed code, a `/run/nologin` the session creates is never
  removed (class `runtime`); D15 counts `runtime` events. Q2 changes both
  (Half-done).
- An armed `try` at boot without a working binary is not rolled back
  (accepted for 3a, design review before v0.2.0).
- The ssh check's no-IPv6 path is verified only by a unit test (Q3,
  step 8).
- Derived files over the copy limit are not rewritten after a package
  file is put back from its `.deb`; a file name the log never mentions
  is not linked again; a rollback finished by `rollback.sh` cannot be
  rolled back; kernel modules, mounts, tc qdiscs are not rolled back.
- E: a boot in which no rollback ran counts as the session's.
- A supervisor that survives SIGKILL defers the deadline's rollback; no
  scenario covers it. A health-check run blocks the watcher's loop
  (bounded). The banner probe counts toward OpenSSH's
  `PerSourcePenalties`. A real outage during keystroke chaff is seen by
  unacked output (90 s), not keepalive.

## Half-done

Uncommitted (Q2), on top of the last commit:

- `src/pathclass.zig`: `run_config_login` (`/run/nologin`,
  `/var/run/nologin`, `/run/sshd`, `/var/run/sshd`) are `run-config`;
  the same paths are access objects (sshd: `/run/sshd/**`; login
  control: `/run/nologin`). Unit tests updated.
- `src/cmd/confirm.zig`: D15 is one rule: any record-only event is
  skipped (`recordOnly`, was `neverAffectsLogin` with a `runtime`
  exception); unit test rewritten.
- Docs: `docs/path-classes.md` (tables, the list of other /run paths
  sshd, PAM and login read, none added), `docs/try.md` (D15 text),
  `docs/phases/phase-3.md` (D15 wording).
- `test/e2e/scenarios/try-confirm-daemon.sh` (new): passes on hg-deb13
  in the dev loop (not a result).
- `test/e2e/scenarios/rb-run-login.sh` (new): legs 1 (/run/nologin,
  `nobody` refused, root in, rollback) and 2 (changed after: a person
  stops, unattended forces) pass on hg-deb13 in the dev loop; leg 3
  (/run/sshd) fails and restarted the host's ssh.service. Do not run it
  again before the maintainer's answer.
- `zig build test` passes on this tree.

Also open: the release note `docs/releases/v0.2.0.md` still lists the
skipped second step under Known problems; it moves to Fixes once the
matrix is green at the commit with the fix. The review transcript
(`docs/phases/`) is due at step 7's final commit.

## Next

1. The maintainer's answer on the restart rule (Questions). Then fix it,
   change rb-run-login's test unit to start through a script (its
   ExecStart then names no /run path), run the Q2 scenarios, commit.
2. The end record's pass time kept in the record file; measure it on
   the crash workload (try-window: 2282 objects); the number in
   `docs/notes.md` with its bounds (B's 60 s, the early part's 75 s).
3. `test/remote.sh all` from `/home/dev/hg-matrix` detached at the
   commit (do not move that worktree while a run uses it); then the
   release note entry to Fixes.
4. Step 7 in full on the four targets (`test/crash/rollback-crash.sh
   all`, defaults).
5. The transcript at step 7's final commit; HANDOFF and notes.
6. Step 8 (the 3a Goal, risky), per `docs/phases/phase-3.md`, with Q3.

## Questions

- **The restart rule and /run/sshd.** Proposed: `RuntimeDirectory=`
  never triggers a restart (systemd makes it at the unit's start; sshd
  checks /run/sshd per connection; nothing else under a runtime
  directory is restored). Or another rule for the ssh units.
- Q3, decided, not yet in the docs: the no-IPv6 boot on hg-u24 is
  reopened at step 8, with the maintainer at the panel: one additive
  GRUB entry booted once, the saved default untouched; before it, show
  the diff of grub.cfg and `grub-editenv list`. It waits for its own go.
- Whether the hash of an unsaved original should be recorded at capture
  (D24 condition 4).
- A Secure Boot machine (lockdown `integrity`) for eBPF work in phase 5.

## Run

From `/home/dev/hostgraph` on the driver server:

```
zig build && zig build test
test/remote.sh hg-sandbox [scenario...]   # e2e + leak check (dev loop)
test/remote.sh all                        # whole matrix: from /home/dev/hg-matrix, detached at the commit
CRASH_STEP7="try-window" test/crash/rollback-crash.sh hg-u24 0 0 0   # crashes the machine
ssh hg-u24 bash /root/hostgraph/test/boot/end-record.sh prepare     # then reboot, booted, later, ready, check, cleanup
```

Standing rules: every risky run recoverable by a panel power cycle (no
console); the host's sshd and network are never the subject (use the
test sshd); stop at the first surprise and report; a result names its
commit, and a run during which the tree changed is not one; times for
the maintainer in Europe/Helsinki. Details: `docs/phases/phase-3.md` ->
Risky work.
