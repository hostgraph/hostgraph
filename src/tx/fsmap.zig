//! Filesystem map for meta.json: each device number an event `id` names,
//! mapped to its mount point, type, source and UUID. A dev_t can change
//! across reboots (device mapper minors, NVMe enumeration), so rollback
//! matches a recorded identity through the UUID (or the mount point) and
//! never compares raw device numbers across boots.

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

/// Write `"filesystems": {"253:1": {...}, ...}` for the given devices
/// (major << 32 | minor), sorted.
pub fn write(w: *json.W, gpa: std.mem.Allocator, devs: []const u64) !void {
    const sorted = try gpa.dupe(u64, devs);
    defer gpa.free(sorted);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    const mi = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(mi);
    const mountinfo = sys.readFile("/proc/self/mountinfo", mi) catch "";
    try w.key("filesystems");
    try w.beginObject();
    for (sorted) |d| {
        const major: u32 = @intCast(d >> 32);
        const minor: u32 = @truncate(d);
        var kb: [24]u8 = undefined;
        try w.key(std.fmt.bufPrint(&kb, "{d}:{d}", .{ major, minor }) catch unreachable);
        try w.beginObject();
        if (findMount(mountinfo, major, minor)) |m| {
            try w.fieldStr("mount_point", m.mount_point);
            try w.fieldStr("fstype", m.fstype);
            try w.fieldStr("source", m.source);
            var ub: [128]u8 = undefined;
            try w.fieldOptStr("uuid", uuidOf(m.source, &ub));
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
