//! The syscalls the supervisor is notified about (x86_64 numbers).
//!
//! Pure data, no syscalls: used by the BPF filter builder and by the
//! notification handler, and unit-tested on any host.

const std = @import("std");
const X64 = std.os.linux.syscalls.X64;

pub const Kind = enum {
    execve,
    execveat,
    open,
    openat,
    openat2,
    creat,
    open_by_handle_at,
    truncate,
    unlink,
    unlinkat,
    rename,
    renameat,
    renameat2,
    mkdir,
    mkdirat,
    rmdir,
    mknod,
    mknodat,
    chmod,
    fchmodat,
    fchmodat2,
    fchmod,
    chown,
    lchown,
    fchownat,
    fchown,
    link,
    linkat,
    symlink,
    symlinkat,
    setxattr,
    lsetxattr,
    fsetxattr,
    removexattr,
    lremovexattr,
    fremovexattr,
    setxattrat,
    removexattrat,
    file_setattr,
    utime,
    utimes,
    futimesat,
    utimensat,
    ioctl,
    socket,
    setsockopt,
};

// Network kernel state (phase 2 step 13). Attribution only: the supervisor
// records that a process used one of these interfaces; what changed is in
// the snapshots. Never denied (invariant 7).

pub const AF_NETLINK: u32 = 16;
/// Netlink protocols whose sockets get a `net` event (bit = index).
pub const NetlinkProto = enum(u32) { route = 0, netfilter = 12 };
pub const netlink_protos = [_]u32{ @intFromEnum(NetlinkProto.route), @intFromEnum(NetlinkProto.netfilter) };

pub const SOL_IP: u32 = 0;
pub const SOL_IPV6: u32 = 41;
/// IPT_SO_SET_REPLACE and IP6T_SO_SET_REPLACE (the same number), ARPT_SO_
/// SET_REPLACE, EBT_SO_SET_ENTRIES: the legacy x_tables replace a table.
pub const SO_SET_REPLACE: u32 = 64;
pub const ARPT_SO_SET_REPLACE: u32 = 96;
pub const EBT_SO_SET_ENTRIES: u32 = 128;
pub const sockopt_levels = [_]u32{ SOL_IP, SOL_IPV6 };
pub const sockopt_names = [_]u32{ SO_SET_REPLACE, ARPT_SO_SET_REPLACE, EBT_SO_SET_ENTRIES };

/// What a legacy table replace by (level, optname) is, or null.
pub fn sockoptVia(level: u32, optname: u32) ?struct { via: []const u8, covered: bool } {
    if (level == SOL_IP and optname == SO_SET_REPLACE) return .{ .via = "iptables-legacy", .covered = true };
    if (level == SOL_IPV6 and optname == SO_SET_REPLACE) return .{ .via = "ip6tables-legacy", .covered = true };
    if (level == SOL_IP and optname == ARPT_SO_SET_REPLACE) return .{ .via = "arptables-legacy", .covered = false };
    if (level == SOL_IP and optname == EBT_SO_SET_ENTRIES) return .{ .via = "ebtables-legacy", .covered = false };
    return null;
}

/// Socket ioctls that change network state (linux/sockios.h, linux/
/// if_bridge.h). `covered`: the change shows in the snapshots (links,
/// addresses, routes); the others (ARP entries) are recorded `uncaptured`.
pub const NetIoctl = struct { req: u32, name: []const u8, covered: bool = true };

pub const net_ioctls = [_]NetIoctl{
    .{ .req = 0x890B, .name = "SIOCADDRT" },
    .{ .req = 0x890C, .name = "SIOCDELRT" },
    .{ .req = 0x8911, .name = "SIOCSIFLINK" },
    .{ .req = 0x8914, .name = "SIOCSIFFLAGS" },
    .{ .req = 0x8916, .name = "SIOCSIFADDR" },
    .{ .req = 0x8918, .name = "SIOCSIFDSTADDR" },
    .{ .req = 0x891A, .name = "SIOCSIFBRDADDR" },
    .{ .req = 0x891C, .name = "SIOCSIFNETMASK" },
    .{ .req = 0x891E, .name = "SIOCSIFMETRIC" },
    .{ .req = 0x8920, .name = "SIOCSIFMEM" },
    .{ .req = 0x8922, .name = "SIOCSIFMTU" },
    .{ .req = 0x8923, .name = "SIOCSIFNAME" },
    .{ .req = 0x8924, .name = "SIOCSIFHWADDR" },
    .{ .req = 0x8926, .name = "SIOCSIFENCAP" },
    .{ .req = 0x8930, .name = "SIOCSIFSLAVE" },
    .{ .req = 0x8931, .name = "SIOCADDMULTI" },
    .{ .req = 0x8932, .name = "SIOCDELMULTI" },
    .{ .req = 0x8934, .name = "SIOCSIFPFLAGS" },
    .{ .req = 0x8936, .name = "SIOCDIFADDR" },
    .{ .req = 0x8937, .name = "SIOCSIFHWBROADCAST" },
    .{ .req = 0x8943, .name = "SIOCSIFTXQLEN" },
    .{ .req = 0x8971, .name = "SIOCSIFMAP" },
    .{ .req = 0x8983, .name = "SIOCSIFVLAN" },
    .{ .req = 0x89A0, .name = "SIOCBRADDBR" },
    .{ .req = 0x89A1, .name = "SIOCBRDELBR" },
    .{ .req = 0x89A2, .name = "SIOCBRADDIF" },
    .{ .req = 0x89A3, .name = "SIOCBRDELIF" },
    .{ .req = 0x8953, .name = "SIOCDARP", .covered = false },
    .{ .req = 0x8955, .name = "SIOCSARP", .covered = false },
};

pub fn netIoctl(req: u32) ?*const NetIoctl {
    for (&net_ioctls) |*r| if (r.req == req) return r;
    return null;
}

/// ioctl requests that change inode flags (chattr). Only these reach the
/// supervisor; every other ioctl is allowed in the kernel. The request is
/// an `unsigned int` in the kernel, so the filter compares the low 32 bits
/// of the argument, as the kernel does.
pub const FS_IOC_SETFLAGS: u32 = 0x40086602;
pub const FS_IOC_FSSETXATTR: u32 = 0x401c5820;

/// Request numbers as the kernel's _IO/_IOW/_IOR/_IOWR macros build them
/// (asm-generic/ioctl.h: dir << 30 | size << 16 | type << 8 | nr).
fn ioc(dir: u32, typ: u8, nr_: u8, size: u14) u32 {
    return (dir << 30) | (@as(u32, size) << 16) | (@as(u32, typ) << 8) | nr_;
}
fn io(typ: u8, nr_: u8) u32 {
    return ioc(0, typ, nr_, 0);
}
fn iow(typ: u8, nr_: u8, size: u14) u32 {
    return ioc(1, typ, nr_, size);
}
fn ior(typ: u8, nr_: u8, size: u14) u32 {
    return ioc(2, typ, nr_, size);
}
fn iowr(typ: u8, nr_: u8, size: u14) u32 {
    return ioc(3, typ, nr_, size);
}

/// Filesystem magics (statfs f_type) the recorded-only ioctls belong to.
pub const Fs = enum(u64) {
    btrfs = 0x9123683E,
    ext4 = 0xEF53, // ext2, ext3 and ext4 share it
    xfs = 0x58465342,
    f2fs = 0xF2F52010,
    ubifs = 0x24051905,
};

/// ioctls that change filesystem state the supervisor does not capture
/// (phase 2, D9). They are notified only to be recorded as `uncaptured`
/// with their name and the fd's filesystem; never denied (invariant 7).
/// Request numbers are not unique across drivers, so a request on an fd
/// that is not on one of `fs` is someone else's ioctl: no event.
pub const RecordOnly = struct { req: u32, name: []const u8, fs: []const Fs };

pub const record_only_ioctls = [_]RecordOnly{
    // btrfs (BTRFS_IOCTL_MAGIC 0x94). btrfs_ioctl_vol_args and _v2: 4096
    // bytes; btrfs_ioctl_received_subvol_args: 200.
    .{ .req = iow(0x94, 1, 4096), .name = "BTRFS_IOC_SNAP_CREATE", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 14, 4096), .name = "BTRFS_IOC_SUBVOL_CREATE", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 15, 4096), .name = "BTRFS_IOC_SNAP_DESTROY", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 19, 8), .name = "BTRFS_IOC_DEFAULT_SUBVOL", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 23, 4096), .name = "BTRFS_IOC_SNAP_CREATE_V2", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 24, 4096), .name = "BTRFS_IOC_SUBVOL_CREATE_V2", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 26, 8), .name = "BTRFS_IOC_SUBVOL_SETFLAGS", .fs = &.{.btrfs} },
    .{ .req = iowr(0x94, 37, 200), .name = "BTRFS_IOC_SET_RECEIVED_SUBVOL", .fs = &.{.btrfs} },
    .{ .req = iow(0x94, 63, 4096), .name = "BTRFS_IOC_SNAP_DESTROY_V2", .fs = &.{.btrfs} },
    // Same number as BTRFS_IOC_SET_FSLABEL (char[256]).
    .{ .req = iow(0x94, 50, 256), .name = "FS_IOC_SETFSLABEL", .fs = &.{ .btrfs, .ext4, .xfs, .f2fs } },
    // fs-verity (struct fsverity_enable_arg, 128 bytes) and fscrypt (the
    // v1 policy size is in the number; v2 policies use the same request).
    .{ .req = iow('f', 133, 128), .name = "FS_IOC_ENABLE_VERITY", .fs = &.{ .ext4, .f2fs, .btrfs } },
    .{ .req = ior('f', 19, 12), .name = "FS_IOC_SET_ENCRYPTION_POLICY", .fs = &.{ .ext4, .f2fs, .ubifs } },
    .{ .req = iow('v', 2, 8), .name = "FS_IOC_SETVERSION", .fs = &.{.ext4} },
    // ext4 ('f'): struct move_extent 40 bytes, struct fsuuid 8.
    .{ .req = io('f', 17), .name = "EXT4_IOC_SWAP_BOOT", .fs = &.{.ext4} },
    .{ .req = iowr('f', 15, 40), .name = "EXT4_IOC_MOVE_EXT", .fs = &.{.ext4} },
    .{ .req = iow('f', 44, 8), .name = "EXT4_IOC_SETFSUUID", .fs = &.{.ext4} },
    .{ .req = iow('f', 16, 8), .name = "EXT4_IOC_RESIZE_FS", .fs = &.{.ext4} },
};

pub fn recordOnly(req: u32) ?*const RecordOnly {
    for (&record_only_ioctls) |*r| if (r.req == req) return r;
    return null;
}

pub const ioctl_requests = blk: {
    var v: [2 + record_only_ioctls.len + net_ioctls.len]u32 = undefined;
    v[0] = FS_IOC_SETFLAGS;
    v[1] = FS_IOC_FSSETXATTR;
    for (record_only_ioctls, 0..) |r, i| v[2 + i] = r.req;
    for (net_ioctls, 0..) |r, i| v[2 + record_only_ioctls.len + i] = r.req;
    break :blk v;
};

test "ioctl request numbers" {
    const t = std.testing;
    // Known values (strace, headers): the formula reproduces them.
    try t.expectEqual(FS_IOC_SETFLAGS, iow('f', 2, 8));
    try t.expectEqual(FS_IOC_FSSETXATTR, iow('X', 32, 28));
    try t.expectEqual(@as(u32, 0x5000940e), recordOnlyByName("BTRFS_IOC_SUBVOL_CREATE").req);
    try t.expectEqual(@as(u32, 0x5000943f), recordOnlyByName("BTRFS_IOC_SNAP_DESTROY_V2").req);
    try t.expectEqual(@as(u32, 0x4008941a), recordOnlyByName("BTRFS_IOC_SUBVOL_SETFLAGS").req);
    try t.expectEqual(@as(u32, 0x41009432), recordOnlyByName("FS_IOC_SETFSLABEL").req);
    try t.expectEqual(@as(u32, 0x40806685), recordOnlyByName("FS_IOC_ENABLE_VERITY").req);
    try t.expectEqual(@as(u32, 0x800c6613), recordOnlyByName("FS_IOC_SET_ENCRYPTION_POLICY").req);
    try t.expectEqual(@as(u32, 0x40087602), recordOnlyByName("FS_IOC_SETVERSION").req);
    try t.expectEqual(@as(u32, 0x00006611), recordOnlyByName("EXT4_IOC_SWAP_BOOT").req);
    try t.expectEqual(@as(u32, 0x890B), netIoctl(0x890B).?.req);
    // No duplicates, and none collides with the chattr requests.
    for (ioctl_requests, 0..) |a, i| for (ioctl_requests[i + 1 ..]) |b| try t.expect(a != b);
}

fn recordOnlyByName(name: []const u8) *const RecordOnly {
    for (&record_only_ioctls) |*r| if (std.mem.eql(u8, r.name, name)) return r;
    unreachable;
}

pub const Entry = struct {
    kind: Kind,
    nr: u32,
    /// If set, the filter notifies only when this argument (low 32 bits)
    /// contains one of the open write flags; otherwise the syscall is allowed
    /// in the kernel without a round trip to the supervisor.
    flags_arg: ?u3 = null,
    /// If set, the filter notifies only when this argument (low 32 bits)
    /// equals one of `match_values`.
    match_arg: ?u3 = null,
    match_values: []const u32 = &.{},
    /// With match_arg: notify only when this argument also equals one of
    /// `match2_values`.
    match2_arg: ?u3 = null,
    match2_values: []const u32 = &.{},
};

fn nr(comptime s: X64) u32 {
    return @intCast(@intFromEnum(s));
}

pub const entries = [_]Entry{
    .{ .kind = .execve, .nr = nr(.execve) },
    .{ .kind = .execveat, .nr = nr(.execveat) },
    .{ .kind = .open, .nr = nr(.open), .flags_arg = 1 },
    .{ .kind = .openat, .nr = nr(.openat), .flags_arg = 2 },
    // openat2: flags live in struct open_how in tracee memory, the filter
    // cannot see them. Notify always, filter in the supervisor.
    .{ .kind = .openat2, .nr = nr(.openat2) },
    .{ .kind = .creat, .nr = nr(.creat) },
    .{ .kind = .open_by_handle_at, .nr = nr(.open_by_handle_at), .flags_arg = 2 },
    .{ .kind = .truncate, .nr = nr(.truncate) },
    .{ .kind = .unlink, .nr = nr(.unlink) },
    .{ .kind = .unlinkat, .nr = nr(.unlinkat) },
    .{ .kind = .rename, .nr = nr(.rename) },
    .{ .kind = .renameat, .nr = nr(.renameat) },
    .{ .kind = .renameat2, .nr = nr(.renameat2) },
    .{ .kind = .mkdir, .nr = nr(.mkdir) },
    .{ .kind = .mkdirat, .nr = nr(.mkdirat) },
    .{ .kind = .rmdir, .nr = nr(.rmdir) },
    .{ .kind = .mknod, .nr = nr(.mknod) },
    .{ .kind = .mknodat, .nr = nr(.mknodat) },
    .{ .kind = .chmod, .nr = nr(.chmod) },
    .{ .kind = .fchmodat, .nr = nr(.fchmodat) },
    .{ .kind = .fchmodat2, .nr = nr(.fchmodat2) }, // 6.6+
    .{ .kind = .fchmod, .nr = nr(.fchmod) },
    .{ .kind = .chown, .nr = nr(.chown) },
    .{ .kind = .lchown, .nr = nr(.lchown) },
    .{ .kind = .fchownat, .nr = nr(.fchownat) },
    .{ .kind = .fchown, .nr = nr(.fchown) },
    .{ .kind = .link, .nr = nr(.link) },
    .{ .kind = .linkat, .nr = nr(.linkat) },
    .{ .kind = .symlink, .nr = nr(.symlink) },
    .{ .kind = .symlinkat, .nr = nr(.symlinkat) },
    .{ .kind = .setxattr, .nr = nr(.setxattr) },
    .{ .kind = .lsetxattr, .nr = nr(.lsetxattr) },
    .{ .kind = .fsetxattr, .nr = nr(.fsetxattr) },
    .{ .kind = .removexattr, .nr = nr(.removexattr) },
    .{ .kind = .lremovexattr, .nr = nr(.lremovexattr) },
    .{ .kind = .fremovexattr, .nr = nr(.fremovexattr) },
    .{ .kind = .setxattrat, .nr = nr(.setxattrat) }, // 6.13+
    .{ .kind = .removexattrat, .nr = nr(.removexattrat) }, // 6.13+
    .{ .kind = .file_setattr, .nr = nr(.file_setattr) }, // 6.17+
    .{ .kind = .utime, .nr = nr(.utime) },
    .{ .kind = .utimes, .nr = nr(.utimes) },
    .{ .kind = .futimesat, .nr = nr(.futimesat) },
    .{ .kind = .utimensat, .nr = nr(.utimensat) },
    .{ .kind = .ioctl, .nr = nr(.ioctl), .match_arg = 1, .match_values = &ioctl_requests },
    // socket(AF_NETLINK, type, NETLINK_ROUTE | NETLINK_NETFILTER)
    .{ .kind = .socket, .nr = nr(.socket), .match_arg = 0, .match_values = &.{AF_NETLINK}, .match2_arg = 2, .match2_values = &netlink_protos },
    // setsockopt(fd, SOL_IP | SOL_IPV6, a legacy table replace, ...)
    .{ .kind = .setsockopt, .nr = nr(.setsockopt), .match_arg = 1, .match_values = &sockopt_levels, .match2_arg = 2, .match2_values = &sockopt_names },
};

/// Syscalls denied with an errno, never notified.
pub const io_uring_setup_nr: u32 = nr(.io_uring_setup);

pub fn lookup(n: i32) ?Kind {
    inline for (entries) |e| {
        if (n == @as(i32, @intCast(e.nr))) return e.kind;
    }
    return null;
}

test "syscall numbers are unique and lookup works" {
    for (entries, 0..) |a, i| {
        for (entries[i + 1 ..]) |b| try std.testing.expect(a.nr != b.nr);
        try std.testing.expectEqual(a.kind, lookup(@intCast(a.nr)).?);
    }
    try std.testing.expectEqual(@as(u32, 257), nr(.openat));
    try std.testing.expectEqual(@as(u32, 59), nr(.execve));
    try std.testing.expect(lookup(0) == null); // read
}
