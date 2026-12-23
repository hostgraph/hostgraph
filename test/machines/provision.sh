#!/usr/bin/env bash
# Bring a freshly created test machine to a known state. Run from
# the clone /home/dev/hostgraph on the driver server.
#
#   test/machines/provision.sh <ssh-alias> <role>
#
# Roles:
#   sandbox  main dev loop (hg-sandbox): common steps only
#   floor    kernel floor (hg-u24): common steps + mainline 5.15.227, stock
#            kernel stays the default boot, 5.15 one-shot via grub-reboot
#   plain    matrix machine (hg-deb13): common steps only
#
# Test machines are cattle: the provider has no snapshots, so a dirty or
# broken machine is deleted, recreated from the provider's image (new IP, new
# host key: update ~/.ssh/config and known_hosts first) and provisioned again.
# Idempotent and safe to rerun. Needs root over SSH with BatchMode.
set -euo pipefail

usage() { echo "usage: test/machines/provision.sh <ssh-alias> <sandbox|floor|plain>" >&2; exit 2; }
[ $# -eq 2 ] || usage
alias=$1 role=$2
case $role in sandbox|floor|plain) ;; *) usage ;; esac

# Everything below runs on the machine, as root.
remote_main() {
    set -euo pipefail
    local role=$1
    export DEBIAN_FRONTEND=noninteractive
    log() { echo "provision: $*"; }
    warn() { echo "provision: warning: $*" >&2; }
    [ "$(id -u)" = 0 ] || { echo "provision: must run as root" >&2; exit 1; }
    have_unit() { systemctl list-unit-files --no-legend "$1" 2>/dev/null | grep -q "^$1"; }

    # --- all roles: no background package changes (they trip the leak check)
    local u
    for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
        if have_unit "$u"; then
            if [ "$(systemctl is-enabled "$u" 2>/dev/null)" = disabled ] && ! systemctl is-active -q "$u"; then
                log "$u: already disabled"
            else
                systemctl disable --now "$u" >/dev/null 2>&1 || warn "could not disable $u"
                log "disabled $u"
            fi
        else
            log "$u: not installed"
        fi
    done
    # A fresh machine may be running them right now; wait for them to finish.
    for u in apt-daily.service apt-daily-upgrade.service; do
        have_unit "$u" && systemctl stop "$u" 2>/dev/null || true
    done
    if command -v snap >/dev/null 2>&1; then
        if snap refresh --time 2>/dev/null | grep -q '^hold: *forever'; then
            log "snap refreshes: already held"
        else
            snap refresh --hold >/dev/null && log "snap refreshes held" || warn "snap refresh --hold failed"
        fi
    else
        log "snap: not installed"
    fi

    apt_get() { apt-get -o DPkg::Lock::Timeout=300 -q "$@"; }
    log "apt-get update"
    apt_get update >/dev/null
    # command:package. btrfs-progs: scenario btrfs-subvol (loop image).
    # attr (getfattr, setfattr): rollback.sh restores xattrs with them
    # (scenario rb-script; Ubuntu 26.04 does not install it by default).
    # acl (setfacl): the phase 2a Goal (test/e2e/goal-2a.py).
    # xfsprogs: benchmarks with the state dir on loop-mounted XFS (BENCH_DIR).
    # nftables, iptables, ipset, ufw: network snapshots and the firewall
    # scenarios (phase 2 step 13; Debian 13 has none of nft, ipset, ufw by
    # default: a scenario hides nft to keep that case covered). ufw stays
    # disabled.
    # curl, tmux, kbd (openvt): phase 3 scenarios (--check commands, a
    # confirm from a tmux pane, a confirm on a spare virtual console).
    # strace: rb-sync-fail (a sync that fails, injected).
    local pkgs=() t
    for t in rsync:rsync python3:python3 mkfs.btrfs:btrfs-progs setfattr:attr setfacl:acl mkfs.xfs:xfsprogs nft:nftables iptables:iptables ipset:ipset ufw:ufw curl:curl tmux:tmux openvt:kbd strace:strace; do
        command -v "${t%%:*}" >/dev/null 2>&1 || pkgs+=("${t#*:}")
    done
    if [ ${#pkgs[@]} -gt 0 ]; then
        log "installing ${pkgs[*]}"
        apt_get install -y --no-install-recommends "${pkgs[@]}" >/dev/null
    else
        log "rsync, python3, btrfs-progs, attr, acl, xfsprogs, nftables, iptables, ipset, ufw, curl, tmux, kbd, strace: present"
    fi
    if ufw status 2>/dev/null | grep -q "Status: active"; then
        warn "ufw is active: disabling it (the firewall scenarios start from no rules)"
        ufw --force disable >/dev/null
    fi
    log "ufw: $(ufw status 2>/dev/null | head -n 1); nftables.service: $(systemctl is-enabled nftables.service 2>/dev/null || echo absent)"

    # --- floor: mainline 5.15.227 as a one-shot boot entry
    if [ "$role" = floor ]; then
        local ver=5.15.227
        local base=https://kernel.ubuntu.com/mainline/v$ver/amd64/
        if ls /boot/vmlinuz-$ver-*-generic >/dev/null 2>&1; then
            log "kernel $ver: already installed"
        else
            local dl
            dl=$(mktemp -d /root/provision-kernel.XXXXXX)
            fetch() { if command -v curl >/dev/null 2>&1; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi; }
            log "fetching the file list from $base"
            fetch "$base" "$dl/index.html"
            fetch "${base}CHECKSUMS" "$dl/CHECKSUMS"
            local files=() pat f n
            for pat in "linux-image-unsigned-$ver-[0-9]+-generic_[^\"/]+_amd64\.deb" "linux-modules-$ver-[0-9]+-generic_[^\"/]+_amd64\.deb"; do
                f=$(grep -oE "href=\"$pat\"" "$dl/index.html" | sed 's/^href="//; s/"$//' | sort -u)
                n=$(printf '%s\n' "$f" | grep -c . || true)
                [ "$n" = 1 ] || { echo "provision: expected one file matching $pat in $base, found $n" >&2; exit 1; }
                files+=("$f")
            done
            for f in "${files[@]}"; do
                log "downloading $f"
                fetch "$base$f" "$dl/$f"
                # CHECKSUMS lists sha1 and sha256 lines; check the 64-hex one.
                grep -E "^[0-9a-f]{64}  $f\$" "$dl/CHECKSUMS" > "$dl/$f.sha256" || { echo "provision: no sha256 for $f in CHECKSUMS" >&2; exit 1; }
                (cd "$dl" && sha256sum -c --quiet "$f.sha256") || { echo "provision: checksum mismatch for $f" >&2; exit 1; }
            done
            log "installing kernel $ver"
            (cd "$dl" && apt_get install -y --no-install-recommends "${files[@]/#/./}" >/dev/null)
            rm -rf "$dl"
        fi

        # GRUB_DEFAULT=saved, as seen after /etc/default/grub.d/*.cfg (sourced
        # after /etc/default/grub, so a later file wins). Without a saved
        # entry GRUB boots the first entry: the newest, i.e. stock kernel.
        effective() { bash -c '. /etc/default/grub; for f in /etc/default/grub.d/*.cfg; do [ -f "$f" ] && . "$f"; done; echo "${GRUB_DEFAULT:-}"'; }
        if [ "$(effective)" != saved ]; then
            mkdir -p /etc/default/grub.d
            printf '# Written by hostgraph test/machines/provision.sh: one-shot boots via grub-reboot.\nGRUB_DEFAULT=saved\n' > /etc/default/grub.d/99-hostgraph.cfg
            log "GRUB_DEFAULT=saved via /etc/default/grub.d/99-hostgraph.cfg"
        else
            log "GRUB_DEFAULT=saved: already set"
        fi
        [ "$(effective)" = saved ] || { echo "provision: GRUB_DEFAULT is still not 'saved'" >&2; exit 1; }
        update-grub >/dev/null 2>&1 || { echo "provision: update-grub failed" >&2; exit 1; }
        local first
        first=$(awk '/^[[:space:]]*linux[[:space:]]/{print $2; exit}' /boot/grub/grub.cfg | sed 's|.*/vmlinuz-||')
        case $first in
            "$ver"-*) echo "provision: the default boot entry is $first, expected the stock kernel" >&2; exit 1 ;;
        esac
        grub-editenv list | grep -q '^saved_entry=.*5\.15' && { echo "provision: saved_entry points at 5.15; clear it with grub-editenv unset saved_entry" >&2; exit 1; }
        log "default boot: $first; one-shot 5.15: test/matrix/boot-kernel.sh"
    fi

    # --- summary
    local state
    echo
    echo "summary"
    echo "  os:       $(. /etc/os-release && echo "$PRETTY_NAME")"
    echo "  kernel:   $(uname -r)"
    echo "  lsm:      $(cat /sys/kernel/security/lsm 2>/dev/null || echo unknown)"
    echo "  cgroup:   $(stat -fc %T /sys/fs/cgroup)"
    echo "  /tmp:     $(stat -fc %T /tmp)"
    for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
        if have_unit "$u"; then state=$(systemctl is-enabled "$u" 2>/dev/null || true); else state=absent; fi
        printf '  %-30s %s\n' "$u:" "$state"
    done
    if command -v snap >/dev/null 2>&1; then
        echo "  snap:     $(snap refresh --time 2>/dev/null | grep -E '^hold:' || echo 'hold: unknown')"
    fi
    if [ "$role" = floor ]; then
        echo "  kernels:  $(ls /boot/vmlinuz-* | sed 's|/boot/vmlinuz-||' | tr '\n' ' ')"
    fi
}

echo "provision: $alias as $role"
ssh -o BatchMode=yes -o ConnectTimeout=10 "$alias" true || {
    echo "provision: cannot reach $alias as root with BatchMode (host key in known_hosts? alias in ~/.ssh/config?)" >&2
    exit 1
}
ssh -o BatchMode=yes "$alias" bash -s <<EOF
$(declare -f remote_main)
remote_main $(printf '%q' "$role")
EOF
