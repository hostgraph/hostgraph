//! The live host as rollback sees it: the state of a path now, whether it
//! holds a recorded object, and whether it equals a recorded state (an
//! original `before` or a `final`).
//!
//! Paths are opened with RESOLVE_NO_SYMLINKS: the log has canonical paths,
//! so a symlink anywhere in a path now means something changed after the
//! session, and rollback must not follow it somewhere else (a conflict,
//! `error.Symlink`). A final symlink is opened itself (O_PATH|O_NOFOLLOW).
//!
//! Identities are compared across reboots through the filesystem maps
//! (`fsmap.sameFs`): the recorded device of an object is described by the
//! transaction's `filesystems`, the live device by the same lookup capture
//! uses, and the two must name the same filesystem (and btrfs subvolume).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const event = @import("../events/event.zig");
const meta = @import("../capture/meta.zig");
const undo = @import("../capture/undo.zig");
const fsmap = @import("../tx/fsmap.zig");
const model = @import("model.zig");
const hashpool = @import("hashpool.zig");
const jsonread = @import("../view/jsonread.zig");
const Value = model.Value;
const Time = event.Time;

/// Inode flags a process can change (FS_FL_USER_MODIFIABLE); the others
/// (extents, htree index, ...) belong to the filesystem.
pub const FLAGS_MODIFIABLE: u32 = 0x000380FF;
pub const FS_IMMUTABLE_FL: u32 = 0x10;
pub const FS_APPEND_FL: u32 = 0x20;

pub const State = struct {
    kind: event.FileKind,
    dev: u64,
    ino: u64,
    btime: ?Time,
    gen: ?u32,
    mode: u32,
    uid: u32,
    gid: u32,
    size: u64,
    nlink: u32,
    mtime: Time,
    ctime: Time,
    link: ?[]const u8 = null,
    /// Regular files up to the hash limit.
    sha256: ?[64]u8 = null,
    /// Its content could not be read (lookupForced).
    unread: bool = false,
    /// null: unreadable.
    xattrs: ?[]const event.Xattr = null,
    flags: ?u32 = null,
    fsx: ?event.Fsx = null,
    /// Immutable and append-only bits from statx (also without `full`);
    /// null when the filesystem does not report them.
    ia: ?u32 = null,

    /// The i/a bits: from the flags if read, else from statx.
    pub fn iaBits(st: *const State) ?u32 {
        if (st.flags) |f| return f & 0x30;
        return st.ia;
    }
};

/// An object as rollback expects to find it: by its recorded identity
/// (dev named in a transaction's filesystem map), or by an identity this
/// process saw (an object it created).
pub const Want = union(enum) {
    rec: struct { dev: []const u8, ino: u64, stamp: []const u8, fs: Value },
    cur: struct { dev: u64, ino: u64, btime: ?Time, gen: ?u32 },

    /// From a model id key ("dev ino stamp") and the filesystems of the
    /// transaction that recorded it.
    pub fn fromKey(key: []const u8, fs: Value) ?Want {
        var it = std.mem.splitScalar(u8, key, ' ');
        const dev = it.next() orelse return null;
        const ino = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        const stamp = it.next() orelse return null;
        return .{ .rec = .{ .dev = dev, .ino = ino, .stamp = stamp, .fs = fs } };
    }

    pub fn ofState(st: *const State) Want {
        return .{ .cur = .{ .dev = st.dev, .ino = st.ino, .btime = st.btime, .gen = st.gen } };
    }
};

/// Two recorded identities (possibly from different transactions' logs)
/// name the same object: same inode, same stamp, same filesystem.
pub fn sameRec(x: Want, y: Want) bool {
    if (x != .rec or y != .rec) return false;
    const a = x.rec;
    const b = y.rec;
    if (a.ino != b.ino or !std.mem.eql(u8, a.stamp, b.stamp)) return false;
    return fsmap.sameFs(recDesc(a.fs, a.dev) orelse return false, recDesc(b.fs, b.dev) orelse return false);
}

fn recDesc(fs: Value, dev: []const u8) ?fsmap.Desc {
    const e = fs.get(dev) orelse return null;
    return .{
        .mount_point = Value.str(e.get("mount_point")),
        .fstype = Value.str(e.get("fstype")) orelse "",
        .uuid = Value.str(e.get("uuid")),
        .subvol_id = if (Value.int(e.get("subvol_id"))) |v| @intCast(v) else null,
    };
}

pub const Error = error{ OutOfMemory, Symlink, Unreadable };

pub const Host = struct {
    a: std.mem.Allocator,
    /// What a lookup returns lives here: `a`, or a pass's scratch memory,
    /// emptied after each object.
    sa: std.mem.Allocator,
    /// During a pass over many files: they are hashed ahead.
    pool: ?*hashpool.Pool = null,
    mountinfo: []const u8,
    descs: std.AutoHashMapUnmanaged(u64, fsmap.Desc) = .empty,
    buf: []u8,
    /// Regular files above this are not hashed (their sha256 is unknown).
    max_hash: u64,
    /// Paths hashed whatever their size: package files a rollback takes
    /// from a kept .deb (D24), compared with the member's sha256.
    hash_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// What the pass over the session's objects hashed, by (dev, ino): the
    /// check of the plan right after it takes these for files unchanged
    /// since, instead of reading everything a second time. Never a step:
    /// it reads the file again before it acts.
    seen: ?*hashpool.Seen = null,
    /// errno of the last Unreadable.
    errno: u16 = 0,
    /// The last Unreadable was the content of a file whose metadata could
    /// be read: what is there is known, it can be replaced.
    content: bool = false,
    /// Unattended: how long this run may still wait for what cannot be
    /// read to be readable again (`again`), all of it together.
    retry_ms: u32 = 0,

    /// After an Unreadable: whether to look once more (waits first).
    pub fn again(h: *Host) bool {
        if (h.retry_ms == 0) return false;
        const n = @min(h.retry_ms, 500);
        h.retry_ms -= n;
        sys.sleepMs(@intCast(n));
        return true;
    }

    /// error.Unreadable: without the mounts no recorded object is
    /// recognised, all of them would be "another file".
    pub fn init(a: std.mem.Allocator, max_hash: u64) Error!Host {
        const buf = try a.alloc(u8, 1 << 20);
        const fd = sys.open("/proc/self/mountinfo", sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return error.Unreadable;
        defer sys.close(fd);
        var mi: std.ArrayList(u8) = .empty;
        while (true) {
            const n = sys.read(fd, buf) catch return error.Unreadable;
            if (n == 0) break;
            try mi.appendSlice(a, buf[0..n]);
        }
        return .{ .a = a, .sa = a, .mountinfo = mi.items, .buf = buf, .max_hash = max_hash };
    }

    /// O_PATH fd of `path` (never following a symlink), or null if absent.
    pub fn openPath(h: *Host, path: []const u8) Error!?sys.fd_t {
        h.content = false;
        const z = try h.sa.dupeSentinel(u8, path, 0);
        const how = sys.OpenHow{ .flags = sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, .mode = 0, .resolve = sys.RESOLVE_NO_SYMLINKS };
        return sys.openat2(sys.AT_FDCWD, z, &how) catch {
            return switch (sys.last_errno) {
                sys.ENOENT, sys.ENOTDIR => null,
                sys.ELOOP => error.Symlink,
                else => {
                    h.errno = sys.last_errno;
                    return error.Unreadable;
                },
            };
        };
    }

    /// The state of `path` now, or null if nothing is there. `full`: also
    /// hash the content and read xattrs and flags.
    pub fn lookup(h: *Host, path: []const u8, full: bool) Error!?State {
        const fd = try h.openPath(path) orelse return null;
        defer sys.close(fd);
        return try h.stateOf(fd, path, full);
    }

    /// `lookup` in full of what will be replaced whatever its content is:
    /// one that cannot be read leaves only its hash out.
    pub fn lookupForced(h: *Host, path: []const u8) Error!?State {
        const fd = try h.openPath(path) orelse return null;
        defer sys.close(fd);
        return h.stateOf(fd, path, true) catch |e| {
            if (e != error.Unreadable or !h.content) return e;
            var st = try h.stateMeta(fd, path);
            st.unread = true;
            return st;
        };
    }

    /// Metadata with xattrs and flags, without the content hash
    /// (endstate.zig hashes what it takes for the session's).
    pub fn stateMeta(h: *Host, fd: sys.fd_t, path: []const u8) Error!State {
        return h.stateOfX(fd, path, true, false);
    }

    pub fn stateOf(h: *Host, fd: sys.fd_t, path: []const u8, full: bool) Error!State {
        return h.stateOfX(fd, path, full, true);
    }

    fn stateOfX(h: *Host, fd: sys.fd_t, path: []const u8, full: bool, hash: bool) Error!State {
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch {
            h.errno = sys.last_errno;
            return error.Unreadable;
        };
        const id = meta.idOfFd(fd, &stx);
        var st = State{
            .kind = event.kindFromMode(stx.mode),
            .dev = @as(u64, stx.dev_major) << 32 | stx.dev_minor,
            .ino = stx.ino,
            .btime = id.btime,
            .gen = id.gen,
            .mode = stx.mode & 0o7777,
            .uid = stx.uid,
            .gid = stx.gid,
            .size = stx.size,
            .nlink = stx.nlink,
            .mtime = Time.of(&stx.mtime),
            .ctime = Time.of(&stx.ctime),
        };
        if (st.kind == .symlink) {
            var lb: [4096]u8 = undefined;
            st.link = if (sys.readlinkat(fd, "", &lb)) |l| try h.sa.dupe(u8, l) else |_| null;
        }
        // statx reports immutable and append-only with the same bits as
        // the inode flags (STATX_ATTR_IMMUTABLE 0x10, STATX_ATTR_APPEND 0x20).
        if (stx.attributes_mask & 0x30 == 0x30) st.ia = @intCast(stx.attributes & 0x30);
        if (!full) return st;
        var b = event.Before{ .kind = st.kind, .mode = 0, .uid = 0, .gid = 0, .size = 0, .nlink = 0, .ino = 0 };
        _ = meta.fill(h.sa, &b, fd, path, &stx);
        st.xattrs = b.xattrs;
        st.flags = b.flags;
        st.fsx = b.fsx;
        if (hash and st.kind == .file and (st.size <= h.max_hash or h.hash_paths.contains(path))) st.sha256 = try h.hashAt(path, fd, .of(&stx));
        return st;
    }

    /// sha256 of the regular file open at `path` (`now`: what it is). A
    /// file that cannot be read is an error, never "no hash".
    pub fn hashAt(h: *Host, path: []const u8, opath: sys.fd_t, now: hashpool.Stamp) Error![64]u8 {
        if (h.seen) |s| if (s.get(now)) |x| return x;
        switch (if (h.pool) |p| p.sha(path, opath, now, h.buf) else hashpool.hash(opath, h.buf)) {
            .ok => |x| {
                if (h.seen) |s| if (s.fill) s.put(now, &x);
                return x;
            },
            .failed => |e| {
                h.errno = e;
                h.content = true;
                return error.Unreadable;
            },
        }
    }

    /// How the live device `dev` (holding `path`) is described.
    pub fn desc(h: *Host, dev: u64, path: []const u8) fsmap.Desc {
        if (h.descs.get(dev)) |d| return d;
        const d = fsmap.describe(h.a, h.mountinfo, dev, path) catch return .{};
        h.descs.put(h.a, dev, d) catch {};
        return d;
    }

    /// Whether `st` (found at `path`) is the object `w`.
    pub fn holds(h: *Host, st: *const State, path: []const u8, w: Want) bool {
        switch (w) {
            .cur => |c| {
                if (c.dev != st.dev or c.ino != st.ino) return false;
                if (c.btime) |b| return st.btime != null and b.sec == st.btime.?.sec and b.nsec == st.btime.?.nsec;
                if (c.gen) |g| return st.gen == g;
                return true;
            },
            .rec => |r| {
                if (r.ino != st.ino) return false;
                if (std.mem.startsWith(u8, r.stamp, "g")) {
                    const g = std.fmt.parseInt(u32, r.stamp[1..], 10) catch return false;
                    if (st.gen != g) return false;
                } else if (!std.mem.eql(u8, r.stamp, "-")) {
                    const b = st.btime orelse return false;
                    var tb: [32]u8 = undefined;
                    if (!std.mem.eql(u8, r.stamp, b.format(&tb))) return false;
                }
                const rec = recDesc(r.fs, r.dev) orelse return false;
                return fsmap.sameFs(rec, h.desc(st.dev, path));
            },
        }
    }

    /// Full metadata and content of `path` as a `before`, with regular
    /// file content saved to `store` (the rollback's own undo store).
    /// `uncaptured` gets the reason when content could not be saved.
    pub fn snapshot(h: *Host, fd: sys.fd_t, path: []const u8, store: *undo.Store, uncaptured: *?[]const u8) Error!event.Before {
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch {
            h.errno = sys.last_errno;
            return error.Unreadable;
        };
        const k = event.kindFromMode(stx.mode);
        var b = event.Before{ .kind = k, .mode = stx.mode & 0o7777, .uid = stx.uid, .gid = stx.gid, .size = stx.size, .nlink = stx.nlink, .ino = stx.ino };
        _ = meta.fill(h.sa, &b, fd, path, &stx);
        switch (k) {
            .file => switch (store.save(fd, stx.size)) {
                .saved => |r| {
                    b.sha256 = r.sha256;
                    b.size = r.size;
                },
                .uncaptured => |r| uncaptured.* = try h.sa.dupe(u8, r),
            },
            .symlink => {
                var lb: [4096]u8 = undefined;
                if (sys.readlinkat(fd, "", &lb)) |l| {
                    b.link = try h.sa.dupe(u8, l);
                } else |_| uncaptured.* = try std.fmt.allocPrint(h.sa, "unreadable: errno {d}", .{sys.last_errno});
            },
            .blk, .chr => uncaptured.* = "device node",
            else => {},
        }
        return b;
    }

    /// The end state of `path` as a `final` event's `state` (null: absent).
    pub fn finalState(h: *Host, path: []const u8, id: *?event.Id) Error!?event.Before {
        const fd = try h.openPath(path) orelse return null;
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch {
            h.errno = sys.last_errno;
            return error.Unreadable;
        };
        const k = event.kindFromMode(stx.mode);
        var b = event.Before{ .kind = k, .mode = stx.mode & 0o7777, .uid = stx.uid, .gid = stx.gid, .size = stx.size, .nlink = stx.nlink, .ino = stx.ino };
        id.* = meta.idOfFd(fd, &stx);
        _ = meta.fill(h.sa, &b, fd, path, &stx);
        if (b.xattrs) |xs| b.xattrs_sha256 = event.xattrsHash(h.sa, xs) catch null;
        b.xattrs = null;
        b.xattrs_unreadable = &.{};
        switch (k) {
            .file => if (stx.size <= h.max_hash) {
                b.sha256 = h.hashAt(path, fd, .of(&stx)) catch null;
            },
            .symlink => {
                var lb: [4096]u8 = undefined;
                b.link = if (sys.readlinkat(fd, "", &lb)) |l| try h.sa.dupe(u8, l) else |_| null;
            },
            else => {},
        }
        return b;
    }
};

/// A look at many objects, one after the other: what each lookup allocates
/// is gone at the next object (`next`), and the files are hashed ahead by
/// several threads (`paths`: those a hash will be asked for, in order).
pub const Pass = struct {
    h: *Host,
    scratch: std.heap.ArenaAllocator,

    pub fn begin(p: *Pass, h: *Host, paths: []const []const u8) Error!void {
        const gpa = std.heap.page_allocator;
        p.* = .{ .h = h, .scratch = .init(gpa) };
        const seen = if (h.seen) |x| (if (x.fill) null else x) else null;
        h.pool = try hashpool.Pool.init(gpa, paths, h.max_hash, hashpool.WORKERS, seen);
        h.sa = p.scratch.allocator();
    }

    pub fn next(p: *Pass) void {
        _ = p.scratch.reset(.{ .retain_with_limit = 1 << 20 });
    }

    pub fn end(p: *Pass) void {
        p.h.pool.?.deinit();
        p.h.pool = null;
        p.h.sa = p.h.a;
        p.scratch.deinit();
    }
};

pub fn hashOpen(fd: sys.fd_t, buf: []u8) ?[64]u8 {
    const x = hashpool.hashOpen(fd, buf);
    return if (x == .ok) x.ok else null;
}

/// What differs between a live state and a recorded one (`before` or
/// `final` layout), or null if they are equal. Compared: kind, mode (not
/// for symlinks), owner, content hash, link target, xattrs (the set, or
/// `xattrs_sha256`), the modifiable inode flags, project id, and mtime when
/// `mtime` is set. Never atime or ctime. A field the record lacks is not
/// compared; a content hash the live side lacks (too large) is.
pub fn differs(a: std.mem.Allocator, st: *const State, rec: Value, mtime: bool) ?[]const u8 {
    return differsExcept(a, st, rec, mtime, 0);
}

/// All that differs is a content that cannot be read (`State.unread`).
pub const UNREAD = "content (cannot be read)";

/// `differs`, not comparing the inode flags in `ignore_flags`.
pub fn differsExcept(a: std.mem.Allocator, st: *const State, rec: Value, mtime: bool, ignore_flags: u32) ?[]const u8 {
    const kind = Value.str(rec.get("kind")) orelse "file";
    if (!std.mem.eql(u8, kind, @tagName(st.kind))) return "type";
    if (st.kind != .symlink) if (Value.int(rec.get("mode"))) |m| if (m != st.mode) return "mode";
    if (Value.int(rec.get("uid"))) |u| if (u != st.uid) return "owner";
    if (Value.int(rec.get("gid"))) |g| if (g != st.gid) return "group";
    if (st.unread) {
        // UNREAD, last: nothing else differs.
        if (Value.int(rec.get("size"))) |sz| if (sz != st.size) return "size";
    } else if (Value.str(rec.get("sha256"))) |h| {
        const have = st.sha256 orelse return "content (not hashed)";
        if (!std.mem.eql(u8, h, &have)) return "content";
    } else if (st.kind == .file) if (Value.int(rec.get("size"))) |sz| {
        // Too large to hash at session end: size and mtime only.
        if (sz != st.size) return "size";
    };
    if (Value.str(rec.get("link"))) |l| {
        if (st.link == null or !std.mem.eql(u8, l, st.link.?)) return "link target";
    }
    // What could not be read of it either differs from nothing.
    if (rec.get("xattrs")) |xv| if (xv.isObject() and !(st.unread and st.xattrs == null)) {
        const live = st.xattrs orelse return "xattrs (unreadable)";
        if (!xattrsEqual(a, xv, rec.get("xattrs_unreadable"), live)) return "xattrs";
    };
    if (Value.str(rec.get("xattrs_sha256"))) |h| if (!(st.unread and st.xattrs == null)) {
        const live = st.xattrs orelse return "xattrs (unreadable)";
        const lh = event.xattrsHash(a, live) catch return "xattrs";
        if (!std.mem.eql(u8, h, &lh)) return "xattrs";
    };
    if (Value.int(rec.get("flags"))) |f| if (!(st.unread and st.flags == null)) {
        const live = st.flags orelse return "flags";
        const mask = FLAGS_MODIFIABLE & ~ignore_flags;
        if ((@as(u32, @intCast(f)) & mask) != (live & mask)) return "flags";
    };
    if (rec.get("fsx")) |fx| if (Value.int(fx.get("projid"))) |p| if (!(st.unread and st.fsx == null)) {
        if (st.fsx == null or st.fsx.?.projid != p) return "project id";
    };
    if (mtime) if (Value.str(rec.get("mtime"))) |m| {
        var tb: [32]u8 = undefined;
        if (!std.mem.eql(u8, m, st.mtime.format(&tb))) return "mtime";
    };
    if (st.unread) return UNREAD;
    return null;
}

fn xattrsEqual(a: std.mem.Allocator, rec: Value, unreadable: ?Value, live: []const event.Xattr) bool {
    const dec = std.base64.standard.Decoder;
    const skip = struct {
        fn f(u: ?Value, name: []const u8) bool {
            const v = u orelse return false;
            return v.isObject() and v.get(name) != null;
        }
    }.f;
    var n_rec: usize = 0;
    var it = jsonread.Fields.of(rec);
    while (it.next()) |fld| {
        if (skip(unreadable, fld.key)) continue;
        n_rec += 1;
        const b64 = Value.str(fld.value) orelse return false;
        const len = dec.calcSizeForSlice(b64) catch return false;
        const want = a.alloc(u8, len) catch return false;
        dec.decode(want, b64) catch return false;
        const have = for (live) |x| {
            if (std.mem.eql(u8, x.name, fld.key)) break x.value;
        } else return false;
        if (!std.mem.eql(u8, want, have)) return false;
    }
    var n_live: usize = 0;
    for (live) |x| {
        if (!skip(unreadable, x.name)) n_live += 1;
    }
    return n_rec == n_live;
}

test differs {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = @import("../view/jsonread.zig");
    var st = State{ .kind = .file, .dev = 1, .ino = 5, .btime = null, .gen = null, .mode = 0o644, .uid = 0, .gid = 0, .size = 2, .nlink = 1, .mtime = .{ .sec = 5, .nsec = 0 }, .ctime = .{ .sec = 6, .nsec = 0 } };
    var hash: [64]u8 = @splat('0');
    hash[0] = 'a';
    hash[1] = 'b';
    st.sha256 = hash;
    st.xattrs = &.{.{ .name = "user.a", .value = "hi" }};
    st.flags = 0x80000; // extents only
    const rec = try J.parse(a, try std.fmt.allocPrint(a, "{{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"sha256\":\"{s}\",\"mtime\":\"5.000000000\",\"xattrs\":{{\"user.a\":\"aGk=\"}},\"flags\":0}}", .{&hash}));
    try t.expect(differs(a, &st, rec, true) == null);
    st.mode = 0o600;
    try t.expectEqualStrings("mode", differs(a, &st, rec, true).?);
    st.mode = 0o644;
    st.xattrs = &.{};
    try t.expectEqualStrings("xattrs", differs(a, &st, rec, true).?);
    st.xattrs = &.{.{ .name = "user.a", .value = "hi" }};
    st.flags = 0x80010; // +i
    try t.expectEqualStrings("flags", differs(a, &st, rec, true).?);
    st.flags = 0x80000;
    st.mtime.sec = 7;
    try t.expectEqualStrings("mtime", differs(a, &st, rec, true).?);
    try t.expect(differs(a, &st, rec, false) == null);
    // Ignored flag bits (i/a handled by their own steps).
    st.flags = 0x80010;
    try t.expect(differsExcept(a, &st, rec, false, 0x10) == null);
    try t.expectEqualStrings("flags", differsExcept(a, &st, rec, false, 0x20).?);
}

test "Want.fromKey" {
    const w = Want.fromKey("253:1 1001 1000.000000001", .null).?;
    try std.testing.expectEqualStrings("253:1", w.rec.dev);
    try std.testing.expectEqual(@as(u64, 1001), w.rec.ino);
    try std.testing.expect(Want.fromKey("x", .null) == null);
}

test "differs: a content that cannot be read is said last, what is unknown with it is no difference" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = @import("../view/jsonread.zig");
    const rec = try J.parse(a, "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":5,\"sha256\":\"abababababababababababababababababababababababababababababababab\",\"xattrs\":{},\"flags\":0}");
    const zero = std.mem.zeroes(Time);
    var st = State{ .kind = .file, .dev = 1, .ino = 2, .btime = null, .gen = null, .mode = 420, .uid = 0, .gid = 0, .size = 5, .nlink = 1, .mtime = zero, .ctime = zero, .unread = true };
    try t.expectEqualStrings(UNREAD, differs(a, &st, rec, false).?);
    st.xattrs = &.{};
    st.flags = 0;
    try t.expectEqualStrings(UNREAD, differs(a, &st, rec, false).?);
    st.flags = 0x10;
    try t.expectEqualStrings("flags", differs(a, &st, rec, false).?);
    st.flags = 0;
    st.size = 6;
    try t.expectEqualStrings("size", differs(a, &st, rec, false).?);
    st.unread = false;
    st.size = 5;
    st.flags = null;
    st.sha256 = @splat('a');
    try t.expectEqualStrings("content", differs(a, &st, rec, false).?);
}
