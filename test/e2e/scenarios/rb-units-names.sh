# Which units the session acted on (docs/rollback.md -> Units, "Which units"):
# the word in argv is not always the unit. By the binary (b) and by
# rollback.sh (s); after each rollback every unit is as before the session
# (active, enabled, and the same process where nothing had to restart), exit 0,
# and the dry run names the same starts and restarts as the run.
# 1. By its own name and by an alias: restart with a broken configuration
#    (fails after the session's end), stop, start, disable --now. By an alias of
#    an alias, by an alias of a template (`stop y@1` where y@ links to x@).
# 2. A new alias (absolute, relative, in /usr/lib) names a unit that runs: it
#    runs on. Also when the rollback is killed after the link went and is run
#    again.
# 3. A pattern (`stop 'x*'`, `[ab]`, `?`); one that only reads names nothing.
# 4. A path: `enable --now /path/x.service`.
# 5. What went down with a unit: B has Requires=, Requisite=, BindsTo=, PartOf=
#    or StopPropagatedFrom= A, C the same of B; also when A fails after the
#    session's end; also in another boot. A unit that only somebody else
#    stopped stays as it is, and the report says why.
# 6. A packaged service started by its alias fills a directory the session made.
# 7. B with Alias=D, enabled while D runs (dbus-broker for dbus), D typed or
#    not: B goes, D is up and enabled.
# 8. A is up again, B that went down with it is not: the rollback killed while A
#    starts and run again, or a person started A.
# 9. A job that needs A and had ended by itself does not run again; a oneshot
#    with RemainAfterExit=yes is up again.
# 10. B, stopped by a person after the session (or after `--to 1`), stays down
#    when A goes back; B that the rollback itself took down does not.
# timeout: 1200
source "$E2E/lib.sh"
setup rb-units-names
EXPECT_EXTERNAL=1 # case 6: a daemon's entries, on purpose
[ "$(cat /proc/1/comm)" = systemd ] || skip "PID 1 is not systemd"
U=hgt-un
UD=/etc/systemd/system
LD=/usr/lib/systemd/system
DEB=$(dirname "$HG_TESTPKG_DEB")/hostgraph-testpkgd_1.0_all.deb
PD=/var/lib/hostgraph-testpkgd
READY=/run/hostgraph-testpkgd.ready
! dpkg-query -W -f '${db:Status-Status}' hostgraph-testpkgd 2> /dev/null | grep -q . || die "hostgraph-testpkgd is known to dpkg; purge it first"
n_gone() {
    systemctl stop "$U*" > /dev/null 2>&1 || true
    systemctl disable $U-x.service > /dev/null 2>&1 || true
    for d in $UD $LD; do rm -rf "${d:?}/${U:?}"* "${d:?}"/multi-user.target.wants/"${U:?}"*; done
    systemctl daemon-reload || true
    systemctl reset-failed "$U*" > /dev/null 2>&1 || true
    mkdir -p "$E"
    echo ok > "$E/conf"
}
n_cleanup() {
    n_gone
    systemctl stop hostgraph-testpkgd.service > /dev/null 2>&1 || true
    dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || true
    rm -rf $PD $READY
    systemctl daemon-reload || true
}
CLEANUP_HOOK=n_cleanup
# svc FILE [UNIT-LINE [INSTALL-LINE]]: a service that runs; appc: one that
# reads its configuration a second after its start, and fails if it is wrong.
svc() { printf '[Unit]\nDescription=Hostgraph e2e names\nStartLimitIntervalSec=0\n%s\n[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n%s\n' "${2:-}" "${3:-}" > "$1"; }
appc() {
    svc "$@"
    sed -i "s|^ExecStart=.*|ExecStart=/bin/sh -c \"sleep 1; grep -q ok $E/conf \&\& exec sleep infinity; exit 1\"|" "$1"
}
st() { # UNIT...: active, enabled
    local u
    for u in "$@"; do echo "$u $(systemctl show -p ActiveState --value "$u") $(systemctl is-enabled "$u" 2> /dev/null || true)"; done
}
pids() { systemctl show -p MainPID --value "$@" | paste -sd ' '; }
starts() { # FILE PREFIX WORD: the units it starts, one per line
    sed -n "s/^$2units: $3 \(hgt-[^(]*\) (.*/\1/p" "$1" | tr -d ' ' | tr , '\n' | LC_ALL=C sort -u
}
session() { # SCRIPT
    hg -- bash -c "set -e; $1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: session failed"; }
    T=$(txdir)
    TX=$(basename "$T")
}
roll() {
    if [ $how = b ]; then same_restarts "$c" rb "$TX"; else same_restarts "$c" sh "$T/rollback.sh"; fi
    [ $RC = 0 ] || bad "$c: exit $RC: $(tail -n 3 "$S/rb.out")"
    starts "$S/dry.out" "  " start > "$S/dry.starts"
    starts "$S/rb.out" "" started > "$S/rb.starts"
    [ -n "${BLIND:-}" ] || diff "$S/dry.starts" "$S/rb.starts" > "$S/d" || { bad "$c: the dry run (<) and the run (>) do not name the same starts"; cat "$S/d"; }
}
settled() { # until the unit is down (or 5 s are over)
    for _ in $(seq 50); do [ "$(systemctl show -p ActiveState --value "$1")" = failed ] && return 0; sleep 0.1; done
    die "$c: $1 did not fail"
}
# leg "UNITS" SCRIPT [keep]: as before afterwards; keep: the same processes.
# WAIT: a unit that fails after the session's end. BOOT=another.
leg() {
    local before p
    before=$(st $1)
    p=$(pids $1)
    session "$2"
    [ -z "${WAIT:-}" ] || settled $WAIT
    [ -z "${AFTER:-}" ] || eval "$AFTER"
    # (Asked here: a `systemctl is-active B` in the session names B.)
    [ -z "${DOWN:-}" ] || [ "$(systemctl is-active $DOWN | sort -u)" = inactive ] || die "$c: not down after the session: $(st $DOWN)"
    if [ "${BOOT:-}" = another ]; then
        sed -i 's/"boot_id":"[^"]*"/"boot_id":"00000000-0000-0000-0000-000000000000"/' "$T/meta.json"
        sed -i 's/^S_BOOT=.*/S_BOOT=00000000-0000-0000-0000-000000000000/' "$T/rollback.sh"
    fi
    roll
    [ -z "${WAIT:-}" ] || sleep 1.3
    if [ "$(st $1)" = "$before" ]; then echo "$c: as before"; else
        bad "$c: not as before (exit $RC): $(st $1 | paste -sd ';'), before: $(paste -sd ';' <<< "$before")"
        grep '^units:' "$S/rb.out" | sed 's/^/        /' || true
    fi
    [ "${3:-}" != keep ] || [ "$(pids $1)" = "$p" ] || bad "$c: another process: $(pids $1), before $p"
}
line() { grep -qF -- "$1" "$S/rb.out" || { bad "$c: no line: $1"; grep '^units:' "$S/rb.out" | sed 's/^/        /' || true; }; }

for how in b s; do
    # 1.
    for n in $U $U-a $U-aa; do
        prep() {
            n_gone
            $1 $LD/$U.service "" "Alias=$U-a.service"
            systemctl daemon-reload
            systemctl enable $U.service 2> /dev/null
            [ $n != $U-aa ] || { ln -s $U-a.service $LD/$U-aa.service; systemctl daemon-reload; }
            [ "$2" = down ] || systemctl start $U.service
        }
        c="1$how restart $n, broken configuration"
        prep appc up
        sleep 1.2
        WAIT=$U.service leg $U.service "echo wrong > $E/conf; systemctl restart $n.service"
        c="1$how stop $n"
        prep svc up
        leg $U.service "systemctl stop $n"
        c="1$how start $n"
        prep svc down
        leg $U.service "systemctl start $n.service"
        [ $n != $U-aa ] || continue # (systemctl does not disable by such a name)
        c="1$how disable --now $n"
        prep svc up
        leg $U.service "systemctl disable --now $n.service || true"
    done
    for l in $U@.service $LD/$U@.service; do
        c="1$how stop y@1, y@ -> $l"
        n_gone
        svc $LD/$U@.service
        ln -s $l $UD/$U-y@.service
        systemctl daemon-reload
        [ $l = $LD/$U@.service ] || { rm $UD/$U-y@.service; ln -s $l $LD/$U-y@.service; systemctl daemon-reload; }
        systemctl start $U@1.service $U@2.service
        p2=$(pids $U@2.service)
        leg "$U@1.service $U@2.service" "systemctl stop $U-y@1"
        [ "$(pids $U@2.service)" = "$p2" ] || bad "$c: the other instance was restarted"
    done

    # 2.
    for l in "$LD/$U.service $UD" "$U.service $UD" "$U.service $LD"; do
        c="2$how new alias $l"
        n_gone
        svc $LD/$U.service
        [ "$l" != "$U.service $UD" ] || mv $LD/$U.service $UD/
        systemctl daemon-reload
        systemctl start $U.service
        leg $U.service "ln -s ${l% *} ${l#* }/$U-b.service; systemctl daemon-reload" keep
        [ ! -L "${l#* }/$U-b.service" ] || bad "$c: the link is left"
        # The link gone, systemd not told yet, and the rollback run once more.
        [ $how = b ] || continue
        c="2$how new alias $l, run again"
        p=$(pids $U.service)
        session "ln -s ${l% *} ${l#* }/$U-b.service; echo changed > $E/conf; systemctl daemon-reload"
        rb "$TX" --test-crash-at after-end-times > "$S/crash.out" 2>&1 && die "$c: not killed: $(cat "$S/crash.out")"
        [ ! -L "${l#* }/$U-b.service" ] || die "$c: killed before the link went"
        rb "$TX" > "$S/rb.out" 2>&1 || bad "$c: exit $?"
        [ "$(st $U.service) $(pids $U.service)" = "$U.service active disabled $p" ] || { bad "$c: $(st $U.service) $(pids $U.service), before: active disabled $p"; cat "$S/rb.out"; }
    done

    # 3.
    for w in "$U-*" "$U-[ab].service" "$U-?.service"; do
        c="3$how stop '$w'"
        n_gone
        svc $LD/$U-a.service
        svc $LD/$U-b.service
        svc $LD/$U.service
        systemctl daemon-reload
        systemctl start $U-a.service $U-b.service $U.service
        p=$(pids $U.service)
        leg "$U-a.service $U-b.service $U.service" "systemctl stop '$w'"
        [ "$(pids $U.service)" = "$p" ] || bad "$c: another process of $U.service"
    done
    c="3$how a pattern that only reads"
    systemctl start $U-a.service
    session "systemctl list-units '$U*' > /dev/null; systemctl show '$U*' > /dev/null; systemd-run --quiet --wait systemctl stop $U-a.service"
    roll
    [ "$(st $U-a.service)" = "$U-a.service inactive disabled" ] || bad "$c: $(st $U-a.service): only somebody else stopped it"
    line "units: $U-a.service: stopped during the session, the session did not name it"

    # 4.
    c="4$how enable --now PATH"
    n_gone
    svc "$S/$U-x.service"
    session "systemctl enable --now $S/$U-x.service 2> /dev/null"
    [ "$(st $U-x.service)" = "$U-x.service active enabled" ] || die "$c: $(st $U-x.service)"
    roll
    [ "$(systemctl show -p ActiveState --value $U-x.service) $(ls -d $UD/$U* $UD/multi-user.target.wants/$U* 2> /dev/null | paste -sd ' ')" = "inactive " ] || bad "$c: $(st $U-x.service), $(ls -d $UD/$U* $UD/multi-user.target.wants/$U* 2> /dev/null | paste -sd ' ')"
    echo "$c: done"

    # 5.
    all="$U-1.service $U-2.service $U-3.service"
    chain() { # DEPENDENCY SVC1
        n_gone
        $2 $LD/$U-1.service
        svc $LD/$U-2.service "$1=$U-1.service
After=$U-1.service"
        svc $LD/$U-3.service "$1=$U-2.service
After=$U-2.service"
        svc $LD/$U-4.service
        systemctl daemon-reload
        systemctl start $U-1.service
        systemctl start $U-2.service
        systemctl start $U-3.service $U-4.service
        [ "$(systemctl is-active $all $U-4.service | sort -u)" = active ] || die "$c: not up: $(st $all)"
    }
    for d in Requires Requisite BindsTo PartOf StopPropagatedFrom; do
        c="5$how stop A, $d="
        chain $d svc
        DOWN=$all leg "$all" "systemctl stop $U-1.service; systemd-run --quiet --wait systemctl stop $U-4.service"
        [ "$(st $U-4.service)" = "$U-4.service inactive disabled" ] || bad "$c: $(st $U-4.service): only somebody else stopped it"
        line "units: $U-4.service: stopped during the session, the session did not name it"
        ! grep -q "$U-[23].service.*did not name it" "$S/rb.out" "$S/dry.out" || bad "$c: B or C is started and named as left"
    done
    for b in this another; do
        c="5$how A fails after the end, BindsTo=, $b boot"
        chain BindsTo appc
        sleep 1.2
        WAIT=$U-1.service DOWN="$U-2.service $U-3.service" BOOT=$b leg "$all" "echo wrong > $E/conf; systemctl restart $U-1.service"
        ! grep -q "$U-[23].service.*left as it is" "$S/rb.out" "$S/dry.out" || bad "$c: B or C is started and named as left"
    done
    c="5$how --no-units"
    chain Requires svc
    session "echo changed > $E/conf; systemctl stop $U-1.service"
    if [ $how = b ]; then rb "$TX" --no-units > "$S/rb.out" 2>&1 || bad "$c: exit $?"; else sh "$T/rollback.sh" --no-units > "$S/rb.out" 2>&1 || bad "$c: exit $?"; fi
    for i in 1 2 3; do line "units: not done (--no-units): start $U-$i.service ("; done
    [ "$(systemctl is-active $all | sort -u)" = inactive ] || bad "$c: started: $(st $all)"
    echo "$c: done"

    # 6.
    for n in hostgraph-testpkgd $U-p; do
        c="6$how start $n"
        n_gone
        rm -rf $PD $READY
        dpkg -i "$DEB" > /dev/null 2>&1 || die "$c: install failed"
        systemctl stop hostgraph-testpkgd.service
        ln -s $LD/hostgraph-testpkgd.service $UD/$U-p.service
        systemctl daemon-reload
        rm -rf $PD $READY
        session "mkdir $PD; systemctl start $n; for i in \$(seq 100); do [ -e $READY ] && break; sleep 0.1; done; [ -e $READY ]"
        [ -f $PD/main.1 ] || die "$c: the daemon made nothing"
        roll
        [ ! -e $PD ] || bad "$c: $PD is left: $(ls $PD | paste -sd ' ')"
        ! systemctl is-active --quiet hostgraph-testpkgd.service || bad "$c: the service still runs"
        echo "$c: done"
        systemctl stop hostgraph-testpkgd.service
        dpkg --purge hostgraph-testpkgd > /dev/null 2>&1 || true
    done

    # 7.
    for v in typed "not typed"; do
        c="7$how B takes D's name, D $v"
        n_gone
        svc $LD/$U-d.service
        svc "$S/$U-b.service" "" "Alias=$U-d.service"
        systemctl daemon-reload
        systemctl enable --now $U-d.service 2> /dev/null
        [ "$v" = typed ] && stop="systemctl stop $U-d; " || stop=
        leg "$U-d.service $U-b.service" "cp $S/$U-b.service $LD/; systemctl daemon-reload; ${stop}systemctl enable --now $U-b 2> /dev/null"
        [ -z "$(ls -d $UD/$U-d.service $LD/$U-b.service 2> /dev/null)" ] || bad "$c: left: $(ls -d $UD/$U-d.service $LD/$U-b.service 2> /dev/null | paste -sd ' ')"
    done

    # 8.
    two() { # [A-SERVICE-LINE [B-UNIT-LINE]]: A and B, which needs it, up
        n_gone
        svc $LD/$U-a.service
        sed -i "s|^ExecStart=|${1:-}&|" $LD/$U-a.service
        svc $LD/$U-b.service "Requires=$U-a.service
After=$U-a.service
${2:-}"
        mkdir -p $UD/$U-a.service.d
        printf '[Service]\nEnvironment=V=1\n' > $UD/$U-a.service.d/x.conf
        systemctl daemon-reload
        systemctl start $U-b.service
        [ "$(systemctl is-active $U-a.service $U-b.service | sort -u)" = active ] || die "$c: not up"
    }
    ab="$U-a.service $U-b.service"
    killed() {
        if [ $how = b ]; then "$HG_BIN" rollback --state-dir "$STATE" "$TX" > "$S/k.out" 2>&1 & else sh "$T/rollback.sh" > "$S/k.out" 2>&1 & fi
        p=$!
        for _ in $(seq 100); do [ "$(systemctl is-active $U-a.service)" = activating ] && break; sleep 0.05; done
        kill -9 $p || die "$c: the rollback had ended: $(cat "$S/k.out")"
        wait $p 2> /dev/null || true
        for _ in $(seq 100); do [ "$(systemctl is-active $U-a.service)" = active ] && break; sleep 0.1; done
        [ "$(systemctl is-active $ab | paste -sd ' ')" = "active inactive" ] || die "$c: after the kill: $(st $ab | paste -sd ';')"
    }
    c="8$how killed while A starts, run again"
    two "ExecStartPre=/bin/sleep 3\\n"
    AFTER=killed leg "$ab" "systemctl stop $U-a.service"
    c="8$how A started by a person"
    two
    AFTER="systemctl start $U-a.service" leg "$ab" "systemctl stop $U-a.service"

    # 9.
    c="9$how a job that ended by itself"
    two
    svc $LD/$U-j.service "Requires=$U-a.service"
    sed -i "s|^ExecStart=.*|Type=oneshot\nExecStart=/bin/sh -c \"sleep 3; echo ran >> $S/jobs\"|" $LD/$U-j.service
    svc $LD/$U-r.service "Requires=$U-a.service"
    sed -i "s|^ExecStart=.*|Type=oneshot\nRemainAfterExit=yes\nExecStart=/bin/true|" $LD/$U-r.service
    : > "$S/jobs"
    systemctl daemon-reload
    systemctl start $U-r.service
    systemctl start --no-block $U-j.service
    sleep 0.3
    [ "$(systemctl is-active $U-j.service $U-r.service | paste -sd ' ')" = "activating active" ] || die "$c: not up: $(st $U-j.service $U-r.service)"
    leg "$ab $U-r.service" "while [ ! -s $S/jobs ]; do sleep 0.1; done; sleep 0.3; systemctl stop $U-a.service"
    sleep 3.5
    [ "$(wc -l < "$S/jobs")" = 1 ] || bad "$c: it ran $(wc -l < "$S/jobs") times"

    # 10.
    person() { # after the rollback: A up, B as the person left it
        [ "$(systemctl is-active $ab | paste -sd ' ')" = "active inactive" ] || bad "$c: A, B are $(systemctl is-active $ab | paste -sd ' ')"
        grep -qx "Environment=V=1" $UD/$U-a.service.d/x.conf || bad "$c: A's configuration is not back"
        echo "$c: done"
    }
    CONF="sed -i s/V=1/V=2/ $UD/$U-a.service.d/x.conf; systemctl daemon-reload; systemctl restart $U-a.service"
    c="10$how B stopped by a person, A's configuration"
    two
    session "$CONF"
    [ "$(systemctl is-active $ab | sort -u)" = active ] || die "$c: not up after the session"
    systemctl stop $U-b.service
    roll
    person
    c="10$how B taken down by the rollback itself"
    two "" "PartOf=$U-x.service"
    svc $LD/$U-x.service
    systemctl daemon-reload
    # (The dry run cannot know what a stop takes along: docs/rollback.md.)
    BLIND=1 leg "$ab $U-x.service" "$CONF; systemctl start $U-x.service"
    [ $how = b ] || continue
    for n in "" "$U-b.service "; do
        c="10b --to 1, B stopped by a person, ${n:+B named}"
        two
        session "$CONF; $HG_BIN checkpoint one; systemctl stop $n$U-a.service"
        rb "$TX" --to 1 > "$S/to.out" 2>&1 || bad "$c: --to 1: exit $?"
        [ "$(systemctl is-active $ab | sort -u)" = active ] || bad "$c: not up after --to 1: $(cat "$S/to.out")"
        systemctl stop $U-b.service
        roll
        person
        line "units: $U-b.service: stopped after an earlier rollback of the session, left as it is"
    done
done
no_bad
