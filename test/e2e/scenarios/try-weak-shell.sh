# Shells without the typed-line hooks or without a terminal (phase 3
# step 5): the idle limit cannot work there.
# 1. A non-bash shell (SHELL=/bin/sh): refused without --max-duration
#    (nothing armed, no transaction); with --max-duration 1m it runs.
# 2. bash without a terminal (stdin /dev/null): refused without
#    --max-duration.
# 3. `try -- CMD` without a terminal: not refused.
# 4. A shell try in a tmux pane: allowed; `try` says no SSH login is
#    above it (no keepalive or unacked-output signal) and names the
#    maximum duration that covers it.
# timeout: 300
source "$E2E/lib.sh"
setup try-weak-shell
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
TM="tmux -L hgt-weak"
CLEANUP_HOOK='$TM kill-server 2> /dev/null; for m in /var/lib/hostgraph/armed/*; do grep -q "^state_dir=$STATE\$" "$m" 2> /dev/null && { systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service"; rm -f "$m"; }; done; true'
ntx() { ls "$STATE/tx" 2> /dev/null | wc -l; }
newtx() { hg_newtx; }
waitfor() { local secs=$1 what=$2 i=0; shift 2; until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done; }
ended() { grep -q '"type":"rolled_back"\|"type":"confirmed"' "$STATE/tx/$1/try.jsonl" && [ ! -e "/var/lib/hostgraph/armed/$1" ]; }

# 1. A non-bash shell.
rc=0; SHELL=/bin/sh "$HG_BIN" try --checks none --state-dir "$STATE" --confirm 30s < /dev/null > "$S/1.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "^hostgraph: try: .*sh has no typed-line hooks (bash has): give --max-duration DUR$" "$S/1.out" || { cat "$S/1.out"; die "1: not refused ($rc)"; }
[ "$(ntx)" = 0 ] && [ -z "$(ls /var/lib/hostgraph/armed)" ] || die "1: something was armed"
SHELL=/bin/sh "$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 3000 --max-duration 1m < /dev/null > "$S/1b.out" 2>&1 || { cat "$S/1b.out"; die "1: refused with --max-duration"; }
grep -q "hostgraph: try: maximum duration 1m" "$S/1b.out" || { cat "$S/1b.out"; die "1: no maximum line"; }
TX=$(newtx)
waitfor 30 "1: not ended" ended "$TX"
echo "1: /bin/sh: refused without --max-duration, runs with it"

# 2. bash without a terminal.
n0=$(ntx)
rc=0; SHELL=/bin/bash "$HG_BIN" try --checks none --state-dir "$STATE" --confirm 30s < /dev/null > "$S/2.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -qx "hostgraph: try: no terminal: give --max-duration DUR" "$S/2.out" || { cat "$S/2.out"; die "2: not refused ($rc)"; }
[ "$(ntx)" = "$n0" ] || die "2: a transaction"
echo "2: bash without a terminal: refused without --max-duration"

# 3. try -- CMD without a terminal.
"$HG_BIN" try --checks none --state-dir "$STATE" --test-confirm-ms 3000 -- true < /dev/null > "$S/3.out" 2>&1 || { cat "$S/3.out"; die "3: refused"; }
TX=$(newtx)
waitfor 30 "3: not ended" ended "$TX"
echo "3: try -- CMD without a terminal: runs"

# 4. tmux.
command -v tmux > /dev/null || { echo "4: no tmux: skipped"; echo "try-weak-shell: ok"; exit 0; }
prev=$(newtx)
$TM new-session -d -s w -x 200 -y 50 "SHELL=/bin/bash $HG_BIN try --checks none --state-dir $STATE --test-confirm-ms 3000 2> $S/4.err; sleep 3600"
# A newer `try` (its directory with try.jsonl; meta.json comes with the
# session, after the watcher's record: nothing here reads it).
newer() { [ "$(newtx)" != "$prev" ]; }
waitfor 20 "4: no session" newer
TX=$(newtx)
waitfor 20 "4: no watcher" grep -q '"type":"watcher"' "$STATE/tx/$TX/try.jsonl"
$TM send-keys -t w "exit" Enter
waitfor 30 "4: not ended" ended "$TX"
grep -q "hostgraph: try: no SSH login above this process (tmux, screen, a console): no keepalive or unacked-output signal" "$S/4.err" || { cat "$S/4.err"; die "4: no coverage line"; }
grep -q "hostgraph: try: maximum duration .* (no keepalive signal)" "$S/4.err" || { cat "$S/4.err"; die "4: no maximum line"; }
grep -q "hostgraph: try: idle limit 30m at the prompt" "$S/4.err" || { cat "$S/4.err"; die "4: no idle line"; }
$TM kill-server 2> /dev/null || true
echo "4: tmux: allowed; the idle limit and the maximum duration cover it"
echo "try-weak-shell: ok"
