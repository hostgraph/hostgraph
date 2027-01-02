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
//! An object gets into the set by proof only (`Pending`, `bornWithin`).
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

/// A path the session is creating: its event is written before the call
/// runs, so the object's identity is learned afterwards. An object found at
/// the path is the session's only by proof (docs/events.md -> Object
/// identity): born between our reply and the moment the call is known to
/// have returned. A thread waits for its reply, so it has one at most.
pub const Pending = struct {
    /// Owned.
    path: []u8,
    /// The create event, its process and step.
    of: u64,
    pid: i32,
    step: u32,
    /// The thread in the call, and the call's number.
    tid: i32,
    nr: i32,
    /// CLOCK_REALTIME_COARSE read just before the reply. Birth times come
    /// from the same clock, which never runs behind an earlier reading of
    /// itself: no tolerance is needed.
    from: sys.timespec = .{ .sec = 0, .nsec = 0 },
    /// The same instant by a tmpfs's inode counter, where it has no birth
    /// times (5.15; 6.8 has them).
    from_ino: ?InodeCount = null,
    /// Monotonic ns: the reply, and the next look.
    replied: u64 = 0,
    next: u64 = 0,
    wait: u64 = first_wait,

    pub const first_wait = std.time.ns_per_ms;
    pub const max_wait = 128 * std.time.ns_per_ms;

    /// The looks after the reply: at 1, 3, 7, 15 ms ..., at last every 128 ms.
    pub fn later(it: *Pending, now: u64) void {
        it.next = now + it.wait;
        it.wait = @min(it.wait * 2, max_wait);
    }
};

/// A tmpfs mount numbers its inodes from one counter, in the order they are
/// made (shmem_reserve_inode, since 5.9): where it has no birth times, an
/// object made between two readings has a number between them.
pub const InodeCount = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,

    pub fn between(from: InodeCount, to: ?InodeCount, stx: *const sys.Statx) bool {
        const t = to orelse return false;
        for ([_][2]u32{ .{ t.dev_major, t.dev_minor }, .{ stx.dev_major, stx.dev_minor } }) |d|
            if (d[0] != from.dev_major or d[1] != from.dev_minor) return false;
        return from.ino < stx.ino and stx.ino < t.ino;
    }
};

/// What /proc/TID/syscall says about call `nr`: `returned` when the thread
/// sleeps in another call or outside any (-1). "running" proves nothing (it
/// may run in the call), nor does the call's own number.
pub fn callReturned(text: []const u8, nr: i32) bool {
    const end = std.mem.findAny(u8, text, " \n") orelse text.len;
    const now = std.fmt.parseInt(i64, text[0..end], 10) catch return false;
    return now != nr;
}

/// Granularity (ns) of birth times that this kernel's clock stamps, by
/// filesystem magic; null: another machine's or a daemon's clock (NFS, CIFS,
/// 9p, FUSE), or a filesystem not looked at: a birth time there proves nothing.
pub fn birthGranularity(magic: u64) ?u32 {
    return switch (magic) {
        0xef53, // ext2/3/4
        0x58465342, // xfs
        0x9123683e, // btrfs
        0x01021994, // tmpfs
        0xf2f52010, // f2fs
        0xca451a4e, // bcachefs
        0x2fc12fc1, // zfs
        0x794c7630, // overlayfs: the upper filesystem's, never a remote one
        => 1,
        0x7366746e => 100, // ntfs3
        0x4d44, 0x2011bab0 => 10 * std.time.ns_per_ms, // vfat, exfat
        else => null,
    };
}

/// Whether an object of this filesystem keeps its inode number (and birth time)
/// as long as it exists. Not vfat and exfat (numbered anew when read again), not
/// overlayfs (a copy to the upper layer is born then), none that another machine or a
/// daemon numbers (NFS, CIFS, FUSE), none not looked at.
pub fn keepsNumber(magic: u64) bool {
    const gran = birthGranularity(magic) orelse return false;
    return gran < 10 * std.time.ns_per_ms and magic != 0x794c7630;
}

/// Born from `from` (rounded down to the filesystem's granularity) to `to`,
/// both included. A clock set back or forth in between can only make this
/// false for the session's own object, or leave it true for one that was
/// born in the window: never true for an older one.
pub fn bornWithin(b: sys.timespec, from: sys.timespec, to: sys.timespec, gran: u32) bool {
    const f = from.nsec - @mod(from.nsec, @as(isize, gran));
    if (b.sec < from.sec or (b.sec == from.sec and b.nsec < f)) return false;
    return b.sec < to.sec or (b.sec == to.sec and b.nsec <= to.nsec);
}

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

test "a call has returned: only another call proves it" {
    const t = std.testing;
    try t.expect(callReturned("35 0x7ffe 0x0 0x0 0x0 0x0 0x0 0x7ffd 0x7f\n", 257));
    try t.expect(callReturned("-1 0x7ffd 0x7f\n", 257)); // in user mode, or a zombie
    try t.expect(!callReturned("257 0xffffff9c 0x7f 0x41 0x1a4 0x0 0x0 0x7ffd 0x7f\n", 257));
    try t.expect(!callReturned("running\n", 257));
    try t.expect(!callReturned("", 257));
}

test "born within the window" {
    const t = std.testing;
    const B = struct {
        fn at(sec: i64, nsec: u32) sys.timespec {
            return .{ .sec = sec, .nsec = nsec };
        }
    };
    const from = sys.timespec{ .sec = 100, .nsec = 504_000_007 };
    const to = sys.timespec{ .sec = 100, .nsec = 509_000_000 };
    try t.expect(bornWithin(B.at(100, 504_000_007), from, to, 1));
    try t.expect(bornWithin(B.at(100, 509_000_000), from, to, 1));
    try t.expect(!bornWithin(B.at(100, 504_000_006), from, to, 1)); // older: renamed there
    try t.expect(!bornWithin(B.at(100, 509_000_001), from, to, 1)); // after the return
    try t.expect(!bornWithin(B.at(99, 999_999_999), from, to, 1));
    // vfat stores 10 ms.
    try t.expect(bornWithin(B.at(100, 500_000_000), from, to, birthGranularity(0x4d44).?));
    try t.expect(!bornWithin(B.at(100, 490_000_000), from, to, birthGranularity(0x4d44).?));
    // The clock set back inside the window: nothing is proven.
    const back = sys.timespec{ .sec = 40, .nsec = 0 };
    try t.expect(!bornWithin(B.at(39, 0), from, back, 1));
    try t.expect(!bornWithin(B.at(100, 505_000_000), from, back, 1));
    // Set forth: the object's own birth is inside, an older one is not.
    const forth = sys.timespec{ .sec = 4000, .nsec = 0 };
    try t.expect(bornWithin(B.at(3999, 0), from, forth, 1));
    try t.expect(!bornWithin(B.at(100, 0), from, forth, 1));
    try t.expect(birthGranularity(0x6969) == null); // NFS
    for ([_]u64{ 0xef53, 0x01021994, 0x9123683e }) |m| try t.expect(keepsNumber(m));
    for ([_]u64{ 0x4d44, 0x2011bab0, 0x794c7630, 0x6969, 0x65735546, 0 }) |m| try t.expect(!keepsNumber(m));
}

test "made between two readings of a tmpfs's inode counter" {
    const t = std.testing;
    var stx = std.mem.zeroes(sys.Statx);
    stx.dev_minor = 25;
    stx.ino = 11;
    const lo = InodeCount{ .dev_major = 0, .dev_minor = 25, .ino = 10 };
    const hi = InodeCount{ .dev_major = 0, .dev_minor = 25, .ino = 12 };
    try t.expect(lo.between(hi, &stx));
    try t.expect(!lo.between(null, &stx));
    stx.ino = 9; // older
    try t.expect(!lo.between(hi, &stx));
    stx.ino = 13; // after the return
    try t.expect(!lo.between(hi, &stx));
    stx.ino = 11;
    stx.dev_minor = 26; // another mount
    try t.expect(!lo.between(hi, &stx));
}

test "looks: 1, 2, 4 ... capped" {
    const t = std.testing;
    var it = Pending{ .path = &.{}, .of = 0, .pid = 0, .step = 0, .tid = 0, .nr = 0 };
    var now: u64 = 0;
    var gaps: [9]u64 = undefined;
    for (&gaps) |*g| {
        it.later(now);
        g.* = (it.next - now) / std.time.ns_per_ms;
        now = it.next;
    }
    try t.expectEqualSlices(u64, &.{ 1, 2, 4, 8, 16, 32, 64, 128, 128 }, &gaps);
}
