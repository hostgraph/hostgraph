# An interrupted rollback resumes (invariant 5, phase 2 step 4). For every
# plan step and every failpoint (after the WAL event, after a temp file was
# written, after the rename into place, before rb_done) the rollback is
# killed there, then `hostgraph recover` finishes it. Each time the result
# equals an uninterrupted rollback (the tree as before the session), the
# same rollback transaction was continued (one, resumes=1), every step that
# acted has exactly one rb_done, no .hostgraph-rb-* temp is left and the
# pending marker is gone; h1 and h2, one inode broken by `sed -i` on h1,
# are one inode again (the original opened by its handle, its name linked back).
# Also: `hostgraph rollback TX` resumes too, and a
# crash before the marker's removal leaves recover only the marker to remove.
source "$E2E/lib.sh"
setup rb-resume
PENDING=/var/lib/hostgraph/pending
UNIT=/etc/systemd/system/hostgraph-recover.service
WANTS=/etc/systemd/system/sysinit.target.wants/hostgraph-recover.service
# A failed case may leave its marker (it names this scenario's state dirs),
# or the boot unit moved aside.
CLEANUP_HOOK='grep -l "^state_dir=$S/" $PENDING/* 2>/dev/null | xargs -r rm -f
if [ -f "$S/unit.bak" ] && [ ! -f "$UNIT" ]; then cp "$S/unit.bak" "$UNIT"; ln -sf "$UNIT" "$WANTS"; systemctl daemon-reload; fi'
D=$E/demo
mkdir -p "$D/conf.d"
printf 'listen 80\n' > "$D/site.conf"
printf 'app\n' > "$D/app.conf"
printf 'a\n' > "$D/conf.d/a.conf"
printf 'legacy\n' > "$D/legacy.conf"
printf 'shared\n' > "$D/h1"
ln "$D/h1" "$D/h2"
touch -h -d '2021-03-04 05:06:07.123456789' "$D"/* "$D"/conf.d/*
treefp "$D" > "$S/before.fp"
mkdir -p "$S/runs"

WORK="cd $D
sed -i s/80/8080/ site.conf
echo more >> app.conf
chmod 600 app.conf
mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
chattr +i site.conf
rm legacy.conf
ln -s app.conf link
sed -i s/shared/x/ h1"

# A fresh state dir per case: session, then (STATE, TX) for the rollback.
session() {
    STATE=$S/runs/$1
    export STATE
    hg -- bash -c "$WORK" > /dev/null || die "session failed"
    TX=$(basename "$(txdir)")
    export TX
}

# After the rollback was finished (by recover or a rerun): the tree, the
# transaction, the marker.
check() {
    treefp "$D" | diff "$S/before.fp" - >&2 || die "$1: tree differs from an uninterrupted rollback"
    if find "$E" -name '.hostgraph-rb-*' | grep -q .; then find "$E" -name '.hostgraph-rb-*' >&2; die "$1: temp files left"; fi
    linked "$D" h1 h2 || die "$1: h1 and h2 are not one inode"
    CASE=$1 RESUMES=$2 python3 - <<'PY'
import json, os
case = os.environ["CASE"]
d = os.path.join(os.environ["STATE"], "tx")
txdirs = lambda: sorted(os.path.join(d, x) for x in os.listdir(d))
meta = lambda t: json.load(open(os.path.join(t, "meta.json")))
events = lambda t: [json.loads(l) for l in open(os.path.join(t, "events.jsonl"))]
rb = [t for t in txdirs() if not t.endswith(os.environ["TX"])]
assert len(rb) == 1, (case, "rollback transactions", rb)
m = meta(rb[0])
assert m["status"] == "finished" and m["exit_code"] == 0, (case, m)
assert m.get("resumes", 0) == int(os.environ["RESUMES"]), (case, m.get("resumes"))
s = m["summary"]
assert s["skipped"] == 0 and s["failed"] == 0 and s["mismatches"] == 0, (case, s)
evs = events(rb[0])
assert [e["seq"] for e in evs] == list(range(len(evs))), (case, "seq not contiguous")
acted, done = set(), {}
for e in evs:
    if "rb_step" not in e or e.get("rb_step") is None:
        continue
    if e["op"] == "rb_done":
        done[e["rb_step"]] = done.get(e["rb_step"], 0) + 1
    elif e["op"] == "rb_skipped":
        raise AssertionError((case, "skipped", e))
    else:
        acted.add(e["rb_step"])
assert all(n == 1 for n in done.values()), (case, "rb_done twice", done)
assert acted <= set(done), (case, "acted without rb_done", sorted(acted - set(done)))
assert len(done) == s["ran"], (case, "ran", s["ran"], "rb_done", len(done))
rid = os.path.basename(rb[0])
assert not os.path.exists(os.path.join("/var/lib/hostgraph/pending", rid)), (case, "marker left")
PY
}

# The marker of the newest rollback in $STATE.
marker() {
    local rid
    rid=$(ls "$STATE/tx" | LC_ALL=C sort | grep -v "^$TX\$" | tail -n 1)
    echo "$PENDING/$rid"
}

session plan
rb "$TX" --dry-run --json > "$S/plan.json" || die "dry run failed"
N=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["steps"]))' "$S/plan.json")
[ "$N" -ge 8 ] || die "plan has only $N steps"
if [ -f "$UNIT" ]; then
    # The first rollback installs the boot unit and says so (D7).
    cp "$UNIT" "$S/unit.bak"
    rm -f "$UNIT" "$WANTS"
    systemctl daemon-reload
    rb "$TX" > "$S/plain.out" || { cat "$S/plain.out"; die "plain rollback failed"; }
    grep -q "^hostgraph: installed hostgraph-recover.service" "$S/plain.out" || { cat "$S/plain.out"; die "unit installation not reported"; }
    cmp -s "$UNIT" "$S/unit.bak" || die "the reinstalled unit differs"
    [ "$(readlink "$WANTS")" = "$UNIT" ] || die "the unit is not enabled"
    rm "$S/unit.bak"
else
    rb "$TX" > "$S/plain.out" || { cat "$S/plain.out"; die "plain rollback failed"; }
fi
check plain 0
# h1 came back as a link of the original, not as a copy: by its handle, so without a
# `target` (the log never mentions h2).
RID=$(ls "$STATE/tx" | LC_ALL=C sort | grep -v "^$TX\$" | tail -n 1)
grep "\"op\":\"link\",\"path\":\"$D/.hostgraph-rb-" "$STATE/tx/$RID/events.jsonl" | grep -qv '"target"' || die "no link by handle in the rollback log"
echo "plan: $N steps, uninterrupted rollback ok"

crashed=0
for point in after-wal after-temp-write after-rename before-rb-done; do
    hit=0
    for n in $(seq 0 $((N - 1))); do
        c=$point:$n
        session "$point-$n"
        rc=0; rb "$TX" --test-crash-at "$c" > "$S/runs/$c.out" 2>&1 || rc=$?
        if [ $rc = 0 ]; then
            # This step never reaches that point (e.g. no temp file).
            check "$c (not hit)" 0
            continue
        fi
        [ $rc = 137 ] || { cat "$S/runs/$c.out"; die "$c: rollback exit $rc, expected the kill (137)"; }
        [ -f "$(marker)" ] || die "$c: no pending marker after the crash"
        hit=$((hit + 1))
        if [ "$point" = before-rb-done ] && [ $hit = 1 ] && [ -f /etc/systemd/system/hostgraph-recover.service ]; then
            # Through the boot unit itself (run.sh installs it).
            # The boot split: the early unit, then the late one (two resumes).
            for u in hostgraph-recover.service hostgraph-recover-late.service; do
                systemctl start $u || die "$c: $u failed: $(systemctl status $u --no-pager 2>&1 | tail -n 5)"
                [ "$(systemctl show -p Result --value $u)" = success ] || die "$c: $u result"
            done
            echo "$c: resumed by hostgraph-recover.service and hostgraph-recover-late.service"
            check "$c" 2
            continue
        elif [ "$point" = after-rename ] && [ $hit = 1 ]; then
            # A rerun of the same command resumes as well.
            rc=0; rb "$TX" > "$S/runs/$c.resume" 2>&1 || rc=$?
            [ $rc = 0 ] || { cat "$S/runs/$c.resume"; die "$c: rerun exit $rc"; }
            grep -q "resum" "$S/runs/$c.resume" || { cat "$S/runs/$c.resume"; die "$c: rerun does not say it resumes"; }
        else
            rc=0; "$HG_BIN" recover > "$S/runs/$c.recover" 2>&1 || rc=$?
            [ $rc = 0 ] || { cat "$S/runs/$c.recover"; die "$c: recover exit $rc"; }
            grep -q "resuming rollback" "$S/runs/$c.recover" || { cat "$S/runs/$c.recover"; die "$c: recover did not resume"; }
        fi
        check "$c" 1
    done
    echo "$point: crashed at $hit of $N steps, all resumed"
    [ $hit -gt 0 ] || die "$point: never hit"
    crashed=$((crashed + hit))
done

# Crash after everything was done and verified, before the marker went.
session before-pending-removal
rc=0; rb "$TX" --test-crash-at before-pending-removal > "$S/runs/bpr.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/runs/bpr.out"; die "before-pending-removal: exit $rc"; }
M=$(marker)
[ -f "$M" ] || die "before-pending-removal: no marker"
grep -q '^v=1$' "$M" && grep -q "^rolls_back=$TX\$" "$M" && grep -q "^state_dir=$STATE\$" "$M" \
    && grep -q '^conflicts=stop$' "$M" || { cat "$M"; die "marker content"; }
"$HG_BIN" recover > "$S/runs/bpr.recover" 2>&1 || { cat "$S/runs/bpr.recover"; die "recover failed"; }
grep -q "had finished (finished); marker removed" "$S/runs/bpr.recover" || { cat "$S/runs/bpr.recover"; die "recover output"; }
check before-pending-removal 0

out=$("$HG_BIN" recover)
[ "$out" = "hostgraph: recover: no interrupted rollback" ] || die "recover with nothing pending: $out"

# A resumed rollback keeps the conflict choice it started with: a plain
# rerun after a crashed --skip-conflicts run skips the conflict (exit 4)
# instead of stopping (exit 3).
session keep-mode
printf 'local\n' >> "$D/app.conf"   # outside change: a conflict
rc=0; rb "$TX" --skip-conflicts --test-crash-at after-wal:0 > "$S/runs/km.out" 2>&1 || rc=$?
[ $rc = 137 ] || { cat "$S/runs/km.out"; die "keep-mode: exit $rc"; }
rc=0; rb "$TX" > "$S/runs/km.resume" 2>&1 || rc=$?
cat "$S/runs/km.resume"
[ $rc = 4 ] || die "keep-mode: rerun exit $rc, expected 4 (skipped conflict)"
grep -q "(as it started: --skip-conflicts)" "$S/runs/km.resume" || die "keep-mode: not said"
grep -q '^local$' "$D/app.conf" || die "keep-mode: the conflicting file was overwritten"
rb "$TX" --force > /dev/null || die "keep-mode: --force failed"
treefp "$D" | diff "$S/before.fp" - >&2 || die "keep-mode: tree differs after --force"

# The interrupted rollback's transaction was deleted: nothing to resume,
# recover drops the marker (last: the tree stays half rolled back).
session vanished
rc=0; rb "$TX" --test-crash-at after-wal:0 > /dev/null 2>&1 || rc=$?
[ $rc = 137 ] || die "vanished: exit $rc"
M=$(marker)
rm -rf "$STATE/tx/$(basename "$M")"
out=$("$HG_BIN" recover) || die "vanished: recover failed: $out"
echo "$out" | grep -q "no longer exists in $STATE; marker removed" || die "vanished: $out"
[ ! -e "$M" ] || die "vanished: marker kept"
echo "crashed and resumed $crashed times"
