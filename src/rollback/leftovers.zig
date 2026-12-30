//! What a session left running (phase 3 step 3, D20): the processes still
//! in its cgroup, `/sys/fs/cgroup/hostgraph/<txid>` (or one it made beneath), after its root has
//! exited, or after its supervisor died. A rollback stops them before it
//! plans (from the finished log) or acts. Every signal goes through a
//! pidfd whose process was checked to be in the cgroup after the pidfd
//! was opened, so a reused pid is never signalled; what is left after the
//! grace period goes by `cgroup.kill` (5.14), which acts by membership.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const pathutil = @import("../capture/pathutil.zig");
const inSession = @import("../supervisor/control.zig").inSession;

pub const CG_ROOT = "/sys/fs/cgroup/hostgraph";

pub const Proc = struct { pid: i32, comm: []const u8 };

/// The session's cgroup path.
pub fn cgPath(a: std.mem.Allocator, txid: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ CG_ROOT, txid }, 0);
}

/// The processes in the session's cgroup now (empty if it is gone).
pub fn list(a: std.mem.Allocator, txid: []const u8) []Proc {
    var whole = true;
    return listed(a, txid, &whole);
}

/// As `list`; `whole.*` becomes false when some could not be listed.
pub fn listed(a: std.mem.Allocator, txid: []const u8, whole: *bool) []Proc {
    var out: std.ArrayList(Proc) = .empty;
    for (tree(a, txid, whole)) |cg| {
        const s = (readWhole(a, std.fmt.allocPrintSentinel(a, "{s}/cgroup.procs", .{cg}, 0) catch {
            whole.* = false;
            break;
        }) catch {
            whole.* = false;
            continue;
        }) orelse continue;
        var it = std.mem.tokenizeScalar(u8, s, '\n');
        while (it.next()) |l| {
            const pid = std.fmt.parseInt(i32, std.mem.trim(u8, l, " "), 10) catch continue;
            const c = comm(a, pid) orelse continue; // exited since
            out.append(a, .{ .pid = pid, .comm = c }) catch {
                whole.* = false;
                break;
            };
        }
    }
    return out.items;
}

/// The session's cgroup and every one beneath it, a parent before its children.
fn tree(a: std.mem.Allocator, txid: []const u8, whole: *bool) []const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = .empty;
    grow(a, txid, &out) catch {
        whole.* = false;
    };
    return out.items;
}

fn grow(a: std.mem.Allocator, txid: []const u8, out: *std.ArrayList([:0]const u8)) !void {
    try out.append(a, try cgPath(a, txid));
    var i: usize = 0;
    while (i < out.items.len) : (i += 1) {
        const fd = sys.open(out.items[i], sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch if (gone()) continue else return error.Unseen;
        defer sys.close(fd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = fd };
        while (it.next() catch if (gone()) null else return error.Unseen) |e| if (e.kind == 4)
            try out.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ out.items[i], e.name }, 0));
    }
}

/// A file of /proc or the cgroup filesystem (its size is not known
/// before), whole; null: what it belongs to is gone.
fn readWhole(a: std.mem.Allocator, path: [*:0]const u8) error{Unseen}!?[]const u8 {
    const fd = sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return if (gone()) null else error.Unseen;
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        out.ensureUnusedCapacity(a, 1 << 16) catch return error.Unseen;
        const n = sys.read(fd, out.unusedCapacitySlice()) catch return if (gone()) null else error.Unseen;
        if (n == 0) return out.items;
        out.items.len += n;
    }
}

/// The last error says that the process, thread, fd or cgroup is gone.
fn gone() bool {
    return switch (sys.last_errno) {
        sys.ENOENT, sys.ESRCH, sys.ENODEV => true,
        else => false,
    };
}

/// An object a process holds open for writing: "major:minor ino", as an
/// event's `id` names it (dev and ino).
pub const Held = []const u8;

/// What processes hold open for writing; `whole` false: something of
/// them could not be read (not because it ended), so any object may be.
pub const Holds = struct { held: []const Held, whole: bool };

/// What the processes hold open for writing: their fds opened for writing
/// (`fdinfo` flags; also of a thread with a table of its own) and their
/// shared writable mappings (`maps` "rw?s"). Writes through them produce
/// no event (docs/phases/phase-3.md step 3: the provisional conflict
/// check before the stop).
pub fn heldForWrite(a: std.mem.Allocator, procs: []const Proc) Holds {
    var w = Walk{ .a = a };
    for (procs) |pr| w.process(pr.pid) catch {
        w.whole = false;
    };
    return .{ .held = w.out.items, .whole = w.whole };
}

const Walk = struct {
    a: std.mem.Allocator,
    out: std.ArrayList(Held) = .empty,
    whole: bool = true,

    const E = error{ Unseen, OutOfMemory };

    fn add(w: *Walk, maj: u32, min: u32, ino: u64) E!void {
        try w.out.append(w.a, try std.fmt.allocPrint(w.a, "{d}:{d} {d}", .{ maj, min, ino }));
    }

    fn process(w: *Walk, pid: i32) E!void {
        var pb: [64]u8 = undefined;
        const tfd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/task", .{pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return if (gone()) {} else error.Unseen;
        defer sys.close(tfd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = tfd };
        var mapped = false;
        while (it.next() catch return if (gone()) {} else error.Unseen) |e| {
            const tid = std.fmt.parseInt(i32, e.name, 10) catch continue;
            // Threads share one address space: that of the first that has
            // one (a leader that ended has none).
            if (!mapped) mapped = try w.maps(pid, tid);
            // And one table of fds, unless one has its own.
            if (tid == pid or !sys.sameFiles(pid, tid)) try w.fds(tid);
        }
    }

    fn fds(w: *Walk, tid: i32) E!void {
        var pb: [64]u8 = undefined;
        const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd", .{tid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return if (gone()) {} else error.Unseen;
        defer sys.close(dfd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = dfd };
        while (it.next() catch return if (gone()) {} else error.Unseen) |e| {
            var ib: [96]u8 = undefined;
            var fb: [512]u8 = undefined;
            const info = sys.readFile(sys.bufPrintZ(&ib, "/proc/{d}/fdinfo/{s}", .{ tid, e.name }), &fb) catch if (gone()) continue else return error.Unseen;
            const flags = fdFlags(info) orelse return error.Unseen;
            if (flags & 3 == 0) continue; // O_RDONLY
            var nb: [64]u8 = undefined;
            var stx: sys.Statx = undefined;
            sys.statx(dfd, sys.bufPrintZ(&nb, "{s}", .{e.name}), 0, &stx) catch if (gone()) continue else return error.Unseen;
            if (stx.mode & 0o170000 != 0o100000) continue; // regular files only
            try w.add(stx.dev_major, stx.dev_minor, stx.ino);
        }
    }

    /// False: the thread has no address space (it ended).
    fn maps(w: *Walk, pid: i32, tid: i32) E!bool {
        var pb: [64]u8 = undefined;
        const s = (try readWhole(w.a, sys.bufPrintZ(&pb, "/proc/{d}/maps", .{tid}))) orelse return false;
        var li = std.mem.tokenizeScalar(u8, s, '\n');
        while (li.next()) |l| if (sharedWritable(l)) |h| {
            // As stat names it: on btrfs `maps` has another device.
            var mbuf: [96]u8 = undefined;
            var stx: sys.Statx = undefined;
            const range = l[0 .. std.mem.findScalar(u8, l, ' ') orelse 0];
            if (range.len > 0 and range.len < 48) if (sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&mbuf, "/proc/{d}/map_files/{s}", .{ pid, range }), 0, &stx)) |_| {
                try w.add(stx.dev_major, stx.dev_minor, stx.ino);
                continue;
            } else |_| {};
            try w.add(h.maj, h.min, h.ino);
        };
        return s.len > 0;
    }
};

/// What a session's command left running, and what that holds open for
/// writing: walked until two walks in a row find the same, so that
/// neither a child forked nor an fd passed on during a walk escapes. All
/// walks' finds together. `unstable`: no two walks agreed, or one could
/// not see everything.
pub const Left = struct { procs: []const Proc, held: []const Held, unstable: bool };

pub fn walk(a: std.mem.Allocator, txid: []const u8) Left {
    var held: std.StringArrayHashMapUnmanaged(void) = .empty;
    var whole = true;
    var procs: []const Proc = listed(a, txid, &whole);
    var round: usize = 0;
    while (round < 20) : (round += 1) {
        const before = held.count();
        const x = heldForWrite(a, procs);
        whole = whole and x.whole;
        for (x.held) |h| held.put(a, h, {}) catch return .{ .procs = procs, .held = held.keys(), .unstable = true };
        const now = listed(a, txid, &whole);
        const same = now.len == procs.len and for (now, procs) |y, z| {
            if (y.pid != z.pid) break false;
        } else true;
        procs = now;
        if (same and round > 0 and held.count() == before) return .{ .procs = procs, .held = held.keys(), .unstable = !whole };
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
        if (!inSession(p.pid, txid)) continue; // the pid is someone else's now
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
    if (!inSession(root, txid)) return false;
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

/// Remove the session's (empty) cgroup, those beneath it first; up to 1 s
/// while the kernel says busy. True if it is gone.
pub fn remove(a: std.mem.Allocator, txid: []const u8) bool {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        var whole = true;
        const all = tree(a, txid, &whole);
        var i = all.len;
        while (i > 0) : (i -= 1) sys.unlinkat(sys.AT_FDCWD, all[i - 1], sys.AT_REMOVEDIR) catch if (!gone()) break;
        if (i == 0 and whole) return true;
        if (sys.last_errno != sys.EBUSY or tries == 50) return false;
        sys.sleepMs(20);
    }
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
