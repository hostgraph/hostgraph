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
#   m  as h, but through a shared mapping only, after 1 MiB of
#      /proc/PID/maps; t: an fd in one thread's own table (heldhide.py);
#      xm, xt: the supervisor killed before L: the rollback itself looks
#   c  the session's last act creates n.conf, somebody replaces it after L:
#      theirs, whatever the mode (ck: the supervisor killed). Its identity
#      was once learned at the next event: theirs was logged as the
#      session's, and removed by --force
# All but q and r also by rollback.sh (q and r have none: the session runs).
# timeout: 400
source "$E2E/lib.sh"
setup rb-left
CLEANUP_HOOK='pkill -f "^sleep 88[0-9]$" 2> /dev/null; pkill -f "^python3 .*heldhide.py" 2> /dev/null'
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
    for L in q r w wr k kr u h m t xm xt n c ck; do
        W=$L-$BY
        case $W in q-sh | r-sh) continue ;; esac
        case $L in
        q) session "while :; do echo x >> $S/$W/t/w.conf; sleep 0.2; done; sleep 881" ;;
        u)
            mkdir -p "$S/$W"; mkfifo "$S/$W/fifo"
            { sleep 0.5; echo one; sleep 3; echo two; } > "$S/$W/fifo" &
            session "sleep 882" "exec dd if=$S/$W/fifo of=$S/$W/t/a.conf bs=64" ;;
        h) session "exec 5>> $S/$W/t/a.conf; until [ -e $S/$W/go ]; do sleep 0.1; done; echo late >&5; sleep 883" ;;
        m) session "exec python3 $E2E/heldhide.py maps $S/$W/t/a.conf $S/$W/go" ;;
        t) session "exec python3 $E2E/heldhide.py thread $S/$W/t/a.conf $S/$W/go" ;;
        x?)
            case $L in xm) x=maps ;; *) x=thread ;; esac
            D=$S/$W; mkdir -p "$D/t"; echo orig > "$D/t/a.conf"; echo orig > "$D/t/b.conf"; STATE=$S/state/$W; export STATE
            "$HG_BIN" trace --state-dir "$STATE" -- sh -c "echo session > $D/t/b.conf; echo session > $D/t/a.conf; python3 $E2E/heldhide.py $x $D/t/a.conf $D/go & exec sleep 888" > "$D/trace.out" 2>&1 &
            SUP=$!; sleep 1.5; kill -9 $SUP; TX=$(hg_newtx)
            [ $BY = bin ] || rb "$TX" --script > /dev/null ;;
        n) session "until [ -e $S/$W/go ]; do sleep 0.1; done; echo late >> $S/$W/t/a.conf; sleep 884" ;;
        c*) session "sleep 886" "sleep 0.3; echo session > $S/$W/t/n.conf" ;;
        *) session "sleep 885" ;;
        esac
        case $L in
        q | w | k) echo admin > "$D/t/a.conf" ;;
        r | wr | kr) sed -i s/session/admin/ "$D/t/a.conf" ;;
        h | m | t | x? | n) touch "$D/go" ;;
        c*) echo admin > "$D/t/n.adm"; mv "$D/t/n.adm" "$D/t/n.conf" ;;
        esac
        sleep 0.5
        case $L in k* | ck) kill -9 $SUP; ended; [ $BY = bin ] || rb "$TX" --script > /dev/null ;; esac
        # (x: the rollback stops them.)
        case $L:$BY in w*:* | [!x]*:sh) ended ;; esac
        case $L in
        q | r)
            run 3; is admin
            kill -0 $SUP 2> /dev/null || bad "$W: the refusal stopped the session's processes"
            run 4 --skip-conflicts; is admin; b
            run 0 --force; is orig ;;
        w* | k*) theirs ;;
        c*)
            v=; [ $BY = sh ] || v=-v
            for x in --dry-run "" --force; do
                run 0 $x $v
                [ "$(cat "$D/t/n.conf" 2>&1)" = admin ] || bad "$W $x: somebody else's n.conf: '$(cat "$D/t/n.conf" 2>&1)'"
                [ "$x" = --force ] || grep -q "n.conf .*another one is there now (kept)" "$D/o" || bad "$W $x: does not say that n.conf is kept"
            done
            is orig; b ;;
        *) run 0; is orig; b ;;
        esac
        ended
    done
done
[ ! -e "$S/bad" ] || die "$(wc -l < "$S/bad") wrong: $(tr '\n' ';' < "$S/bad")"
echo "after its command ended, only what the leftover can reach is the session's"
