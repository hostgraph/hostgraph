#!/usr/bin/env bash
# Build here, run the e2e suite on a test machine, stream its output.
#
#   test/remote.sh <host-alias> [scenario...]
#
# Builds for x86_64-linux-none (release), rsyncs zig-out/bin and test/ to
# /root/hostgraph/ on the host, runs test/e2e/run.sh there as root, and exits
# with its exit code. Test machines are disposable (deleted and recreated,
# see test/machines/provision.sh): nothing there is ever the only copy of
# anything.
set -euo pipefail
host=${1:?usage: test/remote.sh <host-alias> [scenario...]}
shift
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

zig build -Drelease
ssh -o BatchMode=yes "$host" 'mkdir -p /root/hostgraph/zig-out/bin /root/hostgraph/test'
rsync -a --delete zig-out/bin/ "$host:/root/hostgraph/zig-out/bin/"
rsync -a --delete --exclude '__pycache__' test/ "$host:/root/hostgraph/test/"

args=""
for a in "$@"; do args+=" $(printf '%q' "$a")"; done
set +e
ssh -o BatchMode=yes "$host" "cd /root/hostgraph && test/e2e/run.sh$args"
rc=$?
exit $rc
