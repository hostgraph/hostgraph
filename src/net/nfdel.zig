//! Delete an nf_tables table or chain over netlink, without `nft`
//! (phase 2 step 13): a table iptables-nft created in a session cannot be
//! deleted with iptables, and `nft` may not be installed (Debian 13's
//! default has only iptables). One batch (begin, delete, end) with an
//! acknowledgement; the kernel refuses a chain that still has rules or is
//! referenced (EBUSY), and deleting a table deletes what is in it, so the
//! caller checks it is empty first.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("../linux/sys.zig");

const NETLINK_NETFILTER = 12;
const NFNL_SUBSYS_NFTABLES = 10;
const NFT_MSG_DELTABLE = 2;
const NFT_MSG_DELCHAIN = 5;
const NFNL_MSG_BATCH_BEGIN = 0x10;
const NFNL_MSG_BATCH_END = 0x11;
const NLM_F_REQUEST = 1;
const NLM_F_ACK = 4;
const NLMSG_ERROR = 2;
const NFTA_TABLE_NAME = 1;
const NFTA_CHAIN_TABLE = 1;
const NFTA_CHAIN_NAME = 3;

pub fn familyNumber(f: []const u8) ?u8 {
    const names = [_]struct { n: []const u8, v: u8 }{
        .{ .n = "inet", .v = 1 }, .{ .n = "ip", .v = 2 }, .{ .n = "arp", .v = 3 },
        .{ .n = "netdev", .v = 5 }, .{ .n = "bridge", .v = 7 }, .{ .n = "ip6", .v = 10 },
    };
    for (names) |x| if (std.mem.eql(u8, x.n, f)) return x.v;
    return null;
}

const Msg = struct {
    buf: [512]u8 = undefined,
    n: usize = 0,

    fn put(m: *Msg, bytes: []const u8) !void {
        if (m.n + bytes.len > m.buf.len) return error.TooLong;
        @memcpy(m.buf[m.n..][0..bytes.len], bytes);
        m.n += bytes.len;
    }

    fn pad(m: *Msg) !void {
        while (m.n % 4 != 0) try m.put(&.{0});
    }

    /// nlmsghdr + nfgenmsg; returns the header's offset.
    fn begin(m: *Msg, typ: u16, flags: u16, seq: u32, family: u8, res_id: u16) !usize {
        const at = m.n;
        var h: [16]u8 = @splat(0);
        std.mem.writeInt(u16, h[4..6], typ, .little);
        std.mem.writeInt(u16, h[6..8], flags, .little);
        std.mem.writeInt(u32, h[8..12], seq, .little);
        try m.put(&h);
        var g: [4]u8 = .{ family, 0, 0, 0 };
        std.mem.writeInt(u16, g[2..4], res_id, .big);
        try m.put(&g);
        return at;
    }

    fn attr(m: *Msg, typ: u16, s: []const u8) !void {
        var h: [4]u8 = undefined;
        std.mem.writeInt(u16, h[0..2], @intCast(4 + s.len + 1), .little);
        std.mem.writeInt(u16, h[2..4], typ, .little);
        try m.put(&h);
        try m.put(s);
        try m.put(&.{0});
        try m.pad();
    }

    fn end(m: *Msg, at: usize) void {
        std.mem.writeInt(u32, m.buf[at..][0..4], @intCast(m.n - at), .little);
    }
};

pub const Error = error{ NoFamily, TooLong, Socket, Send, Recv, NoAck } || error{Kernel};

/// Delete table `family table`, or its chain `chain` when given. On a
/// refusal, `errno` holds the kernel's error (ENOENT: already gone).
pub fn delete(family: []const u8, table: []const u8, chain: ?[]const u8, errno: *u32) Error!void {
    errno.* = 0;
    const fam = familyNumber(family) orelse return error.NoFamily;
    var m = Msg{};
    const b = try m.begin(NFNL_MSG_BATCH_BEGIN, NLM_F_REQUEST, 1, 0, NFNL_SUBSYS_NFTABLES);
    m.end(b);
    const typ: u16 = (NFNL_SUBSYS_NFTABLES << 8) | @as(u16, if (chain != null) NFT_MSG_DELCHAIN else NFT_MSG_DELTABLE);
    const d = try m.begin(typ, NLM_F_REQUEST | NLM_F_ACK, 2, fam, 0);
    if (chain) |c| {
        try m.attr(NFTA_CHAIN_TABLE, table);
        try m.attr(NFTA_CHAIN_NAME, c);
    } else try m.attr(NFTA_TABLE_NAME, table);
    m.end(d);
    const e = try m.begin(NFNL_MSG_BATCH_END, NLM_F_REQUEST, 3, 0, NFNL_SUBSYS_NFTABLES);
    m.end(e);

    const fd = sys.socket(16, 3 | sys.SOCK_CLOEXEC, NETLINK_NETFILTER) catch return error.Socket;
    defer sys.close(fd);
    var addr: [12]u8 = @splat(0);
    addr[0] = 16;
    if (sys.errnoOf(linux.syscall6(.sendto, @bitCast(@as(isize, fd)), @intFromPtr(&m.buf), m.n, 0, @intFromPtr(&addr), addr.len)) != 0) return error.Send;
    // The acknowledgement of message 2 (an error message with error 0 on
    // success). Wait at most 5 s.
    var rb: [4096]u8 = undefined;
    while (true) {
        var pf = [1]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
        const r = sys.poll(&pf, 5000) catch return error.Recv;
        if (r == 0) return error.NoAck;
        const k = sys.read(fd, &rb) catch return error.Recv;
        var off: usize = 0;
        while (off + 16 <= k) {
            const len = std.mem.readInt(u32, rb[off..][0..4], .little);
            if (len < 16 or off + len > k) break;
            const t = std.mem.readInt(u16, rb[off + 4 ..][0..2], .little);
            const seq = std.mem.readInt(u32, rb[off + 8 ..][0..4], .little);
            if (t == NLMSG_ERROR and len >= 20) {
                const err = std.mem.readInt(i32, rb[off + 16 ..][0..4], .little);
                if (err != 0) {
                    errno.* = @intCast(-err);
                    return error.Kernel;
                }
                if (seq == 2) return;
            }
            off += std.mem.alignForward(usize, len, 4);
        }
    }
}

test "delete message" {
    const t = std.testing;
    try t.expectEqual(@as(?u8, 10), familyNumber("ip6"));
    try t.expectEqual(@as(?u8, null), familyNumber("ipx"));
}
