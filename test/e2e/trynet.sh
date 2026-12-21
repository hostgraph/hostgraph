# Network namespace harness for the `try` scenarios (phase 3 step 5):
# source it after lib.sh's `setup`. Nothing on the host's own network,
# sshd or firewall changes.
#
#   tn_up N          namespace hgt<N> (N: 1..250, one per scenario), a veth
#                    to the host namespace (10.251.N.1 host side, .2
#                    inside), a test sshd inside on port 2298 (its own
#                    config, host key and client key in $S/tn), lo up
#   tn_ssh ARGS...   ssh from the host namespace to root@10.251.N.2
#                    (BatchMode, no ControlMaster unless ARGS say so)
#   tn_bg NAME ARGS...  the same in the background: $S/tn/NAME.out, pid in
#                    $S/tn/NAME.pid; a fifo keeps its stdin open (tn_in NAME)
#   tn_in NAME TEXT  write a line to that connection's stdin
#   tn_down          the namespace, its sshd and clients gone
#
# The namespace is in /run/netns, so `try` arms its watcher with
# NetworkNamespacePath=/run/netns/hgt<N> (docs/try.md).
TN_PORT=2298

tn_up() {
    TN_N=$1
    TN_NS=hgt$1
    TN_IP=10.251.$1.2
    TN_DIR=$S/tn
    mkdir -p "$TN_DIR"
    # First: whatever fails below, the namespace and the veth go.
    CLEANUP_HOOK="${CLEANUP_HOOK:-true}; tn_down"
    command -v sshd > /dev/null || [ -x /usr/sbin/sshd ] || skip "no sshd"
    ip netns del $TN_NS 2> /dev/null || true
    ip netns add $TN_NS
    ip link add ${TN_NS}h type veth peer name ${TN_NS}n
    ip link set ${TN_NS}n netns $TN_NS
    ip addr add 10.251.$1.1/30 dev ${TN_NS}h
    ip link set ${TN_NS}h up
    ip -n $TN_NS addr add $TN_IP/30 dev ${TN_NS}n
    ip -n $TN_NS link set ${TN_NS}n up
    ip -n $TN_NS link set lo up
    ssh-keygen -q -t ed25519 -N '' -C hostgraph-test -f "$TN_DIR/id"
    ssh-keygen -q -t ed25519 -N '' -C hostgraph-test-host -f "$TN_DIR/hostkey"
    cp "$TN_DIR/id.pub" "$TN_DIR/authorized_keys"
    chmod 600 "$TN_DIR/authorized_keys"
    cat > "$TN_DIR/sshd_config" <<EOF
Port $TN_PORT
ListenAddress 0.0.0.0
HostKey $TN_DIR/hostkey
AuthorizedKeysFile $TN_DIR/authorized_keys
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
# PAM: with UsePAM no, sshd refuses an account whose password is locked
# (root's on the cloud images) even for a key.
UsePAM yes
StrictModes no
PidFile $TN_DIR/sshd.pid
AcceptEnv LANG LC_*
EOF
    mkdir -p /run/sshd
    # nsenter, not `ip netns exec`: that one remounts /sys in a mount
    # namespace of its own, without cgroup2 (hostgraph refuses to run).
    nsenter --net=/run/netns/$TN_NS /usr/sbin/sshd -f "$TN_DIR/sshd_config" -E "$TN_DIR/sshd.log" || die "the test sshd did not start"
    local i=0
    until ip netns exec $TN_NS ss -Hltn "sport = :$TN_PORT" | grep -q .; do
        i=$((i + 1)); [ $i -lt 50 ] || die "the test sshd does not listen"; sleep 0.1
    done
    TN_SSH=(ssh -i "$TN_DIR/id" -p $TN_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
        -o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=10)
    tn_ssh true || die "no login to the test sshd"
}

tn_ssh() {
    "${TN_SSH[@]}" -o ControlMaster=no -o ControlPath=none root@$TN_IP "$@"
}

# tn_ssh with options that go before the host (ControlMaster, -tt) and the
# remote command after it.
tn_ssh_opts() { # OPTS... -- CMD...
    local opts=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do opts+=("$1"); shift; done
    shift
    "${TN_SSH[@]}" "${opts[@]}" root@$TN_IP "$@"
}

tn_bg() { # NAME ARGS...: a client in the background, its stdin a fifo
    local name=$1; shift
    rm -f "$TN_DIR/$name.in"; mkfifo "$TN_DIR/$name.in"
    sleep 1000000 > "$TN_DIR/$name.in" &
    echo $! > "$TN_DIR/$name.keeper"
    "${TN_SSH[@]}" -o ControlMaster=no -o ControlPath=none root@$TN_IP "$@" < "$TN_DIR/$name.in" > "$TN_DIR/$name.out" 2>&1 &
    echo $! > "$TN_DIR/$name.pid"
}

tn_in() { printf '%s\n' "$2" > "$TN_DIR/$1.in"; }

tn_down() {
    [ -n "${TN_DIR:-}" ] || return 0
    local f
    for f in "$TN_DIR"/*.keeper "$TN_DIR"/*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2> /dev/null; done
    [ -f "$TN_DIR/sshd.pid" ] && kill "$(cat "$TN_DIR/sshd.pid" 2> /dev/null)" 2> /dev/null
    # Every process still in the namespace (logins, sessions).
    ip netns pids $TN_NS 2> /dev/null | xargs -r kill -9 2> /dev/null
    ip netns del $TN_NS 2> /dev/null || true
    ip link del ${TN_NS}h 2> /dev/null || true
    true
}

# The newest session (not a rollback) in $STATE.
tn_newtx() { ls -t "$STATE/tx" 2> /dev/null | while read -r t; do grep -q '"kind":"rollback"' "$STATE/tx/$t/meta.json" || { echo "$t"; break; }; done; }
tn_unit() { echo "hostgraph-try-$(echo "$1" | tail -c 7).service"; }
tn_wait() { # SECS WHAT CMD...: until CMD succeeds
    local secs=$1 what=$2 i=0; shift 2
    until "$@"; do i=$((i + 1)); [ $i -lt $((secs * 10)) ] || die "$what"; sleep 0.1; done
}
tn_rec() { grep -c "\"type\":\"$2\"" "$STATE/tx/$1/try.jsonl" 2> /dev/null || true; }
tn_journal() { journalctl --sync 2> /dev/null; journalctl -u "$(tn_unit "$1")" -o cat --no-pager; }
# Armed markers of this scenario: their watchers stopped, removed.
tn_disarm() {
    local m
    for m in /var/lib/hostgraph/armed/*; do
        grep -q "^state_dir=$STATE\$" "$m" 2> /dev/null || continue
        systemctl stop "hostgraph-try-$(basename "$m" | tail -c 7).service" 2> /dev/null
        rm -f "$m"
    done
}
