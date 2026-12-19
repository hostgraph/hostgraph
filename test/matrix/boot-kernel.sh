#!/usr/bin/env bash
# Boot a test machine into a given kernel and verify it. Run from
# the clone /home/dev/hostgraph on the driver server.
#
#   test/matrix/boot-kernel.sh <alias> <default|VERSION-PREFIX> [--arm-only|--entry]
#
# --entry prints the GRUB entry id grub-reboot would be given (nothing for
# `default`) and changes nothing (the crash test's guard sets the one-boot
# override again at each boot of an iteration).
# --arm-only sets GRUB's one-shot entry (or clears it, for `default`) and
# does not reboot: the next reboot of any kind (e.g. the crash tests' sysrq)
# boots that kernel.
#
# VERSION-PREFIX (e.g. 5.15) must match exactly one kernel among the GRUB
# menu entries (recovery entries ignored); the machine boots it once via
# grub-reboot, which needs GRUB_DEFAULT=saved (test/machines/provision.sh,
# role floor). `default` reboots only if the machine is not already on its
# default kernel. /etc/default/grub is never edited: a kernel that hangs
# comes back on the default after a hard reset.
#
# Prints the kernel it ends on; exits non-zero if the machine does not come
# back within the timeout or boots a different kernel than requested.
# Compatible with macOS's bash 3.2.
set -euo pipefail

usage() { echo "usage: test/matrix/boot-kernel.sh <alias> <default|VERSION-PREFIX> [--arm-only]" >&2; exit 2; }
[ $# -eq 2 ] || { [ $# -eq 3 ] && { [ "$3" = --arm-only ] || [ "$3" = --entry ]; }; } || usage
alias=$1 want=$2 arm_only= entry_only=
[ "${3:-}" = --arm-only ] && arm_only=1
[ "${3:-}" = --entry ] && entry_only=1
TIMEOUT=${BOOT_TIMEOUT:-300}

say() { echo "boot-kernel: $alias: $*"; }
fail() { echo "boot-kernel: $alias: $*" >&2; exit 1; }
rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$alias" "$@"; }

# Runs on the machine: describes the boot configuration as key=value lines
# and one `entry <id path> <kernel>` line per non-recovery menu entry.
remote_query() {
    set -eu
    local cfg=/boot/grub/grub.cfg
    echo "running=$(uname -r)"
    echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
    [ -r "$cfg" ] || { echo "error=$cfg not readable"; return 0; }
    echo "saved_entry=$(grub-editenv list 2>/dev/null | sed -n 's/^saved_entry=//p')"
    echo "next_entry=$(grub-editenv list 2>/dev/null | sed -n 's/^next_entry=//p')"
    # /etc/default/grub.d/*.cfg is sourced after /etc/default/grub: last wins.
    echo "grub_default=$(bash -c '. /etc/default/grub; for f in /etc/default/grub.d/*.cfg; do [ -f "$f" ] && . "$f"; done; echo "${GRUB_DEFAULT:-0}"')"
    # Top-level entries start in column 0; a line "}" in column 0 closes a
    # top-level block (entry or submenu). Ids are the $menuentry_id_option
    # argument; nested ids are "<submenu id>><entry id>" as grub-reboot wants.
    awk -v "q='" '
        function qid(line,   m) {
            if (match(line, "[$]menuentry_id_option +" q "[^" q "]*" q)) {
                m = substr(line, RSTART, RLENGTH); sub("^[^" q "]*" q, "", m); sub(q "$", "", m); return m
            }
            return ""
        }
        /^submenu / { sub_id = qid($0); next }
        /^}/ { sub_id = ""; next }
        /^[ \t]*menuentry / {
            id = qid($0); nested = ($0 ~ /^[ \t]/)
            cur = (nested && sub_id != "") ? sub_id ">" id : id
            skip = ($0 ~ /recovery mode/ || id ~ /recovery/)
            next
        }
        /^[ \t]*linux[ \t]/ {
            if (cur != "" && !skip) { k = $2; sub(/.*\/vmlinuz-/, "", k); print "entry " cur " " k }
            cur = ""
        }
    ' "$cfg"
}

query() { rssh bash -s <<EOF
$(declare -f remote_query)
remote_query
EOF
}

q=$(query) || fail "unreachable"
val() { printf '%s\n' "$q" | sed -n "s/^$1=//p" | head -n 1; }
err=$(val error)
[ -z "$err" ] || fail "$err"
running=$(val running)
boot_id=$(val boot_id)
saved=$(val saved_entry)
grub_default=$(val grub_default)
entries=$(printf '%s\n' "$q" | sed -n 's/^entry //p')
[ -n "$entries" ] || fail "no kernel entries found in /boot/grub/grub.cfg"

# The default kernel: what GRUB boots without a one-shot entry.
default_kernel() {
    case $grub_default in
        0) printf '%s\n' "$entries" | head -n 1 | awk '{print $2}' ;;
        saved)
            if [ -z "$saved" ]; then
                printf '%s\n' "$entries" | head -n 1 | awk '{print $2}'
            else
                printf '%s\n' "$entries" | awk -v s="$saved" '$1 == s {print $2; exit}'
            fi ;;
        *) printf '%s\n' "$entries" | awk -v s="$grub_default" '$1 == s {print $2; exit}' ;;
    esac
}
dflt=$(default_kernel)
[ -n "$dflt" ] || fail "cannot tell the default kernel (GRUB_DEFAULT=$grub_default, saved_entry=$saved)"

if [ "$want" = default ]; then
    target=$dflt
    entry=""
else
    matches=$(printf '%s\n' "$entries" | awk -v w="$want" 'index($2, w) == 1 {print $2}' | sort -u)
    n=$(printf '%s\n' "$matches" | grep -c . || true)
    if [ "$n" != 1 ]; then
        echo "boot-kernel: $alias: $n kernels match '$want'; installed:" >&2
        printf '%s\n' "$entries" | awk '{print "  " $2}' | sort -u >&2
        exit 1
    fi
    target=$matches
    # Prefer the nested (advanced) entry: its id names the kernel explicitly.
    entry=$(printf '%s\n' "$entries" | awk -v k="$target" '$2 == k && $1 ~ />/ {print $1; exit}')
    [ -n "$entry" ] || entry=$(printf '%s\n' "$entries" | awk -v k="$target" '$2 == k {print $1; exit}')
fi

if [ -n "$entry_only" ]; then
    [ -z "$entry" ] || [ "$grub_default" = saved ] || fail "GRUB_DEFAULT is '$grub_default', grub-reboot needs 'saved'"
    echo "$entry"
    exit 0
fi
if [ "$running" = "$target" ] && [ -z "$arm_only" ]; then
    say "already on $running"
    exit 0
fi

if [ -n "$entry" ]; then
    [ "$grub_default" = saved ] || fail "GRUB_DEFAULT is '$grub_default', grub-reboot needs 'saved' (test/machines/provision.sh, role floor)"
    rssh "grub-reboot '$entry'" || fail "grub-reboot failed"
else
    # Back to the default: drop a pending one-shot entry, if any.
    rssh "grub-editenv - unset next_entry" || fail "grub-editenv failed"
fi

if [ -n "$arm_only" ]; then
    say "the next boot: $target"
    exit 0
fi
say "$running -> $target, rebooting"
start=$(date +%s)
rssh "systemctl reboot" >/dev/null 2>&1 || true
while :; do
    sleep 5
    now=$(rssh 'echo "$(cat /proc/sys/kernel/random/boot_id) $(uname -r)"' 2>/dev/null) || now=""
    if [ -n "$now" ] && [ "${now%% *}" != "$boot_id" ]; then break; fi
    [ $(( $(date +%s) - start )) -lt "$TIMEOUT" ] || fail "did not come back within ${TIMEOUT}s"
done
got=${now#* }
[ "$got" = "$target" ] || fail "booted $got, expected $target"
say "now $got ($(( $(date +%s) - start ))s)"
