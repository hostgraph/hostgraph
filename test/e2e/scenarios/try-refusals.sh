# What `try` refuses before anything runs (phase 3 step 5):
# 1. nested: `try` inside a session ("already inside session");
# 2. a second `try` while one is armed ("try X is waiting for
#    confirmation"), whatever its state dir; the first is not touched.
# (No systemd and a failing check before the session: with step 6.)
source "$E2E/lib.sh"
setup try-refusals
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=.*/try-refusals/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
F=$E/f
echo orig > "$F"

# 1. Nested.
rc=0; "$HG_BIN" trace --state-dir "$STATE/outer" -- "$HG_BIN" try --checks none --state-dir "$STATE/inner" --test-confirm-ms 20000 -- sh -c "echo new > $F" > "$S/n.out" 2>&1 || rc=$?
grep -q "already inside session .*; nested sessions are not supported" "$S/n.out" || { cat "$S/n.out"; die "1: not refused as nested"; }
[ "$(cat "$F")" = orig ] || die "1: the inner command ran"
[ ! -d "$STATE/inner/tx" ] || [ -z "$(ls "$STATE/inner/tx")" ] || die "1: a transaction was made"
echo "1: nested: refused"

# 2. A second try while one is armed.
"$HG_BIN" try --checks none --state-dir "$STATE/a" --test-confirm-ms 30000 -- sh -c "echo new > $F" > "$S/a.out" 2>&1 || { cat "$S/a.out"; die "2: the first try failed"; }
TXA=$(ls "$STATE/a/tx" | head -n 1)
rc=0; "$HG_BIN" try --checks none --state-dir "$STATE/b" --test-confirm-ms 30000 -- sh -c "echo second > $F" > "$S/b.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "try ${TXA: -6} is waiting for confirmation: confirm it (hostgraph confirm ${TXA: -6}) or let it roll back first" "$S/b.out" || { cat "$S/b.out"; die "2: the second try was not refused ($rc)"; }
[ "$(cat "$F")" = new ] || die "2: the second command ran"
[ ! -d "$STATE/b/tx" ] || [ -z "$(ls "$STATE/b/tx")" ] || die "2: the second try made a transaction"
[ -e "/var/lib/hostgraph/armed/$TXA" ] && [ ! -e "$STATE/a/tx/$TXA/decision" ] || die "2: the first try was touched"
"$HG_BIN" confirm "$TXA" --from-any --state-dir "$STATE/a" > "$S/c.out" 2>&1 || { cat "$S/c.out"; die "2: the first try cannot be confirmed"; }
echo "2: a second try while one is armed: refused"
echo "try-refusals: ok"
