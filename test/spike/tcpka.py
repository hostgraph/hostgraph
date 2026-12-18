#!/usr/bin/env python3
"""Spike 1a helper (phase 3, step 1): another process's TCP socket.

Takes a copy of the socket with pidfd_getfd (as option (e) would) and reads
TCP_INFO or the keepalive settings, or sets them. The copy is closed at
exit; socket options set through it apply to the shared socket.

  tcpka.py info PID PORT          JSON: state, probes, retransmits, backoff,
                                  unacked, last_data_sent, last_ack_recv (ms)
  tcpka.py get PID PORT           JSON: keepalive, idle, intvl, cnt
  tcpka.py set PID PORT IDLE INTVL CNT   enable keepalive; prints the old values
  tcpka.py restore PID PORT ON IDLE INTVL CNT
  tcpka.py getfd PID FD           pidfd_getfd of one fd number: ok or the errno

PORT is the socket's local port (the test sshd's). Exit 3 when no such
socket, 4 when pidfd_getfd is refused (errno printed).
"""
import ctypes
import json
import os
import socket
import struct
import sys

SYS_pidfd_open = 434
SYS_pidfd_getfd = 438
TCP_INFO = 11
TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT = 4, 5, 6

libc = ctypes.CDLL(None, use_errno=True)


def sys_call(nr, *args):
    r = libc.syscall(nr, *[ctypes.c_long(a) for a in args])
    if r < 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e))
    return r


def find_socket(pid, port):
    pidfd = sys_call(SYS_pidfd_open, pid, 0)
    try:
        for name in os.listdir(f"/proc/{pid}/fd"):
            try:
                if not os.readlink(f"/proc/{pid}/fd/{name}").startswith("socket:"):
                    continue
            except OSError:
                continue
            try:
                fd = sys_call(SYS_pidfd_getfd, pidfd, int(name), 0)
            except OSError as e:
                print(json.dumps({"error": "pidfd_getfd", "errno": e.errno, "msg": e.strerror}))
                sys.exit(4)
            s = socket.socket(fileno=fd)
            try:
                if s.type == socket.SOCK_STREAM and s.family in (socket.AF_INET, socket.AF_INET6) \
                        and s.getsockname()[1] == port:
                    s.getpeername()
                    return s
            except OSError:
                pass
            s.close()
    finally:
        os.close(pidfd)
    print(json.dumps({"error": "no socket", "pid": pid, "port": port}))
    sys.exit(3)


def tcp_info(s):
    b = s.getsockopt(socket.IPPROTO_TCP, TCP_INFO, 104)
    state, ca, retrans, probes, backoff = struct.unpack_from("5B", b, 0)
    (rto, ato, snd_mss, rcv_mss, unacked, sacked, lost, retrans_n, fackets,
     last_data_sent, last_ack_sent, last_data_recv, last_ack_recv) = struct.unpack_from("13I", b, 8)
    return {"state": state, "probes": probes, "retransmits": retrans, "backoff": backoff,
            "unacked": unacked, "rto_us": rto, "last_data_sent": last_data_sent,
            "last_data_recv": last_data_recv, "last_ack_recv": last_ack_recv}


def ka_get(s):
    return {"keepalive": s.getsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE),
            "idle": s.getsockopt(socket.IPPROTO_TCP, TCP_KEEPIDLE),
            "intvl": s.getsockopt(socket.IPPROTO_TCP, TCP_KEEPINTVL),
            "cnt": s.getsockopt(socket.IPPROTO_TCP, TCP_KEEPCNT)}


def ka_set(s, on, idle, intvl, cnt):
    s.setsockopt(socket.IPPROTO_TCP, TCP_KEEPIDLE, idle)
    s.setsockopt(socket.IPPROTO_TCP, TCP_KEEPINTVL, intvl)
    s.setsockopt(socket.IPPROTO_TCP, TCP_KEEPCNT, cnt)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, on)


def main(argv):
    if len(argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, pid, port = argv[1], int(argv[2]), int(argv[3])
    if cmd == "getfd":
        pidfd = sys_call(SYS_pidfd_open, pid, 0)
        try:
            os.close(sys_call(SYS_pidfd_getfd, pidfd, port, 0))
            print(json.dumps({"pidfd_getfd": "ok"}))
            return 0
        except OSError as e:
            print(json.dumps({"pidfd_getfd": "refused", "errno": e.errno, "msg": e.strerror}))
            return 4
    s = find_socket(pid, port)
    if cmd == "info":
        print(json.dumps(tcp_info(s)))
    elif cmd == "get":
        print(json.dumps(ka_get(s)))
    elif cmd == "set":
        old = ka_get(s)
        ka_set(s, 1, int(argv[4]), int(argv[5]), int(argv[6]))
        print(json.dumps({"old": old, "new": ka_get(s)}))
    elif cmd == "restore":
        ka_set(s, int(argv[4]), int(argv[5]), int(argv[6]), int(argv[7]))
        print(json.dumps(ka_get(s)))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
