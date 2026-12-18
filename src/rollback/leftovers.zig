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
