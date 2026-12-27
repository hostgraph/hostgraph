# Rollback cases, one session per op and variant (rb-ops, rb-script). The
# sourcing scenario sets D (the tree) and defines case_ CMD: build the tree
# with base, run CMD in a session, roll it back, compare.
base() {
    chattr -R -i -a "$D" 2>/dev/null || true
    rm -rf "$D"
    mkdir -p "$D/sub" "$D/empty"
    printf 'one\n' > "$D/f"
    printf 'two\n' > "$D/g"
    printf 's\n' > "$D/sub/x"
    mkfifo "$D/fifo"
    ln -s f "$D/lnk"
    python3 -c "import os; os.setxattr('$D/f', 'user.a', b'1')"
    touch -h -d '2021-01-02 03:04:05.5' "$D"/* "$D/sub/x"
}
case_ "printf more >> $D/f"
case_ "printf new > $D/f"
case_ "truncate -s 1 $D/f"
case_ "printf x > $D/new"
case_ "rm $D/f"
case_ "mv $D/f $D/h"
case_ "mv $D/f $D/g"
case_ "printf n > $D/n; mv $D/f $D/n"
case_ "printf t > $D/t; mv $D/t $D/f"
case_ "$H rename-exchange $D/f $D/g"
case_ "$H rename-exchange $D/f $D/sub"
case_ "mkdir $D/d2; rmdir $D/empty"
case_ "chmod 4755 $D/f; chown 1000:1000 $D/g"
case_ "ln $D/f $D/hard; ln -s g $D/s2"
case_ "python3 -c \"import os; os.setxattr('$D/f', 'user.b', b'x'); os.removexattr('$D/f', 'user.a')\""
case_ "chattr +i $D/f; chattr +a $D/g"
case_ "touch -d 2000-01-01 $D/f; touch -h -d 2000-01-01 $D/lnk"
case_ "mkfifo $D/p2; rm $D/fifo"
case_ "$H tmpfile-link $D $D/tl content empty"
case_ "sed -i s/one/uno/ $D/f"
case_ "mkdir $D/pkg.dpkg-new; printf p > $D/pkg.dpkg-new/x; mv $D/pkg.dpkg-new $D/pkg; printf n > $D/f.dpkg-new; mv $D/f.dpkg-new $D/f"
case_ "mkdir $D/e.new; mv -T $D/e.new $D/empty"
case_ "mv $D/sub $D/sub2; printf y >> $D/sub2/x; mkdir $D/sub2/n"
case_ "rm -r $D/sub $D/empty"
case_ "ln -sfn g $D/lnk"
case_ "rm $D/f; printf again > $D/f"
case_ "chmod 700 $D/sub; mv $D/sub/x $D/x; rm -r $D/sub; mv $D/x $D/sub"
# Writes through a new hard link name of a pre-session file: the write
# saves the original.
case_ "ln $D/f $D/hard; printf more >> $D/hard"
# dpkg's status rotation: unlink f-old, link f f-old, new file renamed over
# f (the original lives on as f-old until rollback).
case_ "rm $D/g; ln $D/f $D/g; printf n > $D/f.new; mv $D/f.new $D/f"
# debconf's rotation, twice: f -> g (over g), f.new -> f, then again.
case_ "printf y >> $D/f; mv $D/f $D/g; printf n > $D/f.new; mv $D/f.new $D/f; printf z >> $D/f; mv $D/f $D/g; printf m > $D/f.new; mv $D/f.new $D/f"
# ... twice in one session (apt: one rotation per dpkg run): the original
# goes back twice (at g, then at f); the copy at g must go again.
case_ "rm $D/g; ln $D/f $D/g; printf n > $D/f.new; mv $D/f.new $D/f; rm $D/g; ln $D/f $D/g; printf m > $D/f.new; mv $D/f.new $D/f"
# Symlinks whose target is not on the link's filesystem or does not exist:
# their identity's mount is the link's own (uutils' stat prints the
# target's for %m, nothing for a dangling link).
case_ "ln -s /nonexistent/hg-dangling $D/dang; ln -s /run $D/torun"
case_ "ln -sfn /run $D/lnk"
case_ "ln -s f $D/s3; rm $D/f"
# `cp -a`, `tar -x` and `rsync -a` onto an existing directory: a file in it,
# its own mode and its own time (a rsync that writes a temp name, renamed).
O="mkdir $S/o; printf new > $S/o/f; printf n > $S/o/n; chmod 750 $S/o; touch -d 2001-02-03 $S/o"
case_ "$O; cp -a $S/o/. $D/; rm -r $S/o"
case_ "$O; rm $S/o/n; cp -a $S/o/. $D/; rm -r $S/o"
case_ "$O; tar -C $S/o -c . | tar -C $D -x; rm -r $S/o"
case_ "$O; cp $S/o/f $D/.f.x; mv $D/.f.x $D/f; chmod 750 $D; touch -r $S/o $D; rm -r $S/o"
