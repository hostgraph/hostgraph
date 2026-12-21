# The ssh health check (phase 3 step 6, D16), in a network namespace
# (trynet.sh) with the test sshd as a transient unit standing for the
# host's (`try --test-ssh-units`, `--test-sshd-config`).
# 1. The session breaks the sshd config (`sshd -T` fails): "1 of 3" ...
#    rolled back before the deadline, the config back. No banner probe
#    (the check stops at `sshd -T`).
# 2. The session moves sshd to another port (Port 2299, SIGHUP: sshd
#    re-executes, the open logins stay): a notice "ssh now listens on
#    2299 (was 2298)", not a failure; the clock runs; a confirm from a
#    new login on 2299 keeps the change. The banner probe (a line from
#    127.0.0.1 in sshd's log) runs when the clock starts and at confirm,
#    never in the 10 s runs between them.
# timeout: 600
source "$E2E/lib.sh"
setup try-check-ssh
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
CLEANUP_HOOK='tn_disarm'
tn_up 22
CFG=$TN_DIR/sshd_config
cp "$CFG" "$S/sshd_config.orig"
probes() { grep -c "127\.0\.0\.1" "$TN_DIR/sshd.log" || true; }
rolled() { grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"; }

# 1. A broken config.
p0=$(probes)
tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 120000 -- sh -c 'echo NoSuchKeyword yes >> $CFG'" > "$S/1.out" 2>&1 || { cat "$S/1.out"; die "1: try"; }
grep -q "^hostgraph: checks before the session: ssh, units: passed\.$" "$S/1.out" || { cat "$S/1.out"; die "1: before"; }
TX=$(tn_newtx)
tn_wait 90 "1: not rolled back" rolled
grep -q "^kind=check_failed$" "$STATE/tx/$TX/decision" || die "1: decision: $(cat "$STATE/tx/$TX/decision")"
grep '"type":"check_failed"' "$STATE/tx/$TX/try.jsonl" | grep -q '"check":"ssh".*sshd -T fails' || die "1: record: $(grep check_failed "$STATE/tx/$TX/try.jsonl")"
cmp -s "$CFG" "$S/sshd_config.orig" || die "1: the config is not back"
J=$(tn_journal "$TX")
echo "$J" | grep -q "hostgraph: check failed: ssh (exit 1), 3 of 3: rolling back ${TX: -6} (unattended)" || { echo "$J"; die "1: no 3 of 3"; }
[ "$(probes)" = "$p0" ] || die "1: banner probes: $(( $(probes) - p0 ))"
echo "1: a broken sshd config: rolled back before the deadline, no banner probe"

# 2. A port move.
p0=$(probes)
tn_bg k2 "$TN_TRY --state-dir $STATE --test-confirm-ms 120000 -- sh -c 'sed -i s/^Port\ $TN_PORT\$/Port\ 2299/ $CFG && kill -HUP \$(systemctl show -p MainPID --value $TN_UNIT) && sleep 2'; sleep 300"
tn_wait 20 "2: no watcher" tn_watching
TX=$(tn_newtx)
tn_wait 30 "2: sshd does not listen on 2299" sh -c "nsenter --net=/run/netns/$TN_NS ss -Hltn 'sport = :2299' | grep -q ."
tn_wait 30 "2: no notice" grep -q '"type":"notice".*ssh now listens on 2299 (was 2298): confirm from a new login on 2299' "$STATE/tx/$TX/try.jsonl"
grep -q "ssh now listens on 2299 (was 2298)" "$TN_DIR/k2.out" || tn_journal "$TX" | grep -q "ssh now listens on 2299 (was 2298)" || die "2: the notice was not said"
# Two 10 s runs after the clock's start.
tn_wait 40 "2: no interval runs" sh -c "[ \$(grep -c '\"type\":\"check\".*\"name\":\"ssh\".*\"phase\":\"interval\"' $STATE/tx/$TX/try.jsonl) -ge 2 ]"
! grep '"type":"check".*"name":"ssh"' "$STATE/tx/$TX/try.jsonl" | grep -q '"ok":false' || die "2: a failing ssh check: $(grep '"name":"ssh"' "$STATE/tx/$TX/try.jsonl")"
[ ! -e "$STATE/tx/$TX/decision" ] || die "2: decided: $(cat "$STATE/tx/$TX/decision")"
n=$(( $(probes) - p0 ))
[ $n = 1 ] || die "2: $n banner probes between the end and the confirmation, wanted 1 (the clock's start)"
SSH2=("${TN_SSH[@]}")
SSH2[4]=2299
"${SSH2[@]}" -o ControlMaster=no -o ControlPath=none root@$TN_IP "$HG_BIN confirm --state-dir $STATE $TX" > "$S/2c.out" 2>&1 || { cat "$S/2c.out"; die "2: confirm on 2299"; }
grep -q "^hostgraph: checks: ssh, units: passed\.$" "$S/2c.out" || { cat "$S/2c.out"; die "2: confirm's checks"; }
grep -q "^kind=confirmed$" "$STATE/tx/$TX/decision" || die "2: not confirmed"
grep -q "^Port 2299$" "$CFG" || die "2: the change is gone"
n=$(( $(probes) - p0 ))
[ $n = 2 ] || die "2: $n banner probes with the confirmation, wanted 2"
echo "REPORT: 2: banner probes: 1 at the clock's start, 1 at confirm, $(grep -c '"phase":"interval"' "$STATE/tx/$TX/try.jsonl") interval runs without one"
tn_kill k2
# Back to the harness's port for tn_down.
cp "$S/sshd_config.orig" "$CFG"
kill -HUP "$(systemctl show -p MainPID --value "$TN_UNIT")"
echo "2: a port move: a notice, the clock runs, a confirm on the new port keeps it"
echo "try-check-ssh: ok"
