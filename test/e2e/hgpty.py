"""Drive an interactive program through a pseudo-terminal (e2e scenarios).

    from hgpty import Pty
    p = Pty([hg, "begin", "--state-dir", state], env=env)
    p.expect(PROMPT)          # regex (str or bytes), searched in unread output
    p.line("echo hi > f")     # type a line
    p.expect(PROMPT)
    p.line("exit")
    status = p.wait()         # exit status in shell convention

`close()` closes the master side: the terminal hangs up, as when an SSH
connection drops. Every failure raises AssertionError with the transcript.
"""

import os
import pty
import re
import select
import signal
import time


class Pty:
    def __init__(self, argv, env=None, cwd=None, timeout=30):
        self.timeout = timeout
        self.buf = b""
        self.log = b""
        self.fd = None
        pid, fd = pty.fork()
        if pid == 0:  # child: hostgraph becomes the session leader of the pty
            try:
                # Python ignores both; a login shell's child does not, and the
                # session has the signals hostgraph is started with.
                for sig in (signal.SIGPIPE, signal.SIGXFSZ):
                    signal.signal(sig, signal.SIG_DFL)
                if cwd:
                    os.chdir(cwd)
                os.execvpe(argv[0], argv, env if env is not None else os.environ)
            finally:
                os._exit(127)
        self.pid, self.fd = pid, fd
        self.status = None

    def _read(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return
        try:
            d = os.read(self.fd, 65536)
        except OSError:  # EIO: the slave side is gone
            d = b""
        if not d:
            raise EOFError
        self.buf += d
        self.log += d

    def transcript(self):
        return self.log.decode(errors="replace")

    def expect(self, pattern, timeout=None):
        rx = re.compile(pattern.encode() if isinstance(pattern, str) else pattern)
        end = time.time() + (timeout or self.timeout)
        while True:
            m = rx.search(self.buf)
            if m:
                self.buf = self.buf[m.end():]
                return m
            left = end - time.time()
            if left <= 0:
                raise AssertionError(f"timeout waiting for {pattern!r}\n--- transcript ---\n{self.transcript()}")
            try:
                self._read(left)
            except EOFError:
                raise AssertionError(f"EOF waiting for {pattern!r}\n--- transcript ---\n{self.transcript()}")

    def send(self, s):
        os.write(self.fd, s.encode() if isinstance(s, str) else s)

    def line(self, s):
        self.send(s + "\n")

    def close(self):
        """Hang up the terminal (close the master)."""
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def wait(self, timeout=None):
        """Read until EOF, then reap the child; returns the shell-style status."""
        end = time.time() + (timeout or self.timeout)
        while self.fd is not None:
            left = end - time.time()
            if left <= 0:
                raise AssertionError(f"timeout waiting for exit\n--- transcript ---\n{self.transcript()}")
            try:
                self._read(min(left, 0.5))
            except EOFError:
                break
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.status = st
                break
        while self.status is None:
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.status = st
                break
            if time.time() > end:
                os.kill(self.pid, signal.SIGKILL)
                raise AssertionError(f"process did not exit\n--- transcript ---\n{self.transcript()}")
            time.sleep(0.05)
        if os.WIFEXITED(self.status):
            return os.WEXITSTATUS(self.status)
        return 128 + os.WTERMSIG(self.status)
