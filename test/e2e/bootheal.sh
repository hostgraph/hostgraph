#!/bin/sh
# The persistent part of a test's network safety net (lib.sh
# net_host_setup, test/goal/lockout.sh). Their timers (heal, then heal
# and reboot) are transient: a power cycle in the middle loses them, and
# the boot would load the test's ufw (ENABLED=yes in /etc/ufw/ufw.conf,
# no rule for SSH) and lock the machine out. This installs a oneshot unit
# that runs at the next boot, before any firewall loader, puts /etc/ufw
# back from the copy taken before the test and removes itself. File
# operations only: nothing at boot runs ufw, nft or systemctl. The
# firewall's kernel state does not survive a reboot, and nothing else
# loads it at boot on the test machines (docs/phases/phase-3.md ->
# Risky work).
#
#   sh bootheal.sh install NAME DIR   # DIR/etc-ufw: the copy of /etc/ufw
#   sh bootheal.sh remove NAME
#
# The unit lives in /usr/local/lib/systemd/system, outside the /etc the
# leak check hashes; it is linked into sysinit.target.wants there. No
# daemon-reload: only the next boot needs to see it.
set -eu
D=/usr/local/lib/systemd/system
U=hg-bootheal-$2.service
case $1 in
install)
    W=$3
    [ -d "$W/etc-ufw" ] || { echo "bootheal: no $W/etc-ufw" >&2; exit 1; }
    mkdir -p $D/sysinit.target.wants
    cat > "$W/boot-heal.sh" <<EOF
#!/bin/sh
# Safety net at boot ($2): /etc/ufw as before the test, then this unit goes.
rm -rf /etc/ufw.hg-heal && cp -a $W/etc-ufw /etc/ufw.hg-heal && rm -rf /etc/ufw && mv /etc/ufw.hg-heal /etc/ufw
date -u >> $W/healed-at-boot
rm -f $D/sysinit.target.wants/$U $D/$U
rmdir $D/sysinit.target.wants 2> /dev/null || true
sync
EOF
    # After hostgraph-recover.service: a rollback it resumes puts /etc/ufw
    # back first; this then writes the same copy again.
    cat > $D/$U.tmp <<EOF
[Unit]
Description=Hostgraph test safety net ($2): /etc/ufw as before the test
DefaultDependencies=no
After=local-fs.target hostgraph-recover.service
Before=ufw.service nftables.service netfilter-persistent.service network-pre.target sysinit.target
ConditionPathExists=$W/boot-heal.sh

[Service]
Type=oneshot
ExecStart=/bin/sh $W/boot-heal.sh
EOF
    mv $D/$U.tmp $D/$U
    ln -sfn ../$U $D/sysinit.target.wants/$U
    sync
    echo "safety net at boot: $U (/etc/ufw from $W/etc-ufw)"
    ;;
remove)
    rm -f $D/sysinit.target.wants/$U $D/$U
    rmdir $D/sysinit.target.wants 2> /dev/null || true
    sync
    ;;
*)
    echo "usage: bootheal.sh install NAME DIR | remove NAME" >&2
    exit 2
    ;;
esac
