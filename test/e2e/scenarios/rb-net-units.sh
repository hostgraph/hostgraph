# rollback.sh of a session that changed a network object, and units,
# parameters and a directory with several files besides: everything after
# the network goes back too. A network object's label once overwrote the
# script's newline variable: what the session had enabled stayed enabled,
# files with several xattrs were skipped as changed since, and the
# script then looped for ever (v0.1.0-alpha.1).
source "$E2E/lib.sh"
setup rb-net-units
command -v nsenter > /dev/null || skip "no nsenter"
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
K1=/proc/sys/vm/vfs_cache_pressure O1=$(cat $K1) U=hgt-rnu
CLEANUP_HOOK='for x in a b; do systemctl disable --runtime $U-$x.service; systemctl stop $U-$x.service; rm -f /run/systemd/system/$U-$x.service; done > /dev/null 2>&1; systemctl daemon-reload; echo $O1 > $K1'
netns_setup
for x in a b; do printf '[Unit]\nDescription=Hostgraph e2e\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target graphical.target\n' > /run/systemd/system/$U-$x.service; done
systemctl daemon-reload
systemctl enable --runtime $U-b.service 2> /dev/null
nsrun ip link add hgnu0 type dummy
D=$S/t; mkdir "$D"
for f in a b "c d"; do echo orig > "$D/$f"; setfattr -n user.one -v 1 "$D/$f"; setfattr -n user.two -v 2 "$D/$f"; done
units() { for x in a b; do echo "$x $(systemctl is-enabled $U-$x.service) $(systemctl is-active $U-$x.service)"; done; }
fp() { treefp "$D"; getfattr -d -m user "$D"/* 2> /dev/null; units; cat $K1; nsrun ip -o link show dev hgnu0 | sed 's/.* mtu \([0-9]*\) .*/\1/'; }
command -v getfattr > /dev/null || echo "xattrs: not compared, no getfattr"
fp > "$S/before"
nshg -- sh -c "ip link set hgnu0 mtu 1400; systemctl enable --runtime $U-a.service; systemctl disable --runtime $U-b.service; systemctl start $U-a.service
    for f in a b 'c d'; do echo new > \"$D/\$f\"; setfattr -x user.one \"$D/\$f\"; done; echo 101 > $K1; mkdir $D/new; echo x > $D/new/x" > "$S/trace.out" 2>&1
TX=$(hg_newtx)
fp | diff "$S/before" - > /dev/null && die "the session changed nothing"
for m in --dry-run ""; do
    rc=0; nsrun timeout 40 sh "$STATE/tx/$TX/rollback.sh" $m > "$S/o" 2>&1 || rc=$?
    cat "$S/o"
    [ $rc = 0 ] || die "rollback.sh $m: exit $rc"
done
fp | diff "$S/before" - || die "not as before the session"
echo "after a network change everything else goes back too"
