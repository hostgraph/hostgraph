//! Filesystem map for meta.json: each device number an event `id` names,
//! mapped to its mount point, type, source, UUID and (btrfs) subvolume id.
//! A dev_t can change across reboots (device mapper minors, NVMe
//! enumeration, btrfs's anonymous devices), so rollback never compares raw
//! device numbers across boots. It matches a recorded device by
//! (uuid, subvol_id) on btrfs, where every subvolume has its own st_dev but
//! all share the filesystem's UUID; by uuid elsewhere; by mount point when
//! there is no UUID (tmpfs, overlay, network filesystems).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");

pub const Mount = struct {
    major: u32,
    minor: u32,
    root: []const u8,
    mount_point: []const u8,
    fstype: []const u8,
    source: []const u8,
};

/// The path `onDisk` failed for; `sys.last_errno` says why.
pub var not_on_disk: []const u8 = "";

/// Mounts that did not answer when this rollback started: nothing beneath
/// them is touched (docs/rollback.md -> A mount that does not answer).
pub var silent: []const []const u8 = &.{};

pub fn silentAt(path: []const u8) ?[]const u8 {
    for (silent) |mp| if (std.mem.startsWith(u8, path, mp) and (path.len == mp.len or path[mp.len] == '/' or mp.len == 1)) return mp;
    return null;
}

/// Find them: one statfs, by a child of its own, per mount that `log`
/// (events.jsonl) names a path beneath, all at once, `ms` for all.
pub fn findSilent(a: std.mem.Allocator, log: []const u8, ms: u64) !void {
    silent = &.{};
    var at: std.ArrayList([]const u8) = .empty;
    var pids: std.ArrayList(i32) = .empty;
    var it = std.mem.splitScalar(u8, try readMounts(a), '\n');
    while (it.next()) |line| {
        const mp = try unescape(a, (parseMountinfoLine(line) orelse continue).mount_point);
        for (at.items) |x| if (std.mem.eql(u8, x, mp)) break else {} else {
            // As the log writes it, without the closing quote.
            var q: std.ArrayList(u8) = .empty;
            try json.writeString(&q, a, mp);
            if (mp.len > 1 and std.mem.find(u8, log, q.items[0 .. q.items.len - 1]) == null) continue;
            const z = try a.dupeSentinel(u8, mp, 0);
            const pid = try sys.fork();
            if (pid == 0) {
                _ = sys.statfsType(z) catch {};
                sys.exit(0);
            }
            try at.append(a, mp);
            try pids.append(a, pid);
        }
    }
    const end = sys.monoMs() + ms;
    var bad: std.ArrayList([]const u8) = .empty;
    for (at.items, pids.items) |mp, pid| {
        const e = sys.waitEnd(pid, end -| sys.monoMs() + 1) catch continue;
        if (e.timed_out) try bad.append(a, mp);
    }
    silent = bad.items;
}

/// All of /proc/self/mountinfo.
pub fn readMounts(a: std.mem.Allocator) ![]const u8 {
    const fd = try sys.open("/proc/self/mountinfo", sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var mi: std.ArrayList(u8) = .empty;
    while (true) {
        try mi.ensureUnusedCapacity(a, 1 << 16);
        const n = try sys.read(fd, mi.unusedCapacitySlice());
        if (n == 0) return mi.items;
        mi.items.len += n;
    }
}

/// A mount point of mountinfo with its octal escapes (\040) read.
fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = if (s[i] == '\\' and i + 3 < s.len) std.fmt.parseInt(u8, s[i + 1 ..][0..3], 8) catch null else null;
        if (c != null) i += 3;
        try o.append(a, c orelse s[i]);
    }
    return o.items;
}

test "a mount point's escapes, what is beneath a silent one" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const p = try unescape(arena.allocator(), "/mnt/a\\040b\\134");
    try t.expectEqualStrings("/mnt/a b\\", p);
    silent = &.{"/mnt/a"};
    defer silent = &.{};
    try t.expect(silentAt("/mnt/a") != null and silentAt("/mnt/a/x") != null and silentAt("/mnt/ab") == null);
}

/// What a record says was left at `paths` is on disk before the record counts
/// (docs/rollback.md -> On disk first): one syncfs per filesystem. `a`: an arena.
pub fn onDisk(a: std.mem.Allocator, paths: []const []const u8) !void {
    var done: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (paths) |path| {
        not_on_disk = path;
        var p = path;
        while (true) : (p = std.fs.path.dirname(p) orelse break) {
            const z = try a.dupeSentinel(u8, p, 0);
            var st: sys.Statx = undefined;
            sys.statx(sys.AT_FDCWD, z, sys.AT_SYMLINK_NOFOLLOW, &st) catch |e|
                if (sys.last_errno == sys.ENOENT or sys.last_errno == sys.ENOTDIR) continue else return e;
            if (st.mode & 0o170000 != 0o040000 and st.mode & 0o170000 != 0o100000) continue; // a link, a fifo: where it is
            if ((try done.getOrPut(a, (@as(u64, st.dev_major) << 32) | st.dev_minor)).found_existing) break;
            // Nothing to write there, and an open may do something.
            if (@import("../capture/resolve.zig").isPseudoFs(try sys.statfsType(z))) break;
            const fd = try sys.open(z, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0);
            defer sys.close(fd);
            break try sys.syncfs(fd);
        }
    }
}

/// One line of /proc/self/mountinfo. Octal escapes (\040 for a space) are
/// left as they are: these strings are for humans and for matching by
/// mount point, which uses the same escaping on both sides.
pub fn parseMountinfoLine(line: []const u8) ?Mount {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return null; // mount id
    _ = it.next() orelse return null; // parent id
    const mm = it.next() orelse return null;
    const root = it.next() orelse return null;
    const mp = it.next() orelse return null;
    _ = it.next() orelse return null; // options
    while (it.next()) |f| {
        if (std.mem.eql(u8, f, "-")) break;
    } else return null;
    const fstype = it.next() orelse return null;
    const source = it.next() orelse return null;
    const colon = std.mem.findScalar(u8, mm, ':') orelse return null;
    return .{
        .major = std.fmt.parseInt(u32, mm[0..colon], 10) catch return null,
        .minor = std.fmt.parseInt(u32, mm[colon + 1 ..], 10) catch return null,
        .root = root,
        .mount_point = mp,
        .fstype = fstype,
        .source = source,
    };
}

/// The mount to describe device major:minor with: one whose root is the
/// filesystem's root if there is one (a bind mount of a subdirectory names
/// the filesystem less well), else the first.
pub fn findMount(mountinfo: []const u8, major: u32, minor: u32) ?Mount {
    var first: ?Mount = null;
    var it = std.mem.splitScalar(u8, mountinfo, '\n');
    while (it.next()) |line| {
        const m = parseMountinfoLine(line) orelse continue;
        if (m.major != major or m.minor != minor) continue;
        if (std.mem.eql(u8, m.root, "/")) return m;
        if (first == null) first = m;
    }
    return first;
}

/// The mount that contains `path` (longest mount point prefix), for a
/// device without a mountinfo entry of its own: btrfs subvolumes (see
/// `write`).
pub fn containingMount(mountinfo: []const u8, path: []const u8) ?Mount {
    var best: ?Mount = null;
    var it = std.mem.splitScalar(u8, mountinfo, '\n');
    while (it.next()) |line| {
        const m = parseMountinfoLine(line) orelse continue;
        const mp = m.mount_point;
        const under = std.mem.eql(u8, mp, "/") or (std.mem.startsWith(u8, path, mp) and
            (path.len == mp.len or path[mp.len] == '/'));
        if (!under) continue;
        // Later lines are mounted on top of earlier ones at the same point.
        if (best == null or mp.len >= best.?.mount_point.len) best = m;
    }
    return best;
}

/// BTRFS_IOC_INO_LOOKUP = _IOWR(0x94, 18, struct btrfs_ioctl_ino_lookup_args)
/// (4096 bytes). With treeid 0 and objectid BTRFS_FIRST_FREE_OBJECTID (256)
/// it returns the id of the subvolume holding the fd, without privileges
/// (since 4.x, so on our 5.15 floor).
pub const BTRFS_IOC_INO_LOOKUP: u32 = 0xD0009412;

pub const BTRFS_SUPER_MAGIC: u64 = 0x9123683E;

/// Subvolume id of the btrfs subvolume with device `dev` that holds `path`
/// (or one of its parent directories still on that device), or null (not
/// btrfs, or nothing on that device can be opened any more). Called when a
/// device is first seen in the session, while the path exists, and again
/// at the end for devices without one.
pub fn btrfsSubvolId(path: []const u8, dev: u64) ?u64 {
    var pb: [4097]u8 = undefined;
    var p = path;
    while (p.len > 0) {
        if (p.len < pb.len) {
            @memcpy(pb[0..p.len], p);
            pb[p.len] = 0;
            // Paths are canonical; O_NOFOLLOW keeps a final symlink (to
            // another filesystem) from being taken for its target.
            if (sys.open(@ptrCast(&pb), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_NONBLOCK | sys.O_CLOEXEC, 0)) |fd| {
                defer sys.close(fd);
                var stx: sys.Statx = undefined;
                sys.fstatx(fd, &stx) catch return null;
                // A directory above the subvolume (its parent subvolume or
                // another mount): the subvolume itself is gone.
                if ((@as(u64, stx.dev_major) << 32 | stx.dev_minor) != dev) return null;
                // The request number means something else elsewhere.
                if ((sys.fstatfsType(fd) catch 0) != BTRFS_SUPER_MAGIC) return null;
                var args: extern struct { treeid: u64, objectid: u64, name: [4080]u8 } = .{ .treeid = 0, .objectid = 256, .name = undefined };
                _ = sys.ioctl(fd, BTRFS_IOC_INO_LOOKUP, @intFromPtr(&args)) catch return null;
                return args.treeid;
            } else |_| {}
        }
        const slash = std.mem.findScalarLast(u8, p, '/') orelse return null;
        p = if (slash == 0 and p.len > 1) "/" else if (slash == 0) "" else p[0..slash];
    }
    return null;
}

/// UUID of a block device source (e.g. /dev/vda1, /dev/mapper/x) from
/// /dev/disk/by-uuid, or null.
fn uuidOf(source: []const u8, out: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, source, "/dev/")) return null;
    var sb: [512]u8 = undefined;
    if (source.len >= sb.len) return null;
    @memcpy(sb[0..source.len], source);
    sb[source.len] = 0;
    var sstx: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, @ptrCast(&sb), 0, &sstx) catch return null;
    if (sstx.mode & sys.S_IFMT != sys.S_IFBLK) return null;
    const dfd = sys.open("/dev/disk/by-uuid", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(dfd);
    var dbuf: [4096]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &dbuf, .fd = dfd };
    while (it.next() catch null) |ent| {
        var nb: [256]u8 = undefined;
        if (ent.name.len >= nb.len) continue;
        @memcpy(nb[0..ent.name.len], ent.name);
        nb[ent.name.len] = 0;
        var stx: sys.Statx = undefined;
        sys.statx(dfd, @ptrCast(&nb), 0, &stx) catch continue; // follows the link
        if (stx.mode & sys.S_IFMT != sys.S_IFBLK) continue;
        if (stx.rdev_major == sstx.rdev_major and stx.rdev_minor == sstx.rdev_minor) {
            if (ent.name.len > out.len) return null;
            @memcpy(out[0..ent.name.len], ent.name);
            return out[0..ent.name.len];
        }
    }
    return null;
}

/// How a device is described in `filesystems`, for matching a recorded
/// device with a live one (rollback).
pub const Desc = struct {
    mount_point: ?[]const u8 = null,
    fstype: []const u8 = "",
    uuid: ?[]const u8 = null,
    subvol_id: ?u64 = null,
};

/// Describe the live device `dev` holding `path`, as `write` records it.
/// Strings are allocated in `a`.
pub fn describe(a: std.mem.Allocator, mountinfo: []const u8, dev: u64, path: []const u8) !Desc {
    const major: u32 = @intCast(dev >> 32);
    const minor: u32 = @truncate(dev);
    const m = findMount(mountinfo, major, minor) orelse containingMount(mountinfo, path) orelse return .{};
    var d = Desc{ .mount_point = try a.dupe(u8, m.mount_point), .fstype = try a.dupe(u8, m.fstype) };
    var ub: [128]u8 = undefined;
    if (uuidOf(m.source, &ub)) |u| d.uuid = try a.dupe(u8, u);
    if (std.mem.eql(u8, m.fstype, "btrfs")) d.subvol_id = btrfsSubvolId(path, dev);
    return d;
}

/// Whether two descriptions name the same filesystem (and btrfs
/// subvolume): (uuid, subvol_id) on btrfs, uuid elsewhere, mount point and
/// type when a uuid is not known. (An object is then still told by its
/// inode number and birth time.) A btrfs device without a subvolume id
/// matches nothing.
pub fn sameFs(rec: Desc, cur: Desc) bool {
    if (!std.mem.eql(u8, rec.fstype, cur.fstype)) return false;
    if (std.mem.eql(u8, rec.fstype, "btrfs")) {
        const r = rec.subvol_id orelse return false;
        const c = cur.subvol_id orelse return false;
        if (r != c) return false;
    }
    // Known on one side only says nothing: with two devices of one UUID (a
    // snapshot, multipath, a loop device and what is stacked on it) udev's
    // link leads to either, and moves.
    if (rec.uuid) |u| if (cur.uuid) |c| return std.mem.eql(u8, u, c);
    const rm = rec.mount_point orelse return false;
    const cm = cur.mount_point orelse return false;
    return std.mem.eql(u8, rm, cm);
}

/// A device (major << 32 | minor), a path seen on it, and its btrfs
/// subvolume id if it was looked up when the device was first seen.
pub const Dev = struct { dev: u64, path: []const u8, subvol_id: ?u64 = null };

/// Write `"filesystems": {"253:1": {...}, ...}` for the given devices,
/// sorted by device number.
pub fn write(w: *json.W, gpa: std.mem.Allocator, devs: []const Dev) !void {
    const sorted = try gpa.dupe(Dev, devs);
    defer gpa.free(sorted);
    std.mem.sort(Dev, sorted, {}, struct {
        fn lt(_: void, a: Dev, b: Dev) bool {
            return a.dev < b.dev;
        }
    }.lt);
    const mi = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(mi);
    const mountinfo = sys.readFile("/proc/self/mountinfo", mi) catch "";
    try w.key("filesystems");
    try w.beginObject();
    for (sorted) |d| {
        const major: u32 = @intCast(d.dev >> 32);
        const minor: u32 = @truncate(d.dev);
        var kb: [24]u8 = undefined;
        try w.key(std.fmt.bufPrint(&kb, "{d}:{d}", .{ major, minor }) catch unreachable);
        try w.beginObject();
        // btrfs: st_dev is per subvolume and never the major:minor of a
        // mountinfo line (not even for the top-level subvolume), so the
        // mount is found by path; (uuid, subvol_id) identifies the device.
        const mount = findMount(mountinfo, major, minor) orelse containingMount(mountinfo, d.path);
        if (mount) |m| {
            try w.fieldStr("mount_point", m.mount_point);
            try w.fieldStr("fstype", m.fstype);
            try w.fieldStr("source", m.source);
            var ub: [128]u8 = undefined;
            try w.fieldOptStr("uuid", uuidOf(m.source, &ub));
            if (std.mem.eql(u8, m.fstype, "btrfs")) {
                // null: rollback refuses paths on this device rather than
                // guess which subvolume they were on.
                if (d.subvol_id orelse btrfsSubvolId(d.path, d.dev)) |id| try w.fieldInt("subvol_id", id) else try w.fieldNull("subvol_id");
            }
        } else {
            try w.fieldNull("mount_point");
        }
        try w.endObject();
    }
    try w.endObject();
}

test parseMountinfoLine {
    const m = parseMountinfoLine("36 35 98:0 /mnt1 /mnt2 rw,noatime master:1 - ext3 /dev/root rw,errors=continue").?;
    try std.testing.expectEqual(@as(u32, 98), m.major);
    try std.testing.expectEqual(@as(u32, 0), m.minor);
    try std.testing.expectEqualStrings("/mnt1", m.root);
    try std.testing.expectEqualStrings("/mnt2", m.mount_point);
    try std.testing.expectEqualStrings("ext3", m.fstype);
    try std.testing.expectEqualStrings("/dev/root", m.source);
    // No optional fields.
    const n = parseMountinfoLine("29 1 253:1 / / rw,relatime - ext4 /dev/vda1 rw").?;
    try std.testing.expectEqualStrings("/", n.mount_point);
    try std.testing.expect(parseMountinfoLine("garbage") == null);
}

test findMount {
    const mi =
        \\29 1 253:1 /var/x /srv rw - ext4 /dev/vda1 rw
        \\30 1 253:1 / / rw - ext4 /dev/vda1 rw
        \\31 30 0:25 / /tmp rw - tmpfs tmpfs rw
    ;
    try std.testing.expectEqualStrings("/", findMount(mi, 253, 1).?.mount_point);
    try std.testing.expectEqualStrings("tmpfs", findMount(mi, 0, 25).?.fstype);
    try std.testing.expect(findMount(mi, 8, 1) == null);
}

test containingMount {
    const mi =
        \\30 1 253:1 / / rw - ext4 /dev/vda1 rw
        \\40 30 0:45 / /srv/data rw - btrfs /dev/vdb rw,subvolid=5,subvol=/
        \\41 30 0:46 /@home /srv/data/home rw - btrfs /dev/vdb rw,subvolid=257,subvol=/@home
    ;
    // A nested subvolume /srv/data/sv (own st_dev, no mountinfo line).
    try std.testing.expectEqualStrings("/srv/data", containingMount(mi, "/srv/data/sv/f").?.mount_point);
    try std.testing.expectEqualStrings("/srv/data/home", containingMount(mi, "/srv/data/home/u/f").?.mount_point);
    try std.testing.expectEqualStrings("/", containingMount(mi, "/srv/database").?.mount_point);
    try std.testing.expectEqualStrings("/", containingMount(mi, "/etc/x").?.mount_point);
}

test "BTRFS_IOC_INO_LOOKUP number" {
    // _IOWR(0x94, 18, 4096 bytes): dir 3 << 30 | size << 16 | type << 8 | nr
    try std.testing.expectEqual(@as(u32, (3 << 30) | (4096 << 16) | (0x94 << 8) | 18), BTRFS_IOC_INO_LOOKUP);
}

test sameFs {
    const t = std.testing;
    try t.expect(sameFs(.{ .fstype = "ext4", .uuid = "u1", .mount_point = "/" }, .{ .fstype = "ext4", .uuid = "u1", .mount_point = "/mnt" }));
    try t.expect(!sameFs(.{ .fstype = "ext4", .uuid = "u1" }, .{ .fstype = "ext4", .uuid = "u2" }));
    try t.expect(!sameFs(.{ .fstype = "ext4", .uuid = "u1", .mount_point = "/" }, .{ .fstype = "ext4", .uuid = "u2", .mount_point = "/" }));
    try t.expect(sameFs(.{ .fstype = "ext4", .uuid = "u1", .mount_point = "/" }, .{ .fstype = "ext4", .mount_point = "/" }));
    try t.expect(sameFs(.{ .fstype = "ext4", .mount_point = "/" }, .{ .fstype = "ext4", .uuid = "u1", .mount_point = "/" }));
    try t.expect(!sameFs(.{ .fstype = "ext4", .uuid = "u1", .mount_point = "/" }, .{ .fstype = "ext4", .mount_point = "/mnt" }));
    try t.expect(sameFs(.{ .fstype = "btrfs", .uuid = "b", .subvol_id = 257 }, .{ .fstype = "btrfs", .uuid = "b", .subvol_id = 257 }));
    try t.expect(!sameFs(.{ .fstype = "btrfs", .uuid = "b", .subvol_id = 257 }, .{ .fstype = "btrfs", .uuid = "b", .subvol_id = 5 }));
    try t.expect(!sameFs(.{ .fstype = "btrfs", .uuid = "b" }, .{ .fstype = "btrfs", .uuid = "b", .subvol_id = 5 }));
    try t.expect(sameFs(.{ .fstype = "tmpfs", .mount_point = "/run" }, .{ .fstype = "tmpfs", .mount_point = "/run" }));
    try t.expect(!sameFs(.{ .fstype = "tmpfs", .mount_point = "/run" }, .{ .fstype = "tmpfs", .mount_point = "/tmp" }));
}
