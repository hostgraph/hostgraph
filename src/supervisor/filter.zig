//! Classic BPF seccomp filter, built at compile time.
//!
//! Layout:
//!   arch != AUDIT_ARCH_X86_64        -> KILL_PROCESS (i386/x32 entry points)
//!   nr & __X32_SYSCALL_BIT           -> ERRNO(ENOSYS)
//!   io_uring_setup                   -> ERRNO(EPERM)  (io_uring bypasses seccomp)
//!   open/openat/open_by_handle_at    -> USER_NOTIF if flags & (WRONLY|RDWR|TRUNC|CREAT)
//!   ioctl                            -> USER_NOTIF if the request changes inode flags or
//!                                       the network, or only to record it
//!   every other entry in syscalls.zig-> USER_NOTIF
//!   anything else                    -> ALLOW
//!
//! The program is a linear list of checks. That is fine: since 5.11 the
//! kernel caches ALLOW for syscalls whose result does not depend on arguments,
//! so unrelated syscalls do not run the program at all.

const std = @import("std");
const syscalls = @import("syscalls.zig");

pub const Insn = extern struct { code: u16, jt: u8, jf: u8, k: u32 };

pub const AUDIT_ARCH_X86_64: u32 = 0xc000003e;
pub const X32_SYSCALL_BIT: u32 = 0x40000000;

pub const RET_KILL_PROCESS: u32 = 0x80000000;
pub const RET_ERRNO: u32 = 0x00050000;
pub const RET_USER_NOTIF: u32 = 0x7fc00000;
pub const RET_ALLOW: u32 = 0x7fff0000;

const ENOSYS = 38;
const EPERM = 1;

const BPF_LD_W_ABS: u16 = 0x20;
const BPF_JEQ_K: u16 = 0x15;
const BPF_JSET_K: u16 = 0x45;
const BPF_RET_K: u16 = 0x06;

const OFF_NR = 0;
const OFF_ARCH = 4;
fn offArgLo(i: u3) u32 {
    return 16 + 8 * @as(u32, i);
}

/// O_WRONLY | O_RDWR | O_TRUNC | O_CREAT (O_TMPFILE requires WRONLY or RDWR).
pub const OPEN_WRITE_MASK: u32 = 0o1 | 0o2 | 0o1000 | 0o100;

fn ld(off: u32) Insn {
    return .{ .code = BPF_LD_W_ABS, .jt = 0, .jf = 0, .k = off };
}
fn jeq(k: u32, jt: u8, jf: u8) Insn {
    return .{ .code = BPF_JEQ_K, .jt = jt, .jf = jf, .k = k };
}
fn jset(k: u32, jt: u8, jf: u8) Insn {
    return .{ .code = BPF_JSET_K, .jt = jt, .jf = jf, .k = k };
}
fn ret(k: u32) Insn {
    return .{ .code = BPF_RET_K, .jt = 0, .jf = 0, .k = k };
}

fn programLen() usize {
    var len: usize = 8 + 1;
    for (syscalls.entries) |e| len += if (e.flags_arg != null) 5 else if (e.match2_arg != null) 6 + e.match_values.len + e.match2_values.len else if (e.match_arg != null) 4 + e.match_values.len else 2;
    return len;
}

pub const program: [programLen()]Insn = blk: {
    @setEvalBranchQuota(10000);
    var p: [programLen()]Insn = undefined;
    var i: usize = 0;
    p[i] = ld(OFF_ARCH);
    i += 1;
    p[i] = jeq(AUDIT_ARCH_X86_64, 1, 0);
    i += 1;
    p[i] = ret(RET_KILL_PROCESS);
    i += 1;
    p[i] = ld(OFF_NR);
    i += 1;
    p[i] = jset(X32_SYSCALL_BIT, 0, 1);
    i += 1;
    p[i] = ret(RET_ERRNO | ENOSYS);
    i += 1;
    p[i] = jeq(syscalls.io_uring_setup_nr, 0, 1);
    i += 1;
    p[i] = ret(RET_ERRNO | EPERM);
    i += 1;
    for (syscalls.entries) |e| {
        if (e.match2_arg) |b| {
            // jeq nr (else skip the block); ld a; jeq a1..an -> ld b;
            // allow; ld b; jeq b1..bm -> notify; allow; notify
            const na = e.match_values.len;
            const nb = e.match2_values.len;
            p[i] = jeq(e.nr, 0, @intCast(5 + na + nb));
            p[i + 1] = ld(offArgLo(e.match_arg.?));
            for (e.match_values, 0..) |v, j| p[i + 2 + j] = jeq(v, @intCast(na - j), 0);
            p[i + 2 + na] = ret(RET_ALLOW);
            p[i + 3 + na] = ld(offArgLo(b));
            for (e.match2_values, 0..) |v, k| p[i + 4 + na + k] = jeq(v, @intCast(nb - k), 0);
            p[i + 4 + na + nb] = ret(RET_ALLOW);
            p[i + 5 + na + nb] = ret(RET_USER_NOTIF);
            i += 6 + na + nb;
            continue;
        }
        if (e.match_arg) |a| {
            // jeq nr (else skip the block); ld arg; jeq v1..vn -> notify;
            // allow; notify
            const nv = e.match_values.len;
            p[i] = jeq(e.nr, 0, @intCast(3 + nv));
            p[i + 1] = ld(offArgLo(a));
            for (e.match_values, 0..) |v, j| {
                // On a match jump to the notify: skip the remaining
                // compares and the allow.
                p[i + 2 + j] = jeq(v, @intCast(nv - j), 0);
            }
            p[i + 2 + nv] = ret(RET_ALLOW);
            p[i + 3 + nv] = ret(RET_USER_NOTIF);
            i += 4 + nv;
            continue;
        }
        if (e.flags_arg) |a| {
            p[i] = jeq(e.nr, 0, 4);
            p[i + 1] = ld(offArgLo(a));
            p[i + 2] = jset(OPEN_WRITE_MASK, 0, 1);
            p[i + 3] = ret(RET_USER_NOTIF);
            p[i + 4] = ret(RET_ALLOW);
            i += 5;
        } else {
            p[i] = jeq(e.nr, 0, 1);
            p[i + 1] = ret(RET_USER_NOTIF);
            i += 2;
        }
    }
    p[i] = ret(RET_ALLOW);
    i += 1;
    std.debug.assert(i == p.len);
    break :blk p;
};

/// struct sock_fprog
pub const Prog = extern struct { len: u16, filter: [*]const Insn };

pub fn fprog() Prog {
    return .{ .len = program.len, .filter = &program };
}

// ---------------------------------------------------------------- test interpreter

/// Minimal classic BPF interpreter for the instructions we emit. Used only in
/// unit tests to check the filter's decisions without a kernel.
pub fn run(prog: []const Insn, data: []const u8) u32 {
    var acc: u32 = 0;
    var pc: usize = 0;
    while (pc < prog.len) {
        const in = prog[pc];
        switch (in.code) {
            BPF_LD_W_ABS => {
                acc = std.mem.readInt(u32, data[in.k..][0..4], .little);
                pc += 1;
            },
            BPF_JEQ_K => pc += 1 + @as(usize, if (acc == in.k) in.jt else in.jf),
            BPF_JSET_K => pc += 1 + @as(usize, if (acc & in.k != 0) in.jt else in.jf),
            BPF_RET_K => return in.k,
            else => @panic("unknown BPF instruction"),
        }
    }
    @panic("fell off the end of the BPF program");
}

fn seccompData(arch: u32, nr: u32, args: [6]u64) [64]u8 {
    var d: [64]u8 = @splat(0);
    std.mem.writeInt(u32, d[0..4], nr, .little);
    std.mem.writeInt(u32, d[4..8], arch, .little);
    for (args, 0..) |a, i| std.mem.writeInt(u64, d[16 + 8 * i ..][0..8], a, .little);
    return d;
}

fn decide(arch: u32, nr: u32, args: [6]u64) u32 {
    const d = seccompData(arch, nr, args);
    return run(&program, &d);
}

const X64 = std.os.linux.syscalls.X64;
fn n(s: X64) u32 {
    return @intCast(@intFromEnum(s));
}
const A = AUDIT_ARCH_X86_64;
const z: [6]u64 = @splat(0);

test "non-x86_64 arch is killed" {
    try std.testing.expectEqual(RET_KILL_PROCESS, decide(0x40000003, 5, z)); // AUDIT_ARCH_I386, open
}

test "x32 syscalls get ENOSYS" {
    try std.testing.expectEqual(RET_ERRNO | ENOSYS, decide(A, X32_SYSCALL_BIT | n(.openat), z));
    try std.testing.expectEqual(RET_ERRNO | ENOSYS, decide(A, X32_SYSCALL_BIT | 0, z));
}

test "io_uring_setup is denied with EPERM" {
    try std.testing.expectEqual(RET_ERRNO | EPERM, decide(A, n(.io_uring_setup), z));
}

test "read-only opens are allowed in the kernel, write opens notify" {
    const O_RDONLY = 0;
    const O_WRONLY = 1;
    const O_RDWR = 2;
    const O_CREAT = 0o100;
    const O_TRUNC = 0o1000;
    const O_CLOEXEC = 0o2000000;
    const O_DIRECTORY = 0o200000;
    const O_TMPFILE = 0o20000000 | O_DIRECTORY;
    try std.testing.expectEqual(RET_ALLOW, decide(A, n(.openat), .{ 0, 0, O_RDONLY | O_CLOEXEC, 0, 0, 0 }));
    try std.testing.expectEqual(RET_ALLOW, decide(A, n(.openat), .{ 0, 0, O_DIRECTORY, 0, 0, 0 }));
    for ([_]u64{ O_WRONLY, O_RDWR, O_CREAT, O_TRUNC, O_TMPFILE | O_WRONLY }) |f| {
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.openat), .{ 0, 0, f, 0, 0, 0 }));
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.open), .{ 0, f, 0, 0, 0, 0 }));
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.open_by_handle_at), .{ 0, 0, f, 0, 0, 0 }));
    }
    try std.testing.expectEqual(RET_ALLOW, decide(A, n(.open), .{ 0, O_RDONLY, 0, 0, 0, 0 }));
    // High bits of the flags argument must not matter.
    try std.testing.expectEqual(RET_ALLOW, decide(A, n(.openat), .{ 0, 0, 0xffffffff_00000000, 0, 0, 0 }));
    // openat2 always notifies (flags are in memory).
    try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.openat2), z));
}

test "ioctl notifies only for the chattr requests (low 32 bits)" {
    for (syscalls.ioctl_requests) |r| {
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.ioctl), .{ 3, r, 0, 0, 0, 0 }));
        // High bits are ignored by the kernel (unsigned int cmd): same here.
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.ioctl), .{ 3, 0xdead0000_00000000 | @as(u64, r), 0, 0, 0, 0 }));
    }
    const TCGETS = 0x5401;
    const FS_IOC_GETFLAGS = 0x80086601;
    for ([_]u64{ TCGETS, FS_IOC_GETFLAGS, 0 }) |r| {
        try std.testing.expectEqual(RET_ALLOW, decide(A, n(.ioctl), .{ 3, r, 0, 0, 0, 0 }));
    }
    // The block does not swallow the syscalls listed after it.
    try std.testing.expectEqual(RET_USER_NOTIF, decide(A, n(.utimensat), z));
}

test "every listed syscall notifies, unrelated ones are allowed" {
    for (syscalls.entries) |e| {
        if (e.flags_arg != null or e.match_arg != null) continue;
        try std.testing.expectEqual(RET_USER_NOTIF, decide(A, e.nr, z));
    }
    for ([_]X64{ .read, .write, .close, .mmap, .sendmsg, .getpid, .fstat, .ftruncate, .clone3, .fsync }) |s| {
        try std.testing.expectEqual(RET_ALLOW, decide(A, n(s), z));
    }
}

test "jump offsets fit and program is within kernel limit" {
    try std.testing.expect(program.len <= 4096);
}

test "socket notifies only for netlink route and netfilter" {
    const t = std.testing;
    try t.expectEqual(RET_USER_NOTIF, decide(A, n(.socket), .{ 16, 3, 0, 0, 0, 0 }));
    try t.expectEqual(RET_USER_NOTIF, decide(A, n(.socket), .{ 16, 0x80003, 12, 0, 0, 0 }));
    try t.expectEqual(RET_ALLOW, decide(A, n(.socket), .{ 16, 3, 16, 0, 0, 0 })); // NETLINK_GENERIC
    try t.expectEqual(RET_ALLOW, decide(A, n(.socket), .{ 2, 1, 0, 0, 0, 0 })); // AF_INET
    try t.expectEqual(RET_ALLOW, decide(A, n(.socket), .{ 1, 1, 12, 0, 0, 0 })); // AF_UNIX
}

test "setsockopt notifies only for the legacy table replaces" {
    const t = std.testing;
    try t.expectEqual(RET_USER_NOTIF, decide(A, n(.setsockopt), .{ 3, 0, 64, 0, 0, 0 }));
    try t.expectEqual(RET_USER_NOTIF, decide(A, n(.setsockopt), .{ 3, 41, 64, 0, 0, 0 }));
    try t.expectEqual(RET_USER_NOTIF, decide(A, n(.setsockopt), .{ 3, 0, 128, 0, 0, 0 }));
    try t.expectEqual(RET_ALLOW, decide(A, n(.setsockopt), .{ 3, 0, 65, 0, 0, 0 })); // add counters
    try t.expectEqual(RET_ALLOW, decide(A, n(.setsockopt), .{ 3, 1, 64, 0, 0, 0 })); // SOL_SOCKET
    try t.expectEqual(RET_ALLOW, decide(A, n(.setsockopt), .{ 3, 6, 1, 0, 0, 0 })); // TCP_NODELAY
    // The entries after a two-argument block still decide (sanity: the
    // jumps land where they should).
    try t.expectEqual(RET_ALLOW, decide(A, n(.read), z));
}
