# Sourced by every scenario. Provides:
#   setup NAME       per-scenario dirs: $S=/tmp/hg-e2e/NAME (scratch, state),
#                    $E=/etc/hostgraph-test/NAME; removed again on exit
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
    S=/tmp/hg-e2e/$NAME
    E=/etc/hostgraph-test/$NAME
    STATE=$S/state
    export NAME S E STATE
    rm -rf "$S" "$E"
    mkdir -p "$S" "$E"
    trap cleanup EXIT
}

cleanup() {
    local rc=$?
    if [ -n "${CLEANUP_HOOK:-}" ]; then eval "$CLEANUP_HOOK" || true; fi
    chattr -R -i -a "$E" 2>/dev/null || true
    rm -rf "$S" "$E"
    rmdir /etc/hostgraph-test 2>/dev/null || true
    rmdir /tmp/hg-e2e 2>/dev/null || true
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
