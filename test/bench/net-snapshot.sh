#!/usr/bin/env bash
# Cost of the network snapshots (phase 2 step 13), on a test machine as
# root: `trace -- true` takes two (start, end); meta.json `stats` has their
# time. Three cases, RUNS each, median per snapshot:
#   host   the host's own network namespace (read only: the session
#          changes nothing)
#   empty  a new network namespace (loopback only)
#   large  a new namespace with a docker-like ruleset: CHAINS chains of
#          RULES iptables-nft rules each, jumps from FORWARD, and an ipset
#          set of ELEMS elements
# Nothing outside the namespaces changes. (nsenter --net, not `ip netns
# exec`: that remounts /sys and hides the cgroup2 mount.)
#
#     test/bench/net-snapshot.sh [RUNS] [CHAINS] [RULES] [ELEMS]
set -euo pipefail
RUNS=${1:-5}
CHAINS=${2:-100}
RULES=${3:-100}
ELEMS=${4:-10000}
HG=${HG:-/root/hostgraph/zig-out/bin/hostgraph}
W=/var/tmp/hg-bench-net
rm -rf "$W"
mkdir -p "$W"
NS=hgt-bench-net
ip netns del $NS 2> /dev/null || true
trap 'ip netns del $NS 2>/dev/null || true; ip netns del $NS-e 2>/dev/null || true; rm -rf "$W"' EXIT

med() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
run() { # run NAME CMD-PREFIX...
    local name=$1
    shift
    for i in $(seq "$RUNS"); do
        "$@" "$HG" trace --state-dir "$W/$name" -- true > /dev/null 2>&1
        python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
s = m["stats"]
print(s["net_snapshot_ns"] / s["net_snapshots"] / 1e6)
' "$(ls -d "$W/$name"/tx/* | sort | tail -n 1)/meta.json"
    done | med > "$W/$name.ms"
    printf '%-6s %8.1f ms per snapshot (median of %d)\n' "$name" "$(cat "$W/$name.ms")" "$RUNS"
}

run host env
ip netns add $NS-e
ip netns exec $NS-e ip link set lo up
run empty nsenter --net=/run/netns/$NS-e

ip netns add $NS
ip netns exec $NS ip link set lo up
python3 - "$CHAINS" "$RULES" > "$W/rules.txt" << 'PY'
import sys
chains, rules = int(sys.argv[1]), int(sys.argv[2])
print("*filter")
print(":INPUT ACCEPT [0:0]\n:FORWARD DROP [0:0]\n:OUTPUT ACCEPT [0:0]")
for c in range(chains):
    print(f":DOCKER-{c} - [0:0]")
for c in range(chains):
    print(f"-A FORWARD -o br-{c:04x} -j DOCKER-{c}")
    for r in range(rules):
        print(f"-A DOCKER-{c} -d 172.{16 + c // 256}.{c % 256}.{r % 250 + 2}/32 ! -i br-{c:04x} -o br-{c:04x} -p tcp -m tcp --dport {1024 + r} -j ACCEPT")
print("COMMIT")
PY
ip netns exec $NS iptables-nft-restore < "$W/rules.txt"
if command -v ipset > /dev/null; then
    {
        echo "create hgtbench hash:ip family inet hashsize 4096 maxelem 1000000"
        python3 -c "
import sys
n = int(sys.argv[1])
for i in range(n):
    print(f'add hgtbench 10.{i // 65536}.{i // 256 % 256}.{i % 256}')
" "$ELEMS"
    } | ip netns exec $NS ipset restore
fi
echo "large: $(ip netns exec $NS iptables-nft-save | grep -c '^-A') rules, $( (ip netns exec $NS ipset save 2> /dev/null || true) | grep -c '^add') ipset elements"
run large nsenter --net=/run/netns/$NS
ip netns exec $NS ipset destroy hgtbench 2> /dev/null || true
