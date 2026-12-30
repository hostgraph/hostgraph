//! Hostgraph's own files (its state dir, the markers): one reader with
//! three answers. Only ENOENT means absent; a failed read, damaged
//! content and a directory that cannot be listed are errors, never "is
//! not there" (docs/notes.md -> Hostgraph's own files that cannot be
//! read, the table of who does what then). By hand an error stops with
//! the file and the errno; unattended it is tried again for RETRY_MS (one
//! budget for all the files of a run), then each caller's row decides.

const std = @import("std");
const sys = @import("linux/sys.zig");

pub const DEFAULT_STATE_DIR = "/var/lib/hostgraph";

pub fn Answer(comptime T: type) type {
    return union(enum) {
        there: T,
        absent,
        /// Why: "errno 5", "damaged".
        err: []const u8,

        /// For messages only: nothing may be decided from it.
        pub fn orNull(x: @This()) ?T {
            return switch (x) {
                .there => |v| v,
                else => null,
            };
        }
    };
}

pub const RETRY_MS: u64 = 30_000;

/// Nobody is there to run it again: the watcher, the backstop, the boot
/// parts, `rollback --unattended`.
pub var unattended = false;
var since: u64 = 0;

fn monoMs() u64 {
    const t = sys.clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}

/// After a read that failed: whether to try again (unattended, for
/// RETRY_MS from the first failure), after a pause.
pub fn again() bool {
    if (!unattended) return false;
    const now = monoMs();
    if (since == 0) since = now;
    if (now - since >= RETRY_MS) return false;
    var pf = [0]sys.pollfd{};
    _ = sys.poll(&pf, 500) catch {};
    return true;
}

/// A read failed in this run and was tried again.
pub fn failed() bool {
    return since != 0;
}

/// A new incident in a process that lives long (the watcher).
pub fn fresh() void {
    since = 0;
}

pub fn errnoText(a: std.mem.Allocator) []const u8 {
    return std.fmt.allocPrint(a, "errno {d}", .{sys.last_errno}) catch "an error";
}

/// The whole file (at most `max` bytes).
pub fn read(a: std.mem.Allocator, path: []const u8, max: usize) Answer([]const u8) {
    const z = a.dupeSentinel(u8, path, 0) catch return .{ .err = "out of memory" };
    const fd = sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch
        return if (sys.last_errno == sys.ENOENT) .absent else .{ .err = errnoText(a) };
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch return .{ .err = errnoText(a) };
        if (n == 0) return .{ .there = out.items };
        if (out.items.len + n > max) return .{ .err = "damaged: too large" };
        out.appendSlice(a, buf[0..n]) catch return .{ .err = "out of memory" };
    }
}

/// `read` without keeping it: whether all of it can be read.
pub fn readThrough(a: std.mem.Allocator, path: []const u8) Answer(void) {
    const z = a.dupeSentinel(u8, path, 0) catch return .{ .err = "out of memory" };
    const fd = sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch
        return if (sys.last_errno == sys.ENOENT) .absent else .{ .err = errnoText(a) };
    defer sys.close(fd);
    var buf: [65536]u8 = undefined;
    while (true) if ((sys.read(fd, &buf) catch return .{ .err = errnoText(a) }) == 0) return .there;
}

/// Whether a name is there: anything but ENOENT says so.
pub fn exists(path: []const u8) bool {
    var pb: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&pb, "{s}", .{path}, 0) catch return true;
    var st: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, z, sys.AT_SYMLINK_NOFOLLOW, &st) catch return sys.last_errno != sys.ENOENT;
    return true;
}

/// A file of ours, durable, whole or not at all: a temp name, synced,
/// renamed over `name`, the directory synced. `many`: several processes
/// may write it at once, each through a temp name of its own.
pub fn write(dirfd: sys.fd_t, name: []const u8, body: []const u8, mode: u32, many: bool) sys.Error!void {
    var nb: [300]u8 = undefined;
    var tb: [320]u8 = undefined;
    const nz = sys.bufPrintZ(&nb, "{s}", .{name});
    const tmp = if (many) sys.bufPrintZ(&tb, ".{s}.{d}.tmp", .{ name, sys.getpid() }) else sys.bufPrintZ(&tb, ".{s}.tmp", .{name});
    {
        const fd = try sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, mode);
        defer sys.close(fd);
        try sys.writeAll(fd, body);
        try sys.fsync(fd);
    }
    try sys.renameat(dirfd, tmp, dirfd, nz);
    try sys.fsync(dirfd);
}

test "three answers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(read(a, "/proc/self/nothing-here", 10) == .absent);
    try t.expect(read(a, "/proc/self", 10) == .err); // EISDIR
    try t.expect(read(a, "/proc/self/stat", 1 << 16) == .there);
    try t.expect(read(a, "/proc/self/stat", 1) == .err);
    try t.expect(exists("/proc/self/stat") and !exists("/proc/self/nothing-here"));
    // By hand nothing is tried again.
    try t.expect(!again());
}
