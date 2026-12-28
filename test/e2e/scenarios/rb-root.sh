# Changes directly in `/`: a new directory, a new file, `rm -r`, `mv`,
# `chmod 711 /`. The parent of `/` is `/`, its name there `.` (`openParent` in
# src/rollback/exec.zig); without that the step on `/` itself (its times, its
# mode) failed, and a failed step ends the run before the services and the
# kernel parameters. So each session also stops a service and sets a kernel
# parameter. By hand, unattended and with rollback.sh, and once through a `try`
# that nobody confirms: exit 0, every entry, the mode and the times of `/`, the
# service and the parameter as before.
# Touches in `/` only names it made (/hgt-root-*). The mode of `/` is put back
# at the end, by a timer too if the scenario is killed.
source "$E2E/lib.sh"
setup rb-root
[ "$(cat /proc/1/comm)" = systemd ] || skip "needs systemd as PID 1"
for x in /hgt-root-new /hgt-root-old; do [ ! -e $x ] || die "$x exists"; done
U=hgt-root K=/proc/sys/vm/dirty_expire_centisecs
[ ! -e /etc/systemd/system/$U.service ] || die "$U.service exists"
MODE=$(stat -c %a /) VAL=$(cat $K) NEW=2718
[ "$VAL" != $NEW ] || die "$K is $NEW already"
r_cleanup() {
    [ -z "${TN_N:-}" ] || tn_disarm
    chmod "$MODE" /
    printf '%s' "$VAL" > $K
    systemctl stop $U.service $U-mode.timer > /dev/null 2>&1 || true
    rm -rf /hgt-root-new /hgt-root-old /etc/systemd/system/$U.service
    systemctl daemon-reload
}
CLEANUP_HOOK=r_cleanup
systemd-run --quiet --collect --unit=$U-mode --on-active=320 chmod "$MODE" /
printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/$U.service
systemctl daemon-reload
state() {
    stat -c 'mode %a owner %u:%g mtime %y' /
    local d
    for d in /hgt-root-*; do
        [ -e "$d" ] || continue # (none)
        find "$d" -printf '%p %y %m %T@ %l\n' | LC_ALL=C sort
        find "$d" -type f -exec sha256sum {} + | LC_ALL=C sort -k 2
    done
    echo "$U $(systemctl is-active $U.service)"
    echo "$K $(cat $K)"
    cat "$E/conf"
}
prepare() {
    rm -rf /hgt-root-new /hgt-root-old
    mkdir -p /hgt-root-old/d
    echo one > /hgt-root-old/f
    echo two > /hgt-root-old/d/g
    echo before > "$E/conf"
    chmod "$MODE" /
    printf '%s' "$VAL" > $K
    systemctl start $U.service
    state > "$S/before"
}
MORE="systemctl stop $U.service; echo $NEW > $K; echo new > $E/conf"
left() { # CASE: the session did what it says
    state > "$S/left"
    [ "$(systemctl is-active $U.service)" = inactive ] && [ "$(cat $K)" = $NEW ] || die "$1: the session did not stop $U or set $K"
    ! cmp -s "$S/before" "$S/left" || die "$1: nothing changed"
}
back() { # CASE EXIT
    [ "$2" = 0 ] || { bad "$1: exit $2, want 0"; grep -E 'FAILED|CONFLICT|interrupted' "$S/rb.out" || tail -n 5 "$S/rb.out"; }
    state | diff "$S/before" - > "$S/d" || { bad "$1: not as before"; cat "$S/d"; }
}
ALL="mkdir /hgt-root-new; mv /hgt-root-old/f /hgt-root-new/f; rm -r /hgt-root-old; chmod 711 /"
for cmd in "mkdir /hgt-root-new" "echo x > /hgt-root-new" "rm -r /hgt-root-old" "mv /hgt-root-old /hgt-root-new" "chmod 711 /" "$ALL"; do
    for how in "" "--unattended expired" rollback.sh; do
        c="$cmd (${how:-by hand})"
        prepare
        hg -- bash -c "$cmd; $MORE" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: the session failed"; }
        T=$(txdir)
        left "$c"
        rc=0
        if [ "$how" = rollback.sh ]; then sh "$T/rollback.sh" > "$S/rb.out" 2>&1 || rc=$?
        else rb "$(basename "$T")" $how > "$S/rb.out" 2>&1 || rc=$?; fi
        back "$c" $rc
    done
done

# A `try` that runs out: the watcher rolls back.
source "$E2E/trynet.sh"
tn_up 97
prepare
tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 5000 -- bash -c '$ALL; $MORE'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "try failed"; }
TX=$(tn_newtx)
left "try"
tn_wait 60 "try: not rolled back" grep -qE '"type":"(rolled_back|rollback_failed|deferred)"' "$STATE/tx/$TX/try.jsonl"
tn_journal "$TX" > "$S/rb.out"
rc=$(sed -n 's/.*"type":"rolled_back".*"exit_code":\([0-9]*\).*/\1/p' "$STATE/tx/$TX/try.jsonl" | tail -n 1)
back "try" "${rc:-none}"
tn_wait 10 "try: the marker stays" test ! -e "/var/lib/hostgraph/armed/$TX"
no_bad
echo "rb-root ok"
