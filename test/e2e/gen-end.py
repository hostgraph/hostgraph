#!/usr/bin/env python3
"""Random sequences against the rules of the session's end
(docs/rollback.md -> The session's end, the table).

A sequence: a session writes files, a kernel parameter and a link's MTU
(the last two in a private network namespace); what it leaves running
writes, through a file it holds open or by a new open; somebody else
edits; the leftover ends or is stopped; the supervisor is killed;
rollbacks refuse, are interrupted, skip conflicts; a later boot is
simulated; by the binary or rollback.sh, full or --to 1. After each run:

  P1  an edit by somebody else, made after the session had ended for that
      object (L where nothing left running could reach it, else its end),
      survives everything but --force
  P2  with L or `final` events, what only the session changed is never a
      conflict
  P3  the same object gets the same verdict from every later run
  P4  the dry run and the real run agree, except where the dry run says
      provisional
  P5  --force puts everything back

  gen-end.py --bin HOSTGRAPH --dir DIR [--seed N] [--count N] [--jobs N] [-v]

Sequence K of seed N is `--seed N+K --count 1`. Exit 1: a violation.
"""
import argparse, ctypes, datetime, json, os, random, re, shutil, signal, subprocess, sys, threading, time

TTL = "/proc/sys/net/ipv4/ip_default_ttl"
LIBC = ctypes.CDLL(None, use_errno=True)
CLONE_NEWTIME, CLONE_NEWNS = 0x80, 0x20000
MS_BIND, MS_REC, MS_PRIVATE = 4096, 16384, 1 << 18


class Violation(Exception):
    pass


class NotReady(Exception):
    pass


def ts_ns(ts):
    """An event's `ts` (UTC, milliseconds) in ns."""
    d = datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc)
    return int(d.timestamp()) * 10 ** 9 + d.microsecond * 1000


def uptime():
    return int(float(open("/proc/uptime").read().split()[0]))


def later_boot(boot_id, start):
    """preexec: a boot that began at uptime `start` (a time namespace,
    another boot id, a journal that names the kernel's own boot as the one
    before it, as laterboot.py)."""
    real, fake = shutil.which("journalctl"), boot_id + ".journalctl"
    if real and not os.path.exists(fake):
        prev = open("/proc/sys/kernel/random/boot_id").read().strip().replace("-", "")
        with open("%s.%d" % (fake, threading.get_ident()), "w") as f:
            f.write("#!/bin/sh\n[ \"$1 $2\" = '-b -1' ] && printf '__CURSOR=x\\n_BOOT_ID=%s\\n\\n'\n" % prev)
        os.chmod(f.name, 0o755)
        os.rename(f.name, fake)

    def f():
        if LIBC.unshare(CLONE_NEWTIME | CLONE_NEWNS):
            os._exit(125)
        with open("/proc/self/timens_offsets", "w") as o:
            o.write("boottime -%d 0" % start)
        LIBC.mount(b"none", b"/", None, MS_REC | MS_PRIVATE, None)
        if LIBC.mount(boot_id.encode(), b"/proc/sys/kernel/random/boot_id", None, MS_BIND, None):
            os._exit(125)
        if real and LIBC.mount(fake.encode(), os.path.realpath(real).encode(), None, MS_BIND, None):
            os._exit(125)
        # The offset holds for children only.
        pid = os.fork()
        if pid:
            st = os.waitpid(pid, 0)[1]
            os._exit(os.waitstatus_to_exitcode(st) if os.waitstatus_to_exitcode(st) >= 0 else 128 - os.waitstatus_to_exitcode(st))
    return f


class Obj:
    """What is true of one object."""

    def __init__(o, name, kind):
        o.name, o.kind = name, kind      # kind: file, new, ttl, mtu
        o.names = [name]                 # where it may be found
        o.orig = o.cp = o.sess = None    # before, at the checkpoint, the session's
        o.touched = False                # by the session
        o.in2 = False                    # changed after the checkpoint
        o.held = False                   # open for writing in the leftover
        o.reached = False                # written by the leftover after L
        o.late_held = False              # through the file it held
        o.edit = None                    # somebody else's last content
        o.edit_ok = False                # ... made after the session's end for it, if unreachable
        o.edit_end = False               # ... made after the session's end
        o.edited = False                 # by somebody else, ever
        o.verdict = None                 # of the last run: conflict, todo
        o.back = False                   # a finished rollback put it back
        o.wrote = False                  # the session changed its content
        o.foreign = False                # the object there now is somebody else's own
        o.mixed = False                  # the leftover wrote over somebody's edit
        o.replaced = False               # ... which replaced what the leftover holds
        o.edit_after_rb = o.boot_edit = False
        o.at_last = False                # row 5: its ctime is in the clock window of the last event
        o.slow = False                   # the session's command writes it through one open file for a while
        o.late = False                   # changed by the session after that window (rows 3b, 5): so, or
                                         # by the write under way when the supervisor died


class Seq:
    def __init__(q, a, seed, ns):
        q.a, q.seed, q.ns = a, seed, ns
        q.r = random.Random(seed)
        q.d = "%s/q%d" % (a.dir, seed)
        q.log = []
        q.sup = q.left_pid = None
        q.L = q.final = q.ended = q.later = q.stopped = False
        q.no_l = False                   # the supervisor died before L
        q.boot_end = False               # E is the later boot's start
        q.t_dead = None
        q.state = q.d + "/state"
        q.no_id = False                  # n0's identity is not in the log
        q.pid_at_last = False            # as Obj.at_last, for left.pid

    # ---------------------------------------------------------- helpers
    def say(q, s):
        q.log.append("%6.2f %s" % (time.time() - q.t0, s))

    def nsrun(q, argv, **kw):
        return subprocess.run(["nsenter", "--net=/run/netns/" + q.ns] + argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw)

    def read(q, o):
        if o.kind == "ttl":
            return q.nsrun(["cat", TTL]).stdout.decode().strip()
        if o.kind == "mtu":
            m = re.search(r" mtu (\d+) ", q.nsrun(["ip", "-o", "link", "show", "dev", "hgg0"]).stdout.decode())
            return m.group(1) if m else None
        for n in o.names:
            try:
                return open("%s/t/%s" % (q.d, n)).read()
            except FileNotFoundError:
                pass
        return None

    def theirs(q, o):
        """Somebody's edit, if it is at any of the object's names (the
        original may be back at another), else what is there."""
        if o.kind in ("ttl", "mtu") or o.edit is None:
            return q.read(o)
        for n in o.names:
            try:
                if open("%s/t/%s" % (q.d, n)).read() == o.edit:
                    return o.edit
            except FileNotFoundError:
                pass
        return q.read(o)

    def path(q, o):
        for n in o.names:
            if os.path.exists("%s/t/%s" % (q.d, n)):
                return "%s/t/%s" % (q.d, n)
        return "%s/t/%s" % (q.d, o.names[-1])

    def wait(q, what, f, s=20):
        end = time.time() + s
        while time.time() < end:
            if f():
                return
            time.sleep(0.02)
        raise NotReady(what)

    # ---------------------------------------------------------- session
    def session(q):
        r = q.r
        os.makedirs(q.d + "/t")
        q.objs = [Obj("f%d" % i, "file") for i in range(4)] + [Obj("n0", "new"), Obj("ttl", "ttl"), Obj("mtu", "mtu")]
        for o in q.objs[:4]:
            o.orig = "orig %s\n" % o.name
            open(q.d + "/t/" + o.name, "w").write(o.orig)
        q.nsrun(["sh", "-c", "echo 64 > %s; ip link del hgg0 2>/dev/null; ip link add hgg0 type dummy; ip link set hgg0 mtu 1500" % TTL])
        q.objs[5].orig, q.objs[6].orig = "64", "1500"
        q.has_cp = r.random() < 0.4
        cmds = []
        for half in (0, 1) if q.has_cp else (0,):
            if half:
                for o in q.objs:
                    o.cp = o.sess if o.touched else o.orig
                cmds.append("%s checkpoint one > /dev/null" % q.a.bin)
            for o in q.objs:
                if r.random() < (0.45 if q.has_cp else 0.6):
                    cmds += q.op(o, half)
        if not any(o.touched for o in q.objs):
            cmds += q.op(q.objs[0], 1 if q.has_cp else 0)
        # The last command may write through one open file for a while: its
        # open is the session's last event.
        slow = [o for o in q.objs[:4] if o.touched and len(o.names) == 1]
        if slow and r.random() < 0.3:
            o = r.choice(slow)
            o.slow = True
            o.sess = "slow\nslow2\n"
            o.in2 = o.wrote = True
            cmds.append("exec 7> %s/t/%s; echo slow >&7; read -t 0.4 x < /dev/zero 2>/dev/null; sleep 0.4; echo slow2 >&7; exec 7>&-" % (q.d, o.names[-1]))
            cmds[-1] = cmds[-1].replace("read -t 0.4 x < /dev/zero 2>/dev/null; ", "")
        q.leftover = r.random() < 0.85
        lead = ""
        if q.leftover:
            q.trap = r.random() < 0.3
            # Not one the last command, after the leftover's start, replaces.
            held = [o for o in q.objs[:4] if r.random() < 0.3 and not (o.touched and len(o.names) > 1) and not cmds[-1].startswith("mv %s/t/%s.tmp " % (q.d, o.name))]
            opens = ""
            q.fds = {}
            for i, o in enumerate(held[:2]):
                o.held, q.fds[o.name] = True, i + 3
                opens += "exec %d>> %s/t/%s\n" % (i + 3, q.d, o.names[-1])
                o.touched = True
                if q.has_cp:
                    o.in2 = True
                if o.sess is None:
                    o.sess = o.orig
            os.mkfifo(q.d + "/ctl")
            tr = ""
            if q.trap and q.fds:
                o = held[0]
                tr = "trap 'echo term >&%d; exit 0' TERM\n" % q.fds[o.name]
                q.term_obj = o
            else:
                q.term_obj = None
            # exec: no write by it outside these commands.
            open(q.d + "/left.sh", "w").write(opens + tr + """echo $$ > %s/left.pid
while :; do
    read -r c x y || continue
    case $c in
    w) echo late >> "$x" ;;
    s) echo "$x" > "$y" ;;
    m) ip link set hgg0 mtu "$x" ;;
    h) eval "echo held >&$x" ;;
    q) exit 0 ;;
    esac
done < %s/ctl
""" % (q.d, q.d))
            lead = "sh %s/left.sh > /dev/null 2>&1 &\nwhile [ ! -s %s/left.pid ]; do sleep 0.02; done\n" % (q.d, q.d)
        open(q.d + "/cmd.sh", "w").write("\n".join(cmds[:-1] + [lead] + cmds[-1:]) + "\nexit 0\n")
        q.say("session: " + " ; ".join(c.replace(q.d + "/t/", "") for c in cmds) + (" ; leftover holds %s%s" % (sorted(q.fds), " (writes on TERM)" if q.term_obj else "") if q.leftover else ""))
        zone = [] if q.a.no_zone_opt else ["--risk-zone", "none"]
        q.out = open(q.d + "/trace.out", "w")
        q.sup = subprocess.Popen(["nsenter", "--net=/run/netns/" + q.ns, q.a.bin, "trace", "--state-dir", q.state] + zone + ["--", "sh", q.d + "/cmd.sh"], stdout=q.out, stderr=q.out, stdin=subprocess.DEVNULL, start_new_session=True)
        if q.leftover:
            q.wait("the fifo", lambda: os.path.exists(q.d + "/left.pid") and os.path.getsize(q.d + "/left.pid") > 0)
            q.left_pid = int(open(q.d + "/left.pid").read())
            q.ctl = open(q.d + "/ctl", "w")
        q.tx = None

        def tx():
            for t in os.listdir(q.state + "/tx") if os.path.isdir(q.state + "/tx") else []:
                if not t.startswith(".") and os.path.exists("%s/tx/%s/meta.json" % (q.state, t)):
                    q.tx = t
            return q.tx
        q.wait("the transaction", tx)
        if q.leftover and r.random() < 0.12:
            # The supervisor dies before L.
            q.wait("the command's end", lambda: "leftover_pids" in q.meta() or q.root_gone())
            if "leftover_pids" not in q.meta():
                q.kill_sup()
                q.no_l = True
                return
        if q.leftover:
            q.wait("L", lambda: "leftover_pids" in q.meta())
            q.L = True
        else:
            q.sup.wait(20)
            q.final = q.ended = True
        q.say("the session's command has ended (%s)" % ("L" if q.L else "final events"))
        for o in q.objs:
            q.check_is(o, o.sess if o.touched else o.orig)

    def op(q, o, half):
        r, p = q.r, "%s/t/%s" % (q.d, o.names[-1])
        o.touched = True
        o.in2 = o.in2 or bool(half)
        v = "session%d %s" % (half, o.name)
        if o.kind == "ttl":
            o.sess = str(70 + half)
            return ["echo %s > %s" % (o.sess, TTL)]
        if o.kind == "mtu":
            o.sess = str(1400 + half)
            return ["ip link set hgg0 mtu " + o.sess]
        k = r.choice(["w", "r", "w", "n", "m"]) if o.kind == "file" else "w"
        if k == "m" and o.sess is None:
            o.sess = o.orig
            return ["chmod 600 " + p]
        if k == "n" and len(o.names) == 1:
            new = "g" + o.name
            o.names.append(new)
            c = ["mv %s %s/t/%s" % (p, q.d, new)]
            o.sess = o.sess or o.orig
            if r.random() < 0.6:
                o.sess = v + "\n"
                o.wrote = True
                c.append("echo '%s' > %s/t/%s" % (v, q.d, new))
            return c
        o.sess = v + "\n"
        o.wrote = True
        if k == "r":
            return ["echo '%s' > %s.tmp" % (v, p), "mv %s.tmp %s" % (p, p)]
        return ["echo '%s' > %s" % (v, p)]

    def meta(q):
        try:
            return json.load(open("%s/tx/%s/meta.json" % (q.state, q.tx)))
        except (OSError, ValueError):
            return {}

    def root_gone(q):
        try:
            pids = open("/sys/fs/cgroup/hostgraph/%s/cgroup.procs" % q.tx).read().split()
        except OSError:
            return True
        return pids == [str(q.left_pid)]

    def check_is(q, o, want):
        got = q.read(o)
        if got != want:
            raise NotReady("%s is %r, the generator expected %r" % (o.name, got, want))

    # ---------------------------------------------------------- events
    def alive(q):
        if not q.left_pid:
            return False
        try:
            os.kill(q.left_pid, 0)
            return open("/proc/%d/stat" % q.left_pid).read().rsplit(")", 1)[1].split()[0] != "Z"
        except OSError:
            return False

    def kill_sup(q):
        pid = q.meta().get("supervisor", {}).get("pid") or q.meta().get("supervisor_pid") or q.sup.pid
        os.kill(int(pid), signal.SIGKILL)
        q.sup.wait(20)
        q.sup_dead = True
        q.say("the supervisor is killed")
        # Row 5: the session's last event, and what changed within the
        # clock window of it (three coarse ticks and the log's millisecond,
        # as exec.zig ctimeWindow), computed from the log and the files.
        lines = open("%s/tx/%s/events.jsonl" % (q.state, q.tx)).read().split("\n")[:-1]
        last = max(ts_ns(json.loads(l)["ts"]) for l in lines)
        window = 3 * q.meta()["clock"]["coarse_res_ns"] + 1000000

        # The write that was under way when the supervisor died: the object
        # of the last event. Its sync lies between the event's time and the
        # write, and can take longer than the window (8 ms seen).
        killed = time.time_ns()
        ev = json.loads(lines[-1])
        own = [x for x in (ev.get("path"), ev.get("to")) if x]

        def after_last(p):
            try:
                return os.stat(p).st_ctime_ns - last
            except OSError:
                return None
        for o in q.objs:
            d = after_last(q.path(o)) if o.kind in ("file", "new") else None
            o.at_last = d is not None and abs(d) <= window
            o.late = d is not None and d > window and (o.slow or q.path(o) in own and d <= killed - last)
        d = after_last(q.d + "/left.pid")
        q.pid_at_last = d is not None and abs(d) <= window
        q.say("the last event: at its time changed: %s; after it: %s" % (" ".join([o.name for o in q.objs if o.at_last] + ["left.pid"] * q.pid_at_last) or "nothing", " ".join(o.name for o in q.objs if o.late) or "nothing"))
        # A create whose identity died with it: left where it is.
        ev = [json.loads(l) for l in open("%s/tx/%s/events.jsonl" % (q.state, q.tx)) if l.endswith("\n")]
        made = {e["seq"] for e in ev if e["op"] == "create" and e["path"].endswith("/t/n0")}
        q.no_id = bool(made - {e["of"] for e in ev if e["op"] == "identity" and e.get("id")}) or not made
        time.sleep(0.05)

    def edit(q):
        r = q.r
        o = r.choice([o for o in q.objs if o.touched] if r.random() < 0.85 else q.objs)
        time.sleep(0.12)
        if o.kind == "ttl":
            o.edit = str(r.randrange(100, 200))
            q.nsrun(["sh", "-c", "echo %s > %s" % (o.edit, TTL)])
        elif o.kind == "mtu":
            o.edit = str(r.randrange(1300, 1390))
            q.nsrun(["ip", "link", "set", "hgg0", "mtu", o.edit])
        else:
            p = q.path(o)
            o.edit = "admin %d\n" % r.randrange(10 ** 6)
            if not os.path.exists(p):
                o.foreign = True  # a file the session made (gone again), made by somebody
            if r.random() < 0.5 and os.path.exists(p):
                open(p + ".adm", "w").write(o.edit)
                os.rename(p + ".adm", p)
                # Another inode: what the leftover holds is not it.
                o.replaced = True
                o.foreign = o.foreign or o.kind == "new"
            else:
                open(p, "w").write(o.edit)
        o.edited = True
        o.edit_ok = True
        o.edit_end = q.ended
        o.boot_edit = q.later
        o.verdict = None
        q.say("somebody edits %s%s" % (o.name, " (after the end)" if q.ended else ""))
        time.sleep(0.05)

    def left_write(q):
        r = q.r
        sup = not getattr(q, "sup_dead", False)
        held = [o for o in q.objs if o.held and not o.replaced]
        c = [("h", o) for o in held] + ([("w", o) for o in q.objs] if sup else [])
        if not c:
            return
        k, o = r.choice(c)
        time.sleep(0.12)
        was = q.read(o)
        if k == "h":
            q.ctl.write("h %d\n" % q.fds[o.name])
        elif o.kind == "ttl":
            q.ctl.write("s %d %s\n" % (80 + r.randrange(9), TTL))
        elif o.kind == "mtu":
            q.ctl.write("m %d\n" % (1450 + r.randrange(9)))
        else:
            q.ctl.write("w %s\n" % q.path(o))
        q.ctl.flush()
        try:
            q.wait("the leftover's write", lambda: q.read(o) != was, 3)
        except NotReady:
            if o.kind in ("ttl", "mtu"):
                return  # the same value
            raise
        o.sess = q.read(o)
        o.touched = o.in2 = True
        o.reached = o.wrote = True
        o.late_held = o.late_held or k == "h"
        if o.edited:
            o.mixed = True
        o.verdict = None
        q.say("the leftover writes %s (%s)" % (o.name, "held open" if k == "h" else "a new open"))

    def left_ends(q):
        q.ctl.write("q\n")
        q.ctl.flush()
        q.wait("the leftover's end", lambda: not q.alive())
        q.say("the leftover ends")
        q.after_left()

    def after_left(q):
        q.left_pid = None
        if not getattr(q, "sup_dead", False):
            q.sup.wait(30)
            q.final = True
        q.ended = True
        time.sleep(0.05)

    # ---------------------------------------------------------- rollbacks
    def reachable(q, o):
        return o.held or o.reached

    def must_survive(q, o):
        """P1: is somebody's edit one that only --force may overwrite?"""
        if not o.edited or o.mixed or o.edit is None:
            return False
        if o.back:
            return o.edit_after_rb
        if q.no_l:
            # Row 3b, 5: clearly after the last event; what the leftover
            # may still have written is judged at the stop.
            # The first run in a later boot: E is that boot's start (row 6).
            return not o.held and o.kind == "file" and (o.boot_edit or not q.boot_end)
        if not q.reachable(o):
            return o.kind in ("file", "new") or not q.later
        # Reachable: the session ended for it at its `final` event or E.
        if not o.edit_end or o.kind in ("ttl", "mtu") and q.later:
            return False
        if q.final or q.stopped:
            return True
        return o.boot_edit if q.boot_end else True

    def forced_back(q, o):
        """P5: does --force put it back? Not somebody's own object at the
        name of one the session made, nor what no step covers any more
        (put back before the edit), nor the content of a file the session
        only renamed or chmodded, nor a create whose identity died with
        the supervisor."""
        if o.foreign or o.mixed or o.back and o.edited:
            return False
        if o.edited and not o.wrote and o.kind == "file":
            return False
        if o.replaced and len(o.names) > 1:
            return False  # not found where the session left it
        if o.kind == "new" and (q.no_id or q.to1_sh and o.cp is not None) or q.to1_sh and len(o.names) > 1:
            return False  # rollback.sh --to 1 leaves no record of its copy
        if o.kind == "mtu" and q.by == "sh" and not q.final and not q.stopped and (q.no_l or o.reached):
            return False  # rollback.sh: no end snapshot of the network (row 11: left, and said)
        return not (o.kind in ("ttl", "mtu") and q.later)

    def never_conflict(q, o):
        """P2."""
        if o.edited or o.kind == "new" and q.no_id:
            return False
        if o.at_last and not q.stopped and not q.boot_end:
            return False  # row 5: not to be told from a change after the last event
        if o.late and not q.boot_end and not (o.held and q.stopped):
            return False  # rows 3b, 5: clearly after the last event, by the session
        if q.no_l and o.kind in ("ttl", "mtu") and not q.stopped:
            return False  # no snapshot at L or at the end
        if q.reachable(o) and not q.final and not q.stopped and (o.late_held or o.kind in ("ttl", "mtu")):
            return False  # row 5 (no end but the last event), 10
        return True

    def dead_session(q):
        return not q.final and not q.sup_alive()

    def sup_alive(q):
        return q.sup.poll() is None

    def run(q, args, by, crash=None, later=False):
        tx = "%s/tx/%s" % (q.state, q.tx)
        q.by = by
        argv = ["nsenter", "--net=/run/netns/" + q.ns]
        if by == "bin":
            argv += [q.a.bin, "rollback", "--state-dir", q.state, q.tx, "--json"] + args
            if crash:
                argv += ["--test-crash-at", crash]
        else:
            argv += ["sh", tx + "/rollback.sh"] + args
        p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=120, preexec_fn=later_boot(q.a.boot_id, q.boot_start) if later else None)
        out, err = p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")
        rc = 137 if p.returncode in (-9, 137) else p.returncode
        res = {"rc": rc, "out": out, "err": err, "conf": set(), "prov": set(), "todo": set(), "by": by}
        if by == "bin" and out.strip():
            try:
                j = json.loads(out[out.index("{"):])
            except ValueError:
                j = None
            if j:
                q.parse(j, res)
        elif by == "sh":
            q.parse_text(out, res)
        q.say("%s %s%s%s: exit %d%s%s" % ("rollback" if by == "bin" else "rollback.sh", " ".join(args), " crash at " + crash if crash else "", " in a later boot" if later else "", rc, ", conflicts: " + " ".join(sorted(res["conf"])) if res["conf"] else "", ", provisional: " + " ".join(sorted(res["prov"])) if res["prov"] else ""))
        q.last = (out + err)[-6000:]
        return res

    def by_name(q, path):
        n = os.path.basename(path)
        for o in q.objs:
            if n in o.names and os.path.dirname(path) == q.d + "/t":
                return o
        return None

    def parse(q, j, res):
        for s in j.get("steps", []):
            if s["kind"] == "times":
                continue
            o = q.by_name(s["path"]) or (q.by_name(s["from"]) if s.get("from") else None)
            if "status" in s and s["status"] == "conflict" and s["path"].endswith("/left.pid"):
                res["pid"] = True
            if not o or "status" not in s:
                continue
            dep = (s.get("why") or "").startswith(("depends on", "follows"))
            if s["status"] in ("conflict", "forced", "skipped") and not dep:
                res["prov" if s.get("provisional") else "conf"].add(o.name)
            elif s["status"] in ("todo", "done", "ran"):
                res["todo"].add(o.name)
        for x in (j.get("sysctl") or {}).get("actions", []):
            if x["key"] == "net.ipv4.ip_default_ttl":
                res["conf" if x["outcome"] in ("conflict", "forced") else "prov" if x["outcome"] == "after_stop" else "todo"].add("ttl")
        for x in (j.get("network") or {}).get("objects", []):
            if x["object"] == "link hgg0":
                if x["outcome"] == "conflict" or x.get("forced"):
                    res["conf"].add("mtu")
                elif x["outcome"] in ("todo", "done"):
                    res["todo"].add("mtu")

    def parse_text(q, out, res):
        for l in out.splitlines():
            bad = "[CONFLICT" in l or "[SKIPPED" in l or "[forced" in l
            if "[CONFLICT" in l and q.d + "/left.pid" in l.split():
                res["pid"] = True
            if bad and "depends on" not in l and ": follows the conflict" not in l:
                for w in l.split():
                    o = q.by_name(w)
                    if o:
                        res["conf"].add(o.name)
            if "ip_default_ttl: a conflict" in l or "ip_default_ttl: not set back" in l:
                res["conf"].add("ttl")
            if "hgg0" in l and "conflict" in l:
                res["conf"].add("mtu")

    def violation(q, p, s):
        raise Violation("%s: %s" % (p, s))

    def judge(q, res, args, dry, before):
        """The rules, after one run."""
        force = "--force" in args
        to1 = "--to" in args
        done = not dry and res["rc"] in (0, 4)
        in_range = [o for o in q.objs if o.touched and (not to1 or o.in2)]
        # P1: nothing but --force touches somebody's edit.
        for o in q.objs:
            now = q.theirs(o)
            if not force or dry or o.foreign and not o.mixed and o.edit is not None:
                if (q.must_survive(o) or o.foreign and not o.mixed) and now != o.edit:
                    q.violation("P1", "%s: somebody's %r became %r" % (o.name, o.edit, now))
            now = q.read(o)
            if not done and res["rc"] != 137 and now != before[o.name] and not (q.term_obj_is(o) and o.edit is None):
                q.violation("P1", "%s changed by a run that changed nothing: %r -> %r" % (o.name, before[o.name], now))
        if res["rc"] not in (0, 3, 4, 137):
            q.violation("exit", "unexpected exit %d" % res["rc"])
        # P2
        for n in sorted(res["conf"]):
            o = next(o for o in q.objs if o.name == n)
            if q.never_conflict(o) and not o.back:
                q.violation("P2", "%s, which only the session changed, is a conflict" % n)
        if res.get("pid") and (not q.pid_at_last or q.stopped or q.boot_end):
            q.violation("P2", "left.pid, which only the session changed, is a conflict")
        if res["rc"] == 3 and not res["conf"] and not res.get("pid"):
            q.violation("P2", "exit 3 without a conflict")
        # P3: verdicts stand while nobody changes the object.
        for o in q.objs:
            v = "conflict" if o.name in res["conf"] else "todo" if o.name in res["todo"] and o.name not in res["prov"] else None
            if v and o.verdict and v != o.verdict[0] and o.verdict[1] == to1 and not (force and not dry):
                if not o.back:
                    q.violation("P3", "%s: %s, before that %s" % (o.name, v, o.verdict[0]))
            if v and not force:
                o.verdict = (v, to1)
        if not done:
            return
        # What the run did.
        for o in in_range:
            now = q.read(o)
            want = o.cp if to1 else o.orig
            if o.kind in ("ttl", "mtu") and q.later:
                continue
            if now != want and force and not q.forced_back(o):
                continue
            if force or q.never_conflict(o) and not o.back:
                if now != want:
                    q.violation("P5" if force else "P2", "%s is %r, not as before (%r)" % (o.name, now, want))
            if now == want:
                o.foreign = False
                o.back, o.edit_after_rb = True, False
                o.edited, o.edit, o.verdict = False, None, None
                o.mixed = False

    def term_obj_is(q, o):
        return getattr(q, "term_obj", None) is o

    def rollback(q, mode=None):
        r = q.r
        gone = not q.alive()
        by = "bin"
        # (rollback.sh knows the session only, not a --to 1 before it.)
        if gone and q.ended and not q.to1_bin and r.random() < 0.4:
            by = "sh"
        if by == "sh" and not os.path.exists("%s/tx/%s/rollback.sh" % (q.state, q.tx)):
            p = q.nsrun([q.a.bin, "rollback", "--state-dir", q.state, q.tx, "--script"])
            if p.returncode:
                by = "bin"
        args = [] if mode is None else [mode]
        if mode is None and r.random() < 0.35:
            args = ["--skip-conflicts"]
        if q.has_cp and mode is None and not q.full_done and r.random() < 0.4 and not q.full_open:
            args += ["--to", "1"]
        if not q.later and q.ended and q.a.later and r.random() < 0.25 and q.pending is None:
            time.sleep(1.1)  # whole seconds: the boot starts after what was done
            q.boot_start = uptime()
            time.sleep(0.1)
            q.later = True
            q.boot_end = not q.final and not q.stopped and not q.judged
            q.say("a later boot")
        if q.pending is not None and mode is not None:
            q.pending = None  # a person gives another mode: allowed
            by = "bin"  # (rollback.sh by hand leaves no record that it finished it)
            if q.has_cp and q.pending_to1:
                args += ["--to", "1"]
        if q.pending is not None:  # an interrupted rollback is continued as it was begun
            args = q.pending
            by = "bin"
        # (rollback.sh knows only the session, not what a --to 1 before it did.)
        if q.to1_bin and "--to" not in args:
            by = "bin"
        before = {o.name: q.read(o) for o in q.objs}
        dry = None
        if r.random() < 0.5 or mode == "dry":
            dry = q.run(args + ["--dry-run"], by, later=q.later)
            if dry["rc"] in (0, 3):
                q.judge(dry, args, True, before)
            else:
                q.violation("exit", "dry run: exit %d" % dry["rc"])
        crash = None
        if by == "bin" and mode is None and q.pending is None and r.random() < 0.2:
            crash = r.choice(["after-rename:0", "before-rb-done:0", "before-rb-done:1", "after-stop", "after-rename:1"])
        was_alive = q.alive()
        res = q.run(args, by, crash, later=q.later)
        if was_alive and not q.alive():
            # The stop: what it wrote on TERM is the session's.
            q.stopped = True
            o = getattr(q, "term_obj", None)
            if o and not o.replaced:
                o.late_held = o.reached = True
                if o.edited:
                    o.mixed = True
            q.after_left()
        if res["rc"] in (0, 3, 4):
            q.judged = True
        if res["rc"] == 137:
            q.pending = [a for a in args]
            q.pending_to1 = "--to" in args
            for o in q.objs:
                if q.must_survive(o) and "--force" not in args and q.theirs(o) != o.edit:
                    q.violation("P1", "%s: somebody's %r became %r" % (o.name, o.edit, q.read(o)))
            for o in q.objs:
                o.verdict = None
            return
        if res["rc"] == 3 and by == "bin" and "--to" in args and was_alive and not q.alive():
            # It stopped the leftover, then found the conflict: unfinished,
            # to be finished before one further back (Chains).
            q.pending, q.pending_to1 = [a for a in args], True
        if res["rc"] == 3 and by == "bin" and "--to" not in args and was_alive and not q.alive():
            q.full_open = True  # the same, a full one: only itself again
        if res["rc"] in (0, 4):
            q.pending = None
            if "--to" not in args:
                q.full_done = True
            else:
                q.to1_bin = q.to1_bin or by == "bin"
                q.to1_sh = q.to1_sh or by == "sh"
        # (rollback.sh does not call what --force overwrites a conflict.)
        if dry and dry["by"] == res["by"] and not (by == "sh" and "--force" in args):
            # P4
            sure = lambda x: x["conf"] - dry["prov"]
            if res["rc"] != 137 and sure(dry) != sure(res):
                q.violation("P4", "the dry run's conflicts %s, the run's %s" % (sorted(sure(dry)), sorted(sure(res))))
        q.judge(res, args, False, before)

    # ---------------------------------------------------------- a sequence
    def go(q):
        q.t0 = time.time()
        q.pending = None
        q.full_open = False
        q.full_done = q.judged = q.to1_bin = q.to1_sh = q.pending_to1 = False
        q.fds, q.term_obj = {}, None
        q.session()
        r = q.r
        for _ in range(r.randrange(1, 6)):
            c = ["edit", "edit", "rb"]
            if q.pending is not None:
                c = ["rb"]
            elif q.alive():
                c += ["left", "left", "end", "end"]
                if not getattr(q, "sup_dead", False):
                    c += ["kill"]
            k = r.choice(c)
            if k == "edit":
                q.edit_guard()
            elif k == "rb":
                q.rollback()
            elif k == "left":
                q.left_write()
            elif k == "end":
                q.left_ends()
            else:
                q.kill_sup()
        n = 0
        while q.pending is not None and n < 3:
            q.rollback()
            n += 1
        q.rollback("--skip-conflicts")
        q.rollback("--force")
        for o in q.objs:
            if o.touched and q.forced_back(o) and q.read(o) != o.orig:
                q.violation("P5", "%s is %r after --force, not %r" % (o.name, q.read(o), o.orig))

    def edit_guard(q):
        q.edit()
        for o in q.objs:
            if o.back and o.edited:
                o.edit_after_rb = True

    def clean(q):
        for pid in (q.left_pid,):
            if pid and q.alive():
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
        if q.sup and q.sup.poll() is None:
            try:
                q.sup.wait(10)
            except subprocess.TimeoutExpired:
                q.sup.kill()
                q.sup.wait()
        pend = "/var/lib/hostgraph/pending"
        for f in os.listdir(pend) if os.path.isdir(pend) else []:
            try:
                if "state_dir=%s\n" % q.state in open(pend + "/" + f).read():
                    os.unlink(pend + "/" + f)
            except OSError:
                pass
        if getattr(q, "tx", None):
            try:
                os.rmdir("/sys/fs/cgroup/hostgraph/" + q.tx)
            except OSError:
                pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--dir", required=True)
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--count", type=int, default=300)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--no-zone-opt", action="store_true", help="for a binary without --risk-zone")
    ap.add_argument("--seeds", help="these sequences only: N,N,...")
    ap.add_argument("-v", action="store_true")
    a = ap.parse_args()
    if a.seed is None:
        a.seed = random.SystemRandom().randrange(10 ** 8)
    if os.path.basename(os.path.realpath(a.bin)) != "hostgraph":
        sys.exit("--bin: the program must be called hostgraph (a supervisor is recognized by it)")
    a.boot_id = a.dir + "/boot_id"
    os.makedirs(a.dir, exist_ok=True)
    open(a.boot_id, "w").write("11111111-2222-3333-4444-555555555555\n")
    a.later = subprocess.run(["true"], preexec_fn=later_boot(a.boot_id, uptime())).returncode == 0
    seeds = [int(x) for x in a.seeds.split(",")] if a.seeds else list(range(a.seed, a.seed + a.count))
    a.count = len(seeds)
    print("%s, %d sequences, %d at a time%s" % ("given seeds" if a.seeds else "seed %d" % a.seed, a.count, a.jobs, "" if a.later else "; no later boot (no time namespaces)"), flush=True)
    lock = threading.Lock()
    stat = {"ok": 0, "violation": 0, "not ready": 0}
    kinds = {}

    def worker(i):
        ns = "hgt-gen-%d" % i
        subprocess.run(["ip", "netns", "del", ns], stderr=subprocess.DEVNULL)
        subprocess.run(["ip", "netns", "add", ns], check=True)
        try:
            while True:
                with lock:
                    if not seeds:
                        return
                    seed = seeds.pop(0)
                q = Seq(a, seed, ns)
                try:
                    q.go()
                    what, why = "ok", ""
                except Violation as e:
                    what, why = "violation", str(e)
                except (NotReady, subprocess.TimeoutExpired) as e:
                    what, why = "not ready", str(e)
                except Exception as e:  # the generator's own mistake
                    what, why = "not ready", "%s: %r (line %d)" % (type(e).__name__, e, e.__traceback__.tb_next.tb_lineno if e.__traceback__.tb_next else 0)
                q.clean()
                with lock:
                    stat[what] += 1
                    if what in ("violation", "not ready") or a.v:
                        kinds[why.split(":")[0] if what == "violation" else what] = kinds.get(why.split(":")[0] if what == "violation" else what, 0) + 1
                        print("%s seed %d: %s" % (what.upper(), seed, why))
                        for l in q.log:
                            print("    " + l)
                        if what != "ok" and hasattr(q, "last"):
                            print("\n".join("      > " + l for l in q.last.splitlines()[-25:] if not l.startswith("{")))
                        sys.stdout.flush()
                if what == "ok":
                    shutil.rmtree(q.d, ignore_errors=True)
        finally:
            subprocess.run(["ip", "netns", "del", ns])

    ts = [threading.Thread(target=worker, args=(i,)) for i in range(a.jobs)]
    t0 = time.time()
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    print("%d sequences in %d s: %s%s" % (a.count, time.time() - t0, ", ".join("%d %s" % (v, k) for k, v in stat.items()), " (%s)" % ", ".join("%s %d" % x for x in sorted(kinds.items())) if kinds else ""))
    sys.exit(1 if stat["violation"] or stat["not ready"] else 0)


main()
