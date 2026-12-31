# Helpers of rb-app-object and rb-app-property (application data as a matter of
# the object): one half of the scenario runs by the binary ($how b), the other
# by rollback.sh (s). $D: the application's directory (BARE=1: not there before
# the session; PRE: commands that make more before it), $R: a place on the same filesystem, $C: a cache, $E: beneath
# /etc, $M: another disk (empty: none), $S: scratch.
gone() { chattr -i $R/n $R/t1 2> /dev/null || true; rm -rf "${D:?}" "${R:?}" "${C:?}" "${E:?}"; [ -z "${M:-}" ] || find "${M:?}" -mindepth 1 -delete; }
WHY="application data that the session moved here"
files() { [ ! -e "$1" ] || (if [ -d "$1" ]; then cd "$1"; set -- .; fi; find "$1" -printf '%p %y %m %U:%G\n' | LC_ALL=C sort && find "$1" -type f -exec sha256sum {} + | LC_ALL=C sort -k 2); }
all() { files $D; echo; files $R; echo; files $C; echo; files "$E"; [ -z "${M:-}" ] || { echo; files "$M"; }; }
prepare() {
    gone
    mkdir -p $D/data $D/notify $D/hints/deep/empty $R/empty $C/sub "$E"
    seq 100 > $D/data/t1
    seq 200 > $D/data/t2
    ln -s data/t1 $D/current
    chown -R 4242:4242 $D
    chmod 700 $D
    seq 50 > $R/t1
    echo other > $R/other
    echo c > $C/sub/c
    echo before > "$E/conf"
    [ -z "${PRE:-}" ] || eval "$PRE"
    [ -z "${BARE:-}" ] || rm -rf "${D:?}"
    all > "$S/before"
}
session() { # SCRIPT
    hg --risk-zone none -- bash -c "$1; echo new > $E/conf" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "session [$1] failed"; }
    T=$(txdir)
    all > "$S/left"
}
roll() { # CASE WANT ARGS...
    local c=$1 want=$2 rc=0 x=rollback.sh
    shift 2
    if [ $how = b ]; then rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || rc=$?
    else
        [ "${1:-}" != --to ] || { x=rollback-to-$2.sh; shift 2; }
        sh "$T/$x" "$@" > "$S/rb.out" 2>&1 || rc=$?
    fi
    all > "$S/after"
    [ $rc = "$want" ] || { bad "$c: exit $rc, want $want"; tail -n 6 "$S/rb.out"; }
}
same() { diff "$S/$2" "$S/after" > "$S/d" || { bad "$1: not as $2"; head -n 8 "$S/d"; }; }
has() { grep -qF -- "$2" "$S/rb.out" || { bad "$1: no line: $2"; tail -n 12 "$S/rb.out"; }; }
conf() { [ "$(cat "$E/conf")" = "$2" ] || bad "$1: the configuration is $(cat "$E/conf")"; }
# try NAME WANT KEEP SAY SCRIPT [TO]: WANT 3: a conflict by hand, 4 otherwise,
# and KEEP (a tree) whole; WANT 0: exit 0 in every way, KEEP whole (none: all
# as before). SAY: a text of the report. ALSO (a command): true after each.
try() {
    local c w keep=$3 to=${6:-}
    for w in "" --skip-conflicts "--unattended expired"; do
        case $how$w in s--un*) continue ;; esac
        [ -z "$to" ] || case $w in --un*) continue ;; esac
        c="$1 ($how ${w:-by hand})"
        prepare
        session "$5"
        [ -z "$keep" ] || files "$keep" > "$S/keep"
        roll "$c" $([ $2 = 3 ] && [ -n "$w" ] && echo 4 || echo $2) $to $w
        [ -z "$4" ] || has "$c" "$4"
        if [ -z "$w" ] && [ $2 = 3 ]; then same "$c" left; continue; fi
        conf "$c" before
        if [ -z "$keep" ]; then same "$c" before; continue; fi
        files "$keep" | diff "$S/keep" - > "$S/d" || { bad "$c: $keep is not whole"; head -n 8 "$S/d"; }
        [ -z "${ALSO:-}" ] || eval "$ALSO" || bad "$c: not true: $ALSO"
    done
}
# renameat2(RENAME_EXCHANGE)
xchg() { echo "python3 -c 'import ctypes; exit(ctypes.CDLL(None).syscall(316, -100, b\"$1\", -100, b\"$2\", 2))'"; }
force() { # NAME WANT SCRIPT: with --force
    prepare
    session "$3"
    roll "$1 ($how --force)" $2 --force
    conf "$1 ($how --force)" before
}

# 5. The supervisor is killed: no `final` events.
crashed() { # SCRIPT
    rm -f "$S/ready"
    hg --risk-zone none -- bash -c "$1; echo new > $E/conf; touch $S/ready; exec sleep 120" > "$S/session.out" 2>&1 &
    local bg=$! c
    while [ ! -e "$S/ready" ]; do sleep 0.05; done
    T=$(txdir)
    kill -9 "$(python3 -c "import json, sys; print(json.load(open(sys.argv[1]))['supervisor']['pid'])" "$T/meta.json")"
    c=/sys/fs/cgroup/hostgraph/$(basename "$T")
    [ ! -d "$c" ] || echo 1 > "$c/cgroup.kill"
    wait $bg 2> /dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ ! -d "$c" ] || rmdir "$c" 2> /dev/null || sleep 0.1; done
    all > "$S/left"
}
