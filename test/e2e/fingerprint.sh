#!/usr/bin/env bash
# Host state fingerprint for leak detection. run.sh takes one before and one
# after the suite and diffs them; any difference fails the run.
#
# Covers: /etc (type, mode, owner, symlink target, content hash), installed
# packages, enabled/masked units, sysctl (minus volatile keys), network
# state (firewall, links, addresses, routes, rules), leftover
# Hostgraph cgroups, pending rollback markers, what a `try` can leave (its
# armed marker, its watcher's unit, the backstop running), test safety nets
# armed for the next boot, leftover test paths.
#
# Lines matching a regex in fingerprint.ignore are dropped (each with a reason);
# its "appear:" entries are applied by run.sh, which sees both fingerprints.
set -u
here=$(cd "$(dirname "$0")" && pwd)
ignore=$(grep -v -E '^\s*(#|$)|^appear: ' "$here/fingerprint.ignore")

emit() {
    if [ -n "$ignore" ]; then grep -v -E -e "$ignore"; else cat; fi
}

{
    echo "### /etc entries: type mode owner path -> target"
    find /etc -xdev -printf '%y %#m %u:%g %p -> %l\n' 2>/dev/null | LC_ALL=C sort
    echo "### /etc content"
    find /etc -xdev -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum 2>/dev/null
    echo "### packages"
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}:${Architecture} ${Version}\n' | LC_ALL=C sort
    echo "### unit files enabled/masked"
    systemctl list-unit-files --no-legend --no-pager --state=enabled,masked 2>/dev/null | awk '{print $1, $2}' | LC_ALL=C sort
    echo "### sysctl"
    sysctl -a 2>/dev/null | LC_ALL=C sort
    echo "### network (firewall without counters, links, addresses, routes, rules)"
    # Only parts whose kernel side is loaded: listing must not load it.
    if [ -d /sys/module/nf_tables ]; then
        if command -v nft >/dev/null; then nft -s list ruleset 2>/dev/null
        else iptables-nft-save 2>/dev/null; ip6tables-nft-save 2>/dev/null; fi
    fi
    [ -s /proc/net/ip_tables_names ] && iptables-legacy-save 2>/dev/null
    [ -s /proc/net/ip6_tables_names ] && ip6tables-legacy-save 2>/dev/null
    [ -d /sys/module/ip_set ] && command -v ipset >/dev/null && ipset save 2>/dev/null
    ip -o link show | sed -E 's/^[0-9]+: //; s/ qlen [0-9]+//'
    ip -o addr show | awk '{print $2, $3, $4}'
    ip -4 route show table all | sed -E 's/ expires [0-9]+sec//'
    ip -6 route show table all | sed -E 's/ expires [0-9]+sec//'
    ip rule show; ip -6 rule show
    echo "### hostgraph cgroups"
    find /sys/fs/cgroup/hostgraph -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort
    echo "### pending rollbacks (markers left behind)"
    find /var/lib/hostgraph/pending -mindepth 1 2>/dev/null | LC_ALL=C sort
    echo "### armed tries (markers left behind)"
    find /var/lib/hostgraph/armed -mindepth 1 2>/dev/null | LC_ALL=C sort
    echo "### watchers of a try: every loaded unit, load active sub"
    systemctl list-units --all --plain --no-legend --no-pager 'hostgraph-try-*' 2>/dev/null | awk '{print $1, $2, $3, $4}' | LC_ALL=C sort
    echo "### the backstop of a try"
    for u in hostgraph-try.timer hostgraph-try.service; do echo "$u $(systemctl is-active "$u" 2>/dev/null)"; done
    echo "### the boot unit's own binary"
    sha256sum /var/lib/hostgraph/bin/hostgraph 2>/dev/null | cut -d' ' -f1
    echo "### test safety nets armed for the next boot (test/e2e/bootheal.sh)"
    find /usr/local/lib/systemd/system -maxdepth 2 -name 'hg-bootheal-*' 2>/dev/null | LC_ALL=C sort
    echo "### test paths"
    ls -d /etc/hostgraph-test /etc/hostgraph-testpkg /var/lib/hostgraph-testpkgd "${HG_E2E_DIR:-/var/tmp/hg-e2e}" 2>/dev/null
} | emit
