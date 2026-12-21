# What a login reads in /run is run-config and an access object (phase 3
# step 7): /run/nologin (pam_nologin) and /run/sshd (sshd's privilege
# separation directory). A test sshd in a network namespace with a
# private /run (a transient unit, TemporaryFileSystem=/run; /run/systemd
# and /run/dbus bound back); the session and the rollbacks run in its
# mount namespace (nsenter -m). The host's /run, and its sshd, are never
# touched: before anything is removed, the namespace's /run/sshd is
# checked to be another directory than the host's.
# 1. The session creates /run/nologin: a non-root login (nobody, whose
#    shell refuses: "not available" means the login got through) is
#    refused; root still logs in; after the rollback, nobody's login gets
#    through again.
# 2. The same, and /run/nologin changed after the session: a person's
#    rollback stops on the conflict (nothing changed); an unattended one
#    forces it (an access object): the login gets through.
# 3. The session removes /run/sshd: a new connection fails; after the
#    rollback, a new connection works. No unit is touched for it
#    (RuntimeDirectory= is no reason for a restart, docs/rollback.md ->
#    Units, item 9): a private /run does not hide the host's units from a
#    rollback, so before the real one a dry run must plan no unit action,
#    and, as a dry run does not decide restarts, a --no-units rollback of
#    a first session, which does decide them and does none, must list
#    none. The test sshd starts through a script: its unit's properties
#    name no /run path.
source "$E2E/lib.sh"
setup rb-run-login
[ "$(cat /proc/1/comm)" = systemd ] || skip "needs systemd as PID 1 (a transient unit with a private /run)"
command -v nsenter > /dev/null || skip "no nsenter"
[ -x /usr/sbin/sshd ] || skip "no sshd"
case "$(getent passwd nobody | cut -d: -f7)" in */nologin) ;; *) skip "nobody's shell is not nologin" ;; esac
grep -Eq '^[^#]*pam_nologin' /etc/pam.d/sshd || skip "pam_nologin is not in sshd's PAM stack"
N=24
NS=hgt$N
IP=10.251.$N.2
PORT=2298
UNIT=hgt-sshd-$N.service
D=$S/tn
# The user manager logind starts for nobody's login, if it was not there.
UM_BEFORE=$(systemctl is-active user@65534.service 2> /dev/null || true)
CLEANUP_HOOK='systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; ip netns del $NS 2>/dev/null; ip link del ${NS}h 2>/dev/null; [ "$UM_BEFORE" = active ] || { systemctl stop user@65534.service user-runtime-dir@65534.service 2>/dev/null; systemctl reset-failed user@65534.service user-runtime-dir@65534.service 2>/dev/null; }; true'
mkdir -p "$D"
chmod 755 "$S" "$D"
ip netns del $NS 2> /dev/null || true
ip netns add $NS
ip link add ${NS}h type veth peer name ${NS}n
ip link set ${NS}n netns $NS
ip addr add 10.251.$N.1/30 dev ${NS}h
ip link set ${NS}h up
ip -n $NS addr add $IP/30 dev ${NS}n
ip -n $NS link set ${NS}n up
ip -n $NS link set lo up
ssh-keygen -q -t ed25519 -N '' -C hostgraph-test -f "$D/id"
ssh-keygen -q -t ed25519 -N '' -C hostgraph-test-host -f "$D/hostkey"
cp "$D/id.pub" "$D/ak.root"
cp "$D/id.pub" "$D/ak.nobody"
chmod 644 "$D/ak.root" "$D/ak.nobody"
cat > "$D/sshd_config" <<EOF
Port $PORT
ListenAddress 0.0.0.0
HostKey $D/hostkey
AuthorizedKeysFile $D/ak.%u
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
StrictModes no
PidFile none
EOF
/usr/sbin/sshd -t -f "$D/sshd_config" || die "the test sshd's config"
printf '%s\n' "mkdir -m 755 /run/sshd && exec /usr/sbin/sshd -D -f $D/sshd_config -E $D/sshd.log" > "$D/start.sh"
systemd-run --quiet --unit=$UNIT --collect -p NetworkNamespacePath=/run/netns/$NS \
    -p TemporaryFileSystem=/run -p "BindPaths=/run/systemd -/run/dbus" \
    /bin/sh "$D/start.sh" || die "the test sshd did not start"
i=0
until ip netns exec $NS ss -Hltn "sport = :$PORT" | grep -q .; do
    i=$((i + 1)); [ $i -lt 50 ] || die "the test sshd does not listen"; sleep 0.1
done
PID=$(systemctl show -p MainPID --value $UNIT)
[ -n "$PID" ] && [ "$PID" != 0 ] || die "no pid for $UNIT"
in_ns() { nsenter -t "$PID" -m -- "$@"; }
SSH=(ssh -i "$D/id" -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
    -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none)

# The namespace's /run is its own: a probe there is not on the host, and
# its /run/sshd is not the host's.
in_ns touch /run/hgt-private-probe
[ ! -e /run/hgt-private-probe ] || { rm -f /run/hgt-private-probe; die "the namespace's /run is the host's"; }
[ ! -e /run/nologin ] || die "the host has a /run/nologin"
in_ns rm /run/hgt-private-probe
[ "$(in_ns stat -c %d:%i /run/sshd)" != "$(stat -c %d:%i /run/sshd 2> /dev/null)" ] || die "the namespace's /run/sshd is the host's"
"${SSH[@]}" root@$IP true || die "no root login to the test sshd"

# nobody's login: through (its shell refuses: "not available") or refused.
nobody_through() { local out; out=$("${SSH[@]}" nobody@$IP true 2>&1) || true; case $out in *"not available"*) return 0 ;; esac; echo "$out" > "$S/nobody.out"; return 1; }
nobody_through || { cat "$S/nobody.out"; die "nobody's login does not get through before the session"; }

hgns() { in_ns "$HG_BIN" trace --state-dir "$STATE" "$@"; }
rbns() { in_ns "$HG_BIN" rollback --state-dir "$STATE" "$@"; }
klass() { # TX PATH: the path's events carry no record_only
    python3 - "$STATE/tx/$1/events.jsonl" "$2" <<'PY'
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
w = [e for e in ev if e.get("path") == sys.argv[2] and e.get("op") not in ("final", "identity")]
assert w, "no event"
assert all("record_only" not in e for e in w), w
PY
}

# 1. /run/nologin created, rolled back.
hgns -- sh -c 'echo "hostgraph test: maintenance" > /run/nologin' > "$S/s1.out" 2>&1 || { cat "$S/s1.out"; die "1: session"; }
TX=$(hg_newtx)
klass "$TX" /run/nologin || die "1: /run/nologin's events are record-only"
"$HG_BIN" show "$TX" --state-dir "$STATE" > "$S/show1.out" 2>&1
awk '/^run-config/ { f = 1; next } /^[^ ]/ { f = 0 } f' "$S/show1.out" | grep -q " /run/nologin " || { cat "$S/show1.out"; die "1: show does not list /run/nologin as run-config"; }
! nobody_through || die "1: nobody's login gets through with /run/nologin"
grep -Eqi "PAM account|nologin" "$D/sshd.log" || { tail -n 20 "$D/sshd.log"; die "1: sshd's log does not say why"; }
"${SSH[@]}" root@$IP true || die "1: root's login refused (pam_nologin lets root in)"
rbns "$TX" > "$S/rb1.out" 2>&1 || { cat "$S/rb1.out"; die "1: rollback"; }
in_ns test ! -e /run/nologin || die "1: /run/nologin is still there"
nobody_through || { cat "$S/nobody.out"; die "1: nobody's login does not get through after the rollback"; }
echo "1: /run/nologin made by the session: a non-root login refused, through after the rollback"

# 2. Changed after the session: a person stops, the unattended one forces.
hgns -- sh -c 'echo "hostgraph test: maintenance" > /run/nologin' > "$S/s2.out" 2>&1 || { cat "$S/s2.out"; die "2: session"; }
TX=$(hg_newtx)
in_ns sh -c 'echo "changed after the session" > /run/nologin'
rc=0; rbns "$TX" > "$S/rb2.out" 2>&1 || rc=$?
[ $rc = 3 ] && grep -q CONFLICT "$S/rb2.out" || { cat "$S/rb2.out"; die "2: a person's rollback: exit $rc, want 3 with a conflict"; }
in_ns grep -qx "changed after the session" /run/nologin || die "2: the conflict changed /run/nologin"
rc=0; rbns "$TX" --unattended expired > "$S/rb2u.out" 2>&1 || rc=$?
[ $rc = 0 ] || { cat "$S/rb2u.out"; die "2: the unattended rollback: exit $rc"; }
grep -Eq "/run/nologin .*\[forced: " "$S/rb2u.out" || { cat "$S/rb2u.out"; die "2: the report does not name the forced /run/nologin"; }
in_ns test ! -e /run/nologin || die "2: /run/nologin is still there"
nobody_through || { cat "$S/nobody.out"; die "2: nobody's login does not get through after the unattended rollback"; }
echo "2: /run/nologin changed after the session: a person's rollback stops, the unattended one forces it"

# 3. /run/sshd removed, rolled back.
want=$(in_ns stat -c '%a %u %g' /run/sshd)
remove_sshd_dir() { # OUT: a session removes the namespace's /run/sshd; sets TX
    hgns -- rmdir /run/sshd > "$S/$1.out" 2>&1 || { cat "$S/$1.out"; die "3: session"; }
    TX=$(hg_newtx)
    klass "$TX" /run/sshd || die "3: /run/sshd's events are record-only"
    [ -d /run/sshd ] || die "3: the host's /run/sshd is gone"
    ! "${SSH[@]}" root@$IP true 2> "$S/$1.err" || die "3: a new connection works without /run/sshd"
}
back_sshd_dir() { # OUT
    [ "$(in_ns stat -c '%a %u %g' /run/sshd)" = "$want" ] || { cat "$S/$1.out"; die "3: /run/sshd: $(in_ns stat -c '%a %u %g' /run/sshd 2>&1), want $want"; }
}
no_unit_action() { # OUT: no line about a unit, but the dry run's general one
    ! grep -E '^ *units' "$S/$1.out" | grep -vxF "  units: restart active services the restored files affect (decided after the files)" > "$S/$1.units" || { cat "$S/$1.out"; die "3: $1: an action on a unit: $(cat "$S/$1.units")"; }
}
remove_sshd_dir s3
grep -Eqi "privilege separation directory|chroot.*/run/sshd" "$D/sshd.log" || { tail -n 20 "$D/sshd.log"; die "3: sshd's log does not say why"; }
rbns "$TX" --dry-run > "$S/rb3dry.out" 2>&1 || { cat "$S/rb3dry.out"; die "3: dry run"; }
grep -q "^  units: restart active services" "$S/rb3dry.out" || { cat "$S/rb3dry.out"; die "3: the dry run has no unit plan"; }
no_unit_action rb3dry
rbns "$TX" --no-units > "$S/rb3list.out" 2>&1 || { cat "$S/rb3list.out"; die "3: rollback --no-units"; }
no_unit_action rb3list
back_sshd_dir rb3list
remove_sshd_dir s3b
rbns "$TX" --dry-run > "$S/rb3dry2.out" 2>&1 || { cat "$S/rb3dry2.out"; die "3: dry run"; }
no_unit_action rb3dry2
rbns "$TX" > "$S/rb3.out" 2>&1 || { cat "$S/rb3.out"; die "3: rollback"; }
no_unit_action rb3
back_sshd_dir rb3
[ "$(systemctl show -p MainPID --value $UNIT)" = "$PID" ] || die "3: the test sshd was restarted"
"${SSH[@]}" root@$IP true || die "3: a new connection fails after the rollback"
echo "3: /run/sshd removed by the session: a new connection fails, works after the rollback; no unit action planned, listed or done"
