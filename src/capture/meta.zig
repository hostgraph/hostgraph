//! Full metadata of an object: identity, timestamps, every xattr, inode
//! flags (chattr) and xflags/project id. Read for capture (`before`) and for
//! the end state (`final`); phase 2 rollback applies it back.
//!
//! The object is given as an O_PATH fd (from resolve.zig) plus its statx.
//! xattrs are read through the fd's /proc/self/fd magic link, which names
//! exactly that object, except for symlinks: following the magic link of a
//! symlink fd would follow the symlink itself, so those are read by their
//! canonical path with the l* calls (best effort, like the path the event
//! names). Flags need a real open: only regular files and directories are
//! opened (opening a device or a fifo can have side effects).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const event = @import("../events/event.zig");

const Id = event.Id;
const Time = event.Time;

/// Inode generation (FS_IOC_GETVERSION) of a regular file or directory, for
/// filesystems without birth time. Other kinds are not opened: null.
/// `path` is a real path (not followed if it is a symlink now) or one of our
/// /proc/self/fd magic links (followed: that is the object).
pub fn generationOf(path: [*:0]const u8, mode: u32) ?u32 {
    const fmt = mode & sys.S_IFMT;
    if (fmt != sys.S_IFREG and fmt != sys.S_IFDIR) return null;
    const magic = std.mem.startsWith(u8, std.mem.span(path), "/proc/self/fd/");
    const nofollow: u32 = if (magic) 0 else sys.O_NOFOLLOW;
    const fd = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | nofollow | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var gen: u64 = 0;
    _ = sys.ioctl(fd, sys.FS_IOC_GETVERSION, @intFromPtr(&gen)) catch return null;
    return @truncate(gen);
}

/// Identity from a statx result. `gen_path` is consulted for the inode
/// generation only when there is no birth time (see generationOf).
pub fn idOf(stx: *const sys.Statx, gen_path: ?[*:0]const u8) Id {
    var id = Id{
        .dev_major = stx.dev_major,
        .dev_minor = stx.dev_minor,
        .ino = stx.ino,
        .kind = event.kindFromMode(stx.mode),
    };
    if (stx.mask & sys.STATX_BTIME != 0) {
        id.btime = Time.of(&stx.btime);
    } else if (gen_path) |p| {
        id.gen = generationOf(p, stx.mode);
    }
    return id;
}

/// Identity of the object behind an O_PATH fd.
pub fn idOfFd(fd: sys.fd_t, stx: *const sys.Statx) Id {
    var pb: [48]u8 = undefined;
    return idOf(stx, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}));
}

/// An object's stat fields as `before` and `final` hold them.
pub fn before(stx: *const sys.Statx) event.Before {
    return .{ .kind = event.kindFromMode(stx.mode), .mode = stx.mode & 0o7777, .uid = stx.uid, .gid = stx.gid, .size = stx.size, .nlink = stx.nlink, .ino = stx.ino };
}

/// "type:hex" (`event.Before.handle`); null: the filesystem has none.
pub fn handleOf(a: std.mem.Allocator, fd: sys.fd_t) ?[]const u8 {
    var h = sys.Handle{};
    sys.nameToHandle(fd, &h) catch return null;
    return std.fmt.allocPrint(a, "{d}:{x}", .{ h.type, h.bytes[0..h.len] }) catch null;
}

/// The file that `s` (handleOf) names, `at` any open file of its filesystem. An error
/// says only that it cannot be reached, not that it is gone.
pub fn openHandle(at: sys.fd_t, s: []const u8, access: u32) sys.Error!sys.fd_t {
    const c = std.mem.indexOfScalar(u8, s, ':') orelse return error.Sys;
    var h = sys.Handle{ .type = std.fmt.parseInt(i32, s[0..c], 10) catch return error.Sys };
    h.len = @intCast((std.fmt.hexToBytes(&h.bytes, s[c + 1 ..]) catch return error.Sys).len);
    return sys.openByHandle(at, &h, access | sys.O_NONBLOCK | sys.O_CLOEXEC);
}

pub fn times(b: *event.Before, stx: *const sys.Statx) void {
    b.atime = Time.of(&stx.atime);
    b.mtime = Time.of(&stx.mtime);
    b.ctime = Time.of(&stx.ctime);
}

/// Fill the metadata fields of `b` (times, xattrs, flags, fsx) for the
/// object behind `fd` (O_PATH) at canonical `path`. Allocations go to `a`
/// (an arena: they live as long as the event). Returns the errno with which
/// the object could not be opened for its flags (null: read, or it has none).
pub fn fill(a: std.mem.Allocator, b: *event.Before, fd: sys.fd_t, path: []const u8, stx: *const sys.Statx) ?u16 {
    times(b, stx);
    var pb: [48]u8 = undefined;
    const is_link = (stx.mode & sys.S_IFMT) == sys.S_IFLNK;
    const xpath: ?[*:0]const u8 = if (is_link)
        (a.dupeSentinel(u8, path, 0) catch null)
    else
        sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}).ptr;
    if (xpath) |xp| readXattrs(a, b, xp, !is_link);
    return readFlags(b, fd, stx.mode);
}

fn listxattr(p: [*:0]const u8, follow: bool, buf: []u8) sys.Error!usize {
    if (!follow) return sys.llistxattr(p, buf);
    return sys.check(std.os.linux.syscall3(.listxattr, @intFromPtr(p), @intFromPtr(buf.ptr), buf.len));
}

fn getxattr(p: [*:0]const u8, follow: bool, name: [*:0]const u8, buf: []u8) sys.Error!usize {
    if (!follow) return sys.lgetxattr(p, name, buf);
    return sys.check(std.os.linux.syscall4(.getxattr, @intFromPtr(p), @intFromPtr(name), @intFromPtr(buf.ptr), buf.len));
}

/// `follow`: `p` is a /proc/self/fd magic link (the object itself).
fn readXattrs(a: std.mem.Allocator, b: *event.Before, p: [*:0]const u8, follow: bool) void {
    var names: []u8 = &.{};
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const need = listxattr(p, follow, &.{}) catch {
            // Filesystems without xattr support say EOPNOTSUPP: no xattrs.
            if (sys.last_errno == sys.EOPNOTSUPP) {
                b.xattrs = &.{};
            } else b.xattrs_error = sys.last_errno;
            return;
        };
        if (need == 0) {
            b.xattrs = &.{};
            return;
        }
        names = a.alloc(u8, need) catch {
            b.xattrs_error = sys.ENOMEM;
            return;
        };
        const n = listxattr(p, follow, names) catch {
            if (sys.last_errno == sys.ERANGE and tries < 4) continue; // grew meanwhile
            b.xattrs_error = sys.last_errno;
            return;
        };
        names = names[0..n];
        break;
    }
    var vals: std.ArrayList(event.Xattr) = .empty;
    var errs: std.ArrayList(event.XattrError) = .empty;
    const vbuf = a.alloc(u8, 65536) catch return; // XATTR_SIZE_MAX
    var it = std.mem.splitScalar(u8, names, 0);
    while (it.next()) |name| {
        if (name.len == 0) continue;
        const nz = a.dupeSentinel(u8, name, 0) catch return;
        if (getxattr(p, follow, nz, vbuf)) |n| {
            vals.append(a, .{ .name = name, .value = a.dupe(u8, vbuf[0..n]) catch return }) catch return;
        } else |_| {
            // ENODATA: removed between list and get; nothing to record.
            if (sys.last_errno != sys.ENODATA) errs.append(a, .{ .name = name, .errno = sys.last_errno }) catch return;
        }
    }
    b.xattrs = vals.items;
    b.xattrs_unreadable = errs.items;
}

fn readFlags(b: *event.Before, fd: sys.fd_t, mode: u32) ?u16 {
    const fmt = mode & sys.S_IFMT;
    if (fmt != sys.S_IFREG and fmt != sys.S_IFDIR) return null;
    var pb: [48]u8 = undefined;
    const rfd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch return sys.last_errno;
    defer sys.close(rfd);
    b.flags = getFlags(rfd);
    b.fsx = getFsx(rfd);
    return null;
}

/// FS_IOC_GETFLAGS of an open fd (null: not supported).
pub fn getFlags(fd: sys.fd_t) ?u32 {
    var f: u64 = 0; // the kernel writes an int; the rest stays zero
    _ = sys.ioctl(fd, sys.FS_IOC_GETFLAGS, @intFromPtr(&f)) catch return null;
    return @truncate(f);
}

/// FS_IOC_FSGETXATTR of an open fd (null: not supported).
pub fn getFsx(fd: sys.fd_t) ?event.Fsx {
    var x = sys.FsXattr{};
    _ = sys.ioctl(fd, sys.FS_IOC_FSGETXATTR, @intFromPtr(&x)) catch return null;
    return .{ .xflags = x.xflags, .projid = x.projid };
}

test "a handle: type:hex; what is none is an error" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const fd = tmp.dir.handle;
    // (A filesystem without handles, as in some containers: null.)
    if (handleOf(t.allocator, fd)) |h| {
        defer t.allocator.free(h);
        const c = std.mem.findScalar(u8, h, ':').?;
        _ = try std.fmt.parseInt(i32, h[0..c], 10);
        var b: [128]u8 = undefined;
        try t.expect((try std.fmt.hexToBytes(&b, h[c + 1 ..])).len > 0);
    }
    for ([_][]const u8{ "", "1", "x:00", "1:0", "1:zz", "1:" ++ @as([258]u8, @splat('0')) }) |bad| {
        try t.expectError(error.Sys, openHandle(fd, bad, sys.O_RDONLY));
    }
}
