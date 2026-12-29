#!/usr/bin/env python3
"""laterboot.py SECONDS BOOT_ID CMD...: run CMD in a boot that began at
uptime SECONDS: a time namespace whose boottime starts there, the file
BOOT_ID over the kernel's boot id. BOOT_ID `-`: the kernel's own.
(util-linux 2.39's `unshare --boottime` takes no negative offset.)
The journal of that boot (`journalctl -b -1`) names the kernel's own boot as
the one before; $LATERBOOT_PREV names another, empty: no answer.
Exit 125: this kernel cannot."""
import ctypes, os, shutil, sys

CLONE_NEWTIME, CLONE_NEWNS = 0x80, 0x20000
MS_BIND, MS_REC, MS_PRIVATE = 4096, 16384, 1 << 18
libc = ctypes.CDLL(None, use_errno=True)
start, boot_id, cmd = int(sys.argv[1]), sys.argv[2], sys.argv[3:]


def need(ok, what):
    if not ok:
        print("laterboot: %s: %s" % (what, os.strerror(ctypes.get_errno())), file=sys.stderr)
        sys.exit(125)


need(libc.unshare(CLONE_NEWTIME | CLONE_NEWNS) == 0, "unshare")
with open("/proc/self/timens_offsets", "w") as f:
    f.write("boottime -%d 0" % start)
need(libc.mount(b"none", b"/", None, MS_REC | MS_PRIVATE, None) == 0, "private mounts")
if boot_id != "-":
    prev = os.environ.get("LATERBOOT_PREV", open("/proc/sys/kernel/random/boot_id").read())
    fake, real = "%s.journalctl.%d" % (os.path.abspath(boot_id), os.getpid()), shutil.which("journalctl")
    if real:
        with open(fake, "w") as f:
            f.write("#!/bin/sh\n[ \"$1 $2\" = '-b -1' ] && [ -n '%s' ] && printf '__CURSOR=x\\n_BOOT_ID=%%s\\n\\n' '%s'\n" % ((prev.strip().replace("-", ""),) * 2))
        os.chmod(fake, 0o755)
        need(libc.mount(fake.encode(), os.path.realpath(real).encode(), None, MS_BIND, None) == 0, "journalctl")
        os.unlink(fake)
    need(libc.mount(boot_id.encode(), b"/proc/sys/kernel/random/boot_id", None, MS_BIND, None) == 0, "boot id")
# The namespace holds for children only.
pid = os.fork()
if pid == 0:
    try:
        os.execvp(cmd[0], cmd)
    except OSError as e:
        print("laterboot: %s: %s" % (cmd[0], e), file=sys.stderr)
        os._exit(127)
st = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
sys.exit(st if st >= 0 else 128 - st)
