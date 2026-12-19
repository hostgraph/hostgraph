#!/usr/bin/env bash
# test/e2e/bootheal.sh at a real boot (phase 3 step 5; the one approved
# exception to "the host's network is never the subject"). Manual, from
# the driver after `test/remote.sh ALIAS <any scenario>` copied test/:
#   ssh ALIAS bash /root/hostgraph/test/boot/bootheal.sh arm
#     copies /etc/ufw, arms the safety net, enables ufw with
#     `allow 22/tcp` (so SSH stays reachable even if the heal fails),
#     then reboots (an ordinary reboot: one-shot, the unit removes itself)
#   ssh ALIAS bash /root/hostgraph/test/boot/bootheal.sh check
#     the heal ran in this boot before ufw.service, /etc/ufw is as before
#     (diff -r), ufw is inactive, the unit is gone
#   ssh ALIAS bash /root/hostgraph/test/boot/bootheal.sh cleanup
set -u
E2E=/root/hostgraph/test/e2e
W=/var/tmp/hg-bootheal-test
NAME=boottest
U=hg-bootheal-$NAME.service
D=/usr/local/lib/systemd/system
die() { echo "FAIL: $*"; exit 1; }

case ${1:-} in
arm)
    command -v ufw > /dev/null || die "no ufw"
    [ -d /etc/ufw ] || die "no /etc/ufw"
    ufw status | grep -q '^Status: inactive' || die "ufw is already active: not the state this test starts from"
    ss -Hltn 'sport = :22' | grep -q . || die "sshd does not listen on 22: allow 22/tcp would not keep SSH"
    rm -rf "$W"
    mkdir -p "$W"
    cp -a /etc/ufw "$W/etc-ufw"
    sh "$E2E/bootheal.sh" install "$NAME" "$W" || die "bootheal install"
    ufw allow 22/tcp > "$W/ufw.out" 2>&1 || { cat "$W/ufw.out"; die "ufw allow 22/tcp"; }
    ufw --force enable >> "$W/ufw.out" 2>&1 || { cat "$W/ufw.out"; die "ufw enable"; }
    ufw status verbose > "$W/status-armed.txt"
    grep -q '^Status: active' "$W/status-armed.txt" || die "ufw not active"
    grep -q '^ENABLED=yes' /etc/ufw/ufw.conf || die "ufw.conf does not say ENABLED=yes"
    diff -r "$W/etc-ufw" /etc/ufw > "$W/diff-armed.txt" 2>&1 && die "/etc/ufw unchanged by the enable"
    cat "$W/status-armed.txt"
    echo "armed: ufw enabled (22/tcp allowed); rebooting"
    sync
    systemctl reboot
    ;;
check)
    timeout 300 systemctl is-system-running --wait > /dev/null 2>&1 || true
    bad=0
    [ -s "$W/healed-at-boot" ] || { echo "the heal did not run (no $W/healed-at-boot)"; bad=1; }
    journalctl -b -u $U -o short-monotonic --no-pager | sed 's/^/  /'
    hx=$(journalctl -b -u $U -o json --no-pager 2> /dev/null | python3 -c '
import json, sys
t = [int(json.loads(l)["__MONOTONIC_TIMESTAMP"]) for l in sys.stdin if json.loads(l).get("MESSAGE", "").startswith("Finished")]
print(t[0] if t else "")')
    us=$(systemctl show -p ExecMainStartTimestampMonotonic --value ufw.service)
    echo "heal finished at ${hx:-?}us, ufw.service started at ${us:-?}us (monotonic)"
    [ -n "$hx" ] && [ -n "$us" ] && [ "$us" -gt 0 ] && [ "$us" -ge "$hx" ] || { echo "ufw.service did not start after the heal"; bad=1; }
    if diff -r "$W/etc-ufw" /etc/ufw > "$W/diff-after.txt" 2>&1; then
        echo "/etc/ufw is as before"
    else
        echo "/etc/ufw differs from before:"; sed 's/^/  /' "$W/diff-after.txt"; bad=1
    fi
    ufw status | tee "$W/status-after.txt" | sed 's/^/  /'
    grep -q '^Status: inactive' "$W/status-after.txt" || { echo "ufw is not inactive"; bad=1; }
    [ ! -e $D/$U ] && [ ! -e $D/sysinit.target.wants/$U ] || { echo "the unit is still there"; bad=1; }
    [ $bad = 0 ] && echo "PASS bootheal" || echo "FAIL bootheal"
    exit $bad
    ;;
cleanup)
    if ufw status 2> /dev/null | grep -q '^Status: active'; then ufw --force disable > /dev/null; fi
    if [ -d "$W/etc-ufw" ] && ! diff -r -q "$W/etc-ufw" /etc/ufw > /dev/null 2>&1; then
        rm -rf /etc/ufw.hg-heal && cp -a "$W/etc-ufw" /etc/ufw.hg-heal && rm -rf /etc/ufw && mv /etc/ufw.hg-heal /etc/ufw
    fi
    sh "$E2E/bootheal.sh" remove "$NAME"
    rm -rf "$W"
    ;;
*)
    echo "usage: bootheal.sh arm | check | cleanup" >&2
    exit 2
    ;;
esac
