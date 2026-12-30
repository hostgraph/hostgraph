# A process of the session in a cgroup it made beneath the session's (a container tool, a
# test runner) is a process of the session: listed, stopped by a rollback, seen at a
# checkpoint, and `hostgraph` run by it is inside the session. The cgroups go with it.
source "$E2E/lib.sh"
setup rb-cgroup-beneath
CG=/sys/fs/cgroup/hostgraph
CLEANUP_HOOK='pkill -f "^sleep 733$"; sleep 0.3; for c in $CG/*/x; do rmdir "$c" "${c%/x}" 2> /dev/null; done'
F=$S/f
# Run in the session: the calling shell moves itself into <the session's cgroup>/x.
cat > "$S/enter" <<'EOF'
c=/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup); mkdir "$c/x"; echo $$ > "$c/x/cgroup.procs"
EOF
runs() { pgrep -f '^sleep 733$' > /dev/null; }
gone() { [ ! -e "$CG/$TX" ] || die "$1: the cgroup is left"; }
back() { # LEG
    [ $rc = 0 ] || { cat "$S/out"; die "$1: exit $rc"; }
    ! runs || die "$1: the process still runs"
    [ "$(cat "$F")" = orig ] || die "$1: f is $(cat "$F")"
}

for how in binary script; do
    echo orig > "$F"
    hg -- sh -c "echo new > $F; . $S/enter; sleep 733 & sleep 0.3; kill -9 \$PPID; sleep 0.3" > "$S/o" 2>&1 || true
    TX=$(hg_newtx); sleep 0.5
    runs || die "$how: no process left to stop"
    rc=0
    if [ $how = binary ]; then rb "$TX" > "$S/out" 2>&1 || rc=$?
    else rb "$TX" --script > /dev/null; sh "$STATE/tx/$TX/rollback.sh" > "$S/out" 2>&1 || rc=$?; fi
    back "supervisor killed, $how"
    [ $how = script ] || gone "supervisor killed"
    echo "supervisor killed, $how: stopped, rolled back"
done

echo orig > "$F"
hg -- sh -c "echo new > $F; . $S/enter; sleep 733 &" > "$S/o" 2>&1 &
HP=$!
n=0; until grep -qs "still supervising" "$S/o"; do n=$((n + 1)); [ $n -lt 100 ] || { cat "$S/o"; die "no leftover reported"; }; sleep 0.1; done
TX=$(hg_newtx)
grep -q "still supervising 1 leftover process(es): $(pgrep -f '^sleep 733$')$" "$S/o" || { cat "$S/o"; die "the leftover is not named"; }
rc=0; rb "$TX" > "$S/out" 2>&1 || rc=$?
wait $HP || true
back "left running"; gone "left running"
echo "left running: named, stopped, rolled back"

echo one > "$S/held"
rc=0; hg -- sh -c ". $S/enter; exec 9>> $S/held; $HG_BIN rollback last --state-dir $STATE > $S/inside 2>&1; $HG_BIN checkpoint here && echo two >&9" > "$S/o" 2>&1 || rc=$?
TX=$(hg_newtx)
[ $rc = 0 ] || { cat "$S/o"; die "checkpoint from beneath: exit $rc"; }
grep -q "inside session ${TX: -6}" "$S/inside" || { cat "$S/inside"; die "a rollback from beneath is not refused as inside"; }
grep '"op":"held"' "$STATE/tx/$TX/events.jsonl" | grep -q "$S/held" || die "the open file is not saved at the checkpoint"
gone "ended by itself"
echo "from beneath: checkpoint works, rollback is refused, the open file is saved"
