# An expired `try` that stopped the ssh service by an alias of it, as `systemctl
# stop sshd` does on Debian and Ubuntu, where sshd.service is a link to
# ssh.service (docs/rollback.md -> Units, "Which units"): after the unattended
# rollback the service runs again and a new login works. The test sshd (a unit
# file of its own here, in trynet.sh's namespace) stands for the host's.
source "$E2E/lib.sh"
setup try-units-names
[ "$(cat /proc/1/comm)" = systemd ] || skip "try needs systemd as PID 1"
source "$E2E/trynet.sh"
LD=/usr/lib/systemd/system
N=37
ALIAS=hgt-sshd-$N-a.service
tun_gone() {
    systemctl stop hgt-sshd-$N.service > /dev/null 2>&1 || true
    rm -f $LD/hgt-sshd-$N.service $LD/$ALIAS
    systemctl daemon-reload || true
    systemctl reset-failed hgt-sshd-$N.service > /dev/null 2>&1 || true
}
CLEANUP_HOOK='tn_disarm; tun_gone'
tn_up $N
systemctl stop $TN_UNIT
printf '[Unit]\nDescription=Hostgraph e2e sshd\n[Service]\nNetworkNamespacePath=/run/netns/%s\nExecStart=/usr/sbin/sshd -D -f %s -E %s\nKillMode=process\n' \
    $TN_NS "$TN_DIR/sshd_config" "$TN_DIR/sshd.log" > $LD/$TN_UNIT
ln -s $TN_UNIT $LD/$ALIAS
systemctl daemon-reload
systemctl start $ALIAS
login() { for _ in $(seq 30); do tn_ssh true 2> /dev/null && return 0; sleep 0.2; done; return 1; }
login || die "no login to the test sshd"

tn_ssh "$TN_TRY --state-dir $STATE --checks none --test-confirm-ms 4000 -- systemctl stop $ALIAS" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
[ "$(systemctl is-active $TN_UNIT)" = inactive ] || die "the session did not stop it"
! tn_ssh true 2> /dev/null || die "a login works with the service down"
tn_wait 60 "not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"
tn_journal "$TX" | grep "units:" | sed 's/^/    /' || true
grep -q '"type":"rolled_back".*"exit_code":0' "$STATE/tx/$TX/try.jsonl" || die "rolled_back: $(grep rolled_back "$STATE/tx/$TX/try.jsonl")"
login || die "no login after the rollback: $TN_UNIT is $(systemctl is-active $TN_UNIT)"
tn_wait 10 "the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
echo "try-units-names: ok"
