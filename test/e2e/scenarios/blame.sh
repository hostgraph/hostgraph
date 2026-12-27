# `hostgraph blame PATH`: the net change per step that `show` has, of one path,
# over every transaction, newest first (docs/events.md -> Derived views).
# 1. A creation, an edit, a mode, a rename of the file, of its directory, and
#    of a directory over an empty one; typed lines; a change outside the
#    session; a removal, its rollback, an edit after it.
# 2. PATH relative, through a linked directory, gone; names with a quote, a
#    backslash, a newline and bytes that are no UTF-8.
# 3. Two sessions at once: by the time of the change, not of the session.
# 4. A kernel parameter. 5. An expired `try`: its rollback has its row.
# 6. rollback.sh writes no events: no row, "not as left by".
# 7. A session that still runs. 8. THE INVARIANT: "no recorded change" only if
#    all was read; a damaged or missing file: named, exit 1; a user who may not
#    read: an error. 9. It takes no lock and writes nothing.
# timeout: 300
source "$E2E/lib.sh"
setup blame
EXPECT_EXTERNAL=1   # an outside change on purpose
shell_home
K=/proc/sys/vm/swappiness
O=$(cat $K)
NAMES=$S/names.sed
: > "$NAMES"
CLEANUP_HOOK='touch "$S/go" "$S/go2"; echo $O > $K; tn_disarm 2> /dev/null; wait'
tn_disarm() { :; }
named() { echo "s/$(basename "$(txdir)" | sed 's/.*-//')/$1/g" >> "$NAMES"; } # NAME: of the newest transaction
blame() { # PATH...: exit code RC, $S/out with times, users and ids as words
    RC=0
    TZ=UTC LC_ALL=C "$HG_BIN" blame --state-dir "$STATE" "$@" > "$S/raw" 2> "$S/err" || RC=$?
    sed -E 's/^20[0-9]{2}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} UTC  ([0-9a-f]{6})  [^ ]+  /\1  /; s/^20[^ ]+ [0-9:]+ UTC  /  /' "$S/raw" | sed -f "$NAMES" > "$S/out"
}
eq() { # WHAT RC < EXPECTED
    cat > "$S/want"
    [ $RC = "$2" ] || bad "$1: exit $RC, wanted $2: $(cat "$S/err")"
    diff "$S/want" "$S/out" > "$S/diff" || { bad "$1:"; cat "$S/diff"; }
}

# 1
D=$E/d
F=$E/e/g
mkdir "$D"
W="echo a > $D/f; sed -i s/a/b/ $D/f; chmod 600 $D/f; mv $D/f $D/g; mv $D $E/e; true"
hg -- bash -c "$W"; named ONE
one() {
    cat << END
ONE  its directory renamed from $D to $E/e by mv
    step 4: mv $D $E/e
ONE  renamed from $D/f to $D/g by mv
    step 3: mv $D/f $D/g
ONE  changed by chmod
    step 2: chmod 600 $D/f
ONE  changed by sed
    step 1: sed -i s/a/b/ $D/f
ONE  created by bash
    step 0: bash -c '$W'
END
}
blame "$F"
{ echo "$F"; one; echo "now: not compared, no end state in ONE"; } | eq "1 one session" 0
ptyrun << 'PY' > "$S/pty.out" 2>&1 || { tail -40 "$S/pty.out"; die "1: the shell"; }
p = begin()
p.expect(PROMPT)
run(p, f"echo c >> {E}/e/g")
p.line("exit 0")
assert p.wait() == 0
PY
named TWO
hg -- bash -c ": > $S/in; until [ -e $S/go ]; do sleep 0.1; done" &
until [ -e "$S/in" ]; do sleep 0.1; done
echo o >> "$F"; touch "$S/go"; wait; named OUT
hg -- rm "$F"; named THREE
blame "$F"
[ "$(tail -n 1 "$S/out")" = "now: as left by THREE" ] || bad "1 gone: $(tail -n 1 "$S/out")"
rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || die "1: rollback: $(cat "$S/rb.out")"
named FOUR
blame "$F"
R=$(sed -n '/outside the session/{n;p}' "$S/out")
all() {
    cat << END
FOUR  created
    rollback THREE
THREE  removed by rm
    step 0: rm $F
  OUT  modified outside the session
$R
TWO  changed by bash
    step 1: echo c >> $F
END
    one
}
[ -n "${R// /}" ] || bad "1: no reason for the change outside"
{ echo "$F"; all; echo "now: as left by FOUR"; } | eq "1 all" 0
echo later >> "$F"
blame "$F"
{ echo "$F"; all; echo "now: not as left by FOUR"; } | eq "1 edited after" 0
mkdir "$E/x" "$E/y"; echo a > "$E/x/f"
hg -- mv -T "$E/x" "$E/y"; named OVER
blame "$E/y/f"
eq "1 over an empty directory" 0 << END
$E/y/f
OVER  its directory renamed from $E/x to $E/y by mv
    step 0: mv -T $E/x $E/y
now: not compared, no end state in OVER
END
cp "$S/out" "$S/yf"
# A rollback renames a directory and removes it: that is no rename of what was in it.
hg -- sh -c "mkdir $E/n.new; mv $E/n.new $E/n; echo x > $E/n/f"; named MADE
rb "$(basename "$(txdir)")" > "$S/rb.out" 2>&1 || die "1: rollback: $(cat "$S/rb.out")"
named GONE
blame "$E/n/f"
eq "1 its directory gone" 0 << END
$E/n/f
GONE  removed
    rollback MADE
MADE  created by sh
    step 0: sh -c 'mkdir $E/n.new; mv $E/n.new $E/n; echo x > $E/n/f'
MADE  its directory renamed from $E/n.new to $E/n by mv
    step 2: mv $E/n.new $E/n
now: as left by GONE
END

# One process writes before and after another renames the directory.
W="mkdir $E/p; echo a > $E/p/f; mv $E/p $E/q; echo b >> $E/q/f; chmod 700 $E/q; true"
hg -- bash -c "$W"; named MIX
blame "$E/q/f"
eq "1 interleaved" 0 << END
$E/q/f
MIX  changed by bash
    step 0: bash -c '$W'
MIX  its directory renamed from $E/p to $E/q by mv
    step 2: mv $E/p $E/q
MIX  created by bash
    step 0: bash -c '$W'
now: as left by MIX
END

# 2
ln -s "$E/e" "$S/link"
blame "$F"; cp "$S/out" "$S/abs"
for p in "$S/link/g" "$E/none/../e/g" "$E//e/./g"; do
    blame "$p"; eq "2 $p" 0 < "$S/abs"
done
cd "$E/e"; for p in g ./g ../e/g; do blame "$p"; eq "2 $p" 0 < "$S/abs"; done; cd /
blame "$S/link"; [ "$(head -n 1 "$S/out")" = "$S/link" ] || bad "2: the last name was followed: $(head -n 1 "$S/out")"
blame /lib/systemd/system/hgt-none.service; [ "$(head -n 1 "$S/out")" = "$(realpath /lib)/systemd/system/hgt-none.service" ] || bad "2: /lib: $(head -n 1 "$S/out")"
rm "$E/y/f"; rmdir "$E/y"
blame "$E/y/f"; eq "2 directory gone" 0 < "$S/yf"
i=0
for n in "q\"'q" 'b\b' $'l\nl' $'u\xffu' 'é'; do
    i=$((i + 1))
    hg -- touch "$E/$n"; named "N$i"
    blame "$E/$n"
    grep -q "^N$i  created by touch\$" "$S/out" && [ "$(tail -n 1 "$S/out")" = "now: as left by N$i" ] && [ $RC = 0 ] || { bad "2 name $i:"; cat "$S/out" "$S/err"; }
    [ "$(wc -l < "$S/out")" = 4 ] || bad "2 name $i: $(wc -l < "$S/out") lines"
done

# 3. EARLY starts first and changes last.
hg -- bash -c ": > $S/in1; until [ -e $S/go1 ]; do sleep 0.1; done; echo early >> $E/two" & a=$!
until [ -e "$S/in1" ]; do sleep 0.1; done
named EARLY
hg -- bash -c "echo late > $E/two; : > $S/in3; until [ -e $S/go3 ]; do sleep 0.1; done" & b=$!
until [ -e "$S/in3" ]; do sleep 0.1; done
named LATE
sleep 0.1; touch "$S/go1"; wait $a; touch "$S/go3"; wait $b
blame "$E/two"
[ "$(grep -oE '^(EARLY|LATE)  (created|changed)' "$S/out" | paste -sd ,)" = "EARLY  changed,LATE  created" ] && [ "$(tail -n 1 "$S/out")" = "now: as left by EARLY" ] || { bad "3:"; cat "$S/out"; }

# 4 (The log has a key's value before its first write and at the end.)
hg -- bash -c "sh -c 'echo 17 > $K'; sh -c 'echo 18 > $K'; true"; named KEY
blame $K
key() {
    cat << END
$K
KEY  ? -> 18 by sh
    step 2: sh -c 'echo 18 > $K'
KEY  $O -> ? by sh
    step 1: sh -c 'echo 17 > $K'
END
}
{ key; echo "now: as left by KEY"; } | eq 4 0
echo 19 > $K
blame $K
{ key; echo "now: not as left by KEY"; } | eq "4 changed after" 0
echo "$O" > $K

# 5
if [ "$(cat /proc/1/comm)" = systemd ]; then
    source "$E2E/trynet.sh"
    tn_up 30
    echo orig > "$E/t"
    tn_ssh "$TN_TRY --state-dir $STATE --test-confirm-ms 4000 -- sh -c 'echo new > $E/t'" > "$S/try.out" 2>&1 || { cat "$S/try.out"; die "5: try"; }
    named TRY
    t=$(basename "$(txdir)")
    tn_wait 60 "5: not rolled back" grep -q '"type":"rolled_back"' "$STATE/tx/$t/try.jsonl"
    named BACK
    blame "$E/t"
    eq 5 0 << END
$E/t
BACK  changed
    rollback TRY
TRY  changed by sh
    step 0: sh -c 'echo new > $E/t'
now: as left by BACK
END
    tn_wait 10 "5: the marker stays" test ! -e "/var/lib/hostgraph/armed/$t"
fi

# 6
echo orig > "$E/s"
hg -- bash -c "echo new > $E/s"; named SH
sh "$(txdir)/rollback.sh" > "$S/sh.out" 2>&1 || die "6: rollback.sh: $(cat "$S/sh.out")"
blame "$E/s"
eq 6 0 << END
$E/s
SH  changed by bash
    step 0: bash -c 'echo new > $E/s'
now: not as left by SH
END

# 7
hg -- bash -c "echo r > $E/r; : > $S/in2; until [ -e $S/go2 ]; do sleep 0.1; done" &
until [ -e "$S/in2" ]; do sleep 0.1; done
named RUN
blame "$E/r"
grep -q "^RUN  created by bash" "$S/out" && [ "$(tail -n 1 "$S/out")" = "now: not compared, no end state in RUN" ] && [ $RC = 0 ] || { bad "7:"; cat "$S/out" "$S/err"; }
touch "$S/go2"; wait

# 9 (before 8 damages the state dir): a rollback's lock is held meanwhile.
fp() { find "$STATE" /var/lib/hostgraph -printf '%p %s %T@ %C@ %i\n' 2> /dev/null | sort | sha256sum; }
x=$(fp)
flock "$STATE/rollback.lock" env TZ=UTC timeout 20 "$HG_BIN" blame --state-dir "$STATE" "$F" > "$S/raw" || bad "9: exit $? while a rollback holds the lock"
[ "$x" = "$(fp)" ] || bad "9: the state dir changed"

# 8
N=$(ls "$STATE/tx" | wc -l)
blame "$E/never"
eq "8 nothing" 0 << END
$E/never
no recorded change in $N transactions
END
blame --state-dir "$S/none" "$E/never"
eq "8 no state dir" 0 << END
$E/never
no recorded change in 0 transactions
END
for how in meta line cut nometa nolog; do
    cp -a "$STATE" "$S/bad"
    t=$(ls -d "$S"/bad/tx/*-"$(sed -n 's/^s.\(.*\).TWO.g$/\1/p' "$NAMES")")
    case $how in
    meta) echo '{"v":1,' > "$t/meta.json" ;;
    line) sed -i '3s/.*/{"v":1,"se/' "$t/events.jsonl" ;;
    cut) truncate -s -5 "$t/events.jsonl" ;;
    nometa) rm "$t/meta.json" ;;
    nolog) rm "$t/events.jsonl" ;;
    esac
    blame --state-dir "$S/bad" "$E/never"
    eq "8 $how" 1 << END
$E/never
not everything was read: 1 of $N transactions (above) could not be, or not whole
END
    grep -q "$(basename "$t")" "$S/err" || bad "8 $how: not named: $(cat "$S/err")"
    blame --state-dir "$S/bad" "$F"
    [ $RC = 1 ] && grep -q "^FOUR  created" "$S/out" && [ "$(tail -n 1 "$S/out" | cut -d: -f1)" = "not everything was read" ] || { bad "8 $how, with rows: exit $RC"; cat "$S/out"; }
    rm -rf "$S/bad"
done
for x in "" "--json $F" "--all $F" "--sysctl $K" "$F $F"; do
    blame $x
    [ $RC = 2 ] || bad "8: blame $x: exit $RC, wanted 2"
done
install -m 755 "$HG_BIN" "$S/hostgraph"
chmod 755 "$S"
RC=0; setpriv --reuid 65534 --regid 65534 --clear-groups "$S/hostgraph" blame --state-dir "$STATE" /etc/passwd > "$S/out" 2>&1 || RC=$?
[ $RC = 1 ] && grep -q "cannot read" "$S/out" && ! grep -q "no recorded change" "$S/out" || { bad "8 a user: exit $RC"; cat "$S/out"; }
no_bad
echo "blame: ok"
