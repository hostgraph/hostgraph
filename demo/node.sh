#!/usr/bin/env bash
# The demo video's steps on the test machine, as root (make.sh runs them over
# ssh from /root/hostgraph, where it syncs zig-out/bin, test/ and demo/).
#
#   node.sh prepare   check the machine is clean, take the baseline, set up
#                     what the recording needs and hides
#   node.sh finish    end and roll back anything the recording left, compare
#                     with the baseline, remove the demo's own files
#
# prepare:
# - refuses when nginx is known to dpkg or port 80 is in use;
# - installs the boot unit (`hostgraph recover --install-unit`) before the
#   baseline: the first rollback on a machine installs it otherwise, and the
#   fingerprint at the end of the video would show it;
# - downloads nginx into apt's cache (`apt-get install -d`), so the install on
#   camera does not wait for the mirror;
# - writes the demo shell's ~/.bashrc in $D/home (make.sh logs in with
#   HOME=$D/home): PATH with the binaries, a short prompt, and $TX, the short
#   id of the newest transaction, updated before every prompt of the shell
#   outside the session (the tape completes `hostgraph show` with it);
# - takes $D/before.txt, the fingerprint the video compares with.
#
# finish (also make.sh's trap after a failed recording):
# - ends a session the recording left running (cgroup.kill: the supervisor
#   finishes it as for any session whose shell dies);
# - rolls back every demo session not rolled back yet (`hostgraph rollback`;
#   never apt as a fallback: a failed rollback is a hostgraph bug to report);
# - compares the fingerprint with the baseline; on a difference it prints
#   the diff, keeps $D and the transactions as evidence, and exits 1;
# - otherwise removes the debs prepare downloaded, the demo's transactions
#   and $D.
set -euo pipefail

D=/var/tmp/hg-demo
ROOT=/root/hostgraph
HG=$ROOT/zig-out/bin/hostgraph
FP=$ROOT/test/e2e/fingerprint.sh
TXD=/var/lib/hostgraph/tx
CACHE=/var/cache/apt/archives

log() { echo "node: $*" >&2; }
die() { log "$*"; exit 1; }

known_to_dpkg() { dpkg-query -W -f '${db:Status-Status}' "$1" 2> /dev/null | grep -q .; }
port80() { ss -Hltn 'sport = :80' | grep -q .; }
txids() { ls "$TXD" 2> /dev/null | LC_ALL=C sort; }

# Wait for systemd to settle (units a rollback stopped, nginx's shutdown).
settle() { timeout 60 systemctl is-system-running --wait > /dev/null 2>&1 || true; }

prepare() {
    [ "$(id -u)" = 0 ] || die "must run as root"
    [ -x "$HG" ] || die "no binary at $HG"
    [ "$(stat -f -c %T /var/tmp)" != tmpfs ] || die "/var/tmp is tmpfs"
    if [ -e "$D" ]; then
        log "$D is left from an earlier run: finishing it first"
        finish
    fi
    for p in nginx nginx-common; do
        ! known_to_dpkg $p || die "$p is known to dpkg; the demo needs a machine without nginx"
    done
    ! port80 || die "port 80 is in use: $(ss -Hltnp 'sport = :80' | head -n 1)"
    ! pgrep -x nginx > /dev/null || die "an nginx process runs"
    [ ! -e /etc/sysctl.d/99-tuning.conf ] || die "/etc/sysctl.d/99-tuning.conf exists"

    "$HG" recover --install-unit > /dev/null

    mkdir -p "$D/home"
    "$FP" > "$D/baseline.fp"
    txids > "$D/tx-before"
    (cd "$CACHE" && ls -1 -- *.deb 2> /dev/null | LC_ALL=C sort) > "$D/debs-before" || true

    log "downloading nginx into apt's cache"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -d -y -q nginx > "$D/download.out" 2>&1; then
        log "download failed; apt-get update and once more"
        DEBIAN_FRONTEND=noninteractive apt-get update -q >> "$D/download.out" 2>&1 &&
            DEBIAN_FRONTEND=noninteractive apt-get install -d -y -q nginx >> "$D/download.out" 2>&1 ||
            { cat "$D/download.out" >&2; die "apt-get install -d nginx failed"; }
    fi

    cat > "$D/home/.bashrc" << EOF
# The demo shell (demo/node.sh). Read by the shell make.sh opens and, through
# hostgraph's rcfile, by the session shell, which prefixes the marker.
export PATH=$ROOT/zig-out/bin:\$PATH
PS1='# '
# No history file: history stays in memory (the session's step hooks read
# it there). A file here is not in the shell-history class (it is not a
# home directory), so the session would show it and roll it back.
unset HISTFILE
if [ -z "\${HOSTGRAPH_TX-}" ]; then
    cd $ROOT
    __demo_tx() { TX=\$(ls $TXD 2> /dev/null | LC_ALL=C sort | tail -n 1); TX=\${TX##*-}; }
    PROMPT_COMMAND=__demo_tx
fi
EOF
    "$FP" > "$D/before.txt"
    if ! diff -u "$D/baseline.fp" "$D/before.txt" > "$D/prepare.diff"; then
        cat "$D/prepare.diff" >&2
        die "the fingerprint changed while preparing (download only, nothing installed)"
    fi
    log "ready: $(uname -n), kernel $(uname -r), nginx $(apt-cache policy nginx | sed -n 's/^  Candidate: //p') in apt's cache"
}

finish() {
    [ -f "$D/tx-before" ] || { log "nothing to finish ($D/tx-before missing)"; rm -rf "$D"; return 0; }
    local new id short status kind rc=0 g
    new=$(txids | LC_ALL=C comm -13 "$D/tx-before" -)

    # A session still running (the recording failed inside it).
    for id in $new; do
        g=/sys/fs/cgroup/hostgraph/$id
        [ -d "$g" ] || continue
        log "ending session ${id##*-}, still running"
        echo 1 > "$g/cgroup.kill" 2> /dev/null || true
        for _ in $(seq 1 100); do [ -d "$g" ] || break; sleep 0.1; done
        [ ! -d "$g" ] || { log "session ${id##*-} did not end"; rc=1; }
    done

    # Sessions not rolled back yet, newest first.
    for id in $(printf '%s\n' $new | LC_ALL=C sort -r); do
        short=${id##*-}
        read -r kind status < <("$HG" list --json | python3 -c '
import json, sys
for t in json.load(sys.stdin):
    if t["txid"] == sys.argv[1]:
        print(t["kind"], t["status"].replace(" ", "_"))' "$id") || { kind=? status=?; }
        case $kind in rollback) continue ;; esac
        case $status in
            rolled_back) ;;
            *)
                log "rolling back $short ($kind, $status)"
                "$HG" rollback "$short" >&2 || { log "rollback of $short failed"; rc=1; }
                ;;
        esac
    done
    settle

    "$FP" > "$D/after.fp"
    if ! diff -u "$D/baseline.fp" "$D/after.fp" > "$D/finish.diff"; then
        head -n 60 "$D/finish.diff" >&2
        die "the host differs from before the demo; kept $D and the transactions ($(printf '%s ' $new))"
    fi
    port80 && die "port 80 is in use after the demo"
    pgrep -a -x nginx >&2 && die "an nginx process runs after the demo"
    [ $rc = 0 ] || die "finish failed (see above); kept $D"

    (cd "$CACHE" && ls -1 -- *.deb 2> /dev/null | LC_ALL=C sort) | LC_ALL=C comm -13 "$D/debs-before" - |
        while IFS= read -r f; do rm -f -- "$CACHE/$f"; done
    for id in $new; do rm -rf -- "${TXD:?}/$id"; done
    rm -rf "$D"
    log "clean: fingerprint equal to the baseline; removed $(printf '%s\n' $new | grep -c .) transaction(s) and the downloaded debs"
}

case ${1-} in
    prepare) prepare ;;
    finish) finish ;;
    *) echo "usage: node.sh prepare|finish" >&2; exit 2 ;;
esac
