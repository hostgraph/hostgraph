#!/usr/bin/env python3
"""The phase 2a Goal (docs/phases/phase-2.md -> Goal -> 2a), end to end, on a
test machine as root, with the default state dir and /etc/hostgraph-test/demo.
Prints a transcript of the real output; exits non-zero when a check fails.

    python3 test/e2e/goal-2a.py /root/hostgraph

Three sessions, each the Goal session (with the checkpoint):
  1. `--dry-run`, `--to "port changed"`, then the full rollback, then a
     second one that changes nothing;
  2. the conflict case (exit 3), then `--force`;
  3. `sh rollback.sh` with no hostgraph binary on the machine (the copy in
     PATH deleted, zig-out/bin/hostgraph moved aside and put back after).
After each, the demo tree must equal its state before the session.

Deviation from the Goal text: `setfacl` is not installed on the test machines
(the `acl` package), so the ACL `u:nobody:r` is written as the raw
`system.posix_acl_access` value with hg-testhelper (what setfacl writes), with the helper linked as `hgt` in PATH.
"""

import fcntl
import os
import shutil
import struct
import subprocess
import sys
import termios
import time
import json
from datetime import datetime

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
from hgpty import Pty  # noqa: E402

ROOT = sys.argv[1]
E2E = os.path.join(ROOT, "test", "e2e")
HELPER = os.path.join(ROOT, "zig-out", "bin", "hg-testhelper")
D = "/etc/hostgraph-test/demo"
W = "/var/tmp/hg-goal"
BIN = os.path.join(W, "bin")  # a copy of the binary, deleted for part 3
STATE = "/var/lib/hostgraph"
ENV = dict(os.environ, PATH=BIN + ":" + os.environ["PATH"], TERM="dumb", HISTFILE="/root/.bash_history")
# user::rw- user:65534:r-- group::--- mask::r-- other::---
ACL = ("02000000" "01000600ffffffff" "02000400feff0000"
       "04000000ffffffff" "10000400ffffffff" "20000000ffffffff")
failed = []


def say(s=""):
    print(s, flush=True)


def check(ok, what):
    say(("  [ok] " if ok else "  [FAILED] ") + what)
    if not ok:
        failed.append(what)


def sh(cmd, show=True, rc_ok=(0,)):
    """Run as a root shell command would; print it and its output."""
    if show:
        say("# " + cmd)
    p = subprocess.run(["bash", "-c", cmd], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if show and p.stdout:
        print(p.stdout, end="", flush=True)
    if p.returncode not in rc_ok:
        check(False, "%r exited %d" % (cmd, p.returncode))
    return p.returncode, p.stdout


def fp():
    return subprocess.run(["python3", os.path.join(E2E, "hgcheck.py"), "treefp", D],
                          check=True, stdout=subprocess.PIPE, text=True).stdout


def setup():
    if os.path.exists(D):
        subprocess.run(["chattr", "-R", "-i", D], stderr=subprocess.DEVNULL)
        shutil.rmtree(D)
    os.makedirs(os.path.join(D, "conf.d"))
    for name, data in [("site.conf", "listen 80\n"), ("conf.d/a.conf", "a\n"), ("conf.d/b.conf", "b\n"),
                       ("key.pem", "secret\n"), ("legacy.conf", "legacy\n")]:
        with open(os.path.join(D, name), "w") as f:
            f.write(data)
    os.chmod(os.path.join(D, "key.pem"), 0o600)
    os.symlink("site.conf", os.path.join(D, "current"))
    subprocess.run(["bash", "-c", "touch -h -d '2021-03-04 05:06:07.123456789' %s/* %s/conf.d/* %s" % (D, D, D)], check=True)


PROMPT = r"\[hgr [0-9a-f]{6}\][^\n]*# $"


def session(checkpoint):
    """The Goal session, typed into `hostgraph begin` through a pty."""
    p = Pty(["hostgraph", "begin"], env=ENV, cwd="/root", timeout=60)
    # A wide terminal, so bash does not scroll long lines horizontally.
    fcntl.ioctl(p.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 400, 0, 0))
    p.expect(PROMPT)
    lines = ["cd " + D, "sed -i s/80/8080/ site.conf"]
    if checkpoint:
        lines.append('hostgraph checkpoint "port changed"')
    lines += ["mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/",
              # setfacl -m u:nobody:r key.pem  (no setfacl here: the same xattr, raw)
              "hgt setxattr-hex key.pem system.posix_acl_access %s; chattr +i site.conf; rm legacy.conf" % ACL]
    for ln in lines:
        p.line(ln)
        p.expect(PROMPT)
    p.line("exit")
    st = p.wait()
    out = p.log.decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "")
    say("# hostgraph begin")
    print(out, end="" if out.endswith("\n") else "\n", flush=True)
    check(st == 0, "session exited 0")
    txs = sorted(os.listdir(os.path.join(STATE, "tx")))
    return txs[-1].rsplit("-", 1)[1]


def ntx():
    return len(os.listdir(os.path.join(STATE, "tx")))


def main():
    if os.path.exists(W):
        shutil.rmtree(W)
    os.makedirs(BIN)
    shutil.copy2(os.path.join(ROOT, "zig-out", "bin", "hostgraph"), os.path.join(BIN, "hostgraph"))
    os.symlink(HELPER, os.path.join(BIN, "hgt"))
    if os.path.exists(os.path.join(STATE, "tx")):
        sys.exit("goal-2a: %s/tx exists; move it away first" % STATE)

    say("=== 1. the session with a checkpoint, --to, the full rollback, again")
    setup()
    before = fp()
    sh("ls -la --time-style=full-iso %s %s/conf.d; lsattr -d %s/site.conf; getfattr -d -m - %s/key.pem 2>/dev/null || true" % (D, D, D, D), show=False)
    tx = session(checkpoint=True)
    sh("hostgraph show %s --tree" % tx)
    n = ntx()
    rc, out = sh("hostgraph rollback %s --dry-run" % tx)
    check(fp() != before and ntx() == n and "nothing changed" in out, "--dry-run: nothing changed, no transaction")
    rc, out = sh('hostgraph rollback %s --to "port changed"' % tx)
    with open(os.path.join(D, "site.conf")) as f:
        check(f.read() == "listen 8080\n", "after --to: site.conf has the checkpoint's content (listen 8080)")
    check(os.path.exists(os.path.join(D, "legacy.conf")) and os.path.isfile(os.path.join(D, "conf.d", "b.conf"))
          and not os.path.exists(os.path.join(D, "conf.d.old")), "after --to: legacy.conf back, conf.d moved back")
    lsattr = subprocess.run(["lsattr", "-d", os.path.join(D, "site.conf")], stdout=subprocess.PIPE, text=True).stdout
    check("i" not in lsattr.split()[0], "after --to: site.conf not immutable")
    try:
        os.getxattr(os.path.join(D, "key.pem"), "system.posix_acl_access")
        check(False, "after --to: key.pem has no ACL")
    except OSError:
        check(True, "after --to: key.pem has no ACL")
    rc, out = sh("hostgraph rollback %s" % tx)
    check(fp() == before, "after the full rollback: the demo tree equals its state before the session "
          "(content, type, mode, owner, link targets, xattrs incl. ACLs, flags, mtimes, directory times)")
    n = ntx()
    rc, out = sh("hostgraph rollback %s; echo \"exit $?\"" % tx)
    check("nothing to do: every step is already done" in out and out.rstrip().endswith("exit 0") and ntx() == n,
          "second rollback: nothing to do, exit 0, no new transaction")
    sh("hostgraph list")

    say()
    say("=== 2. the same session again: a conflict, then --force")
    tx = session(checkpoint=True)
    sh("echo '# local' >> %s/conf.d/a.conf     # outside any session" % D)
    rc, out = sh("hostgraph rollback %s; echo \"exit $?\"" % tx, rc_ok=(0,))
    check(out.rstrip().endswith("exit 3") and "stopped before changing anything" in out, "conflict: exit 3, nothing changed")
    rc, out = sh("hostgraph rollback %s --force; echo \"exit $?\"" % tx)
    check(fp() == before, "after --force: the demo tree equals its state before the session (the local line is gone, "
          "saved in the rollback's undo/)")

    say()
    say("=== 3. the same session again, rolled back by rollback.sh with the binary deleted")
    tx = session(checkpoint=True)
    txid = [t for t in os.listdir(os.path.join(STATE, "tx")) if t.endswith("-" + tx)][0]
    real = os.path.join(ROOT, "zig-out", "bin", "hostgraph")
    away = os.path.join(W, "hostgraph.away")
    os.rename(real, away)  # put back below, whatever happens
    try:
        sh("rm %s/hostgraph; command -v hostgraph || echo 'no hostgraph in PATH'; "
           "find / -xdev -name hostgraph -type f -perm -u+x 2>/dev/null | grep -v '^%s$' || echo 'no hostgraph binary on the machine (but %s, out of PATH)'" % (BIN, away, away))
        t0 = time.monotonic()
        rc, out = sh("sh %s/tx/%s/rollback.sh; echo \"exit $?\"" % (STATE, txid))
        script_s = time.monotonic() - t0
    finally:
        os.rename(away, real)
    check(out.rstrip().endswith("exit 0"), "rollback.sh: exit 0")
    check(fp() == before, "after rollback.sh: the demo tree equals its state before the session, as after the binary's rollback")

    say()
    say("=== durations (meta.json start/end; rollback.sh: wall clock)")
    for t in sorted(os.listdir(os.path.join(STATE, "tx"))):
        with open(os.path.join(STATE, "tx", t, "meta.json")) as f:
            m = json.load(f)
        def ts(x):
            return datetime.strptime(x, "%Y-%m-%dT%H:%M:%S.%fZ")
        d = (ts(m["end"]) - ts(m["start"])).total_seconds() if m.get("end") else None
        what = " ".join(m["command"][1:]) if m["kind"] == "rollback" else m["kind"] + " session"
        say("  %s  %-40s %s" % (t.rsplit("-", 1)[1], what, "%.3f s" % d if d is not None else "-"))
    say("  rollback.sh (part 3)                             %.3f s" % script_s)
    # The first rollback installed the boot unit with the binary it ran
    # as (the copy, now deleted): point it at the real one again.
    subprocess.run([os.path.join(ROOT, "zig-out", "bin", "hostgraph"), "recover", "--install-unit"], check=False)
    say()
    if failed:
        say("FAILED: " + "; ".join(failed))
        sys.exit(1)
    say("all checks passed")


main()
