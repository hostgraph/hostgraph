# Later

What was decided to come after v0.2.0, with what is known about it.

## A conflict for somebody else's rule in the session's chain

v0.2.0 only says that somebody else's rules in a chain the session changed go
with the rollback (`docs/rollback.md` -> Network). By hand that should be a
conflict, about the rule, not the chain. Measured in network namespaces on
hg-u24, hg-deb13 and hg-sandbox:

- **The commits in the log name the chain only.** A restart of a real dockerd
  29.1 commits to its own chains and to FORWARD, OUTPUT, PREROUTING and
  POSTROUTING, not to INPUT. In FORWARD it deletes its jumps and inserts the
  same again. So "somebody else committed to this chain" is a false conflict for
  a session with one `iptables -A FORWARD`; with `-A INPUT` nothing changes.
- **The handle identifies a rule.** Every NEWRULE and DELRULE message has it
  (`NFTA_RULE_HANDLE`, attribute 3); `nft -a list chain` prints it, in the order
  of `iptables-nft-save`'s lines, for both tools. So a commit's event could
  carry the handles, and a rule of the end snapshot be known as the session's,
  somebody's, or put back by somebody as it was.
- **Who it was**: the program is always known (`iptables`, `nft`, never
  `dockerd`); its service (`docker.service`) could be read when the commit's
  message arrived in 107 of 150 commits (hg-deb13), 135 (hg-u24), 150
  (hg-sandbox); then the process is gone.
- Without nf_tables (a legacy table) the replaces outside the session are not
  seen at all.

## Mode, owner and group of a file whose content was not saved

v0.2.0 leaves such a file (over `--max-copy-size`, or no room for its original) as
the session left it, names it, and ends with exit 4. Its mode, owner and group
before the session are in the log (`before`), so a rollback could put these back
and leave only the content.

## A large original kept by a hard link

A file over `--max-copy-size` is not saved, so after `gzip big` or `mv big` onto
another disk a rollback can only guess which file is its last copy
(`docs/rollback.md` -> The last copy). The answer: before the session removes or
replaces such a file, give it a second name on its own filesystem. That costs no
space and no time, and the rollback has the original. It does not help where the
file is written in place. Planned after v0.2.0.

## A rollback that another version began, once a plan has other steps

A resume, and a rollback after another one, make the earlier rollback's plan again and
count its steps by number: both rely on the same plan. v0.2.0 needs no check for that:
v0.1.0-alpha.1's rollbacks are refused, and there is no other release before it. **A duty
of the first release after v0.2.0 that changes which steps a plan has**: it refuses to
resume, or to start from, a rollback that another version made, and names that version.
Every rollback's `meta.json` has it (`supervisor.version`).

## `hostgraph purge`: room back, the record stays

A finished session keeps its originals, its `.deb`s and its snapshots for good. `purge`
removes, per session, what only a rollback needs: `undo/`, `debs/`, the snapshots
(`systemd-*.txt`, `sysctl-*.txt`, `net/`) and the `rollback*.sh` files. It keeps
`meta.json` and `events.jsonl`, so `list`, `show` and `blame` go on; `rollback` of such a
session is refused, with that reason.

- By hand only, never by a timer of ours: for example `hostgraph purge --older-than 30d`.
  `--dry-run` lists the sessions and says how much room it frees.
- Never a running session, a `try` that waits for `confirm`, or a rollback that is not
  finished.
- A session and its rollbacks go together: a rollback's own originals are of no use
  without the session, and a session's not after half of its rollbacks are gone.

## Two parts of the cleanup before v0.2.0

Left out then: little gained for the risk.

- **`rollback.sh`** (about 29 lines): `finish_pending` writes `completed` by hand
  where `tx_file` does it; `same_content` repeats `orig_same`; the blocks for a
  step that ran, was forced or was skipped stand several times in `q_lines` and
  `main`; `act_keep` cannot be reached; `keep_dir` and `pk_seed` look up and
  record the same; `chk_flag` ends twice the same way.
- **`nftAction` in `src/net/plan.zig`** (about 17 lines): it handles several
  tables and is only given one. It writes firewall rules.

Also for then: one enum of the operations in place of three (capture, rollback,
`show`).
