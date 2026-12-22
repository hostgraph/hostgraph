# Shell `try`s whose clock (--test-max-ms) starts while the shell runs, and
# `confirm` from new logins: try-confirm-idle, try-confirm-late. Source it
# after trynet.sh's tn_up. One armed `try` per host: legs run one after
# another. A wrong answer is noted in $S/bad, and the legs go on.
bad() { echo "BAD: $*"; echo "$*" >> "$S/bad"; }
start() { # LEG SHELL LINE [OPTS]: a shell try that ran LINE, its clock running
    L=$1
    tn_bg_tty "$1" "SHELL=$2 $TN_TRY --state-dir $STATE --confirm 4m --max-duration 1m --test-max-ms 4000 ${4:-}"
    tn_wait 20 "$1: no watcher" tn_watching
    TX=$(tn_newtx); ROOT=$(tn_root "$TX")
    tn_in "$1" "echo $1 > $E/$1"
    tn_wait 10 "$1: no change" grep -qx "$1" "$E/$1"
    [ -z "$3" ] || { sleep 0.3; tn_in "$1" "$3"; }
    tn_wait 20 "$1: no clock" grep -q '"type":"clock".*"source":"max"' "$STATE/tx/$TX/try.jsonl"
}
pid() { # N: the `sleep N` of the leg
    local p; p=$(pgrep -f "^sleep $1\$") || die "$L: sleep $1 does not run"; echo "$p"
}
confirm() { # WANT OUT OPTS...
    local rc=0 want=$1 out=$S/$2; shift 2
    tn_ssh "$HG_BIN confirm --state-dir $STATE $* $TX" > "$out" 2>&1 || rc=$?
    sed "s/^/$L: /" "$out"
    [ $rc = "$want" ] || bad "$L: confirm $*: exit $rc, want $want"
}
says() { grep -Eq "$2" "$S/$1" || bad "$1 does not say: $2"; }
undecided() { [ ! -e "$STATE/tx/$TX/decision" ] || bad "$L: decided"; kill -0 "$ROOT" 2> /dev/null || bad "$L: the shell was ended"; }
gone() { ! kill -0 "$1" 2> /dev/null || bad "$L: pid $1 still runs"; }
end() { # the leg is over: nothing rolled back
    [ "$(tn_rec "$TX" rolled_back)" = 0 ] || bad "$L: rolled back"
    tn_kill "$L"; tn_disarm
}
