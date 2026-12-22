"""heldhide.py maps|thread FILE GO: hold FILE open for writing where a walk
of /proc finds it only if it looks everywhere, write once GO exists.
maps: a shared mapping alone (its fd closed), after more than 1 MiB of
/proc/PID/maps. thread: an fd in the table of one thread (CLONE_FILES
unshared), not in the process's."""
import ctypes, os, sys, threading, time

mode, path, go = sys.argv[1:4]
c = ctypes.CDLL(None, use_errno=True)


def wait():
    while not os.path.exists(go):
        time.sleep(0.1)


def check(r):
    if r in (-1, ctypes.c_void_p(-1).value):
        raise OSError(ctypes.get_errno(), "libc")
    return r


def rest():
    try:
        os.execvp("sleep", ["sleep", "887"])
    except OSError:  # the supervisor is gone: fail closed
        time.sleep(20)


def maps():
    c.mmap.restype = ctypes.c_void_p
    c.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
    c.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    n, pg = 40000, 4096
    base = check(c.mmap(None, (n + 1) * pg, 0, 0x22, -1, 0))  # PROT_NONE, private anonymous
    for i in range(0, n, 2):  # every second page readable: a line per page
        check(c.mprotect(base + i * pg, pg, 1))
    fd = os.open(path, os.O_RDWR)
    at = check(c.mmap(base + n * pg, pg, 3, 0x11, fd, 0))  # shared, fixed, after them all
    os.close(fd)
    assert len(open("/proc/self/maps").read()) > 1 << 20
    wait()
    ctypes.memmove(at, b"L", 1)


def thread():
    def f():
        check(c.unshare(0x400))
        fd = os.open(path, os.O_WRONLY | os.O_APPEND)
        wait()
        os.write(fd, b"late\n")
        rest()  # in this thread: its table stays

    t = threading.Thread(target=f)
    t.start()
    t.join()


{"maps": maps, "thread": thread}[mode]()
rest()
