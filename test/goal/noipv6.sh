#!/usr/bin/env bash
# One boot of hg-u24 without IPv6 (docs/phases/phase-3.md -> step 8, The
# no-IPv6 boot; Q3): the `ssh` health check on a kernel that has none. Run
# from the driver.
#
#   test/goal/noipv6.sh ALIAS show      # reads only: the diff of grub.cfg and
#                                       # `grub-editenv list`
#   GO="ALIAS noipv6" test/goal/noipv6.sh ALIAS run
#
# The entry is the machine's default one with a name, an id and
# `ipv6.disable=1` of its own, appended to grub.cfg (nothing is generated
# anew, /etc/default/grub is not touched). grub-reboot boots it once: GRUB
# clears next_entry before it starts the kernel, so any later boot, a power
# cycle in the middle included, is the default one. Afterwards grub.cfg is
# put back and compared.
set -u
HOST=${1:-} DO=${2:-}
case $DO in show | run) ;; *) echo "usage: test/goal/noipv6.sh ALIAS show|run" >&2; exit 2 ;; esac
ID=hgt-noipv6
CFG=/boot/grub/grub.cfg
KEEP=/var/tmp/hg-goal-noipv6
HG=/root/hostgraph/zig-out/bin/hostgraph
F=$(mktemp -d)
fresh() { ssh -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -o BatchMode=yes "$HOST" "$@"; }
say() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { say "[FAILED] $*"; exit 1; }

fresh "cat $CFG" > "$F/before" && [ -s "$F/before" ] || die "cannot read $CFG"
fresh 'grub-editenv list' > "$F/env" || die "grub-editenv"
grep -q "$ID" "$F/before" && die "the entry is already in $CFG"
# The default is the first entry only while nothing is saved.
grep -q '^saved_entry=.' "$F/env" && die "a saved entry: $(cat "$F/env")"
awk -v id=$ID '
    { print }
    /^menuentry / && !n { n = 1; on = 1 }
    on { e = e $0 "\n" }
    on && /^}/ { on = 0 }
    END {
        q = "\047"
        sub("menuentry " q "[^" q "]*" q, "menuentry " q "Ubuntu without IPv6 (hostgraph test)" q, e)
        sub("menuentry_id_option " q "[^" q "]*" q, "menuentry_id_option " q id q, e)
        if (sub("\n\tlinux\t[^\n]*", "& ipv6.disable=1", e) != 1) exit 1
        printf "%s", e
    }' "$F/before" > "$F/after" || die "no default entry with a linux line"
[ "$(grep -c 'ipv6.disable=1' "$F/after")" = 1 ] || die "not exactly one ipv6.disable=1"
say "== $HOST: grub.cfg, before and after"
diff -u --label "$CFG" --label "$CFG with the entry" "$F/before" "$F/after"
say "== $HOST: grub-editenv list (GRUB_DEFAULT=$(fresh ". /etc/default/grub; echo \$GRUB_DEFAULT"))"
cat "$F/env"
[ $DO = run ] || exit 0

[ "${GO:-}" = "$HOST noipv6" ] || { echo "noipv6: not started: GO must be \"$HOST noipv6\" (the maintainer's go)" >&2; exit 2; }
fresh "[ -z \"\$(ls -A /var/lib/hostgraph/armed /var/lib/hostgraph/pending 2> /dev/null | grep '^2')\" ]" || die "a rollback is armed or pending"
case $(fresh 'echo $SSH_CONNECTION') in *:*) die "SSH comes over IPv6: this boot would have none" ;; esac
wait_boot() { # OLD-BOOT-ID SECONDS
    local t0 b; t0=$(date +%s)
    while [ $(($(date +%s) - t0)) -lt "$2" ]; do
        sleep 5
        b=$(fresh 'cat /proc/sys/kernel/random/boot_id' 2> /dev/null) && [ -n "$b" ] && [ "$b" != "$1" ] && { say "back after $(($(date +%s) - t0)) s"; return 0; }
    done
    return 1
}
fresh "mkdir $KEEP && cp -a $CFG $KEEP/grub.cfg && cat > $CFG.hgt && grub-script-check $CFG.hgt && chmod --reference=$CFG $CFG.hgt && sync $CFG.hgt && mv $CFG.hgt $CFG && sync && grub-reboot $ID && sync && grub-editenv list" < "$F/after" || die "the entry was not installed (the copy from before: $KEEP/grub.cfg)"
B=$(fresh 'cat /proc/sys/kernel/random/boot_id')
say "== booting it once"
fresh 'systemctl reboot' 2> /dev/null
OK=1
wait_boot "$B" 300 || die "not back in 300 s: reboot the machine from the provider's panel (it boots the default entry), then put $KEEP/grub.cfg back"
B=$(fresh 'cat /proc/sys/kernel/random/boot_id')
fresh 'grep -o "ipv6.disable=1" /proc/cmdline && [ ! -e /proc/net/if_inet6 ] && echo "no IPv6"; systemctl is-active ssh.socket ssh.service; systemctl show -p Listen ssh.socket; ss -Hltn "sport = :22"; journalctl -b -u ssh.socket --no-pager | tail -n 5'
[ "$(fresh '[ ! -e /proc/net/if_inet6 ] && echo none')" = none ] || { OK=0; say "[FAILED] the kernel has IPv6"; }
say "== a try with the ssh check, confirmed from a new login"
fresh "$HG try --confirm 3m -- sh -c 'mkdir -p /etc/hostgraph-test && date > /etc/hostgraph-test/noipv6'" 2>&1 | tee "$F/try"
TX=$(sed -n 's/^hostgraph: session \([^ ]*\) .*/\1/p' "$F/try" | head -n 1)
[ -n "$TX" ] || TX=$(fresh "$HG list --json" | python3 -c 'import json,sys; print([t for t in json.load(sys.stdin) if t.get("kind") != "rollback"][0]["txid"])')
fresh "$HG confirm $TX" || { OK=0; say "[FAILED] confirm"; }
fresh "grep '\"type\":\"check\"' /var/lib/hostgraph/tx/$TX/try.jsonl; $HG rollback $TX; rmdir /etc/hostgraph-test 2> /dev/null; true"
fresh "! grep '\"name\":\"ssh\"' /var/lib/hostgraph/tx/$TX/try.jsonl | grep -q '\"ok\":false'" || { OK=0; say "[FAILED] the ssh check failed"; }
say "== the entry removed, back to the default boot"
fresh "cp -a $KEEP/grub.cfg $CFG.hgt && sync $CFG.hgt && mv $CFG.hgt $CFG && sync && cmp $CFG $KEEP/grub.cfg && grub-editenv list" || die "grub.cfg is not as before: $KEEP/grub.cfg is the copy"
fresh 'systemctl reboot' 2> /dev/null
wait_boot "$B" 300 || die "not back in 300 s: reboot the machine from the provider's panel"
fresh "grep -q ipv6.disable /proc/cmdline && exit 1; [ -e /proc/net/if_inet6 ] && cmp $CFG $KEEP/grub.cfg && rm -rf /var/tmp/hg-goal-noipv6 && echo 'IPv6 is back, grub.cfg as before'" || die "the default boot is not as before"
[ $OK = 1 ] || die "no-IPv6 boot"
say "no-IPv6 boot: OK"
