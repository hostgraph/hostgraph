# What the session changed and the rollback cannot look at is not "nothing to do": it is
# named, and the exit is not 0; what it can look at goes back. By the binary, by hand and
# unattended, and by rollback.sh.
# 1. the network: a tool that fails or is gone (nft), in a private network namespace
# 2. a unit, where `systemctl list-units` fails (a fake one in a private mount namespace)
# 3. a file on a filesystem that answers every look with EIO (XFS that shut itself down):
#    a conflict that --force does not run
# A tool that fails for what the session did not change is no exception.
source "$E2E/lib.sh"
setup rb-not-looked
U=hgt-notlooked-$$.service D=/etc/systemd/system
XFS=$([ -d /sys/module/xfs ] && echo 1 || true)
clean() {
    umount -l "$S/m" 2> /dev/null || true
    # (Its kernel parameters come with the module.)
    [ -n "$XFS" ] || { umount -l "$S/m" 2> /dev/null; for _ in 1 2 3 4 5; do modprobe -r xfs 2> /dev/null && break; sleep 0.5; done; } || true
    systemctl stop $U 2> /dev/null || true
    rm -f $D/multi-user.target.wants/$U $D/$U; systemctl daemon-reload
}
CLEANUP_HOOK=clean
want() { # WHAT EXIT LINE-WITH
    [ $rc = "$2" ] && grep -qF -- "$3" "$S/out" || { bad "$1: exit $rc, want $2 and a line with \"$3\""; tail -n 6 "$S/out" | cut -c1-200; }
}
run() { rc=0; "$@" > "$S/out" 2>&1 || rc=$?; }

# --- 1. the network
mkdir "$S/bin"; printf '#!/bin/sh\nexit 1\n' > "$S/bin/fails"; chmod 755 "$S/bin/fails"
cat > "$S/net.sh" <<'X'
ip link set lo up
rules() { nft list table inet hgt 2> /dev/null; }
cd "$S"
session() {
    nft delete table inet hgt 2> /dev/null; rm -f bin/nft; echo old > k
    $HG_BIN trace --state-dir "$STATE" --risk-zone none -- sh -c 'echo new > k; nft add table inet hgt; nft "add chain inet hgt c { type filter hook input priority 0; policy drop; }"' > /dev/null 2>&1 || echo "the session failed"
    T=$(ls -t "$STATE/tx" | head -n 1); ln -sf fails bin/nft
}
session
rc=0; PATH=$S/bin:$PATH sh "$STATE/tx/$T/rollback.sh" > net.sh.stop 2>&1 || rc=$?; echo "sh-stop $rc $(cat k)"
rc=0; PATH=$S/bin:$PATH sh "$STATE/tx/$T/rollback.sh" --skip-conflicts > net.sh.out 2>&1 || rc=$?; echo "sh $rc $(cat k)"
session
rc=0; PATH=$S/bin:$PATH $HG_BIN rollback "$T" --state-dir "$STATE" --unattended expired > net.bin.out 2>&1 || rc=$?; echo "bin $rc $(cat k)"
rules > /dev/null && echo "the table is there"
# Again, with nft: all goes back.
rc=0; $HG_BIN rollback "$T" --state-dir "$STATE" > net.again.out 2>&1 || rc=$?; echo "again $rc"
rules > /dev/null || echo "the table is gone"
# ipset fails: nothing of the session's is in it.
$HG_BIN trace --state-dir "$STATE" --risk-zone none -- nft add table inet hgt > /dev/null 2>&1
T=$(ls -t "$STATE/tx" | head -n 1); rm bin/nft; ln -sf fails bin/ipset
rc=0; PATH=$S/bin:$PATH $HG_BIN rollback "$T" --state-dir "$STATE" > net.other.out 2>&1 || rc=$?; echo "other $rc"
X
if command -v nft > /dev/null; then
    export S STATE
    unshare -n bash "$S/net.sh" > "$S/net.out"; cat "$S/net.out"
    l() { grep -qx -- "$1" "$S/net.out" || { bad "network: want \"$1\""; tail -n 8 "$S/$2" | cut -c1-200; }; }
    l "sh-stop 3 new" net.sh.stop; l "sh 4 old" net.sh.out; l "bin 4 old" net.bin.out
    l "the table is there" net.bin.out; l "again 0" net.again.out; l "the table is gone" net.again.out; l "other 0" net.other.out
    grep -q "inet hgt.*cannot be read" "$S/net.sh.stop" && grep -q "inet hgt.*cannot be read" "$S/net.sh.out" && grep -q "inet hgt.*cannot be read" "$S/net.bin.out" ||
        bad "network: the table is not named"
else echo "(no nft here)"; fi

# --- 2. a unit
printf '[Service]\nExecStart=/bin/sleep 300\n[Install]\nWantedBy=multi-user.target\n' > $D/$U
systemctl daemon-reload; systemctl enable --now $U 2> /dev/null
echo old > "$S/k"
(cd "$S"; hg --risk-zone none -- sh -c "echo new > k; systemctl disable --now $U") > "$S/session" 2>&1 || die "session: $(cat "$S/session")"
TX=$(hg_newtx)
cp -L "$(command -v systemctl)" "$S/real"
printf '#!/bin/sh\ncase " $* " in *" list-units "*) echo "Failed to list units: Connection timed out" >&2; exit 1 ;; esac\nexec %s/real "$@"\n' "$S" > "$S/fake"
chmod 755 "$S/fake"
run unshare -m sh -c 'mount --make-rprivate /; mount --bind "$0" "$(readlink -f "$(command -v systemctl)")"; exec "$@"' "$S/fake" "$HG_BIN" rollback "$TX" --state-dir "$STATE"
want "a unit that cannot be looked at" 4 "$U"
[ "$(cat "$S/k")" = old ] || bad "units: the file did not go back"
run rb "$TX"; want "the same, looked at" 0 "$U"
[ "$(systemctl is-enabled $U) $(systemctl is-active $U)" = "enabled active" ] || bad "units: $(systemctl is-enabled $U) $(systemctl is-active $U)"

# --- 3. a file
mkdir "$S/m"; truncate -s 400M "$S/img"
if mkfs.xfs -q "$S/img" 2> /dev/null && mount -o loop "$S/img" "$S/m" 2> /dev/null; then
    mkdir "$S/m/d"; echo old > "$S/k"; sync -f "$S/m"
    (cd "$S"; hg --risk-zone none -- sh -c "echo made > m/d/new; mkdir m/d/dir; echo new > k") > "$S/session" 2>&1 || die "session: $(cat "$S/session")"
    TX=$(hg_newtx); sync -f "$S/m"
    python3 -c 'import fcntl,os,struct,sys; fcntl.ioctl(os.open(sys.argv[1], os.O_RDONLY), 0x8004587d, struct.pack("I", 1))' "$S/m"
    for o in "" --force; do
        run sh "$STATE/tx/$TX/rollback.sh" $o
        [ "$o" = --force ] && w=4 || w=3
        want "rollback.sh $o, EIO" $w "m/d/new"; grep -q "cannot examine" "$S/out" || bad "rollback.sh $o: not said why"
    done
    [ "$(cat "$S/k")" = old ] || bad "rollback.sh --force: the other file did not go back"
    umount "$S/m"; mount -o loop "$S/img" "$S/m"
    run sh "$STATE/tx/$TX/rollback.sh"; want "rollback.sh, mounted again" 0 ""
    [ -z "$(ls "$S/m/d")" ] || bad "mounted again: $(ls "$S/m/d") is still there"
else echo "(no XFS here)"; fi
no_bad
echo "rb-not-looked ok"
