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
};

/// ioctl requests that change inode flags (chattr). Only these reach the
/// supervisor; every other ioctl is allowed in the kernel. The request is
/// an `unsigned int` in the kernel, so the filter compares the low 32 bits
/// of the argument, as the kernel does.
pub const FS_IOC_SETFLAGS: u32 = 0x40086602;
pub const FS_IOC_FSSETXATTR: u32 = 0x401c5820;
pub const ioctl_requests = [_]u32{ FS_IOC_SETFLAGS, FS_IOC_FSSETXATTR };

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
