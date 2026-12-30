//! Control channel between processes inside a session and their supervisor.
//!
//! The supervisor listens on the abstract unix socket `@hostgraph/<txid>`
//! (SOCK_SEQPACKET: one request, one reply, message boundaries kept). A client
//! (`hostgraph checkpoint`, `hostgraph end`, the bash step hooks) finds its
//! session from /proc/self/cgroup (`0::/hostgraph/<txid>`), not from the
//! environment, so `env -i` and `sudo -i` do not lose it.
//!
//! The supervisor answers only peers whose SO_PEERCRED pid is in the
//! session's cgroup. That is a safety check for the phase 0-4 threat model
//! (mistakes), not enforcement (CLAUDE.md, invariant 7): a pid can be reused,
//! and a root session can move itself between cgroups.
//!
//! Messages are text: a command word, then '\n'-separated arguments.
//!   checkpoint\n<label>          -> ok <n> <seq>
//!   end                          -> ok
//!   step-start\n<histnum>\n<line> -> ok <step>
//!   step-end[\n<histnum>]        -> ok (the history number after the line)
//! Errors: `err <message>`.

const std = @import("std");
const sys = @import("../linux/sys.zig");

pub const MAX_MSG = 20 * 1024;
pub const MAX_LABEL = 256;
/// Typed lines longer than this are cut (`line_truncated`).
pub const MAX_LINE = 16 * 1024;
const MAX_CONNS = 8;

pub const Request = union(enum) {
    checkpoint: []const u8,
    end,
    step_start: struct { hist: u64, line: []const u8 },
    step_end: ?u64,
};

pub fn parse(msg: []const u8) ?Request {
    const nl = std.mem.findScalar(u8, msg, '\n');
    const cmd = if (nl) |i| msg[0..i] else msg;
    const rest = if (nl) |i| msg[i + 1 ..] else "";
    if (std.mem.eql(u8, cmd, "checkpoint")) return if (nl != null) .{ .checkpoint = rest } else null;
    if (std.mem.eql(u8, cmd, "end")) return .end;
    if (std.mem.eql(u8, cmd, "step-end")) {
        if (nl == null) return .{ .step_end = null };
        return .{ .step_end = std.fmt.parseInt(u64, rest, 10) catch return null };
    }
    if (std.mem.eql(u8, cmd, "step-start")) {
        const nl2 = std.mem.findScalar(u8, rest, '\n') orelse return null;
        const hist = std.fmt.parseInt(u64, rest[0..nl2], 10) catch return null;
        return .{ .step_start = .{ .hist = hist, .line = rest[nl2 + 1 ..] } };
    }
    return null;
}

/// Txid from the content of /proc/<pid>/cgroup (cgroup v2 line `0::<path>`):
/// the session's cgroup or one a process of it made beneath.
pub fn txidFromCgroup(content: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0::")) continue;
        const p = line[3..];
        const prefix = "/hostgraph/";
        if (!std.mem.startsWith(u8, p, prefix)) return null;
        const id = std.mem.sliceTo(p[prefix.len..], '/');
        return if (id.len == 0) null else id;
    }
    return null;
}

/// Txid of the session `pid` (0: the caller) belongs to, or null.
pub fn sessionOf(pid: i32, buf: []u8) ?[]const u8 {
    var pb: [48]u8 = undefined;
    const path = if (pid == 0) sys.bufPrintZ(&pb, "/proc/self/cgroup", .{}) else sys.bufPrintZ(&pb, "/proc/{d}/cgroup", .{pid});
    const s = sys.readFile(path, buf) catch return null;
    return txidFromCgroup(s);
}

pub fn inSession(pid: i32, txid: []const u8) bool {
    var b: [4096]u8 = undefined;
    return std.mem.eql(u8, sessionOf(pid, &b) orelse return false, txid);
}

pub fn shortId(txid: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, txid, '-') orelse return txid;
    return txid[i + 1 ..];
}

fn sockName(buf: []u8, txid: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "hostgraph/{s}", .{txid}) catch buf[0..0];
}

pub const CallError = error{ NotRunning, Io };

/// Send one request to the supervisor of `txid`, return its reply.
pub fn call(txid: []const u8, msg: []const u8, reply: []u8) CallError![]const u8 {
    const fd = sys.socket(sys.AF_UNIX, sys.SOCK_SEQPACKET | sys.SOCK_CLOEXEC, 0) catch return error.Io;
    defer sys.close(fd);
    var nb: [96]u8 = undefined;
    var addr: sys.SockaddrUn = .{};
    const len = sys.abstractAddr(&addr, sockName(&nb, txid));
    sys.connect(fd, &addr, len) catch return if (sys.last_errno == sys.ECONNREFUSED or sys.last_errno == sys.ENOENT) error.NotRunning else error.Io;
    sys.writeAll(fd, msg) catch return error.Io;
    const n = sys.read(fd, reply) catch return error.Io;
    if (n == 0) return error.Io;
    return reply[0..n];
}

/// Supervisor side. Polled from the notification loop; never blocks.
pub const Server = struct {
    fd: sys.fd_t,
    txid: []const u8,
    conns: [MAX_CONNS]Conn = @splat(.{}),
    buf: [MAX_MSG]u8 = undefined,

    const Conn = struct {
        fd: sys.fd_t = -1,
        /// `end` was answered; act when the client hangs up.
        end_pending: bool = false,
    };

    pub const Reply = struct {
        text: []const u8,
        /// Keep the connection until the client closes it, then call
        /// ctx.endConfirmed() (used by `end`).
        wait_for_close: bool = false,
    };

    pub const NFDS = 1 + MAX_CONNS;

    pub fn listen(txid: []const u8) sys.Error!Server {
        const fd = try sys.socket(sys.AF_UNIX, sys.SOCK_SEQPACKET | sys.SOCK_CLOEXEC | sys.SOCK_NONBLOCK, 0);
        errdefer sys.close(fd);
        var nb: [96]u8 = undefined;
        var addr: sys.SockaddrUn = .{};
        const len = sys.abstractAddr(&addr, sockName(&nb, txid));
        try sys.bind(fd, &addr, len);
        try sys.listen(fd, 16);
        return .{ .fd = fd, .txid = txid };
    }

    pub fn close(s: *Server) void {
        for (&s.conns) |*c| if (c.fd >= 0) {
            sys.close(c.fd);
            c.fd = -1;
        };
        sys.close(s.fd);
    }

    pub fn fillPoll(s: *const Server, out: *[NFDS]sys.pollfd) void {
        out[0] = .{ .fd = s.fd, .events = sys.POLLIN, .revents = 0 };
        for (s.conns, 0..) |c, i| out[1 + i] = .{ .fd = c.fd, .events = sys.POLLIN, .revents = 0 };
    }

    /// Handle whatever poll reported. ctx must provide
    ///   handleRequest(peer_pid: i32, req: Request, out: []u8) Reply
    ///   endConfirmed() void
    pub fn service(s: *Server, pfds: *const [NFDS]sys.pollfd, ctx: anytype) void {
        if (pfds[0].revents & sys.POLLIN != 0) s.acceptAll();
        for (&s.conns, 0..) |*c, i| {
            if (c.fd < 0 or pfds[1 + i].fd != c.fd) continue;
            const ev = pfds[1 + i].revents;
            if (ev == 0) continue;
            const n = sys.read(c.fd, &s.buf) catch 0;
            if (n == 0) {
                const was_end = c.end_pending;
                sys.close(c.fd);
                c.* = .{};
                if (was_end) ctx.endConfirmed();
                continue;
            }
            if (c.end_pending) continue; // nothing more expected
            var out: [256]u8 = undefined;
            const reply = s.answer(c.fd, s.buf[0..n], ctx, &out);
            _ = sys.write(c.fd, reply.text) catch {};
            if (reply.wait_for_close) {
                c.end_pending = true;
            } else {
                sys.close(c.fd);
                c.* = .{};
            }
        }
    }

    fn answer(s: *Server, fd: sys.fd_t, msg: []const u8, ctx: anytype, out: []u8) Reply {
        const cred = sys.peerCred(fd) catch return .{ .text = "err cannot identify the caller" };
        if (!inSession(cred.pid, s.txid)) return .{ .text = "err the caller is not in this session" };
        const req = parse(msg) orelse return .{ .text = "err malformed request" };
        return ctx.handleRequest(cred.pid, req, out);
    }

    fn acceptAll(s: *Server) void {
        while (true) {
            const fd = sys.accept4(s.fd, sys.SOCK_CLOEXEC | sys.SOCK_NONBLOCK) catch return;
            var placed = false;
            for (&s.conns) |*c| if (c.fd < 0) {
                c.* = .{ .fd = fd };
                placed = true;
                break;
            };
            if (!placed) {
                _ = sys.write(fd, "err supervisor busy, retry") catch {};
                sys.close(fd);
            }
        }
    }
};

test parse {
    const t = std.testing;
    try t.expectEqualStrings("after mv", parse("checkpoint\nafter mv").?.checkpoint);
    try t.expectEqualStrings("a\nb", parse("checkpoint\na\nb").?.checkpoint);
    try t.expect(parse("checkpoint") == null);
    try t.expect(parse("end").? == .end);
    try t.expect(parse("step-end").?.step_end == null);
    try t.expect(parse("step-end\n17").?.step_end.? == 17);
    try t.expect(parse("step-end\nx") == null);
    const s = parse("step-start\n42\nsed -i 's/a/b/' f\necho x").?.step_start;
    try t.expectEqual(@as(u64, 42), s.hist);
    try t.expectEqualStrings("sed -i 's/a/b/' f\necho x", s.line);
    try t.expect(parse("step-start\nx\nl") == null);
    try t.expect(parse("bogus") == null);
}

test txidFromCgroup {
    const t = std.testing;
    try t.expectEqualStrings("20261209T101512.031Z-a1b2c3", txidFromCgroup("0::/hostgraph/20261209T101512.031Z-a1b2c3\n").?);
    try t.expect(txidFromCgroup("0::/user.slice/user-0.slice/session-3.scope\n") == null);
    try t.expect(txidFromCgroup("0::/hostgraph/\n") == null);
    try t.expectEqualStrings("x", txidFromCgroup("0::/hostgraph/x/y\n").?);
    try t.expect(txidFromCgroup("12:pids:/\n0::/hostgraph/abc\n") != null);
    try t.expectEqualStrings("a1b2c3", shortId("20261209T101512.031Z-a1b2c3"));
}
