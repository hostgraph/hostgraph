//! nf_tables generation listener (phase 2 step 13, D11): which process
//! committed each nf_tables transaction during the session.
//!
//! The supervisor joins the NFNLGRP_NFTABLES multicast group of
//! NETLINK_NETFILTER. Every commit in its network namespace sends the
//! changed objects, then one NFT_MSG_NEWGEN with the generation, the pid
//! and the name of the committing process. The tables named by the object
//! messages before a NEWGEN are that commit's tables. Commits by session
//! processes become `net` events (`via: "nf_tables"`) in the session's
//! step; commits by others (docker, fail2ban) become `net` events with
//! `outside_pid`, so the session-end diff knows they are not the
//! session's.
//!
//! Joining the group loads nf_tables. So the listener starts with the
//! session only when nf_tables is loaded already; otherwise the first
//! session process that opens a NETLINK_NETFILTER socket starts it (in
//! its socket() notification, before it can commit anything: capture.zig
//! netlinkSocket). Without the module there are no tables to change.
//!
//! The pid is matched against the processes the supervisor knows (exec
//! and notification events), then the thread's group leader; a /proc
//! cgroup lookup is the fallback, marked `pid_from: "proc"`. Messages are
//! read before exited children are reaped (session.zig), so a committer
//! that just exited is still known.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("../linux/sys.zig");
const capture = @import("../capture/capture.zig");
const event = @import("../events/event.zig");
const pathutil = @import("../capture/pathutil.zig");

const NETLINK_NETFILTER = 12;
const SOL_NETLINK = 270;
const NETLINK_ADD_MEMBERSHIP = 1;
const NFNLGRP_NFTABLES = 7;
const SOL_SOCKET = 1;
const SO_RCVBUF = 8;
const SO_RCVBUFFORCE = 33;
const ENOBUFS = 105;

const NFNL_SUBSYS_NFTABLES = 10;
const NFT_MSG_NEWGEN = 15;
const NFT_MSG_GETGEN = 16;
const NFTA_GEN_ID = 1;
const NFTA_GEN_PROC_PID = 2;
const NFTA_GEN_PROC_NAME = 3;

pub const Listener = struct {
    gpa: std.mem.Allocator,
    fd: sys.fd_t = -1,
    /// The socket's buffer overflowed (ENOBUFS): messages were lost, and a
    /// commit may be cut (its generation there, some of its objects not).
    /// None is logged until the queue was empty (`lost`) and one more has
    /// gone by (`torn`): the log then lacks their generations (attr.zig).
    lost: bool = false,
    torn: bool = false,
    /// Objects of the commit in progress ("chain F T C", ...).
    pending: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn deinit(l: *Listener) void {
        if (l.fd >= 0) sys.close(l.fd);
        l.fd = -1;
        l.clearPending();
        l.pending.deinit(l.gpa);
    }

    /// At session start: listen if nf_tables is loaded.
    pub fn start(l: *Listener) void {
        if (@import("snapshot.zig").absent(.nf_tables) == null) l.open();
    }

    /// A session process opens a NETLINK_NETFILTER socket: listen from now
    /// on. (Without it the log lacks the generations: attr.zig.)
    pub fn ensure(l: *Listener) void {
        if (l.fd < 0) l.open();
    }

    fn open(l: *Listener) void {
        const fd = sys.socket(16, 3 | sys.SOCK_NONBLOCK | sys.SOCK_CLOEXEC, NETLINK_NETFILTER) catch return;
        var addr: [12]u8 = @splat(0); // sockaddr_nl: family, pad, pid 0, groups 0
        addr[0] = 16;
        if (sys.errnoOf(linux.syscall3(.bind, @bitCast(@as(isize, fd)), @intFromPtr(&addr), addr.len)) != 0) return sys.close(fd);
        const grp: u32 = NFNLGRP_NFTABLES;
        if (sys.errnoOf(linux.syscall5(.setsockopt, @bitCast(@as(isize, fd)), SOL_NETLINK, NETLINK_ADD_MEMBERSHIP, @intFromPtr(&grp), 4)) != 0) return sys.close(fd);
        // A large ruleset load (docker, ufw) sends one message per rule.
        const size: u32 = 8 << 20;
        if (sys.errnoOf(linux.syscall5(.setsockopt, @bitCast(@as(isize, fd)), SOL_SOCKET, SO_RCVBUFFORCE, @intFromPtr(&size), 4)) != 0)
            _ = linux.syscall5(.setsockopt, @bitCast(@as(isize, fd)), SOL_SOCKET, SO_RCVBUF, @intFromPtr(&size), 4);
        l.fd = fd;
    }

    fn clearPending(l: *Listener) void {
        for (l.pending.keys()) |k| l.gpa.free(k);
        l.pending.clearRetainingCapacity();
    }

    /// Read every queued message; emit an event per commit.
    pub fn drain(l: *Listener, h: *capture.Handler) void {
        if (l.fd < 0) return;
        var buf: [65536]u8 align(4) = undefined;
        while (true) {
            const rc = linux.syscall6(.recvfrom, @bitCast(@as(isize, l.fd)), @intFromPtr(&buf), buf.len, 0x40, 0, 0); // MSG_DONTWAIT
            const e = sys.errnoOf(rc);
            if (e == sys.EINTR) continue;
            if (e == ENOBUFS) {
                l.lost = true;
                l.torn = true;
                continue;
            }
            if (e != 0 or rc == 0) {
                l.lost = false;
                return;
            }
            l.parse(h, buf[0..rc]);
        }
    }

    fn parse(l: *Listener, h: *capture.Handler, data: []const u8) void {
        var off: usize = 0;
        while (off + 16 <= data.len) {
            const len = std.mem.readInt(u32, data[off..][0..4], .little);
            if (len < 16 or off + len > data.len) return;
            const typ = std.mem.readInt(u16, data[off + 4 ..][0..2], .little);
            const msg = data[off .. off + len];
            off += std.mem.alignForward(usize, len, 4);
            if (typ >> 8 != NFNL_SUBSYS_NFTABLES or msg.len < 20) continue;
            const family = msg[16];
            const attrs = msg[20..];
            if (typ & 0xff == NFT_MSG_NEWGEN) {
                l.commit(h, attrs);
                continue;
            }
            // Every object message has its table's name as attribute 1;
            // chains, rules, sets and elements name their chain or set.
            const tname = std.mem.sliceTo(attr(attrs, 1) orelse continue, 0);
            const fam = familyName(family);
            const k = switch (typ & 0xff) {
                3, 5 => objKey(l.gpa, "chain", fam, tname, attr(attrs, 3)),
                6, 8 => objKey(l.gpa, "chain", fam, tname, attr(attrs, 2)),
                9, 11, 12, 14 => objKey(l.gpa, "set", fam, tname, attr(attrs, 2)),
                // Tables, stateful objects, flowtables: the whole table.
                else => objKey(l.gpa, "table", fam, tname, null),
            } orelse continue;
            if (l.pending.contains(k)) {
                l.gpa.free(k);
            } else l.pending.put(l.gpa, k, {}) catch l.gpa.free(k);
        }
    }

    fn commit(l: *Listener, h: *capture.Handler, attrs: []const u8) void {
        defer l.clearPending();
        if (l.torn) {
            l.torn = l.lost;
            return;
        }
        const gen: ?u32 = if (attr(attrs, NFTA_GEN_ID)) |v| (if (v.len >= 4) std.mem.readInt(u32, v[0..4], .big) else null) else null;
        const pid: i32 = if (attr(attrs, NFTA_GEN_PROC_PID)) |v| (if (v.len >= 4) @bitCast(std.mem.readInt(u32, v[0..4], .big)) else 0) else 0;
        const pname: []const u8 = if (attr(attrs, NFTA_GEN_PROC_NAME)) |v| std.mem.sliceTo(v, 0) else "";
        // A commit that changed nothing (an empty batch) is not a change.
        if (l.pending.count() == 0) return;
        const who = sessionPid(h, pid);
        var cb: [64][]const u8 = undefined;
        var nb: [300]u8 = undefined;
        var ev = event.Event{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .net,
            .path = null,
            .sys = "nf_tables",
            .via = "nf_tables",
            .gen = gen,
            .objects = l.pending.keys(),
        };
        if (who) |w| {
            ev.pid = w.tgid;
            ev.step = h.procs.stepOf(w.tgid);
            ev.chain = h.procs.chain(w.tgid, &cb);
            if (w.from_proc) ev.pid_from = "proc";
        } else {
            ev.outside_pid = pid;
            ev.outside_name = withService(&nb, pid, pname) orelse pname;
        }
        _ = h.emit(ev, false) catch {};
    }
};

/// The generation of this network namespace's nf_tables: one more with
/// every commit, whoever makes it (not with a read, `nft -c` or a commit
/// that fails). null: not known.
pub fn generation() ?u32 {
    const fd = sys.socket(16, 3 | sys.SOCK_NONBLOCK | sys.SOCK_CLOEXEC, NETLINK_NETFILTER) catch return null;
    defer sys.close(fd);
    // nlmsghdr (length, type, NLM_F_REQUEST, sequence, port), nfgenmsg.
    const msg = [20]u8{ 20, 0, 0, 0, NFT_MSG_GETGEN, NFNL_SUBSYS_NFTABLES, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const to = [12]u8{ 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (sys.errnoOf(linux.syscall6(.sendto, @bitCast(@as(isize, fd)), @intFromPtr(&msg), msg.len, 0, @intFromPtr(&to), to.len)) != 0) return null;
    // Answered before sendto returns.
    var b: [4096]u8 = undefined;
    const n = sys.read(fd, &b) catch return null;
    if (n < 20 or b[4] != NFT_MSG_NEWGEN or b[5] != NFNL_SUBSYS_NFTABLES) return null;
    const v = attr(b[20..n], NFTA_GEN_ID) orelse return null;
    return if (v.len == 4) std.mem.readInt(u32, v[0..4], .big) else null;
}

/// "iptables (docker.service)": with the service `pid` runs in, if it is
/// still there to be asked and runs in one.
fn withService(out: []u8, pid: i32, name: []const u8) ?[]const u8 {
    var pb: [64]u8 = undefined;
    var b: [2048]u8 = undefined;
    const cg = std.mem.trimEnd(u8, sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/cgroup", .{pid}), &b) catch return null, "\n");
    if (!std.mem.endsWith(u8, cg, ".service")) return null;
    return std.fmt.bufPrint(out, "{s} ({s})", .{ name, cg[(std.mem.lastIndexOfScalar(u8, cg, '/') orelse return null) + 1 ..] }) catch null;
}

const Who = struct { tgid: i32, from_proc: bool };

/// The session process behind `pid` (a thread id), or null.
fn sessionPid(h: *capture.Handler, pid: i32) ?Who {
    if (pid <= 0) return null;
    if (h.procs.get(pid) != null) return .{ .tgid = pid, .from_proc = false };
    var pb: [64]u8 = undefined;
    var b: [2048]u8 = undefined;
    const st = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/status", .{pid}), &b) catch return null;
    const tgid = std.fmt.parseInt(i32, pathutil.statusField(st, "Tgid") orelse return null, 10) catch return null;
    if (h.procs.get(tgid) != null) return .{ .tgid = tgid, .from_proc = false };
    // Fallback: still alive, in the session's cgroup.
    const cg = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/cgroup", .{tgid}), &b) catch return null;
    if (inCgroup(cg, h.cgroup)) return .{ .tgid = tgid, .from_proc = true };
    return null;
}

/// `/proc/<pid>/cgroup` (v2: "0::/path") names the session's cgroup
/// (`cg_path` is under /sys/fs/cgroup) or one below it.
fn inCgroup(cg: []const u8, cg_path: []const u8) bool {
    const root = "/sys/fs/cgroup";
    if (!std.mem.startsWith(u8, cg_path, root)) return false;
    const rel = cg_path[root.len..];
    var it = std.mem.splitScalar(u8, cg, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "0::")) continue;
        const p = l[3..];
        if (std.mem.eql(u8, p, rel)) return true;
        if (std.mem.startsWith(u8, p, rel) and p.len > rel.len and p[rel.len] == '/') return true;
    }
    return false;
}

/// "KIND F T NAME" (or "table F T" without a name), owned by `gpa`.
fn objKey(gpa: std.mem.Allocator, kind: []const u8, fam: []const u8, table: []const u8, name: ?[]const u8) ?[]u8 {
    if (name) |n| return std.fmt.allocPrint(gpa, "{s} {s} {s} {s}", .{ kind, fam, table, std.mem.sliceTo(n, 0) }) catch null;
    return std.fmt.allocPrint(gpa, "table {s} {s}", .{ fam, table }) catch null;
}

fn familyName(f: u8) []const u8 {
    return switch (f) {
        1 => "inet",
        2 => "ip",
        3 => "arp",
        5 => "netdev",
        7 => "bridge",
        10 => "ip6",
        else => "unknown",
    };
}

/// The payload of top-level attribute `typ`, or null.
fn attr(attrs: []const u8, typ: u16) ?[]const u8 {
    var off: usize = 0;
    while (off + 4 <= attrs.len) {
        const len = std.mem.readInt(u16, attrs[off..][0..2], .little);
        const t = std.mem.readInt(u16, attrs[off + 2 ..][0..2], .little) & 0x3fff;
        if (len < 4 or off + len > attrs.len) return null;
        if (t == typ) return attrs[off + 4 .. off + len];
        off += std.mem.alignForward(usize, len, 4);
    }
    return null;
}

test "attributes and helpers" {
    const t = std.testing;
    // NFTA_GEN_ID 7, NFTA_GEN_PROC_PID 1234, NFTA_GEN_PROC_NAME "nft"
    const a = [_]u8{ 8, 0, 1, 0, 0, 0, 0, 7, 8, 0, 2, 0, 0, 0, 4, 0xd2, 8, 0, 3, 0, 'n', 'f', 't', 0 };
    try t.expectEqual(@as(u32, 7), std.mem.readInt(u32, attr(&a, 1).?[0..4], .big));
    try t.expectEqual(@as(u32, 1234), std.mem.readInt(u32, attr(&a, 2).?[0..4], .big));
    try t.expectEqualStrings("nft", std.mem.sliceTo(attr(&a, 3).?, 0));
    try t.expect(attr(&a, 4) == null);
    try t.expect(inCgroup("0::/hostgraph/abc\n", "/sys/fs/cgroup/hostgraph/abc"));
    try t.expect(inCgroup("0::/hostgraph/abc/sub\n", "/sys/fs/cgroup/hostgraph/abc"));
    try t.expect(!inCgroup("0::/hostgraph/abcd\n", "/sys/fs/cgroup/hostgraph/abc"));
}
