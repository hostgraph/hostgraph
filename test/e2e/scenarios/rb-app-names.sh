# Files of the system with the name of deleted application data
# (docs/rollback.md -> Conflicts, the last copy). An image layer holds a whole
# system, so `rm -rf /var/lib/docker` (Docker's own instructions for removing
# it) deletes files of every name. Where the path itself says what the file is
# (`pathclass.isKnown`), it is no copy of one of them. By the binary (b),
# unattended (u), and by rollback.sh (s).
# 1. In /etc a changed and a new file of such a name: both go back, exit 0.
#    Below /usr/local the rule holds: a new file there stays, exit 3.
# 2. The session also installs a package (a layer has dpkg's status and the
#    package's info/*.list), and changes a file in /etc, the test user's
#    authorized_keys and crontab: all of it goes back, exit 0.
# 3. The same, and the test user's .profile, which nothing says is not
#    application data: by hand exit 3 and nothing changed; unattended and
#    with --skip-conflicts exit 4, everything back except .profile, which is
#    named; --force puts it back too.
source "$E2E/lib.sh"
setup rb-app-names
D=/var/lib/docker
L=/usr/local/hgt-an
U=hgtan H=/home/hgtan
CR=/var/spool/cron/crontabs
[ ! -e $D ] && [ ! -e $L ] && [ ! -e $H ] || die "$D, $L or $H exists"
! getent passwd $U > /dev/null || die "user $U exists"
pkg_setup
cp -a /etc/subuid- /etc/subgid- "$S/accounts/" # useradd writes these too
# The user goes before pkg_cleanup puts the account files back.
CLEANUP_HOOK="userdel $U > /dev/null 2>&1; $CLEANUP_HOOK; rm -rf $D $L $H; rm -f $CR/$U"
[ -d $CR ] || { mkdir -p $CR; CLEANUP_HOOK="$CLEANUP_HOOK; rmdir -p $CR 2> /dev/null"; }
useradd -M -d $H -s /bin/sh $U
mkdir -p $H/.ssh
session() { # SCRIPT
    hg -- bash -c "set -e; $1" > "$S/session.out" 2>&1 || { cat "$S/session.out"; die "$c: session failed"; }
    T=$(txdir)
}
roll() { # WANT ARGS...
    local want=$1 rc=0
    shift
    if [ "$how" = s ]; then sh "$T/rollback.sh" "$@" > "$S/rb.out" 2>&1 || rc=$?
    elif [ "$how" = u ]; then rb "$(basename "$T")" --unattended expired "$@" > "$S/rb.out" 2>&1 || rc=$?
    else rb "$(basename "$T")" "$@" > "$S/rb.out" 2>&1 || rc=$?; fi
    [ $rc = "$want" ] || { bad "$c: exit $rc, want $want"; grep -E 'CONFLICT|refus|package|dpkg' "$S/rb.out" | head -n 5 | cut -c1-250 || true; }
}
layer() {
    local l=$D/overlay2/l
    mkdir -p $D/containers/x $l/var/lib/dpkg/info $l/etc/nginx $l/root/.ssh $l$CR
    echo "127.0.0.1 c" | tee $D/containers/x/hosts > $D/containers/x/resolv.conf
    echo "server {}" > $l/etc/nginx/default.conf
    echo "Package: base" > $l/var/lib/dpkg/status
    echo / > $l/var/lib/dpkg/info/hostgraph-testpkg.list
    echo "# image" | tee $l/root/.profile $l/root/.ssh/authorized_keys > $l$CR/$U
}
person() { # the test user's files and the one in /etc, as before the session
    echo good | tee "$E/hosts" $H/.profile > $H/.ssh/authorized_keys
    echo "# good" > $CR/$U
    chown -R $U: $H
    chmod 600 $H/.ssh/authorized_keys $CR/$U
}
state() { # without .profile
    pkgstate
    stat -c '%n %a %U %s' "$E/hosts" $H/.ssh/authorized_keys $CR/$U
    cat "$E/hosts" $H/.ssh/authorized_keys $CR/$U
}
WORK="rm -rf $D; dpkg -i $PKGS/hostgraph-testpkg_1.0_all.deb; for f in $E/hosts $H/.ssh/authorized_keys $CR/$U; do echo '# changed' >> \$f; done"
for how in b u s; do
    c="1$how /etc"
    layer
    mkdir -p "$E/new"
    echo good > "$E/hosts"
    session "rm -rf $D; echo broken > $E/hosts; echo broken > $E/new/hosts; echo broken > $E/new/default.conf"
    roll 0
    [ "$(cat "$E/hosts") $(ls "$E/new" | wc -l)" = "good 0" ] || bad "$c: $(cat "$E/hosts"), left: $(ls "$E/new" | paste -sd ' ')"
    echo "$c: done"

    c="1$how /usr/local"
    layer
    mkdir -p $L
    session "cp $D/containers/x/hosts $L/hosts; rm -rf $D"
    roll $([ $how = u ] && echo 4 || echo 3)
    [ -f $L/hosts ] || bad "$c: the copy is gone"
    rm -rf $L
    echo "$c: done"

    c="2$how package, /etc, key, crontab"
    layer
    person
    state > "$S/before"
    session "$WORK"
    roll 0
    state | diff "$S/before" - > "$S/d" || { bad "$c: not as before"; head -n 5 "$S/d"; }
    dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
    echo "$c: done"

    c="3$how and .profile"
    layer
    person
    state > "$S/before"
    session "$WORK; echo '# changed' >> $H/.profile"
    if [ $how != u ]; then
        state > "$S/left"
        roll 3
        state | diff "$S/left" - > "$S/d" || { bad "$c, by hand: something changed"; head -n 5 "$S/d"; }
        grep -c "CONFLICT" "$S/rb.out" | grep -qx 1 || bad "$c, by hand: not one conflict: $(grep CONFLICT "$S/rb.out" | cut -c1-120 | head -n 4)"
        roll 4 --skip-conflicts
    else
        roll 4
    fi
    state | diff "$S/before" - > "$S/d" || { bad "$c, exit 4: not as before"; head -n 5 "$S/d"; }
    [ "$(tail -n 1 $H/.profile)" = "# changed" ] || bad "$c: .profile went back"
    grep -qF "$H/.profile" "$S/rb.out" || { bad "$c: .profile is not named"; tail -n 12 "$S/rb.out"; }
    if [ $how != u ]; then
        roll 0 --force
        [ "$(cat $H/.profile)" = good ] || bad "$c --force: .profile is not back"
    fi
    dpkg --purge hostgraph-testpkg > /dev/null 2>&1 || true
    echo "$c: done"
done
no_bad
