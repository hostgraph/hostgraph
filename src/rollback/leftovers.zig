//! What a session left running (phase 3 step 3, D20): the processes still
//! in its cgroup, `/sys/fs/cgroup/hostgraph/<txid>`, after its root has
//! exited, or after its supervisor died. A rollback stops them before it
//! plans (from the finished log) or acts. Every signal goes through a
//! pidfd whose process was checked to be in the cgroup after the pidfd
//! was opened, so a reused pid is never signalled; what is left after the
//! grace period goes by `cgroup.kill` (5.14), which acts by membership.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const pathutil = @import("../capture/pathutil.zig");

pub const CG_ROOT = "/sys/fs/cgroup/hostgraph";

pub const Proc = struct { pid: i32, comm: []const u8 };

/// The session's cgroup path.
pub fn cgPath(a: std.mem.Allocator, txid: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ CG_ROOT, txid }, 0);
}

/// The processes in the session's cgroup now (empty if it is gone).
pub fn list(a: std.mem.Allocator, txid: []const u8) []Proc {
    const cg = cgPath(a, txid) catch return &.{};
    const p = std.fmt.allocPrintSentinel(a, "{s}/cgroup.procs", .{cg}, 0) catch return &.{};
    const buf = a.alloc(u8, 1 << 16) catch return &.{};
    const s = sys.readFile(p, buf) catch return &.{};
    var out: std.ArrayList(Proc) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    while (it.next()) |l| {
        const pid = std.fmt.parseInt(i32, std.mem.trim(u8, l, " "), 10) catch continue;
        const c = comm(a, pid) orelse continue; // exited since
        out.append(a, .{ .pid = pid, .comm = c }) catch break;
    }
    return out.items;
}

/// An object a process holds open for writing: "major:minor ino", as an
/// event's `id` names it (dev and ino).
pub const Held = []const u8;

/// What the processes hold open for writing: their fds opened for writing
/// (`fdinfo` flags) and their shared writable mappings (`maps` "rw?s").
/// Writes through them produce no event (docs/phases/phase-3.md step 3:
/// the provisional conflict check before the stop).
pub fn heldForWrite(a: std.mem.Allocator, procs: []const Proc) []const Held {
    var out: std.ArrayList(Held) = .empty;
    for (procs) |pr| {
        var pb: [64]u8 = undefined;
        const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd", .{pr.pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch continue;
        defer sys.close(dfd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = dfd };
        while (it.next() catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            var ib: [96]u8 = undefined;
            var fb: [512]u8 = undefined;
            const info = sys.readFile(sys.bufPrintZ(&ib, "/proc/{d}/fdinfo/{s}", .{ pr.pid, e.name }), &fb) catch continue;
            const flags = fdFlags(info) orelse continue;
            if (flags & 3 == 0) continue; // O_RDONLY
            var nb: [64]u8 = undefined;
            const nz = sys.bufPrintZ(&nb, "{s}", .{e.name});
            var stx: sys.Statx = undefined;
            sys.statx(dfd, nz, 0, &stx) catch continue;
            if (stx.mode & 0o170000 != 0o100000) continue; // regular files only
            out.append(a, std.fmt.allocPrint(a, "{d}:{d} {d}", .{ stx.dev_major, stx.dev_minor, stx.ino }) catch continue) catch {};
        }
        const mb = a.alloc(u8, 1 << 20) catch continue;
        const maps = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/maps", .{pr.pid}), mb) catch continue;
        var li = std.mem.tokenizeScalar(u8, maps, '\n');
        while (li.next()) |l| if (sharedWritable(l)) |h| {
            // As stat names it: on btrfs `maps` has another device.
            var mbuf: [96]u8 = undefined;
            var stx: sys.Statx = undefined;
            const range = l[0 .. std.mem.findScalar(u8, l, ' ') orelse 0];
            if (range.len > 0 and range.len < 48) if (sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&mbuf, "/proc/{d}/map_files/{s}", .{ pr.pid, range }), 0, &stx)) |_| {
                out.append(a, std.fmt.allocPrint(a, "{d}:{d} {d}", .{ stx.dev_major, stx.dev_minor, stx.ino }) catch continue) catch {};
                continue;
            } else |_| {};
            out.append(a, std.fmt.allocPrint(a, "{d}:{d} {d}", .{ h.maj, h.min, h.ino }) catch continue) catch {};
        };
    }
    return out.items;
}

/// What a session's command left running, and what that holds open for
/// writing: walked until two walks in a row find the same, so that
/// neither a child forked nor an fd passed on during a walk escapes. All
/// walks' finds together.
pub const Left = struct { procs: []const Proc, held: []const Held, unstable: bool };

pub fn walk(a: std.mem.Allocator, txid: []const u8) Left {
    var held: std.StringArrayHashMapUnmanaged(void) = .empty;
    var procs: []const Proc = list(a, txid);
    var round: usize = 0;
    while (round < 20) : (round += 1) {
        const before = held.count();
        for (heldForWrite(a, procs)) |h| held.put(a, h, {}) catch return .{ .procs = procs, .held = held.keys(), .unstable = true };
        const now = list(a, txid);
        const same = now.len == procs.len and for (now, procs) |x, y| {
            if (x.pid != y.pid) break false;
        } else true;
        procs = now;
        if (same and round > 0 and held.count() == before) return .{ .procs = procs, .held = held.keys(), .unstable = false };
    }
    return .{ .procs = procs, .held = held.keys(), .unstable = true };
}

/// `flags:` of an fdinfo file (octal).
fn fdFlags(info: []const u8) ?u32 {
    var it = std.mem.tokenizeScalar(u8, info, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "flags:")) {
        return std.fmt.parseInt(u32, std.mem.trim(u8, l["flags:".len..], " \t"), 8) catch null;
    };
    return null;
}

/// A `maps` line of a shared writable file mapping: its device (hex
/// major:minor) and inode.
fn sharedWritable(l: []const u8) ?struct { maj: u32, min: u32, ino: u64 } {
    var f = std.mem.tokenizeScalar(u8, l, ' ');
    _ = f.next() orelse return null;
    const perms = f.next() orelse return null;
    if (perms.len < 4 or perms[1] != 'w' or perms[3] != 's') return null;
    _ = f.next() orelse return null;
    const dev = f.next() orelse return null;
    const ino = std.fmt.parseInt(u64, f.next() orelse return null, 10) catch return null;
    if (ino == 0) return null;
    const c = std.mem.indexOfScalar(u8, dev, ':') orelse return null;
    return .{
        .maj = std.fmt.parseInt(u32, dev[0..c], 16) catch return null,
        .min = std.fmt.parseInt(u32, dev[c + 1 ..], 16) catch return null,
        .ino = ino,
    };
}

test "fdFlags, sharedWritable" {
    try std.testing.expectEqual(@as(?u32, 0o102001), fdFlags("pos:\t0\nflags:\t0102001\nmnt_id:\t30\n"));
    try std.testing.expectEqual(@as(?u32, null), fdFlags("pos:\t0\n"));
    const h = sharedWritable("7f1c2a000000-7f1c2a001000 rw-s 00000000 fc:01 131090                     /var/x").?;
    try std.testing.expectEqual(@as(u32, 0xfc), h.maj);
    try std.testing.expectEqual(@as(u32, 1), h.min);
    try std.testing.expectEqual(@as(u64, 131090), h.ino);
    try std.testing.expect(sharedWritable("7f1c2a000000-7f1c2a001000 rw-p 00000000 fc:01 131090 /var/x") == null);
    try std.testing.expect(sharedWritable("7f1c2a000000-7f1c2a001000 r--s 00000000 fc:01 131090 /var/x") == null);
    try std.testing.expect(sharedWritable("7ffd1000-7ffd2000 rw-s 00000000 00:00 0 [anon]") == null);
}

fn comm(a: std.mem.Allocator, pid: i32) ?[]const u8 {
    var pb: [48]u8 = undefined;
    var b: [64]u8 = undefined;
    const s = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/comm", .{pid}), &b) catch return null;
    return a.dupe(u8, std.mem.trimEnd(u8, s, "\n")) catch null;
}

/// Whether `/proc/<pid>/cgroup` content puts the process in the session's
/// cgroup (cgroup v2: "0::/hostgraph/<txid>").
pub fn inCgroup(content: []const u8, txid: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, content, '\n');
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "0::")) continue;
        const path = l[3..];
        const want = "/hostgraph/";
        return path.len == want.len + txid.len and std.mem.startsWith(u8, path, want) and std.mem.eql(u8, path[want.len..], txid);
    }
    return false;
}

/// `populated` of the session's cgroup; null if it is gone.
pub fn populated(a: std.mem.Allocator, txid: []const u8) ?bool {
    const cg = cgPath(a, txid) catch return null;
    var pb: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    const s = sys.readFile(sys.bufPrintZ(&pb, "{s}/cgroup.events", .{cg}), &b) catch return null;
    return pathutil.cgroupPopulated(s);
}

pub const Result = struct {
    /// Processes sent SIGTERM.
    termed: usize = 0,
    /// The grace period passed with processes left: `cgroup.kill` was used.
    killed: bool = false,
    /// The cgroup is empty (or gone) at the end.
    empty: bool = true,
};

/// SIGTERM to every process in the cgroup, up to `grace_ms` for it to
/// empty, then `cgroup.kill` and up to 5 s more.
pub fn stop(a: std.mem.Allocator, txid: []const u8, grace_ms: i64) Result {
    var r = Result{};
    for (list(a, txid)) |p| {
        const fd = sys.pidfdOpen(p.pid) catch continue; // gone
        defer sys.close(fd);
        var pb: [48]u8 = undefined;
        var b: [4096]u8 = undefined;
        const cg = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/cgroup", .{p.pid}), &b) catch continue;
        if (!inCgroup(cg, txid)) continue; // the pid is someone else's now
        sys.pidfdSendSignal(fd, sys.SIGTERM) catch continue;
        r.termed += 1;
    }
    if (waitEmpty(a, txid, grace_ms)) return r;
    r.killed = true;
    if (cgPath(a, txid)) |cg| {
        var pb: [256]u8 = undefined;
        if (sys.open(sys.bufPrintZ(&pb, "{s}/cgroup.kill", .{cg}), sys.O_WRONLY | sys.O_CLOEXEC, 0)) |fd| {
            sys.writeAll(fd, "1") catch {};
            sys.close(fd);
        } else |_| {}
    } else |_| {}
    r.empty = waitEmpty(a, txid, 5000);
    return r;
}

/// SIGHUP to the session's root (pidfd, membership checked), as a hangup
/// would, then up to `ms` for it to exit. False if it was not signalled
/// (gone, or no longer the session's).
pub fn hangupRoot(txid: []const u8, root: i32, ms: i32) bool {
    const fd = sys.pidfdOpen(root) catch return false;
    defer sys.close(fd);
    var pb: [48]u8 = undefined;
    var b: [4096]u8 = undefined;
    const cg = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/cgroup", .{root}), &b) catch return false;
    if (!inCgroup(cg, txid)) return false;
    sys.pidfdSendSignal(fd, sys.SIGHUP) catch return false;
    var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
    _ = sys.poll(&fds, ms) catch {};
    return true;
}

fn waitEmpty(a: std.mem.Allocator, txid: []const u8, ms: i64) bool {
    const t0 = monoMs();
    while (true) {
        const p = populated(a, txid) orelse return true;
        if (!p) return true;
        if (monoMs() - t0 >= ms) return false;
        sys.sleepMs(50);
    }
}

/// Remove the (empty) cgroup a crashed supervisor left. True if it is gone.
pub fn remove(a: std.mem.Allocator, txid: []const u8) bool {
    const cg = cgPath(a, txid) catch return false;
    sys.unlinkat(sys.AT_FDCWD, cg, sys.AT_REMOVEDIR) catch return sys.last_errno == sys.ENOENT;
    return true;
}

/// Wait up to `ms` for process `pid` to exit (pidfd). True if it did (or
/// was gone).
pub fn waitExit(pid: i32, ms: i32) bool {
    const fd = sys.pidfdOpen(pid) catch return true;
    defer sys.close(fd);
    var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
    const n = sys.poll(&fds, ms) catch return false;
    return n > 0;
}

fn monoMs() i64 {
    const ts = sys.clockMonotonic();
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

test inCgroup {
    const t = std.testing;
    try t.expect(inCgroup("0::/hostgraph/20261218T1-ab\n", "20261218T1-ab"));
    try t.expect(!inCgroup("0::/hostgraph/20261218T1-abc\n", "20261218T1-ab"));
    try t.expect(!inCgroup("0::/user.slice/x\n", "20261218T1-ab"));
    try t.expect(!inCgroup("0::/hostgraph/20261218T1-ab/sub\n", "20261218T1-ab"));
    try t.expect(!inCgroup("", "x"));
}
