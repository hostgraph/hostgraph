# `confirm` against the deadline (phase 3 step 5, A): one decision per
# try, made by one exclusive operation (decision.zig). TRY_RACE_ROUNDS
# rounds (default 200) of `confirm` started at the deadline, each
# checked by tryrace.py: exactly one decision, actions and messages that
# match it on both sides. Then TRY_RACE_PERSON_ROUNDS (default 100) of a
# person's `hostgraph rollback` against `confirm` (Q2).
# timeout: 2400
source "$E2E/lib.sh"
setup try-race
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
CLEANUP_HOOK='for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=.*/try-race/" "$m" 2>/dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2>/dev/null; rm -f "$m"; }; done; true'
python3 "$E2E/tryrace.py" "$HG_BIN" "$STATE" "$E/f" "${TRY_RACE_ROUNDS:-200}" 1500 || die "race with the deadline"
# A person's rollback against confirm (Q2): the deadline far away.
python3 "$E2E/tryrace.py" "$HG_BIN" "$STATE" "$E/f" "${TRY_RACE_PERSON_ROUNDS:-100}" 60000 person || die "race with a person's rollback"
echo "try-race: ok"
