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
