#!/usr/bin/env bash
# Which scenarios need the test hooks (a `-Dtest-hooks` build, src/testhooks.zig):
# prints their names, one per line. No root, runs anywhere.
#
#   test/e2e/needhooks.sh [NAME...]     of all scenarios, or of these
#
# One does if it, or a file of test/e2e that it sources or runs, uses a
# `--test-*` option, `_crypttab` or `_risk-zone`; comments do not count, nor
# does the definition of $TN_TRY (trynet.sh), only its use. A binary without
# hooks refuses each of these with exit 2.
set -euo pipefail
cd "$(dirname "$0")"
uses() { # FILE
    local f
    # (Into a variable: `| grep -q` ends sed early, and pipefail calls that a no.)
    f=$(sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*TN_TRY=/d' "$1")
    ! grep -qE -e '--test-[a-z]|_crypttab|_risk-zone|\$\{?TN_TRY' <<< "$f" || return 0
    for f in $(sed '/^[[:space:]]*#/d' "$1" | grep -oE '\$\{?E2E\}?/[A-Za-z0-9_./-]+\.(sh|py)' | sed 's,^[^/]*/,,' | sort -u); do
        if [ "$f" != "$1" ] && [ -f "$f" ] && uses "$f"; then return 0; fi
    done
    return 1
}
[ $# -gt 0 ] || set -- $(cd scenarios && ls ./*.sh | sed 's,^\./,,; s,\.sh$,,')
for s in "$@"; do
    [ ! -f "scenarios/$s.sh" ] || ! uses "scenarios/$s.sh" || echo "$s"
done
