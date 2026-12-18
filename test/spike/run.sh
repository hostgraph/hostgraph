#!/usr/bin/env bash
# Run a phase 3 step 1 spike on a test machine, from the driver's clone:
#
#   test/spike/run.sh ALIAS sshd-silent CASE   # spike 1a (survey, idle, output, ka, outage, netem, cleanup)
#   test/spike/run.sh ALIAS own-paths          # spike 1d (uses the binary remote.sh last copied)
#   test/spike/watcher-unit.sh ALIAS           # spike 1c runs from the driver itself
#
# Copies test/spike to /root/hostgraph/test/spike on the machine and runs
# the script there as root; its output is also kept on the machine under
# /var/tmp/hg-spike/. Compatible with macOS's bash 3.2.
set -u
cd "$(dirname "$0")/../.."
HOST=${1:?usage: run.sh ALIAS SCRIPT [ARGS...]}
S=${2:?usage: run.sh ALIAS SCRIPT [ARGS...]}
shift 2
rsync -a test/spike/ "$HOST:/root/hostgraph/test/spike/" || exit 1
ssh -o ControlMaster=no -o ControlPath=none -o BatchMode=yes "$HOST" "bash /root/hostgraph/test/spike/$S.sh $*"
