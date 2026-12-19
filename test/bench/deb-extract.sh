#!/usr/bin/env bash
# Is a package file taken out of its .deb (`dpkg-deb --fsys-tarfile`, the
# member alone, as root with tar's owner and mode) equal to what `dpkg -i`
# of that .deb leaves at the installed path? For the review of the
# rollback's reinstall (phase 3 step 5). On a test machine, as root:
#
#   bash test/bench/deb-extract.sh [CASE...]
#
# CASE is PACKAGE|MEMBER|PATH[|PATH2]: MEMBER the path in the archive,
# PATH where dpkg puts it (they differ for a diverted file), PATH2 a
# second name of the same inode (hard links in the archive). Without
# cases: the default set below, the ones this machine has. hostgraph-testpkg
# (built from test/e2e/pkg, its big.bin) is installed at 1.0 and purged.
#
# Changes the host: each package is reinstalled at its installed version
# (`dpkg -i` of the downloaded .deb: maintainer scripts and triggers run).
# Test machines only. Prints per case the fields that differ (content,
# size, mode, uid, gid, mtime, xattrs incl. security.capability, flags,
# links), with the statoverride and diversion dpkg applies there.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "deb-extract.sh: run as root" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
ST="python3 $HERE/deb-extract.py"
W=/var/tmp/hg-deb-extract
rm -rf "$W"
mkdir -p "$W/debs" "$W/x"
export DEBIAN_FRONTEND=noninteractive

defaults() {
    local icu ssl
    icu=$(ls /usr/lib/x86_64-linux-gnu/libicudata.so.*.* 2> /dev/null | head -n 1)
    ssl=/usr/lib/x86_64-linux-gnu/libcrypto.so.3
    echo "iputils-ping|/usr/bin/ping|/usr/bin/ping"
    echo "mtr-tiny|/usr/bin/mtr-packet|/usr/bin/mtr-packet"
    echo "libmagic-mgc|/usr/lib/file/magic.mgc|/usr/lib/file/magic.mgc"
    echo "dbus|/usr/lib/dbus-1.0/dbus-daemon-launch-helper|/usr/lib/dbus-1.0/dbus-daemon-launch-helper"
    echo "vim-tiny|/usr/share/vim/vim91/doc/help.txt|/usr/share/vim/vim91/doc/help.txt.vim-tiny"
    echo "perl-base|/usr/bin/perl|/usr/bin/perl|$(ls /usr/bin/perl5.* 2> /dev/null | head -n 1)"
    [ -n "$icu" ] && echo "$(dpkg -S "$icu" | cut -d: -f1)|$icu|$icu"
    [ -e "$ssl" ] && echo "$(dpkg -S "$ssl" | cut -d: -f1)|$ssl|$ssl"
    echo "hostgraph-testpkg|/usr/share/hostgraph-testpkg/big.bin|/usr/share/hostgraph-testpkg/big.bin"
    echo "local|-|-"
}

# local: a diversion and a statoverride an admin adds (dpkg-divert --local,
# dpkg-statoverride) on hostgraph-testpkg's one.txt and two.txt, on every
# userspace (a superseded package version cannot be downloaded again).
local_case() {
    local deb tarf D=/usr/share/hostgraph-testpkg x d
    echo "== local: hostgraph-testpkg 1.0, $D/one.txt diverted (--local), $D/two.txt statoverride root mail 0640"
    dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q . && { echo "  skipped: hostgraph-testpkg is installed"; return; }
    bash "$HERE/../e2e/pkg/build.sh" "$W/pkgs" > /dev/null 2>&1 || { echo "  skipped: build.sh failed"; return; }
    mkdir -p "$W/accounts"
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do [ -e "/etc/$f" ] && cp -a "/etc/$f" "$W/accounts/$f"; done
    deb=$W/pkgs/hostgraph-testpkg_1.0_all.deb
    tarf=$W/local.tar
    dpkg-deb --fsys-tarfile "$deb" > "$tarf"
    rm -rf "$W/x/local"
    mkdir -p "$W/x/local"
    tar -x -f "$tarf" -C "$W/x/local" --same-owner -p ".$D/one.txt" ".$D/two.txt"
    dpkg-divert --local --rename --divert "$D/one.txt.local" --add "$D/one.txt" > /dev/null
    dpkg-statoverride --add root mail 0640 "$D/two.txt"
    if DPKG_FRONTEND_LOCKED= dpkg -i "$deb" > "$W/dpkg.out" 2>&1 < /dev/null; then
        x=$($ST "$W/x/local$D/one.txt")
        d=$($ST "$D/one.txt.local")
        echo "  one.txt member vs $D/one.txt.local (dpkg -i): $(compare "$x" "$d")"
        echo "  $D/one.txt after dpkg -i: $($ST "$D/one.txt" | python3 -c 'import json,sys; print("absent" if json.load(sys.stdin).get("absent") else "present")')"
        x=$($ST "$W/x/local$D/two.txt")
        d=$($ST "$D/two.txt")
        echo "  two.txt member vs $D/two.txt (dpkg -i): $(compare "$x" "$d")"
    else
        echo "  dpkg -i failed: $(tail -n 1 "$W/dpkg.out")"
    fi
    testpkg_cleanup
    dpkg-divert --local --rename --remove "$D/one.txt" > /dev/null || true
    dpkg-statoverride --remove "$D/two.txt" || true
    rm -f "$D/one.txt" "$D/one.txt.local"
    rmdir "$D" 2> /dev/null || true
}

# compare A B: the fields of two states (JSON) that differ, or "equal".
compare() {
    python3 - "$1" "$2" << 'EOF'
import json, sys
a, b = json.loads(sys.argv[1]), json.loads(sys.argv[2])
out = []
for k in ("absent", "kind", "sha256", "size", "mode", "uid", "gid", "mtime", "nlink", "xattrs", "flags", "link"):
    if a.get(k) != b.get(k):
        out.append("%s: extracted %s, dpkg -i %s" % (k, a.get(k), b.get(k)))
print("; ".join(out) if out else "equal")
EOF
}

# member TAR MEMBER: the archive's name for MEMBER (./usr/bin/x, or its
# /usr-merge alias ./bin/x), or nothing.
member() {
    local m alt
    m=".$2"
    # A list first: grep -q would close the pipe, and pipefail would turn
    # tar's SIGPIPE into a miss.
    tar -tf "$1" > "$W/members"
    grep -qxF "$m" "$W/members" && { echo "$m"; return; }
    case $2 in
    /usr/bin/* | /usr/sbin/* | /usr/lib/* | /usr/lib64/*) alt=".${2#/usr}" ;;
    /bin/* | /sbin/* | /lib/* | /lib64/*) alt="./usr$2" ;;
    *) alt= ;;
    esac
    [ -n "$alt" ] && grep -qxF "$alt" "$W/members" && echo "$alt"
    return 0
}

testpkg_cleanup() {
    systemctl stop hostgraph-testpkg.service > /dev/null 2>&1 || true
    dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
    rm -f /var/mail/hostgraph-testpkg /etc/hostgraph-testpkg/postinst-wrote
    rmdir /etc/hostgraph-testpkg 2> /dev/null || true
    local f
    for f in "$W"/accounts/*; do [ -e "$f" ] && cat "$f" > "/etc/${f##*/}"; done
    systemctl daemon-reload || true
    systemctl reset-failed hostgraph-testpkg.service > /dev/null 2>&1 || true
}

one() { # PACKAGE MEMBER PATH [PATH2]
    local pkg=$1 mem=$2 path=$3 path2=${4:-} ver deb tarf m x d x2 d2 so dv
    echo "== $pkg: $path"
    if [ "$pkg" = hostgraph-testpkg ]; then
        dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q . && { echo "  skipped: hostgraph-testpkg is installed"; return; }
        bash "$HERE/../e2e/pkg/build.sh" "$W/pkgs" > /dev/null 2>&1 || { echo "  skipped: build.sh failed"; return; }
        mkdir -p "$W/accounts"
        for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do [ -e "/etc/$f" ] && cp -a "/etc/$f" "$W/accounts/$f"; done
        deb=$W/pkgs/hostgraph-testpkg_1.0_all.deb
        ver=1.0
    else
        ver=$(dpkg-query -W -f '${Version}' "$pkg" 2> /dev/null) || { echo "  skipped: not installed"; return; }
        [ -e "$path" ] || { echo "  skipped: $path absent"; return; }
        (cd "$W/debs" && apt-get download -q "$pkg=$ver" > /dev/null 2>&1) || { echo "  skipped: apt-get download $pkg=$ver failed"; return; }
        deb=$(ls "$W/debs/${pkg}_"*.deb 2> /dev/null | head -n 1)
    fi
    tarf=$W/$pkg.tar
    dpkg-deb --fsys-tarfile "$deb" > "$tarf"
    m=$(member "$tarf" "$mem")
    [ -n "$m" ] || { echo "  skipped: no member $mem in the archive"; return; }
    [ "$m" = ".$mem" ] || echo "  archive member: $m (a /usr-merge alias of $mem)"
    rm -rf "$W/x/$pkg"
    mkdir -p "$W/x/$pkg"
    # The member alone (and, for a hard link, the member it links to).
    tar -x -f "$tarf" -C "$W/x/$pkg" --same-owner -p "$m" ${path2:+".${path2}"} 2> "$W/tar.err" || tar -x -f "$tarf" -C "$W/x/$pkg" --same-owner -p "$m" 2>> "$W/tar.err" || { echo "  skipped: tar failed: $(head -n 1 "$W/tar.err")"; return; }
    x=$($ST "$W/x/$pkg/${m#./}")
    # What dpkg -i of that .deb leaves (a same-version reinstall).
    DPKG_FRONTEND_LOCKED= dpkg -i --force-confold --force-confdef "$deb" > "$W/dpkg.out" 2>&1 < /dev/null || { echo "  dpkg -i failed: $(tail -n 1 "$W/dpkg.out")"; [ "$pkg" = hostgraph-testpkg ] && testpkg_cleanup; return; }
    d=$($ST "$path")
    so=$(dpkg-statoverride --list "$path" 2> /dev/null || true)
    dv=$(dpkg-divert --list "$mem" 2> /dev/null || true)
    echo "  version $ver; statoverride: ${so:-none}; diversion: ${dv:-none}"
    echo "  extracted vs dpkg -i: $(compare "$x" "$d")"
    if [ -n "$path2" ]; then
        x2=$($ST "$W/x/$pkg/${path2#/}" 2> /dev/null || echo '{"absent": true}')
        d2=$($ST "$path2")
        echo "  second name $path2: extracted vs dpkg -i: $(compare "$x2" "$d2")"
        echo "  same inode: extracted $(python3 -c 'import json,sys; a,b=json.loads(sys.argv[1]),json.loads(sys.argv[2]); print(a.get("ino")==b.get("ino"))' "$x" "$x2"), dpkg -i $(python3 -c 'import json,sys; a,b=json.loads(sys.argv[1]),json.loads(sys.argv[2]); print(a.get("ino")==b.get("ino"))' "$d" "$d2")"
    fi
    [ "$pkg" = hostgraph-testpkg ] && testpkg_cleanup
    return 0
}

echo "deb-extract: $(. /etc/os-release && echo "$PRETTY_NAME"), dpkg $(dpkg-query -W -f '${Version}' dpkg), kernel $(uname -r)"
if [ $# -gt 0 ]; then cases=$(printf '%s\n' "$@"); else cases=$(defaults); fi
while IFS='|' read -r p mem path path2; do
    [ -n "$p" ] || continue
    [ "$p" = local ] && { local_case; continue; }
    one "$p" "$mem" "$path" "$path2"
done <<< "$cases"
rm -rf "$W"
