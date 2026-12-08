# Sourced by every scenario. Provides:
#   setup NAME [--allow-tmpfs]
#                    per-scenario dirs: $S=$HG_E2E_DIR/NAME (scratch, state),
#                    $E=/etc/hostgraph-test/NAME; removed again on exit.
#                    Fails if the state dir is on tmpfs (fsync is free there
#                    and hides durability behaviour), unless --allow-tmpfs
#   hg ARGS...       hostgraph trace --state-dir $STATE ARGS...
#   txdir            the newest transaction dir of this scenario
#   pycheck          run python assertions from stdin (see hgcheck.py)
#   sha FILE         sha256 of a file
#   die MSG          fail the scenario
#   skip MSG         skip the scenario (exit 77)
set -euo pipefail

H=$HG_HELPER
export H

die() { echo "FAIL: $*" >&2; exit 1; }
skip() { echo "skip: $*"; exit 77; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

setup() {
    NAME=$1
    local allow_tmpfs=0
    [ "${2:-}" = --allow-tmpfs ] && allow_tmpfs=1
    S=${HG_E2E_DIR:-/var/tmp/hg-e2e}/$NAME
    E=/etc/hostgraph-test/$NAME
    STATE=$S/state
    export NAME S E STATE
    rm -rf "$S" "$E"
    mkdir -p "$S" "$E"
    trap cleanup EXIT
    if [ $allow_tmpfs = 0 ] && [ "$(stat -f -c %T "$S")" = tmpfs ]; then
        die "$S is on tmpfs; use a disk-backed HG_E2E_DIR or setup $NAME --allow-tmpfs"
    fi
}

cleanup() {
    local rc=$?
    if [ -n "${CLEANUP_HOOK:-}" ]; then eval "$CLEANUP_HOOK" || true; fi
    chattr -R -i -a "$E" 2>/dev/null || true
    rm -rf "$S" "$E"
    rmdir /etc/hostgraph-test 2>/dev/null || true
    rmdir "${HG_E2E_DIR:-/var/tmp/hg-e2e}" 2>/dev/null || true
    exit $rc
}

hg() { "$HG_BIN" trace --state-dir "$STATE" "$@"; }

# txids sort in creation order (millisecond timestamp first).
txdir() { ls -d "$STATE"/tx/* | LC_ALL=C sort | tail -n 1; }

pycheck() {
    python3 -c '
import os, sys
sys.path.insert(0, os.environ["E2E"])
from hgcheck import *
tx = Tx(sys.argv[1])
code = sys.stdin.read()
try:
    exec(compile(code, "<scenario check>", "exec"))
except AssertionError as e:
    print("assertion failed:", e, file=sys.stderr)
    print("events:", file=sys.stderr)
    tx.dump(sys.stderr)
    sys.exit(1)
print("checks ok:", tx.dir)
' "$(txdir)"
}
