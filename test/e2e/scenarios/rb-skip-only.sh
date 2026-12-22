# --skip-conflicts when a file, a kernel parameter or a network object
# conflicts and what is left to do is of another kind: it runs (exit 4),
# it does not stop as if nothing could be done (exit 3). By the binary
# and rollback.sh. Each leg: what somebody changed since -> what goes back
#   fp  file -> parameter          pp  parameter -> another parameter
#   fn  file -> a link's MTU       nn  link -> another link
#   fu  file -> unit stopped       pu  parameter -> unit stopped
#   pf  parameter -> file          np  link -> parameter
#   zf, zp, zn  the only change of the session: nothing to do, exit 3, no
#       transaction left
# Then --force, with only the conflict left to do: it goes back, exit 0
# (a network object was once left as it was, "nothing to do", exit 0).
# Before all that the dry run: exit 3, and it counts what goes back (it once
# subtracted a network conflict it had not counted, and panicked).
source "$E2E/lib.sh"
setup rb-skip-only
command -v nsenter > /dev/null || skip "no nsenter"
[ -d /run/systemd/system ] || skip "PID 1 is not systemd"
K1=/proc/sys/vm/vfs_cache_pressure K2=/proc/sys/vm/dirty_expire_centisecs
O1=$(cat $K1) O2=$(cat $K2) U=hgt-rso.service
CLEANUP_HOOK='systemctl stop $U 2> /dev/null; rm -f /run/systemd/system/$U; systemctl daemon-reload; echo $O1 > $K1; echo $O2 > $K2'
netns_setup
printf '[Unit]\nDescription=Hostgraph e2e\n[Service]\nExecStart=/bin/sleep infinity\n' > /run/systemd/system/$U
systemctl daemon-reload
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
mtu() { nsrun ip -o link show dev $1 | sed 's/.* mtu \([0-9]*\) .*/\1/'; }
val() { case $1 in f) cat "$D/f" ;; p1) cat $K1 ;; p2) cat $K2 ;; n1) mtu hgso1 ;; n2) mtu hgso2 ;; u) systemctl is-active $U ;; esac; }
was() { case $1 in f) echo orig ;; p1) echo 100 ;; p2) echo 3000 ;; n*) echo 1500 ;; u) echo inactive ;; esac; }
ses() { case $1 in f) echo "echo new > $D/f" ;; p1) echo "echo 101 > $K1" ;; p2) echo "echo 3001 > $K2" ;; n1) echo "ip link set hgso1 mtu 1400" ;; n2) echo "ip link set hgso2 mtu 1401" ;; u) echo "systemctl start $U" ;; esac; }
edit() { case $1 in f) echo "admin's" > "$D/f" ;; p1) echo 103 > $K1 ;; n1) nsrun ip link set hgso1 mtu 1300 ;; esac; }
leg() { # NAME CHANGED-SINCE GOES-BACK
    local W=$1-$BY c=$2 g=$3 x rc cmd theirs n want
    D=$S/$W; mkdir -p "$D"; echo orig > "$D/f"; STATE=$S/state/$W; export STATE
    systemctl stop $U; echo 100 > $K1; echo 3000 > $K2
    for x in hgso1 hgso2; do nsrun ip link del $x 2> /dev/null || true; nsrun ip link add $x type dummy; done
    cmd=$(ses "$c"); [ -z "$g" ] || cmd="$cmd; $(ses "$g")"
    nshg -- sh -c "$cmd" > "$D/trace.out" 2>&1
    TX=$(hg_newtx); sleep 0.2
    edit "$c"; theirs=$(val "$c"); [ -z "$g" ] || n=$(val "$g")
    [ -z "$g" ] || [ "$n" != "$(was "$g")" ] || bad "$W: the session did not change $g"
    want=1; case $g in "" | u) want=0 ;; esac # a unit is listed, not counted
    for x in --dry-run "" --skip-conflicts --force; do
        rc=0
        if [ $BY = bin ]; then nsrb "$TX" $x > "$D/o" 2>&1 || rc=$?; else nsrun sh "$STATE/tx/$TX/rollback.sh" $x > "$D/o" 2>&1 || rc=$?; fi
        sed "s/^/$W $x: /" "$D/o"
        if [ "$x" = --force ]; then
            [ $rc = 0 ] || bad "$W $x: exit $rc, want 0"
            [ "$(val "$c")" = "$(was "$c")" ] || bad "$W $x: $c was not forced back: $(val "$c")"
            continue
        fi
        [ "$(val "$c")" = "$theirs" ] || bad "$W $x: somebody's $c was overwritten: $(val "$c")"
        [ "$x" != --dry-run ] || grep -q "^dry run: $want to do, 0 already done, 1 conflict" "$D/o" || bad "$W $x: not $want to do, 1 conflict"
        if [ "$x" != --skip-conflicts ] || [ -z "$g" ]; then
            [ $rc = 3 ] || bad "$W $x: exit $rc, want 3"
            [ -z "$g" ] || [ "$(val "$g")" = "$n" ] || bad "$W $x: $g was changed by a run that stopped"
            [ "$(ls "$STATE/tx" | wc -l)" = 1 ] || bad "$W $x: a transaction is left"
        else
            [ $rc = 4 ] || bad "$W $x: exit $rc, want 4"
            [ "$(val "$g")" = "$(was "$g")" ] || bad "$W $x: $g did not go back: $(val "$g")"
        fi
    done
}
for BY in bin sh; do
    leg fp f p1; leg pp p1 p2; leg fn f n1; leg nn n1 n2; leg fu f u; leg pu p1 u; leg pf p1 f; leg np n1 p1
    leg zf f ""; leg zp p1 ""; leg zn n1 ""
done
# --force with a conflict that cannot be forced (the renamed file is
# gone) and one of another kind that can: that one goes back, exit 4 (it
# once stopped, exit 3).
away() { # KIND
    local W=x$1-$BY c=$1 rc=0
    D=$S/$W; mkdir -p "$D"; echo orig > "$D/h"; echo x > "$D/f"; STATE=$S/state/$W; export STATE
    echo 100 > $K1; nsrun ip link set hgso1 mtu 1500
    nshg -- sh -c "mv $D/h $D/h2; $(ses $c)" > "$D/trace.out" 2>&1
    TX=$(hg_newtx); sleep 0.2; edit $c; mv "$D/h2" "$D/theirs"
    if [ $BY = bin ]; then nsrb "$TX" --force > "$D/o" 2>&1 || rc=$?; else nsrun sh "$STATE/tx/$TX/rollback.sh" --force > "$D/o" 2>&1 || rc=$?; fi
    sed "s/^/$W: /" "$D/o"
    [ $rc = 4 ] || bad "$W: exit $rc, want 4"
    [ "$(val $c)" = "$(was $c)" ] || bad "$W: $c was not forced back: $(val $c)"
    [ "$(cat "$D/theirs")" = orig ] && [ ! -e "$D/h" ] || bad "$W: the file moved away was touched"
}
for BY in bin sh; do away p1; away n1; done
# A rollback to 1 that left a conflict out, then somebody settles it: the
# rerun finds nothing to do and finishes the rollback, so the way further
# back is open (it was refused for ever: "finish it first").
W=chain; D=$S/$W; mkdir -p "$D"; STATE=$S/state/$W; export STATE
echo orig > "$D/f"; echo orig > "$D/g"
hg -- sh -c "echo one > $D/f; $HG_BIN checkpoint one; echo two > $D/f; echo two > $D/g" > "$D/trace.out" 2>&1
TX=$(hg_newtx); sleep 0.2; echo "admin's" > "$D/f"
step() { # WANT ARGS...
    local want=$1 rc=0; shift
    rb "$TX" "$@" > "$D/o" 2>&1 || rc=$?
    sed "s/^/$W $*: /" "$D/o"; [ $rc = "$want" ] || bad "$W $*: exit $rc, want $want"
}
step 4 --to 1 --skip-conflicts
step 2
echo one > "$D/f"; step 0 --to 1
n=$(ls "$STATE/tx" | wc -l); step 0 --to 1
[ "$(ls "$STATE/tx" | wc -l)" = "$n" ] || bad "$W: a finished rollback run again left a transaction"
step 3 # not refused: what somebody wrote to f is a conflict, as any
step 0 --force; [ "$(cat "$D/f" "$D/g" | tr '\n' ' ')" = "orig orig " ] || bad "$W: $(cat "$D/f" "$D/g")"
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "--skip-conflicts runs whatever does not conflict, of any kind"
