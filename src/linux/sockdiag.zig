//! NETLINK_SOCK_DIAG for TCP (phase 3 steps 5 and 6): read-only. The
//! login socket's peer and `TCP_INFO` by inode (loss signal (d), the
//! confirming login's address, D15), and listening sockets (the ssh
//! check, without a connection). It sees the sockets of the calling
//! process's network namespace.
//!
//! Message building and parsing are pure (unit-tested with crafted
//! bytes); `dump` talks to the kernel.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const AF_NETLINK = 16;
const NETLINK_SOCK_DIAG = 4;
const SOCK_DIAG_BY_FAMILY: u16 = 20;
const NLM_F_REQUEST: u16 = 1;
const NLM_F_DUMP: u16 = 0x300;
const NLMSG_ERROR: u16 = 2;
const NLMSG_DONE: u16 = 3;
const IPPROTO_TCP = 6;
const INET_DIAG_INFO: u16 = 2;
/// An AF_INET6 socket's IPV6_V6ONLY (a u8; sent with every AF_INET6
/// socket).
const INET_DIAG_SKV6ONLY: u16 = 11;

pub const AF_INET: u8 = 2;
pub const AF_INET6: u8 = 10;

/// TCP states (include/net/tcp_states.h).
pub const TCP_ESTABLISHED: u8 = 1;
pub const TCP_LISTEN: u8 = 10;

pub fn stateBit(s: u8) u32 {
    return @as(u32, 1) << @intCast(s);
}

/// The fields of `struct tcp_info` the loss signals use (offsets from
/// include/uapi/linux/tcp.h, stable since 2.6).
pub const TcpInfo = struct {
    state: u8,
    retransmits: u8,
    probes: u8,
    backoff: u8,
    unacked: u32,
    /// ms since the last ACK received.
    last_ack_recv: u32,
    /// ms since the last data sent.
    last_data_sent: u32,

    pub fn parse(b: []const u8) ?TcpInfo {
        if (b.len < 60) return null;
        return .{
            .state = b[0],
            .retransmits = b[2],
            .probes = b[3],
            .backoff = b[4],
            .unacked = std.mem.readInt(u32, b[24..28], .little),
            .last_data_sent = std.mem.readInt(u32, b[44..48], .little),
            .last_ack_recv = std.mem.readInt(u32, b[56..60], .little),
        };
    }
};

pub const Sock = struct {
    family: u8,
    state: u8,
    sport: u16,
    dport: u16,
    /// IPv4 in the first 4 bytes, IPv6 in all 16.
    src: [16]u8,
    dst: [16]u8,
    uid: u32,
    inode: u32,
    tcp: ?TcpInfo = null,
    /// AF_INET6 only: IPV6_V6ONLY (null: not reported).
    v6only: ?bool = null,

    pub fn srcAddr(s: *const Sock) []const u8 {
        return if (s.family == AF_INET) s.src[0..4] else s.src[0..16];
    }
    pub fn dstAddr(s: *const Sock) []const u8 {
        return if (s.family == AF_INET) s.dst[0..4] else s.dst[0..16];
    }
};

/// A dump request: `struct nlmsghdr` + `struct inet_diag_req_v2`.
pub fn request(buf: *[72]u8, family: u8, states: u32, want_info: bool, seq: u32) []const u8 {
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[0..4], 72, .little);
    std.mem.writeInt(u16, buf[4..6], SOCK_DIAG_BY_FAMILY, .little);
    std.mem.writeInt(u16, buf[6..8], NLM_F_REQUEST | NLM_F_DUMP, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    buf[16] = family;
    buf[17] = IPPROTO_TCP;
    buf[18] = if (want_info) @as(u8, 1) << @intCast(INET_DIAG_INFO - 1) else 0;
    std.mem.writeInt(u32, buf[20..24], states, .little);
    // inet_diag_sockid stays zero: no filter (a dump).
    return buf[0..72];
}

pub const Parsed = struct { done: bool, err: i32 = 0 };

/// Parses one buffer of replies, appending sockets. `done` at NLMSG_DONE
/// or an error message (`err`, a negative errno).
pub fn parseReplies(a: std.mem.Allocator, b: []const u8, out: *std.ArrayList(Sock)) !Parsed {
    var off: usize = 0;
    while (off + 16 <= b.len) {
        const len = std.mem.readInt(u32, b[off..][0..4], .little);
        if (len < 16 or off + len > b.len) break;
        const t = std.mem.readInt(u16, b[off + 4 ..][0..2], .little);
        const m = b[off + 16 .. off + len];
        off += std.mem.alignForward(usize, len, 4);
        switch (t) {
            NLMSG_DONE => return .{ .done = true },
            NLMSG_ERROR => return .{ .done = true, .err = if (m.len >= 4) std.mem.readInt(i32, m[0..4], .little) else -1 },
            SOCK_DIAG_BY_FAMILY => {},
            else => continue,
        }
        // struct inet_diag_msg: 72 bytes.
        if (m.len < 72) continue;
        var s: Sock = .{
            .family = m[0],
            .state = m[1],
            .sport = std.mem.readInt(u16, m[4..6], .big),
            .dport = std.mem.readInt(u16, m[6..8], .big),
            .src = m[8..24].*,
            .dst = m[24..40].*,
            .uid = std.mem.readInt(u32, m[64..68], .little),
            .inode = std.mem.readInt(u32, m[68..72], .little),
        };
        // Attributes: struct rtattr { u16 len; u16 type; }, 4-aligned.
        var ao: usize = 72;
        while (ao + 4 <= m.len) {
            const al = std.mem.readInt(u16, m[ao..][0..2], .little);
            const at = std.mem.readInt(u16, m[ao + 2 ..][0..2], .little);
            if (al < 4 or ao + al > m.len) break;
            if (at == INET_DIAG_INFO) s.tcp = TcpInfo.parse(m[ao + 4 .. ao + al]);
            if (at == INET_DIAG_SKV6ONLY and al >= 5) s.v6only = m[ao + 4] != 0;
            ao += std.mem.alignForward(usize, al, 4);
        }
        try out.append(a, s);
    }
    return .{ .done = false };
}

pub const Error = error{ Socket, Send, Recv, Kernel, Timeout, OutOfMemory };

/// Every TCP socket of `family` in `states` (a mask of stateBit), with
/// TCP_INFO when `want_info`. At most 2 s of waiting per reply.
pub fn dump(a: std.mem.Allocator, family: u8, states: u32, want_info: bool) Error![]Sock {
    const fd = sys.socket(AF_NETLINK, 3 | sys.SOCK_CLOEXEC, NETLINK_SOCK_DIAG) catch return error.Socket;
    defer sys.close(fd);
    var req: [72]u8 = undefined;
    const msg = request(&req, family, states, want_info, 1);
    var addr: [12]u8 = @splat(0);
    addr[0] = AF_NETLINK;
    if (sys.errnoOf(linux.syscall6(.sendto, @bitCast(@as(isize, fd)), @intFromPtr(msg.ptr), msg.len, 0, @intFromPtr(&addr), addr.len)) != 0) return error.Send;
    var out: std.ArrayList(Sock) = .empty;
    var rb: [32768]u8 align(4) = undefined;
    while (true) {
        var pf = [1]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
        const r = sys.poll(&pf, 2000) catch return error.Recv;
        if (r == 0) return error.Timeout;
        const k = sys.read(fd, &rb) catch return error.Recv;
        if (k == 0) return error.Recv;
        const p = try parseReplies(a, rb[0..k], &out);
        if (p.err != 0) return error.Kernel;
        if (p.done) return out.items;
    }
}

/// The socket with this inode, IPv4 or IPv6, any state, with TCP_INFO.
pub fn byInode(a: std.mem.Allocator, inode: u32) Error!?Sock {
    for ([_]u8{ AF_INET, AF_INET6 }) |fam| {
        const socks = try dump(a, fam, 0xffff_ffff, true);
        for (socks) |s| if (s.inode == inode) return s;
    }
    return null;
}

/// Listening TCP sockets, IPv4 and IPv6.
pub fn listening(a: std.mem.Allocator) Error![]Sock {
    var out: std.ArrayList(Sock) = .empty;
    for ([_]u8{ AF_INET, AF_INET6 }) |fam| try out.appendSlice(a, try dump(a, fam, stateBit(TCP_LISTEN), false));
    return out.items;
}

/// An address as text: dotted IPv4, or IPv6 in full hex groups with the
/// longest run of zero groups shortened (`::1`, `fe80::1`); an IPv4-mapped
/// IPv6 address as `::ffff:a.b.c.d`.
pub fn fmtAddr(buf: []u8, family: u8, addr: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (family == AF_INET) {
        w.print("{d}.{d}.{d}.{d}", .{ addr[0], addr[1], addr[2], addr[3] }) catch {};
        return w.buffered();
    }
    var g: [8]u16 = undefined;
    for (&g, 0..) |*x, i| x.* = std.mem.readInt(u16, addr[i * 2 ..][0..2], .big);
    if (g[0] == 0 and g[1] == 0 and g[2] == 0 and g[3] == 0 and g[4] == 0 and g[5] == 0xffff) {
        w.print("::ffff:{d}.{d}.{d}.{d}", .{ addr[12], addr[13], addr[14], addr[15] }) catch {};
        return w.buffered();
    }
    // The longest run of zero groups (at least 2).
    var best: usize = 0;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (g[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and g[j] == 0) j += 1;
        if (j - i > best_len) {
            best = i;
            best_len = j - i;
        }
        i = j;
    }
    if (best_len < 2) best_len = 0;
    i = 0;
    while (i < 8) {
        if (best_len > 0 and i == best) {
            w.writeAll("::") catch {};
            i += best_len;
            continue;
        }
        if (i > 0 and !(best_len > 0 and i == best + best_len)) w.writeAll(":") catch {};
        w.print("{x}", .{g[i]}) catch {};
        i += 1;
    }
    return w.buffered();
}

/// True for loopback: 127.0.0.0/8, ::1, and ::ffff:127.0.0.0/104.
pub fn isLoopback(family: u8, addr: []const u8) bool {
    if (family == AF_INET) return addr[0] == 127;
    if (std.mem.allEqual(u8, addr[0..15], 0) and addr[15] == 1) return true;
    if (std.mem.allEqual(u8, addr[0..10], 0) and addr[10] == 0xff and addr[11] == 0xff) return addr[12] == 127;
    return false;
}

test request {
    var b: [72]u8 = undefined;
    const m = request(&b, AF_INET, stateBit(TCP_LISTEN), true, 7);
    try std.testing.expectEqual(@as(usize, 72), m.len);
    try std.testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, m[4..6], .little));
    try std.testing.expectEqual(@as(u8, 2), m[18]);
    try std.testing.expectEqual(@as(u32, 1 << 10), std.mem.readInt(u32, m[20..24], .little));
}

test parseReplies {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One socket message with an INET_DIAG_INFO attribute, then DONE.
    var b: [16 + 72 + 4 + 64 + 20]u8 = @splat(0);
    const len1: u32 = 16 + 72 + 4 + 64;
    std.mem.writeInt(u32, b[0..4], len1, .little);
    std.mem.writeInt(u16, b[4..6], SOCK_DIAG_BY_FAMILY, .little);
    const m = b[16..];
    m[0] = AF_INET;
    m[1] = TCP_ESTABLISHED;
    std.mem.writeInt(u16, m[4..6], 22, .big);
    std.mem.writeInt(u16, m[6..8], 50123, .big);
    m[8..12].* = .{ 10, 0, 0, 5 };
    m[24..28].* = .{ 192, 0, 2, 7 };
    std.mem.writeInt(u32, m[68..72], 99887, .little);
    std.mem.writeInt(u16, m[72..74], 4 + 64, .little);
    std.mem.writeInt(u16, m[74..76], INET_DIAG_INFO, .little);
    const ti = m[76 .. 76 + 64];
    ti[0] = TCP_ESTABLISHED;
    ti[3] = 2; // probes
    std.mem.writeInt(u32, ti[24..28], 1, .little); // unacked
    std.mem.writeInt(u32, ti[56..60], 61000, .little); // last_ack_recv
    const d = b[len1..];
    std.mem.writeInt(u32, d[0..4], 20, .little);
    std.mem.writeInt(u16, d[4..6], NLMSG_DONE, .little);
    var out: std.ArrayList(Sock) = .empty;
    const p = try parseReplies(a, &b, &out);
    try std.testing.expect(p.done);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    const s = out.items[0];
    try std.testing.expectEqual(@as(u16, 22), s.sport);
    try std.testing.expectEqual(@as(u16, 50123), s.dport);
    try std.testing.expectEqual(@as(u32, 99887), s.inode);
    try std.testing.expectEqual(@as(u8, 2), s.tcp.?.probes);
    try std.testing.expectEqual(@as(u32, 1), s.tcp.?.unacked);
    try std.testing.expectEqual(@as(u32, 61000), s.tcp.?.last_ack_recv);
    var ab: [64]u8 = undefined;
    try std.testing.expectEqualStrings("192.0.2.7", fmtAddr(&ab, s.family, s.dstAddr()));
}

test fmtAddr {
    var b: [64]u8 = undefined;
    var x: [16]u8 = @splat(0);
    x[15] = 1;
    try std.testing.expectEqualStrings("::1", fmtAddr(&b, AF_INET6, &x));
    try std.testing.expect(isLoopback(AF_INET6, &x));
    x = @splat(0);
    x[0] = 0xfe;
    x[1] = 0x80;
    x[15] = 1;
    try std.testing.expectEqualStrings("fe80::1", fmtAddr(&b, AF_INET6, &x));
    try std.testing.expect(!isLoopback(AF_INET6, &x));
    x = @splat(0);
    x[10] = 0xff;
    x[11] = 0xff;
    x[12..16].* = .{ 127, 0, 0, 1 };
    try std.testing.expectEqualStrings("::ffff:127.0.0.1", fmtAddr(&b, AF_INET6, &x));
    try std.testing.expect(isLoopback(AF_INET6, &x));
    x = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1 };
    try std.testing.expectEqualStrings("2001:db8::1:0:0:1", fmtAddr(&b, AF_INET6, &x));
    try std.testing.expect(isLoopback(AF_INET, &.{ 127, 0, 0, 2 }));
    try std.testing.expect(!isLoopback(AF_INET, &.{ 10, 0, 0, 2 }));
}

test {
    std.testing.refAllDecls(@This());
}
