# A service the session broke runs again after the rollback
# (docs/rollback.md -> Units, items 7 and 9): a failed unit is judged by what it
# ran with, not by when it failed. The services here fail 2 s after their
# start, as an application does that reads its configuration first: the
# session has ended by then. By the binary (b) and by rollback.sh (s).
# 1. Named by the session, its configuration broken, failed after the end:
#    up again. Only a restored file affects it (somebody restarts it after
#    the end): up again. Masked and killed in the session: unmasked and up.
#    Stopped by hand after the session: not started. Failed before the
#    session: still failed. Failed, neither named nor affected: left, and
#    the report names it. First with --no-units: listed, nothing done.
# 2. Another boot: a file beside the configuration broke the service at
#    that boot (the session only reloaded it): up again.
# 3. Another boot: a service installed in the session failed at it: its
#    file goes and no failed unit is left.
# 4. `try --checks units --check-failures 1`: the unattended rollback
#    brings the service back.
# 5. --to a checkpoint: a unit active then, failed since, not of the
#    session: named "at the checkpoint".
# timeout: 900
source "$E2E/lib.sh"
setup rb-units-failed
[ "$(cat /proc/1/comm)" = systemd ] || skip "PID 1 is not systemd"
source "$E2E/trynet.sh"
U=hgt-rbf
UD=/usr/local/lib/systemd/system
UNITS="conf env drop once mask hand old other new"
made_ud= made_parent=
[ -d $UD ] || made_ud=1
[ -d ${UD%/*} ] || made_parent=1
f_units_gone() {
    for x in $UNITS; do
        systemctl unmask $U-$x.service > /dev/null 2>&1 || true
        systemctl disable $U-$x.service > /dev/null 2>&1 || true
        systemctl stop $U-$x.service > /dev/null 2>&1 || true
        rm -f "${UD:?}/${U:?}-$x.service"
        rm -rf "/etc/systemd/system/${U:?}-$x.service.d"
    done
    rm -rf "${E:?}"
    systemctl daemon-reload || true
    systemctl reset-failed "$U-*" > /dev/null 2>&1 || true
}
f_cleanup() {
    tn_disarm
    f_units_gone
    [ -z "$made_ud" ] || rmdir $UD 2> /dev/null || true
    [ -z "$made_parent" ] || rmdir ${UD%/*} 2> /dev/null || true
    return 0
}
CLEANUP_HOOK=f_cleanup

unit() { # NAME LINES...: a unit with these lines in [Service]
    local x=$1
    shift
    {
        printf '[Unit]\nDescription=Hostgraph e2e %s\n[Service]\n' "$x"
        printf '%s\n' "$@"
        printf '[Install]\nWantedBy=multi-user.target\n'
    } > $UD/$U-$x.service
}
# later FILE: runs while FILE says ok; else it fails 2 s after its start.
later() { echo "ExecStart=/bin/sh -c 'sleep 2; grep -qs ok $E/$1 && [ ! -e $E/conf.d/bad ] && exec sleep infinity; exit 1'"; }
st() { systemctl is-active $U-$1.service || true; }
# Up now, and still after the 2 s its start takes to fail.
up() { # CASE NAME...
    local c=$1 x
    shift
    sleep 3
    for x in "$@"; do [ "$(st $x)" = active ] || bad "$c: $x is $(st $x), wanted active"; done
}
failed() { # WHAT NAME...: wait until they are
    local c=$1 x
    shift
    for x in "$@"; do tn_wait 15 "$c: $x did not fail" systemctl is-failed --quiet $U-$x.service; done
}
says() { grep -qxF -- "$2" "$S/rb.out" || { bad "$1: no line: $2"; grep units: "$S/rb.out" || true; }; }
dry() { grep -qxF -- "  $2" "$S/dry.out" || { bad "$1: dry run: no line: $2"; grep units: "$S/dry.out" || true; }; }
silent() { ! grep -q -- "$2" "$S/rb.out" || { bad "$1: a line with: $2"; grep -- "$2" "$S/rb.out"; }; }
LEFT="nothing the rollback put back is known to affect it, left as it is"

prepare() {
    f_units_gone
    mkdir -p $UD "$E/conf.d"
    echo ok > "$E/conf"
    echo ok > "$E/hand"
    echo no > "$E/old"
    echo ok > "$E/other"
    echo OK=0 > "$E/env"
    unit conf ExecReload=/bin/true "$(later conf)"
    unit hand "$(later hand)"
    unit old "$(later old)"
    unit other "$(later other)"
    unit env "EnvironmentFile=$E/env" "ExecStart=/bin/sh -c 'sleep 2; exit \$\$OK'" RemainAfterExit=yes
    unit drop Environment=OK=0 "ExecStart=/bin/sh -c 'sleep 2; exit \$\$OK'" RemainAfterExit=yes
    unit once Type=oneshot "EnvironmentFile=$E/env" "ExecStart=/bin/sh -c 'exit \$\$OK'"
    unit mask "ExecStart=/bin/sleep infinity"
    systemctl daemon-reload
    systemctl start $U-conf $U-hand $U-old $U-other $U-env $U-drop $U-mask
    failed prepare old
    for x in conf hand other env drop mask; do [ "$(st $x)" = active ] || die "prepare: $x is $(st $x)"; done
}
session() { # SCRIPT
    hg -- bash -c "$1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session [$1] failed"; }
    T=$(txdir)
    TX=$(basename "$T")
}
another_boot() { # the session's boot is not this one (faked, as rb-units does)
    python3 - "$T/meta.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
m['host']['boot_id'] = '00000000-0000-0000-0000-000000000000'
json.dump(m, open(p, 'w'))
PY
    sed -i 's/^S_BOOT=.*/S_BOOT=00000000-0000-0000-0000-000000000000/' "$T/rollback.sh"
}
roll() { # CASE HOW ARGS...
    local c=$1 how=$2
    shift 2
    if [ $how = b ]; then same_restarts "$c" rb "$TX" "$@"; else same_restarts "$c" sh "$T/rollback.sh" "$@"; fi
    [ $RC = 0 ] || { cat "$S/rb.out"; die "$c: exit $RC"; }
}

BREAK="echo wrong > $E/conf && echo OK=1 > $E/env && mkdir -p /etc/systemd/system/$U-drop.service.d &&
    printf '[Service]\nEnvironment=OK=1\n' > /etc/systemd/system/$U-drop.service.d/x.conf &&
    systemctl restart $U-conf $U-hand $U-old && systemctl mask $U-mask 2> /dev/null && systemctl kill -s KILL $U-mask"
after() { # what happens once the session has ended
    systemctl daemon-reload
    systemctl restart $U-env $U-drop
    systemctl start $U-once 2> /dev/null && die "once did not fail"
    systemctl stop $U-hand
    systemctl kill -s KILL $U-other
    failed "after the session" conf env drop old other mask
    [ "$(st hand)" = inactive ] || die "hand is $(st hand)"
}
WAS="active before it failed"
NAMED="named by the session, failed after it"
OWN="its unit file or a drop-in changed"

for how in b s; do
    c="1$how --no-units"
    prepare
    session "$BREAK"
    [ "$(st conf)" = active ] || die "$c: conf failed in the session already"
    after
    roll "$c" $how --no-units
    for x in conf env drop other mask once; do systemctl is-failed --quiet $U-$x || bad "$c: $x is $(st $x)"; done
    says "$c" "units: not done (--no-units): reset-failed $U-conf.service ($NAMED)"

    c="1$how"
    prepare
    session "$BREAK"
    after
    roll $c $how
    says $c "units: reset the failed state of $U-conf.service ($NAMED)"
    says $c "units: started $U-conf.service ($WAS)"
    dry $c "units: start $U-conf.service ($WAS)"
    says $c "units: restarted $U-drop.service ($OWN)"
    dry $c "units: reset-failed $U-drop.service ($OWN)"
    says $c "units: $U-other.service: failed, was active before the session; $LEFT"
    dry $c "units: $U-other.service: failed, was active before the session; $LEFT"
    silent $c "$U-hand"
    silent $c "\(reset\|start\|restart\).* $U-old"
    up $c conf drop mask
    if [ $how = b ]; then
        says $c "units: restarted $U-env.service ($E/env put back (EnvironmentFiles))"
        up $c env
        [ "$(st once)" = inactive ] || bad "$c: once is $(st once), wanted inactive (reset, not started)"
    else
        # rollback.sh knows only unit files, drop-ins and packages.
        says $c "units: $U-env.service: failed, was active before the session; $LEFT"
    fi
    [ "$(st hand)" = inactive ] || bad "$c: hand was started"
    [ "$(st old)" = failed ] || bad "$c: old is $(st old), wanted failed"
    [ "$(st other)" = failed ] || bad "$c: other is $(st other), wanted failed"
    echo "$c: done"

    c="2$how"
    prepare
    session "touch $E/conf.d/bad && systemctl reload $U-conf"
    up "$c before" conf
    another_boot
    systemctl restart $U-conf
    failed $c conf
    roll $c $how
    [ ! -e "$E/conf.d/bad" ] || die "$c: the file is still there"
    says $c "units: started $U-conf.service ($WAS)"
    up $c conf
    echo "$c: done"

    c="3$how"
    prepare
    cp $UD/$U-old.service "$S/new.service"
    session "cp $S/new.service $UD/$U-new.service && systemctl daemon-reload && systemctl enable --now $U-new 2> /dev/null"
    another_boot
    failed $c new
    roll $c $how
    [ ! -e $UD/$U-new.service ] || die "$c: the unit file is still there"
    says $c "units: reset the failed state of $U-new.service (its unit file goes)"
    ! systemctl list-units --all --plain --no-legend 2> /dev/null | grep -F "$U-new.service" || bad "$c: systemd still lists new"
    echo "$c: done"

    c="5$how"
    prepare
    session "$HG_BIN checkpoint one && echo changed > $E/hand"
    systemctl kill -s KILL $U-other
    failed $c other
    roll $c $how --to 1
    says $c "units: $U-other.service: failed, was active at the checkpoint; $LEFT"
    echo "$c: done"
done

prepare
"$HG_BIN" try --state-dir "$STATE" --test-confirm-ms 120000 --checks units --check-failures 1 -- sh -c "echo wrong > $E/conf; systemctl restart $U-conf" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "4: try"; }
TX=$(hg_newtx)
rolled() { grep -q '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl"; }
tn_wait 60 "4: not rolled back" rolled
grep '"type":"check"' "$STATE/tx/$TX/try.jsonl" | grep -q "failed since the start: $U-conf.service" || { cat "$STATE/tx/$TX/try.jsonl"; die "4: the units check did not see it"; }
grep '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl" | grep -q '"exit_code":0' || bad "4: $(grep '"type":"rolled_back"' "$STATE/tx/$TX/try.jsonl")"
grep -qx ok "$E/conf" || die "4: the configuration is not back"
up 4 conf
echo "4: done"
no_bad
