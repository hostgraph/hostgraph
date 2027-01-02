//! Reading and hashing many files at once, for the passes that compare a
//! large session's objects with the host (endstate.zig, exec.zig check).
//! Reading them one after another is mostly waiting for the disk.
//!
//! The workers only read and hash; the caller judges, one file after the
//! other in its own order, so no result depends on which file was read
//! first. A result counts only for the file it was made from: `sha` gives
//! it out when the caller's own statx, taken after, still shows the same
//! inode, size, mtime and ctime; else, or when no worker has begun with
//! the file, the caller's thread hashes it with the same code. So with no
//! worker at all everything is the same, only slower.
//!
//! No thread is left when `deinit` returns: a rollback forks.

const std = @import("std");
const fsmap = @import("../tx/fsmap.zig");
const sys = @import("../linux/sys.zig");
const Sha256 = @import("../sha256.zig").Sha256;
const Time = @import("../events/event.zig").Time;

pub const WORKERS = 16;
/// How far ahead of the caller the workers read.
const AHEAD = 512;
const STRIDE = 64;
const BUF = 128 << 10;

pub const Sha = union(enum) {
    ok: [64]u8,
    /// errno of the open or read that failed.
    failed: u16,

    pub fn orNull(x: Sha) ?[64]u8 {
        return if (x == .ok) x.ok else null;
    }
};

const Job = struct {
    path: []const u8,
    state: std.atomic.Value(u32) = .init(TODO),
    was: Stamp = undefined,
    sha: Sha = .{ .failed = 0 },
    /// Not hashed: gone, not a regular file, too large.
    none: bool = true,

    const TODO = 0;
    const BUSY = 1;
    const DONE = 2;
    /// BUSY, and the caller waits for it.
    const AWAITED = 3;
};

/// What tells one state of a file from another.
pub const Stamp = struct {
    dev: u64,
    ino: u64,
    size: u64,
    mtime: Time,
    ctime: Time,

    pub fn of(x: *const sys.Statx) Stamp {
        return .{ .dev = @as(u64, x.dev_major) << 32 | x.dev_minor, .ino = x.ino, .size = x.size, .mtime = Time.of(&x.mtime), .ctime = Time.of(&x.ctime) };
    }
};

/// Hashes of files by what tells their states apart (live.zig `Host.seen`).
pub const Seen = struct {
    map: std.AutoHashMapUnmanaged([2]u64, One) = .empty,
    /// False: only looked up.
    fill: bool = true,

    const One = struct { size: u64, mtime: Time, ctime: Time, sha: [32]u8 };
    /// A file changed this recently is not remembered: another change in
    /// the same tick of the clock would leave the same ctime.
    const RECENT_S = 2;

    pub fn put(s: *Seen, now: Stamp, hex: *const [64]u8) void {
        if (now.ctime.sec + RECENT_S >= sys.clockRealtime().sec) return;
        var x = One{ .size = now.size, .mtime = now.mtime, .ctime = now.ctime, .sha = undefined };
        _ = std.fmt.hexToBytes(&x.sha, hex) catch return;
        s.map.put(std.heap.page_allocator, .{ now.dev, now.ino }, x) catch {};
    }

    pub fn get(s: *const Seen, now: Stamp) ?[64]u8 {
        const x = s.map.get(.{ now.dev, now.ino }) orelse return null;
        if (x.size != now.size or !std.meta.eql(x.mtime, now.mtime) or !std.meta.eql(x.ctime, now.ctime)) return null;
        return std.fmt.bytesToHex(x.sha, .lower);
    }

    pub fn deinit(s: *Seen) void {
        s.map.deinit(std.heap.page_allocator);
        s.* = .{};
    }
};

test "Seen: a file's hash until it changes, never of one changed just now" {
    const t = std.testing;
    var s = Seen{};
    defer s.deinit();
    const old = sys.clockRealtime().sec - 100;
    var f = Stamp{ .dev = 1, .ino = 2, .size = 3, .mtime = .{ .sec = old, .nsec = 1 }, .ctime = .{ .sec = old, .nsec = 1 } };
    const hex: [64]u8 = @splat('a');
    s.put(f, &hex);
    try t.expectEqualStrings(&hex, &s.get(f).?);
    f.ctime.nsec = 2;
    try t.expect(s.get(f) == null);
    f.ctime.sec = sys.clockRealtime().sec;
    s.put(f, &hex);
    try t.expect(s.get(f) == null);
}

pub const Pool = struct {
    arena: std.heap.ArenaAllocator,
    jobs: []Job,
    at: std.StringHashMapUnmanaged(u32),
    /// Files above this are not hashed ahead.
    max: u64,
    /// Hashes known already (not written while there are workers).
    seen: ?*const Seen = null,
    threads: []std.Thread = &.{},
    bufs: []u8 = &.{},
    next: std.atomic.Value(u32) = .init(0),
    /// The caller is here; bumped, it wakes workers that are too far ahead.
    base: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    /// `paths` in the order they will be asked for (the first of equal ones
    /// counts); not copied, they must outlive the pool. `workers` 0: none.
    pub fn init(gpa: std.mem.Allocator, paths: []const []const u8, max: u64, workers: usize, seen: ?*const Seen) !*Pool {
        const p = try gpa.create(Pool);
        p.* = .{ .arena = .init(gpa), .jobs = undefined, .at = .empty, .max = max, .seen = seen };
        errdefer {
            p.arena.deinit();
            gpa.destroy(p);
        }
        const a = p.arena.allocator();
        // Sized once: a list or table growing in an arena leaves its
        // smaller copies behind, and there are as many jobs as paths.
        const jobs = try a.alloc(Job, paths.len);
        try p.at.ensureTotalCapacity(a, @intCast(paths.len));
        var nj: usize = 0;
        for (paths) |x| {
            const g = p.at.getOrPutAssumeCapacity(x);
            if (g.found_existing) continue;
            if (fsmap.silentAt(x) != null) {
                _ = p.at.remove(x);
                continue;
            }
            g.value_ptr.* = @intCast(nj);
            jobs[nj] = .{ .path = x };
            nj += 1;
        }
        p.jobs = jobs[0..nj];
        const n = @min(workers, nj);
        const ts = try a.alloc(std.Thread, n);
        p.bufs = try a.alloc(u8, n * BUF);
        var k: usize = 0;
        while (k < n) : (k += 1) ts[k] = std.Thread.spawn(.{ .stack_size = 256 << 10 }, work, .{ p, p.bufs[k * BUF ..][0..BUF] }) catch break;
        p.threads = ts[0..k];
        return p;
    }

    pub fn deinit(p: *Pool) void {
        p.stop.store(true, .release);
        _ = p.base.fetchAdd(1, .release);
        sys.futexWake(&p.base.raw);
        for (p.threads) |t| t.join();
        const gpa = p.arena.child_allocator;
        p.arena.deinit();
        gpa.destroy(p);
    }

    fn work(p: *Pool, buf: []u8) void {
        while (true) {
            const i = p.next.fetchAdd(1, .monotonic);
            if (i >= p.jobs.len) return;
            while (true) {
                // `base` first: `deinit` sets `stop`, then bumps it, so a
                // worker that misses `stop` does not sleep on the new value.
                const b = p.base.load(.acquire);
                if (p.stop.load(.acquire)) return;
                if (i < b +| AHEAD) break;
                sys.futexWait(&p.base.raw, b);
            }
            const j = &p.jobs[i];
            if (j.state.cmpxchgStrong(Job.TODO, Job.BUSY, .acquire, .monotonic) != null) continue;
            read(j, p, buf);
            if (j.state.swap(Job.DONE, .release) == Job.AWAITED) sys.futexWake(&j.state.raw);
        }
    }

    fn read(j: *Job, p: *const Pool, buf: []u8) void {
        const how = sys.OpenHow{ .flags = sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, .mode = 0, .resolve = sys.RESOLVE_NO_SYMLINKS };
        var zb: [4097]u8 = undefined;
        if (j.path.len >= zb.len) return;
        const fd = sys.openat2(sys.AT_FDCWD, sys.bufPrintZ(&zb, "{s}", .{j.path}), &how) catch return;
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return;
        if ((stx.mode & sys.S_IFMT) != sys.S_IFREG or stx.size > p.max) return;
        j.was = .of(&stx);
        const known = if (p.seen) |s| s.get(j.was) else null;
        j.sha = if (known) |x| .{ .ok = x } else hash(fd, buf);
        j.none = false;
    }

    /// The hash of the regular file `path`, open as `opath`, that is `now`.
    pub fn sha(p: *Pool, path: []const u8, opath: sys.fd_t, now: Stamp, buf: []u8) Sha {
        const i = p.at.get(path) orelse return hash(opath, buf);
        const j = &p.jobs[i];
        // In strides: a wake per file costs more than hashing a small one.
        if (i >= p.base.load(.monotonic) + STRIDE) {
            p.base.store(i, .release);
            sys.futexWake(&p.base.raw);
        }
        if (j.state.cmpxchgStrong(Job.TODO, Job.BUSY, .acquire, .monotonic) == null) {
            j.state.store(Job.DONE, .release);
            return hash(opath, buf);
        }
        while (j.state.load(.acquire) != Job.DONE) {
            _ = j.state.cmpxchgStrong(Job.BUSY, Job.AWAITED, .monotonic, .monotonic);
            sys.futexWait(&j.state.raw, Job.AWAITED);
        }
        return if (!j.none and j.sha == .ok and std.meta.eql(j.was, now)) j.sha else hash(opath, buf);
    }
};

/// sha256 of the regular file behind an O_PATH fd.
pub fn hash(opath: sys.fd_t, buf: []u8) Sha {
    var pb: [48]u8 = undefined;
    const p = sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{opath});
    const fd = sys.open(p, sys.O_RDONLY | sys.O_NOATIME | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch
        sys.open(p, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch return .{ .failed = sys.last_errno };
    defer sys.close(fd);
    return hashOpen(fd, buf);
}

pub fn hashOpen(fd: sys.fd_t, buf: []u8) Sha {
    var hs = Sha256.init();
    while (true) {
        const n = sys.read(fd, buf) catch return .{ .failed = sys.last_errno };
        if (n == 0) break;
        hs.update(buf[0..n]);
    }
    return .{ .ok = hs.finalHex() };
}

test "any number of workers gives the same hashes, a changed file its own" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nb: [64]u8 = undefined;
    const dir = try a.dupe(u8, sys.bufPrintZ(&nb, "/tmp/hg-hashpool-{d}", .{sys.getpid()}));
    try sys.mkdirat(sys.AT_FDCWD, try a.dupeSentinel(u8, dir, 0), 0o700);
    defer {
        var k: usize = 0;
        while (k < 1000) : (k += 1) sys.unlinkat(sys.AT_FDCWD, (std.fmt.allocPrintSentinel(a, "{s}/{d}", .{ dir, k }, 0) catch unreachable), 0) catch {};
        sys.unlinkat(sys.AT_FDCWD, (a.dupeSentinel(u8, dir, 0) catch unreachable), sys.AT_REMOVEDIR) catch {};
    }
    const paths = try a.alloc([]const u8, 1000);
    for (paths, 0..) |*p, k| {
        const z = try std.fmt.allocPrintSentinel(a, "{s}/{d}", .{ dir, k }, 0);
        p.* = z;
        const fd = try sys.open(z, sys.O_WRONLY | sys.O_CREAT | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        for (0..k % 7) |_| try sys.writeAll(fd, z);
    }
    const buf = try a.alloc(u8, 4096);
    var want: [1000]Sha = undefined;
    for ([_]usize{ 0, 1, 3, WORKERS }) |n| {
        const p = try Pool.init(t.allocator, paths, 1 << 20, n, null);
        defer p.deinit();
        for (paths, 0..) |x, k| {
            // One is replaced after a worker may have read it.
            if (k == 700) {
                sys.sleepMs(20);
                const fd = try sys.open(try a.dupeSentinel(u8, paths[701], 0), sys.O_WRONLY | sys.O_TRUNC | sys.O_CLOEXEC, 0);
                defer sys.close(fd);
                try sys.writeAll(fd, try std.fmt.allocPrint(a, "changed {d}", .{n}));
            }
            const fd = try sys.open(try a.dupeSentinel(u8, x, 0), sys.O_PATH | sys.O_CLOEXEC, 0);
            defer sys.close(fd);
            var stx: sys.Statx = undefined;
            try sys.fstatx(fd, &stx);
            const h = p.sha(x, fd, .of(&stx), buf);
            if (k == 701) {
                var d: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(try std.fmt.allocPrint(a, "changed {d}", .{n}), &d, .{});
                try t.expectEqualStrings(&std.fmt.bytesToHex(d, .lower), &h.ok);
            } else if (n == 0) want[k] = h else try t.expectEqualStrings(&want[k].ok, &h.ok);
        }
    }
}

test "deinit wakes the workers that are too far ahead" {
    const gpa = std.heap.page_allocator;
    var paths: [AHEAD + 64][]const u8 = undefined;
    var names: [paths.len][8]u8 = undefined;
    for (&paths, &names, 0..) |*x, *n, i| x.* = std.fmt.bufPrint(n, "/no{d}", .{i}) catch unreachable;
    // Nobody asks for a file: they get as far as they may, and stop there.
    for (0..1000) |_| {
        const p = try Pool.init(gpa, &paths, 1 << 20, 4, null);
        // The moment one gets there: `deinit` between its two loads.
        while (p.threads.len > 0 and p.next.load(.monotonic) <= AHEAD) std.atomic.spinLoopHint();
        p.deinit();
    }
}
