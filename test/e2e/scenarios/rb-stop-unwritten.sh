# A rollback stops what the session left running only once its log and its pending marker
# are written. The marker cannot be written: nothing is stopped or changed; by hand exit 2,
# unattended exit 5, tried again (a watcher ends on 2 and nobody would roll back). Once it
# can be written, the next unattended run does it all.
source "$E2E/lib.sh"
setup rb-stop-unwritten
P=/var/lib/hostgraph/pending
CLEANUP_HOOK='chattr -i $P 2> /dev/null; pkill -f "^sleep 734$"; sleep 0.3; for c in /sys/fs/cgroup/hostgraph/*; do rmdir $c 2> /dev/null; done'
mkdir -p $P; F=$S/f; echo orig > "$F"
hg -- sh -c "echo new > $F; sleep 734 & sleep 0.3; kill -9 \$PPID; sleep 0.3" > "$S/o" 2>&1 || true
sleep 0.5; TX=$(hg_newtx)
runs() { pgrep -f '^sleep 734$' > /dev/null; }
runs || die "nothing left running"
chattr +i $P
for how in "2" "5 --unattended expired" "5 --unattended expired"; do
    rc=0; rb "$TX" ${how#?} > "$S/out" 2>&1 || rc=$?
    [ $rc = ${how%% *} ] || { cat "$S/out"; chattr -i $P; die "rollback${how#?}: exit $rc, want ${how%% *}"; }
    runs && [ "$(cat "$F")" = new ] || die "rollback${how#?}: something was changed"
done
chattr -i $P
grep -q "cannot write the pending marker" "$STATE/tx/$TX/deferred" || die "the reason is not in $TX/deferred"
[ "$(ls "$STATE/tx" | wc -l)" -le 3 ] || { ls "$STATE/tx"; die "every try left a transaction"; }
rc=0; rb "$TX" --unattended expired > "$S/out" 2>&1 || rc=$?
[ $rc = 0 ] && ! runs && [ "$(cat "$F")" = orig ] || { cat "$S/out"; die "the next run: exit $rc, f is $(cat "$F")"; }
echo "the marker cannot be written: nothing changed, exit 2 by hand, 5 unattended; then rolled back"
