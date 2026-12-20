#!/usr/bin/env bash
# What does `dpkg -i` of a package's installed version write besides its
# package files and dpkg's database? Condition 1 of the decision on the
# rollback's reinstall (phase 3 step 5): the reinstall goes, files come
# from the .deb; does a rollback need anything a same-version `dpkg -i`
# writes elsewhere that the reverse replay does not put back? On a test
# machine, as root, with the binary test/remote.sh put there:
#
#   bash test/bench/dpkg-trace.sh [PACKAGE...]
#
# Runs each `dpkg -i` as the reinstall did (src/pkg/rb.zig: /usr/bin/dpkg
# -i --force-confold --force-confdef, PATH, LC_ALL=C,
# DEBIAN_FRONTEND=noninteractive; no DPKG_FRONTEND_LOCKED: no frontend
# holds the lock here) under `hostgraph trace` (a state dir of its own),
# then test/bench/dpkg-trace.py classifies its events. Without packages:
# one per mechanism, the first this machine can download at its
# installed version: a setcap in postinst (iputils-ping), no scripts
# (libmagic-mgc), a library (the ldconfig trigger), update-alternatives,
# and hostgraph-testpkg (built from test/e2e/pkg: a conffile, a unit
# through deb-systemd-helper and deb-systemd-invoke, adduser, postinst
# writes outside the package), installed at 1.0 first and purged after.
#
# Never a package whose files an initramfs-tools trigger watches, or whose
# scripts call update-initramfs (a rewritten initrd on a machine without a
# console), nor one whose files dpkg --verify finds changed (dpkg -i would
# put the package's version back). Changes the host only as a
# same-version reinstall does; the e2e fingerprint before and after each
# package must be equal. Prints the dpkg file triggers this machine has
# (what the traces may not exercise).
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "dpkg-trace.sh: run as root" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
HG=${HG:-$HERE/../../zig-out/bin/hostgraph}
[ -x "$HG" ] || { echo "dpkg-trace.sh: no $HG" >&2; exit 1; }
FP=$HERE/../e2e/fingerprint.sh
W=/var/tmp/hg-dpkg-trace
rm -rf "$W"
mkdir -p "$W/debs" "$W/state"
export DEBIAN_FRONTEND=noninteractive

# Packages whose installed version can be downloaded again, one per line.
downloadable() {
    local p v
    for p in "$@"; do
        v=$(dpkg-query -W -f '${Version}' "$p" 2> /dev/null) || continue
        [ -n "$v" ] || continue
        apt-get download -q --print-uris "$p=$v" > /dev/null 2>&1 && echo "$p"
    done
}

defaults() {
    local libs alts
    downloadable iputils-ping | head -n 1
    downloadable libmagic-mgc | head -n 1
    libs=$(dpkg-query -W -f '${Package}\n' 'libicu[0-9]*' 'libssl3*' 'libmagic1*' 'libpcre2-8-0' 'libzstd1' 'liblz4-1' 'libexpat1' 'libnghttp2-14' 'libpsl5*' 2> /dev/null | sort -u)
    # shellcheck disable=SC2086
    downloadable $libs | head -n 1
    alts=
    for p in vim-tiny nano less mawk; do
        grep -qs update-alternatives "/var/lib/dpkg/info/$p.postinst" && alts="$alts $p"
    done
    # shellcheck disable=SC2086
    downloadable $alts | head -n 1
    echo hostgraph-testpkg
}

# initramfs: the package's files under an interest of initramfs-tools
# (triggers/File: "PATH PACKAGE"), or update-initramfs in its scripts.
initramfs_hit() {
    local p=$1 lst
    lst=$(ls /var/lib/dpkg/info/"$p".list /var/lib/dpkg/info/"$p":*.list 2> /dev/null | head -n 1)
    grep -qs 'update-initramfs\|initramfs' /var/lib/dpkg/info/"$p".postinst /var/lib/dpkg/info/"$p".triggers /var/lib/dpkg/info/"$p":*.postinst /var/lib/dpkg/info/"$p":*.triggers && return 0
    [ -n "$lst" ] || return 1
    python3 - "$lst" << 'EOF'
import sys
watched = [l.split()[0] for l in open("/var/lib/dpkg/triggers/File") if len(l.split()) == 2 and "initramfs" in l.split()[1]]
files = [l.rstrip("\n") for l in open(sys.argv[1])]
sys.exit(0 if any(f == w or f.startswith(w.rstrip("/") + "/") for f in files for w in watched) else 1)
EOF
}

accounts_save() {
    mkdir -p "$W/accounts"
    for f in passwd group shadow gshadow passwd- group- shadow- gshadow- subuid subgid; do [ -e "/etc/$f" ] && cp -a "/etc/$f" "$W/accounts/$f"; done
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

one() {
    local p=$1 v deb tx rc
    echo "== $p"
    bash "$FP" > "$W/fp.before" 2> /dev/null
    if [ "$p" = hostgraph-testpkg ]; then
        dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkg 2> /dev/null | grep -q . && { echo "  skipped: hostgraph-testpkg is installed"; return; }
        bash "$HERE/../e2e/pkg/build.sh" "$W/pkgs" > /dev/null 2>&1 || { echo "  skipped: build.sh failed"; return; }
        accounts_save
        deb=$W/pkgs/hostgraph-testpkg_1.0_all.deb
        dpkg -i "$deb" > "$W/install.out" 2>&1 < /dev/null || { echo "  skipped: installing 1.0 failed"; testpkg_cleanup; return; }
        v=1.0
    else
        v=$(dpkg-query -W -f '${Version}' "$p" 2> /dev/null) || { echo "  skipped: not installed"; return; }
        if initramfs_hit "$p"; then echo "  skipped: an initramfs trigger or script"; return; fi
        if [ -n "$(dpkg --verify "$p" 2> /dev/null)" ]; then echo "  skipped: dpkg --verify finds changed files"; return; fi
        rm -rf "$W/debs/$p"
        mkdir -p "$W/debs/$p"
        (cd "$W/debs/$p" && apt-get download -q "$p=$v" > /dev/null 2>&1) || { echo "  skipped: apt-get download $p=$v failed"; return; }
        deb=$(ls "$W/debs/$p/"*.deb | head -n 1)
    fi
    echo "  version $v, $(dpkg-deb -f "$deb" Package Version | tr '\n' ' ')"
    rc=0
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C DEBIAN_FRONTEND=noninteractive \
        "$HG" trace --state-dir "$W/state" -- /usr/bin/dpkg -i --force-confold --force-confdef "$deb" > "$W/trace.out" 2>&1 < /dev/null || rc=$?
    tx=$(ls -td "$W"/state/tx/*/ | head -n 1)
    tx=${tx%/}
    echo "  trace exit $rc, transaction ${tx##*/}"
    [ $rc = 0 ] || sed 's/^/  | /' "$W/trace.out" | tail -n 8
    "$HG" show --state-dir "$W/state" "${tx##*/}" --all --json > "$W/show.json" 2> /dev/null || echo "  show --json failed"
    python3 "$HERE/dpkg-trace.py" "$tx" "$W/show.json" "$p"
    if [ "$p" = hostgraph-testpkg ]; then
        # The .deb has no DEBIAN/md5sums: does dpkg write its own?
        if [ -e /var/lib/dpkg/info/hostgraph-testpkg.md5sums ]; then
            echo "  info/hostgraph-testpkg.md5sums: present ($(wc -l < /var/lib/dpkg/info/hostgraph-testpkg.md5sums) lines; the .deb has $(dpkg-deb -I "$deb" | grep -c ' md5sums' || true) md5sums member)"
        else
            echo "  info/hostgraph-testpkg.md5sums: absent"
        fi
        testpkg_cleanup
    fi
    bash "$FP" > "$W/fp.after" 2> /dev/null
    if diff -q "$W/fp.before" "$W/fp.after" > /dev/null; then
        echo "  fingerprint: equal"
    else
        echo "  fingerprint: DIFFERS"
        diff "$W/fp.before" "$W/fp.after" | head -n 20 | sed 's/^/  | /'
    fi
    return 0
}

echo "dpkg-trace: $(. /etc/os-release && echo "$PRETTY_NAME"), dpkg $(dpkg-query -W -f '${Version}' dpkg), kernel $(uname -r), $("$HG" --version)"
echo "file triggers here (interest, package): $(wc -l < /var/lib/dpkg/triggers/File)"
awk '{print "  trigger-interest: " $2 " " $1}' /var/lib/dpkg/triggers/File | sort | awk '{k=$2; n[k]++; if (n[k] <= 3) print; else if (n[k] == 4) print "  trigger-interest: " k " ..."}'
if [ $# -gt 0 ]; then pkgs=$(printf '%s\n' "$@"); else pkgs=$(defaults); fi
for p in $pkgs; do one "$p"; done
rm -rf "$W"
