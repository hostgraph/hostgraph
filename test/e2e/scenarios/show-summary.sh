# The summary counts what it does not list, each with the option that lists
# it: changes outside the session, originals that were not saved, what a
# rollback does not cover, application data, a session that crashed or still
# runs. One count of originals (files and kernel parameters) in the end
# line, `show` and --json. And `last`: the newest session, never a rollback,
# also when it runs, crashed or is rolled back; none there: an error with the
# exit code of an unknown id; one that cannot be read: no older one instead.
source "$E2E/lib.sh"
setup show-summary
EXPECT_EXTERNAL=1   # an outside change on purpose (cleanup: stray-externals)
shell_home
A=/var/mail/hgt-summary
M=$S/mnt
K=/proc/sys/vm/swappiness
O=$(cat $K)
CLEANUP_HOOK='kill ${RUNPID:-} 2>/dev/null; umount "$M" 2>/dev/null; rm -f "$A"; echo "$O" > $K'
mkdir -p "$M"
view() { LANG=C.UTF-8 LC_ALL= "$HG_BIN" show --state-dir "$STATE" "$@"; }
want() { grep -qE -- "$1" "$S/out" || { cat "$S/out"; die "$2: no line with: $1"; }; }
# as_id WHAT CMD...: with `last` CMD says and returns what it does with the id $TX.
as_id() {
    local what=$1 a=0 b=0; shift
    "$@" "$TX" --state-dir "$STATE" > "$S/a" 2>&1 || a=$?
    "$@" last --state-dir "$STATE" > "$S/b" 2>&1 || b=$?
    [ $a = $b ] && cmp -s "$S/a" "$S/b" || { cat "$S/a" "$S/b"; die "$what: $* last is not as with the id (exit $b, $a)"; }
}

# 1. No session at all: as an unknown id, with a clear word.
for c in show rollback confirm; do
    a=0 b=0
    "$HG_BIN" $c zzzzzz --state-dir "$STATE" > "$S/a" 2>&1 || a=$?
    "$HG_BIN" $c last --state-dir "$STATE" > "$S/out" 2>&1 || b=$?
    [ $b != 0 ] && [ $a = $b ] || die "1: $c last: exit $b, with an unknown id $a"
    want "no session in $STATE/tx" "1: $c"
done

# 2. The counts, and the one count of originals.
printf 'one\n' > "$E/one"; printf 'two\n' > "$E/two"; head -c 5000 /dev/zero > "$E/big"; printf 'm\n' > "$A"
export A M K V=$((O == 17 ? 18 : 17))
ptyrun <<'PY' > "$S/pty.out" 2>&1 || { tail -40 "$S/pty.out"; die "2: the session"; }
A, M, K, V = (os.environ[k] for k in ("A", "M", "K", "V"))
p = begin(args=["--max-copy-size", "1000"])
p.expect(PROMPT)
run(p, f"echo x >> {E}/one; echo x >> {E}/two; echo x >> {E}/big; echo x > {E}/new; echo x >> {A}")
run(p, f"echo {V} > {K}; echo $(cat /proc/sys/vm/dirty_ratio) > /proc/sys/vm/dirty_ratio")
run(p, f"mount -t tmpfs none {M}; umount {M}")
open(f"{E}/outside", "w").write("o\n")   # this process is not in the session
p.line("exit 0")
assert p.wait() == 0
open(S + "/end.txt", "w").write(p.transcript())
PY
TX=$(basename "$(txdir)")
view "$TX" > "$S/out"; cat "$S/out"
want '^changes .*, 4 originals saved, 1 not saved \(--files\)' 2
want "^  !  $E/big " 2
want "^sysctl   vm.swappiness $O → $V\$" 2
want '^         1 key written with its current value \(--all\)' 2
want '^not covered by a rollback: step [0-9]+ ran mount, step [0-9]+ ran umount$' 2
want '^outside  1 path changed outside the session, a rollback leaves it \(--files\)' 2
want '^app data 1 in /var/mail, never restored' 2
want '^files    [0-9]+ new, 3 changed: 4 in /etc' 2
grep -q "ended: .*, 4 originals saved\." "$S/end.txt" || { cat "$S/end.txt"; die "2: the end line's count"; }
view "$TX" --json | python3 -c 'import json, sys; j = json.load(sys.stdin); assert j["originals_saved"] == 4 == sum(p["original_saved"] for p in j["paths"]), j' || die "2: --json"
view "$TX" --files > "$S/out"
want "$E/outside" "2 --files"
want "$E/big" "2 --files"
want '1 key written with its current value' "2 --files"
! grep -q "vm.dirty_ratio" "$S/out" || { cat "$S/out"; die "2: --files lists a key written with its value"; }
view "$TX" --tree > "$S/out"
want "vm.dirty_ratio" "2 --tree"
view "$TX" --all > "$S/out"
want "vm.dirty_ratio" "2 --all"
want "$E/outside" "2 --all"
want "ran mount" "2 --all"

# 2b. Containers: dockerd (or podman's monitor) runs them, a rollback does not
#     take them away. Said by `show` and by the rollback. Stand-ins for the tools.
(
STATE=$S/state-2b
mkdir -p "$S/bin"
for c in docker podman; do printf '#!/bin/sh\nexit 0\n' > "$S/bin/$c"; chmod +x "$S/bin/$c"; done
PATH=$S/bin:$PATH hg -- bash -c "docker run -d --name web nginx; docker compose -f $S/c.yml -p x up -d; docker create nginx
    podman run nginx; podman compose up; podman container create nginx
    docker ps; docker exec web run; docker compose down; podman rm create; echo x > $E/new2" > "$S/run.out" 2>&1 || { cat "$S/run.out"; die "2b: the session"; }
CT=$(basename "$(txdir)")
view "$CT" --all > "$S/out"
names=$(grep -oE 'step [0-9]+ ran [a-z]+ (compose )?[a-z]+' "$S/out" | sed 's/.*ran //' | paste -sd, || true)
[ "$names" = "docker run,docker compose up,docker create,podman run,podman compose up,podman create" ] || { cat "$S/out"; die "2b: show names '$names'"; }
rb "$CT" > "$S/out" 2>&1 || { cat "$S/out"; die "2b: rollback"; }
for c in "docker run" "docker compose up" "docker create" "podman run" "podman compose up" "podman create"; do
    want "^  step [0-9]+  ran $c: containers are not rolled back" "2b rollback"
done
[ "$(grep -c "containers are not rolled back" "$S/out")" = 6 ] || { cat "$S/out"; die "2b: a command that makes no container is named"; }
)

# 3. `last` is this session; rolled back it still is, and says so.
as_id "3 finished" "$HG_BIN" show
#    Exit 4: `big` stays changed, its original was not saved.
rc=0; rb last > "$S/rb.out" 2>&1 || rc=$?
cat "$S/rb.out"; [ $rc = 4 ] || die "3: rollback last: exit $rc, not 4"
grep -q "^  $E/big  (original not saved" "$S/rb.out" || die "3: the rollback does not name big"
[ "$(cat "$E/one")" = one ] || die "3: not rolled back"
[ "$(ls "$STATE/tx" | wc -l)" = 2 ] || die "3: no rollback transaction"
as_id "3 rolled back" "$HG_BIN" show
view last > "$S/out"
want "^session  $TX " 3
want '^rolled back, with exceptions by ' 3
as_id "3 again" "$HG_BIN" confirm

# 4. A newer one that still runs.
hg -- bash -c "echo r > $E/run; exec sleep 300" > "$S/run.out" 2>&1 & RUNPID=$!
for i in $(seq 100); do [ -e "$E/run" ] && break; sleep 0.1; done
[ "$(basename "$(txdir)")" != "$TX" ] || die "4: no session"
TX=$(basename "$(txdir)")
view last > "$S/out"
want "^session  $TX  trace, running" 4
as_id "4 running" "$HG_BIN" rollback
grep -q "is still running" "$S/b" || { cat "$S/b"; die "4: rollback last of a running session"; }

# 5. It crashed.
kill -9 "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["supervisor"]["pid"])' "$STATE/tx/$TX/meta.json")"
wait $RUNPID 2> /dev/null || true
view last > "$S/out"
want "^session  $TX  trace, crashed" 5
want '^units    not known: no snapshot' 5
as_id "5 crashed" "$HG_BIN" show
as_id "5 crashed" "$HG_BIN" rollback --dry-run

# 6. Its meta.json cannot be read: it may be the last session.
mv "$STATE/tx/$TX/meta.json" "$S/meta"; echo '{' > "$STATE/tx/$TX/meta.json"
for c in show rollback confirm; do
    rc=0; "$HG_BIN" $c last --state-dir "$STATE" > "$S/out" 2>&1 || rc=$?
    [ $rc != 0 ] || die "6: $c last took an older session"
    want "which session is the last one is not known" "6: $c"
done
mv "$S/meta" "$STATE/tx/$TX/meta.json"
for c in /sys/fs/cgroup/hostgraph/*"${TX##*-}"*/; do [ -d "$c" ] && echo 1 > "$c/cgroup.kill"; done
