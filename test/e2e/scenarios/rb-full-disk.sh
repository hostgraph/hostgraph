# A full disk under the state directory (docs/rollback.md -> The reserve):
# Hostgraph's own records take their room from STATE_DIR/reserve, 64 MiB made
# when a session starts. Loop filesystems of the scenario's own.
#   after    0 bytes free after the session: by hand, unattended, rollback.sh:
#            exit 0, all as before, also a file on the full disk itself
#   session  the session fills the disk, then makes 1500 files: all in the log,
#            exit 0, nothing left; the file that filled it, not copied, is named
#   small    the session fills the disk, then overwrites one small file, removes
#            another and changes an access file (all but that one on the full
#            disk): the originals of small files have the reserve too, all back
#   rm       the session fills the disk and frees it again with rm: a file
#            changed while it was full and one changed after are both back
#   names    a boot part removes a file over the size limit: it is named there
#   start    no room for the reserve: `try` refuses and runs nothing, trace
#            says it and goes on
#   size     a file over the size limit is removed, and named
#   boot     an armed `try` of an earlier boot, the disk full: `recover` takes its
#            decision and rolls it back
#   lock     rollback.sh while another rollback runs: refused, and that one's
#            reserve is left to it
#   force    --force over somebody else's change without room for its copy:
#            the step fails, their file stays; with room it goes
# A program that keeps filling the disk, and a quota: rb-full-disk-writer.
# rollback.sh keeps no copies and has no name to say (docs/rollback.md).
source "$E2E/lib.sh"
setup rb-full-disk
command -v mkfs.ext4 > /dev/null || skip "no mkfs.ext4"
source "$E2E/fulldisk.sh"
for how in hand unattended sh; do
    up ext4 160
    session "after, $how" "$CH; echo changed > $M/x"
    [ "$(stat -c '%a %s' "$STATE/reserve" 2> /dev/null)" = "600 67108864" ] || bad "after, $how: no reserve of 64 MiB, mode 600"
    fill
    roll $how; back "after, $how"
    echo "after, $how: exit $rc"

    up ext4 160
    session "session, $how" "$CH; cat /dev/zero > $M/fill1; $(many 1500)"
    [ $rc = 0 ] || bad "session, $how: a change was refused on the full disk (exit $rc)"
    in_log "session, $how" 1500
    roll $how; back "session, $how"
    [ ! -e "$M/fill1" ] || bad "session, $how: the file that filled the disk is left"
    [ $how = sh ] || grep -qF "no copy of $M/fill1 was made (" "$S/out" || bad "session, $how: a file removed without a copy is not named"
    echo "session, $how: exit $rc"
done

A=/home/hgt-fulldisk/.ssh/authorized_keys
CLEANUP_HOOK='down; rm -rf /home/hgt-fulldisk'
for how in hand unattended sh; do
    up ext4 160
    mkdir -p "$M/etc" /home/hgt-fulldisk/.ssh
    echo "Port 22" > "$M/etc/app.conf"; echo "orig gone" > "$M/etc/gone.conf"; echo "orig key" > $A
    session "small, $how" "cat /dev/zero > $M/fill1; echo 'Port 2222' > $M/etc/app.conf; rm $M/etc/gone.conf; echo 'new key' > $A"
    [ $rc = 0 ] && [ "$(cat $A)" = "new key" ] && [ ! -e "$M/etc/gone.conf" ] || bad "small, $how: a change was refused (exit $rc)"
    [ "$(stat -c %s "$STATE/reserve")" -ge 33554432 ] || bad "small, $how: more than half of the reserve is gone"
    roll $how; back "small, $how"
    [ "$(cat "$M/etc/app.conf")" = "Port 22" ] && [ "$(cat $A)" = "orig key" ] || bad "small, $how: not back"
    echo "small, $how: exit $rc"
done

up ext4 160
session rm "echo changed > $E/f1; cat /dev/zero > $M/fill1; echo changed > $E/f2; rm $M/fill1; echo changed > $E/f3"
[ $rc = 0 ] && [ ! -e "$M/fill1" ] || bad "rm: the session could not free the disk (exit $rc)"
roll hand; back rm
echo "rm: exit $rc"

up ext4 40
rc=0; "$HG_BIN" try --confirm 1m --checks none --state-dir "$STATE" -- sh -c "echo ran > $E/f1" > "$S/out" 2>&1 || rc=$?
sed 's/^/start: /' "$S/out"
[ $rc = 2 ] && [ "$(cat "$E/f1")" = "orig 1" ] || bad "start: try without room: exit $rc, want 2 and nothing run"
grep -q "no room for $STATE/reserve, 64 MiB" "$S/out" || bad "start: try does not name what it needs"
session start "echo changed > $E/f1"
[ $rc = 0 ] && grep -q "no room for $STATE/reserve, 64 MiB" "$S/session.out" || bad "start: trace without room: exit $rc, or not said"
[ "$(stat -c %s "$STATE/reserve" 2> /dev/null)" = 0 ] || bad "start: a part of the reserve is left on a disk without room"
roll hand; back start

up ext4 160
session size "truncate -s 300M $M/fill1"
roll hand; back size
grep -F "no copy of $M/fill1 was made (" "$S/out" || bad "size: a file over the limit is not named"

up ext4 160
session names "echo changed > $E/f1; truncate -s 300M $M/fill1"
sed -i 's/"boot_id":"[^"]*"/"boot_id":"00000000-0000-0000-0000-0000000000aa"/' "$STATE/tx/$TX/meta.json"
rc=0; rb "$TX" --unattended expired --test-crash-at before-units > "$S/out" 2>&1 || rc=$?
[ $rc = 137 ] || bad "names: not killed (exit $rc)"
for part in "--boot" "--late"; do
    "$HG_BIN" recover $part --test-crash-at no-reboot > "$S/out" 2>&1 || true
    sed "s/^/names, $part: /" "$S/out"
    [ "$(grep -cF "no copy of $M/fill1 was made (" "$S/out")" = 1 ] || bad "names, $part: a file removed without a copy is not named (once)"
done
rc=0; back names

up ext4 160
head -c 9000000 /dev/urandom > "$E/f1"
session force "echo changed > $E/f1"
head -c 9000000 /dev/urandom > "$E/f1"; THEIRS=$(sha "$E/f1")
fill
roll hand --force
grep -F "$E/f1" "$S/out" || true
[ $rc = 1 ] && [ "$(sha "$E/f1")" = "$THEIRS" ] || bad "force: exit $rc, want 1 and their file kept"
rm "$M/fill1" "$M/fill2"
roll hand --force; back "force, with room"

up ext4 160
session lock "echo changed > $E/f1"
(flock 9; exec sleep 2) 9>> "$STATE/rollback.lock" & P=$!
sleep 0.5; roll sh
[ $rc = 2 ] && [ "$(stat -c %s "$STATE/reserve")" = 67108864 ] || bad "lock: exit $rc, reserve $(stat -c %s "$STATE/reserve"): want 2 and all of it"
wait $P

if [ "$(cat /proc/1/comm)" = systemd ]; then
    up ext4 160
    state > "$S/before"
    "$HG_BIN" try --checks none --state-dir "$STATE" --confirm 10m -- sh -c "echo changed > $E/f1; echo changed > $M/x" > "$S/out" 2>&1 || { cat "$S/out"; die "boot: try"; }
    TX=$(hg_newtx) A=/var/lib/hostgraph/armed/$(hg_newtx)
    for _ in $(seq 100); do grep -q '"type":"clock"' "$STATE/tx/$TX/try.jsonl" && break; sleep 0.1; done
    systemctl stop "hostgraph-try-${TX: -6}.service"
    sed -i "s/^boot=.*/boot=00000000-0000-4000-8000-000000000000/" "$A"
    fill
    rc=0; "$HG_BIN" recover > "$S/out" 2>&1 || rc=$?
    back boot
    [ ! -e "$A" ] || { bad "boot: still armed"; rm -f "$A"; }
    # The backstop's next run finds nothing armed and stops its timer: now, not in 30 s.
    systemctl start hostgraph-try.service || true
    for _ in $(seq 50); do systemctl is-active -q hostgraph-try.timer || break; sleep 0.1; done
    ! systemctl is-active -q hostgraph-try.timer || bad "boot: the backstop's timer runs on with nothing armed"
fi
[ ! -e "$S/bad" ] || die "see BAD"
echo "rb-full-disk ok"
