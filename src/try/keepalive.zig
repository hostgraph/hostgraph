//! Loss signal (e) (phase 3 step 5, decided at the step 1 review):
//! keepalive on the login socket. The watcher takes a copy of the
//! per-connection sshd's TCP socket (`pidfd_getfd`, 5.6), reads its
//! keepalive settings, and sets SO_KEEPALIVE, TCP_KEEPIDLE 30,
//! TCP_KEEPINTVL 10 and TCP_KEEPCNT 127. The signal is TCP_INFO's probe
//! count, never the kernel's reset. The old values go back (written as
//! read, never defaults: sshd sets SO_KEEPALIVE itself) when the root
//! exits, on confirm, on abort, and at the end of the unattended
//! rollback; the `keepalive` record keeps them for a restarted watcher.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("../linux/sys.zig");

const SOL_SOCKET = 1;
const SO_KEEPALIVE = 9;
const IPPROTO_TCP = 6;
const TCP_KEEPIDLE = 4;
const TCP_KEEPINTVL = 5;
const TCP_KEEPCNT = 6;

pub const Values = struct {
    on: i32,
    idle: i32,
    intvl: i32,
    cnt: i32,

    pub fn eql(a: Values, b: Values) bool {
        return a.on == b.on and a.idle == b.idle and a.intvl == b.intvl and a.cnt == b.cnt;
    }
};

/// What the watcher sets (spike 1a: 3 unanswered probes about 40 s after
/// a silent cut; the kernel's own reset after 127 probes, ~21 min, is
/// the outer bound).
pub const WANT: Values = .{ .on = 1, .idle = 30, .intvl = 10, .cnt = 127 };

fn getInt(fd: sys.fd_t, level: u32, name: u32) !i32 {
    var v: i32 = 0;
    var len: u32 = @sizeOf(i32);
    const rc = linux.syscall5(.getsockopt, @bitCast(@as(isize, fd)), level, name, @intFromPtr(&v), @intFromPtr(&len));
    if (sys.errnoOf(rc) != 0) {
        sys.last_errno = sys.errnoOf(rc);
        return error.Sys;
    }
    return v;
}

fn setInt(fd: sys.fd_t, level: u32, name: u32, v: i32) !void {
    const rc = linux.syscall5(.setsockopt, @bitCast(@as(isize, fd)), level, name, @intFromPtr(&v), @sizeOf(i32));
    if (sys.errnoOf(rc) != 0) {
        sys.last_errno = sys.errnoOf(rc);
        return error.Sys;
    }
}

pub fn read(fd: sys.fd_t) !Values {
    return .{
        .on = try getInt(fd, SOL_SOCKET, SO_KEEPALIVE),
        .idle = try getInt(fd, IPPROTO_TCP, TCP_KEEPIDLE),
        .intvl = try getInt(fd, IPPROTO_TCP, TCP_KEEPINTVL),
        .cnt = try getInt(fd, IPPROTO_TCP, TCP_KEEPCNT),
    };
}

/// Sets `v`, the TCP values before SO_KEEPALIVE (the timer starts with
/// the values in place).
pub fn write(fd: sys.fd_t, v: Values) !void {
    try setInt(fd, IPPROTO_TCP, TCP_KEEPIDLE, v.idle);
    try setInt(fd, IPPROTO_TCP, TCP_KEEPINTVL, v.intvl);
    try setInt(fd, IPPROTO_TCP, TCP_KEEPCNT, v.cnt);
    try setInt(fd, SOL_SOCKET, SO_KEEPALIVE, v.on);
}

/// A copy of `fd` of the process `pidfd` names (pidfd_getfd, 5.6;
/// refused with EPERM under Yama ptrace_scope 3 or an LSM).
pub fn getfd(pidfd: sys.fd_t, fd: i32) !sys.fd_t {
    const rc = linux.syscall3(.pidfd_getfd, @bitCast(@as(isize, pidfd)), @bitCast(@as(isize, fd)), 0);
    if (sys.errnoOf(rc) != 0) {
        sys.last_errno = sys.errnoOf(rc);
        return error.Sys;
    }
    return @intCast(rc);
}

/// The fd of `pid` that is the socket with this inode, by its
/// `/proc/PID/fd` link (`socket:[INODE]`).
pub fn fdOfSocket(pid: u32, inode: u32) ?i32 {
    var pb: [64]u8 = undefined;
    const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd", .{pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(dfd);
    var buf: [4096]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = dfd };
    var want: [32]u8 = undefined;
    const w = std.fmt.bufPrint(&want, "socket:[{d}]", .{inode}) catch return null;
    while (it.next() catch null) |e| {
        var nb: [32]u8 = undefined;
        var lb: [64]u8 = undefined;
        const l = sys.readlinkat(dfd, sys.bufPrintZ(&nb, "{s}", .{e.name}), &lb) catch continue;
        if (std.mem.eql(u8, l, w)) return std.fmt.parseInt(i32, e.name, 10) catch null;
    }
    return null;
}

/// The inodes of the TCP sockets `pid` holds (`socket:[N]` links): the
/// caller keeps those sock_diag shows established with a remote peer.
pub fn socketInodes(a: std.mem.Allocator, pid: u32) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    var pb: [64]u8 = undefined;
    const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd", .{pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return out.items;
    defer sys.close(dfd);
    var buf: [4096]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = dfd };
    while (it.next() catch null) |e| {
        var nb: [32]u8 = undefined;
        var lb: [64]u8 = undefined;
        const l = sys.readlinkat(dfd, sys.bufPrintZ(&nb, "{s}", .{e.name}), &lb) catch continue;
        if (parseSocketLink(l)) |n| try out.append(a, n);
    }
    return out.items;
}

pub fn parseSocketLink(l: []const u8) ?u32 {
    const p = "socket:[";
    if (!std.mem.startsWith(u8, l, p) or l.len < p.len + 2 or l[l.len - 1] != ']') return null;
    return std.fmt.parseInt(u32, l[p.len .. l.len - 1], 10) catch null;
}

test parseSocketLink {
    try std.testing.expectEqual(@as(?u32, 12345), parseSocketLink("socket:[12345]"));
    try std.testing.expectEqual(@as(?u32, null), parseSocketLink("pipe:[12345]"));
    try std.testing.expectEqual(@as(?u32, null), parseSocketLink("socket:[]"));
    try std.testing.expect(WANT.eql(.{ .on = 1, .idle = 30, .intvl = 10, .cnt = 127 }));
}

test {
    std.testing.refAllDecls(@This());
}
