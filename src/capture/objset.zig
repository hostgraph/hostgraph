//! Objects created during the session, for the group-commit rule of
//! invariant 1: an unlink, rmdir, rename or setxattr event whose objects
//! were all created in the session is group-committed instead of synced
//! before its syscall continues (losing it can only leave leftover objects
//! after rollback).
//!
//! Identity is (dev, ino) plus a stamp that changes when the inode number
//! is reused: the birth time (statx STATX_BTIME), or, where the filesystem
//! has no birth time, the inode generation (FS_IOC_GETVERSION). Without
//! either the object is never in the set, so its events are synced.
//!
//! A directory created in the session loses its "session-created only"
//! status (`holds_pre`) once a pre-session object is moved or linked
//! anywhere beneath it; renaming or removing it is then synced again.
//!
//! Pure bookkeeping; capture.zig feeds it statx results.

const std = @import("std");
const sys = @import("../linux/sys.zig");

pub const Stamp = union(enum) {
    btime: struct { sec: i64, nsec: u32 },
    generation: u32,
};

pub const Key = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
    stamp: Stamp,
};

/// Identity from a statx result; `generation` is consulted only when the
/// filesystem reports no birth time.
pub fn keyOf(stx: *const sys.Statx, generation: ?u32) ?Key {
    const stamp: Stamp = if (stx.mask & sys.STATX_BTIME != 0)
        .{ .btime = .{
            .sec = std.mem.readInt(i64, stx.btime[0..8], .little),
            .nsec = std.mem.readInt(u32, stx.btime[8..12], .little),
        } }
    else if (generation) |g| .{ .generation = g } else return null;
    return .{ .dev_major = stx.dev_major, .dev_minor = stx.dev_minor, .ino = stx.ino, .stamp = stamp };
}

/// Born at or after `start` (realtime)? Only meaningful for btime keys;
/// generation keys carry no time and pass.
pub fn bornAfter(k: Key, start: sys.timespec) bool {
    return switch (k.stamp) {
        .btime => |b| b.sec > start.sec or (b.sec == start.sec and b.nsec >= start.nsec),
        .generation => true,
    };
}

pub const Set = struct {
    gpa: std.mem.Allocator,
    /// value: holds_pre (a pre-session object was moved or linked beneath it)
    map: std.AutoHashMapUnmanaged(Key, bool) = .empty,

    pub fn deinit(s: *Set) void {
        s.map.deinit(s.gpa);
    }

    pub fn add(s: *Set, k: Key) void {
        s.map.put(s.gpa, k, false) catch {}; // out of memory: not tracked, synced
    }

    /// Created in the session and nothing pre-session beneath it.
    pub fn onlyNew(s: *const Set, k: ?Key) bool {
        const key = k orelse return false;
        const holds_pre = s.map.get(key) orelse return false;
        return !holds_pre;
    }

    pub fn contains(s: *const Set, k: ?Key) bool {
        return if (k) |key| s.map.contains(key) else false;
    }

    /// A pre-session object now lives beneath this directory.
    pub fn markHoldsPre(s: *Set, k: ?Key) void {
        const key = k orelse return;
        if (s.map.getPtr(key)) |v| v.* = true;
    }

    /// The object is gone (last link removed, or directory removed).
    pub fn remove(s: *Set, k: ?Key) void {
        if (k) |key| _ = s.map.remove(key);
    }
};

/// Paths created by the session whose identity is not known yet: the event
/// is written before the syscall runs, so the object is stat'ed at the next
/// notification (before that notification's own event). An entry that
/// still does not exist after `max_age` notifications is dropped (the
/// create failed, or the object is gone); its object is then never in the
/// set (synced). Every entry gets exactly one lookup with `last` set or a
/// `.found` result, so the caller can record each create's outcome once.
pub const Pending = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    pub const max_age = 64;
    pub const max_items = 4096;
    /// `of`, `pid`, `step`: the create event, for the `identity` event that
    /// records the object once it is known.
    pub const Item = struct { path: []u8, age: u32 = 0, of: u64 = 0, pid: i32 = 0, step: u32 = 0 };

    pub fn deinit(p: *Pending) void {
        for (p.items.items) |it| p.gpa.free(it.path);
        p.items.deinit(p.gpa);
    }

    /// `ctx`, `lookup`: see `resolve`; called with `last` for the oldest
    /// entry when the list is full.
    pub fn add(p: *Pending, ctx: anytype, comptime lookup: fn (@TypeOf(ctx), *const Item, bool) Lookup, path: []const u8, of: u64, pid: i32, step: u32) void {
        if (p.items.items.len >= max_items) {
            _ = lookup(ctx, &p.items.items[0], true);
            const old = p.items.orderedRemove(0);
            p.gpa.free(old.path);
        }
        const owned = p.gpa.dupe(u8, path) catch return;
        p.items.append(p.gpa, .{ .path = owned, .of = of, .pid = pid, .step = step }) catch p.gpa.free(owned);
    }

    /// Call `lookup(ctx, item, last)` for each entry: `.found` and `.gone`
    /// remove it, `.missing` keeps it until it is `max_age` notifications
    /// old (`final`: resolve now, nothing is kept). `last` tells the lookup
    /// that the entry is removed whatever it finds.
    pub fn resolve(p: *Pending, ctx: anytype, comptime lookup: fn (@TypeOf(ctx), *const Item, bool) Lookup, final: bool) void {
        var i: usize = 0;
        while (i < p.items.items.len) {
            const it = &p.items.items[i];
            const last = final or it.age + 1 >= max_age;
            const r = lookup(ctx, it, last);
            it.age += 1;
            if (r == .missing and !last) {
                i += 1;
                continue;
            }
            p.gpa.free(it.path);
            _ = p.items.orderedRemove(i);
        }
    }
};

pub const Lookup = enum { found, missing, gone };

test "identity, holds_pre, removal" {
    const t = std.testing;
    var s = Set{ .gpa = t.allocator };
    defer s.deinit();
    var stx = std.mem.zeroes(sys.Statx);
    stx.mask = sys.STATX_BTIME;
    stx.ino = 42;
    stx.dev_major = 8;
    std.mem.writeInt(i64, stx.btime[0..8], 1000, .little);
    const k = keyOf(&stx, null).?;
    try t.expect(!s.onlyNew(k));
    s.add(k);
    try t.expect(s.onlyNew(k));
    // Same inode number, later birth: a different object (inode reuse).
    var reused = stx;
    std.mem.writeInt(i64, reused.btime[0..8], 2000, .little);
    try t.expect(!s.onlyNew(keyOf(&reused, null)));
    s.markHoldsPre(k);
    try t.expect(!s.onlyNew(k) and s.contains(k));
    s.remove(k);
    try t.expect(!s.contains(k));
    // No birth time: generation, or nothing.
    var nob = stx;
    nob.mask = 0;
    try t.expect(keyOf(&nob, null) == null);
    try t.expect(!s.onlyNew(keyOf(&nob, null)));
    const kg = keyOf(&nob, 7).?;
    try t.expect(kg.stamp == .generation);
    try t.expect(bornAfter(k, .{ .sec = 999, .nsec = 0 }) and !bornAfter(k, .{ .sec = 1001, .nsec = 0 }));
}

test "pending: found, missing until max_age" {
    const t = std.testing;
    var p = Pending{ .gpa = t.allocator };
    defer p.deinit();
    const Ctx = struct {
        /// Count of lookups with `last` set, per create seq.
        lasts: [8]u32 = @splat(0),
        found: [8]u32 = @splat(0),
        fn look(c: *@This(), it: *const Pending.Item, last: bool) Lookup {
            if (std.mem.eql(u8, it.path, "/a")) {
                c.found[it.of] += 1;
                return .found;
            }
            if (last) c.lasts[it.of] += 1;
            return .missing;
        }
    };
    var c = Ctx{};
    p.add(&c, Ctx.look, "/a", 1, 10, 1);
    p.add(&c, Ctx.look, "/b", 2, 10, 1);
    p.resolve(&c, Ctx.look, false);
    try t.expectEqual(@as(usize, 1), p.items.items.len);
    try t.expectEqual(@as(u64, 2), p.items.items[0].of);
    var i: usize = 1;
    while (i < Pending.max_age) : (i += 1) p.resolve(&c, Ctx.look, false);
    try t.expectEqual(@as(usize, 0), p.items.items.len);
    p.add(&c, Ctx.look, "/c", 3, 10, 1);
    p.resolve(&c, Ctx.look, true);
    try t.expectEqual(@as(usize, 0), p.items.items.len);
    // Every create resolved exactly once: found, or a last lookup.
    try t.expectEqual(@as(u32, 1), c.found[1]);
    try t.expectEqual(@as(u32, 1), c.lasts[2]);
    try t.expectEqual(@as(u32, 1), c.lasts[3]);
    // A full list looks up its oldest entry for the last time before
    // dropping it.
    var j: u64 = 0;
    while (j < Pending.max_items) : (j += 1) p.add(&c, Ctx.look, "/d", 4, 10, 1);
    p.add(&c, Ctx.look, "/e", 5, 10, 1);
    try t.expectEqual(@as(u32, 1), c.lasts[4]);
    try t.expectEqual(@as(usize, Pending.max_items), p.items.items.len);
}
