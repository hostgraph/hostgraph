# What a session left running, and who changed a file after its command
# ended (docs/rollback.md -> The session's end). At L the supervisor
# records what it left and what that holds open for writing. From L on an
# object the leftover cannot reach is not the session's to change: a later
# change is somebody else's, kept by everything but --force. Files only
# (rb-left-state: kernel parameters, units, network).
#   q  the leftover logs on another file, an admin edits a.conf: exit 3,
#      nothing stopped; --skip-conflicts keeps the edit
#   r  the admin replaces a.conf (sed -i), the leftover is silent: the same
#   w  as q, then the leftover ends by itself: the `final` event holds the
#      edit, the edit is a conflict all the same (wr: as r)
#   k  as q, then the supervisor is killed and the leftover ends (kr: as r)
#   u  the session's last command writes a.conf for 3 s through one open
#      file (its open is the last event): its own, no conflict
#   h  the leftover holds a.conf open and writes after L: the session's
#   n  the leftover opens a.conf after L (an event): the session's
# All but q and r also by rollback.sh (q and r have none: the session runs).
# timeout: 400
source "$E2E/lib.sh"
setup rb-left
CLEANUP_HOOK='pkill -f "^sleep 88[0-9]$" 2> /dev/null'
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
session() { # LEG LEFTOVER [LAST]: a.conf is changed, LEFTOVER left running
    D=$S/$W; mkdir -p "$D/t"; echo orig > "$D/t/a.conf"; echo w0 > "$D/t/w.conf"; echo orig > "$D/t/b.conf"
    STATE=$S/state/$W; export STATE
    "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo session > $D/t/b.conf; echo session > $D/t/a.conf; { $1; } > /dev/null 2>&1 & ${2:-sleep 0.3}" > "$D/trace.out" 2>&1 &
    SUP=$!
    local i=0
    until grep -q '"leftover_pids"' "$STATE"/tx/*/meta.json 2> /dev/null; do i=$((i + 1)); [ $i -lt 150 ] || die "$W: not ready"; sleep 0.1; done
    TX=$(hg_newtx); sleep 0.5
}
ended() { # the leftover ends by itself, the session with it
    pkill -f "^sleep 88[0-9]$" || true
    wait $SUP 2> /dev/null || true
}
run() { # WANT ARGS...
    local want=$1 rc=0; shift
    if [ $BY = bin ]; then rb "$TX" "$@" > "$D/o" 2>&1 || rc=$?
    else sh "$STATE/tx/$TX/rollback.sh" "$@" > "$D/o" 2>&1 || rc=$?; fi
    sed "s/^/$W $*: /" "$D/o"
    [ $rc = "$want" ] || bad "$W $*: exit $rc, want $want"
}
b() { [ "$(cat "$D/t/b.conf")" = orig ] || bad "$W: b.conf, which nobody else changed, was not put back"; }
is() { [ "$(cat "$D/t/a.conf" 2>&1)" = "$1" ] || bad "$W: a.conf is '$(cat "$D/t/a.conf" 2>&1)', want '$1'"; }
theirs() { # the edit survives a plain run and --skip-conflicts, not --force
    run 3; is admin
    run 4 --skip-conflicts; is admin; b
    run 0 --force; is orig
}
for BY in bin sh; do
    for L in q r w wr k kr u h n; do
        W=$L-$BY
        case $W in q-sh | r-sh) continue ;; esac
        case $L in
        q) session "while :; do echo x >> $S/$W/t/w.conf; sleep 0.2; done; sleep 881" ;;
        u)
            mkdir -p "$S/$W"; mkfifo "$S/$W/fifo"
            { sleep 0.5; echo one; sleep 3; echo two; } > "$S/$W/fifo" &
            session "sleep 882" "exec dd if=$S/$W/fifo of=$S/$W/t/a.conf bs=64" ;;
        h) session "exec 5>> $S/$W/t/a.conf; until [ -e $S/$W/go ]; do sleep 0.1; done; echo late >&5; sleep 883" ;;
        n) session "until [ -e $S/$W/go ]; do sleep 0.1; done; echo late >> $S/$W/t/a.conf; sleep 884" ;;
        *) session "sleep 885" ;;
        esac
        case $L in
        q | w | k) echo admin > "$D/t/a.conf" ;;
        r | wr | kr) sed -i s/session/admin/ "$D/t/a.conf" ;;
        h | n) touch "$D/go" ;;
        esac
        sleep 0.5
        case $L in k*) kill -9 $SUP; ended; [ $BY = bin ] || rb "$TX" --script > /dev/null ;; esac
        case $L:$BY in w*:* | *:sh) ended ;; esac
        case $L in
        q | r)
            run 3; is admin
            kill -0 $SUP 2> /dev/null || bad "$W: the refusal stopped the session's processes"
            run 4 --skip-conflicts; is admin; b
            run 0 --force; is orig ;;
        w* | k*) theirs ;;
        *) run 0; is orig; b ;;
        esac
        ended
    done
done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "after its command ended, only what the leftover can reach is the session's"
