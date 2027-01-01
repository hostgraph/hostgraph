# A unit link that the log saw made (the package's postinst, deb-systemd-helper) and that
# PID 1 then took away, or made again, unseen (`systemctl disable`, `enable`): the file at
# that name is not the one of the log. The unit part judges it by the snapshots
# (docs/rollback.md -> Units). An @ is a checkpoint: `--to 1`, then the whole rollback.
# Exit 0, and no link, no package and no running service is left. By hand, unattended and
# by rollback.sh (after `--to 1`: killed at its first step, finished by `--pending`).
# timeout: 600
source "$E2E/lib.sh"
setup rb-units-relink
pkg_setup
U=hostgraph-testpkg.service PENDING=/var/lib/hostgraph/pending
WANTS=/etc/systemd/system/multi-user.target.wants
state() { pkgstate; echo "$U: $(systemctl is-active $U) $(readlink $WANTS/$U || echo "no link")"; }
state > "$S/before"
while IFS= read -r c; do
    for how in hand unattended sh; do
        a=${c%%" @ "*} b=; TO=
        [ "$a" = "$c" ] || { TO=1; b="$HG_BIN checkpoint one; ${c#*" @ "}"; }
        T0=$(stat -c %y $WANTS)
        hg -- bash -c "set -e; dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb; $a; $b" > "$S/session" 2>&1 || { cat "$S/session"; die "$c: the session failed"; }
        TX=$(hg_newtx)
        if [ -n "$TO" ]; then
            rc=0; rb "$TX" --to 1 > "$S/out" 2>&1 || rc=$?
            [ $rc = 0 ] && systemctl is-enabled --quiet $U || { bad "$how, $c: --to 1: exit $rc, $U: $(systemctl is-enabled $U)"; tail -n 5 "$S/out" | cut -c1-200; }
        fi
        rc=0
        case $how$TO in
        hand*) rb "$TX" ;;
        unattended*) rb "$TX" --unattended expired ;;
        sh) sh "$STATE/tx/$TX/rollback.sh" ;;
        sh1)
            rb "$TX" --test-crash-at after-wal:1 || rc=$?
            m=$(grep -lx "rolls_back=$TX" "$PENDING"/* 2> /dev/null) || m=
            [ $rc = 137 ] && [ -n "$m" ] || bad "$how, $c: not killed: exit $rc"
            rc=0; sh "$STATE/tx/${m##*/}/rollback.sh" --pending "$m"
            ;;
        esac > "$S/out" 2>&1 || rc=$?
        [ $rc = 0 ] || { bad "$how, $c: exit $rc"; grep -v '\[done\]' "$S/out" | tail -n 6 | cut -c1-200; }
        state | diff "$S/before" - > "$S/d" || { bad "$how, $c: not as before (exit $rc)"; head -n 6 "$S/d" | cut -c1-160; }
        # (After --to 1, PID 1 changed the directory for the rollback: docs/notes.md -> Known gaps.)
        [ -n "$TO" ] || [ "$(stat -c %y $WANTS)" = "$T0" ] || bad "$how, $c: the time of $WANTS: $(stat -c %y $WANTS), want $T0"
        [ ! -L $WANTS/$U ] || rm -f $WANTS/$U # (the next one starts clean)
        rm -f /var/mail/hostgraph-testpkg
    done
done << EOC
:
systemctl disable $U
systemctl disable $U; systemctl enable $U
: @ systemctl disable $U
: @ systemctl disable $U; systemctl enable $U
systemctl disable $U; systemctl enable $U @ systemctl stop $U
EOC
no_bad
echo "rb-units-relink ok"
