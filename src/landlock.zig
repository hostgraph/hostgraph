//! Landlock spike: make one directory (the state dir) unwritable for the
//! session while the rest of the filesystem stays writable.
//!
//! Landlock is allow-list only: a ruleset "handles" some access rights, and
//! every handled right is denied unless a rule grants it on a hierarchy. To
//! express "everything except X" we grant the handled rights on every sibling
//! along the path to X: for /var/lib/hostgraph that is every entry of /
//! except var, every entry of /var except lib, every entry of /var/lib except
//! hostgraph. Read and execute are never handled (always allowed).
//!
//! Costs (measured and discussed in docs/notes.md):
//! - Nothing can be created in, removed from, or renamed within the ancestors
//!   themselves (/, /var, /var/lib): the rights for that live on the ancestor
//!   directory, and granting them would cover X too. `mkdir /var/lib/newpkg`
//!   fails with EACCES.
//! - Entries created in the ancestors after the ruleset is built get no rule.
//! - ABI < 2 (before 5.19): rename and link across directories are always
//!   denied inside any Landlock domain (no REFER right). Unusable for whole
//!   sessions; we refuse.
//! - ABI < 3 (before 6.2): truncate(2) is not controlled by Landlock. The
//!   supervisor's state-dir guard covers it (best effort, TOCTOU).
//!
//! Only std is used here, so the test helper can import this file as its own
//! module without pulling in src/linux/sys.zig twice.

const std = @import("std");
const linux = std.os.linux;

pub const FS_EXECUTE: u64 = 1 << 0;
pub const FS_WRITE_FILE: u64 = 1 << 1;
pub const FS_READ_FILE: u64 = 1 << 2;
pub const FS_READ_DIR: u64 = 1 << 3;
pub const FS_REMOVE_DIR: u64 = 1 << 4;
pub const FS_REMOVE_FILE: u64 = 1 << 5;
pub const FS_MAKE_CHAR: u64 = 1 << 6;
pub const FS_MAKE_DIR: u64 = 1 << 7;
pub const FS_MAKE_REG: u64 = 1 << 8;
pub const FS_MAKE_SOCK: u64 = 1 << 9;
pub const FS_MAKE_FIFO: u64 = 1 << 10;
pub const FS_MAKE_BLOCK: u64 = 1 << 11;
pub const FS_MAKE_SYM: u64 = 1 << 12;
pub const FS_REFER: u64 = 1 << 13; // ABI 2
pub const FS_TRUNCATE: u64 = 1 << 14; // ABI 3

const RULE_PATH_BENEATH = 1;
const CREATE_RULESET_VERSION = 1;

/// Rights that can be granted on a non-directory.
const FILE_RIGHTS: u64 = FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE;

pub fn abiVersion() i32 {
    const rc = linux.syscall3(.landlock_create_ruleset, 0, 0, CREATE_RULESET_VERSION);
    const s: isize = @bitCast(rc);
    return if (s < 0) 0 else @intCast(s);
}

/// Write-type rights we handle for a given ABI.
pub fn handledFor(abi: i32) u64 {
    var h: u64 = FS_WRITE_FILE | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_CHAR | FS_MAKE_DIR |
        FS_MAKE_REG | FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_BLOCK | FS_MAKE_SYM;
    if (abi >= 2) h |= FS_REFER;
    if (abi >= 3) h |= FS_TRUNCATE;
    return h;
}

pub const Decision = enum { usable, unusable_abi1, unavailable };

pub fn decide(abi: i32) Decision {
    if (abi <= 0) return .unavailable;
    if (abi < 2) return .unusable_abi1;
    return .usable;
}

pub fn decisionText(abi: i32) []const u8 {
    return switch (decide(abi)) {
        .unavailable => "unavailable (Landlock not enabled)",
        .unusable_abi1 => "not used: ABI 1 denies every cross-directory rename/link in a Landlock domain (needs ABI 2, 5.19)",
        .usable => "experimental (--landlock): per-sibling rules; blocks new entries in the state dir's ancestors",
    };
}

pub const Ruleset = struct {
    fd: i32,
    rules: u32,
    handled: u64,
    build_ns: u64,
};

pub const Error = error{ Unsupported, Syscall, PathTooLong };

fn ok(rc: usize) Error!usize {
    const s: isize = @bitCast(rc);
    if (s < 0 and s > -4096) return error.Syscall;
    return rc;
}

fn now() u64 {
    var ts: extern struct { sec: i64, nsec: i64 } = undefined;
    _ = linux.syscall2(.clock_gettime, 1, @intFromPtr(&ts));
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn addRule(ruleset: i32, fd: i32, allowed: u64) Error!void {
    // struct landlock_path_beneath_attr is packed: u64 allowed_access, s32 parent_fd.
    var attr: [12]u8 = undefined;
    std.mem.writeInt(u64, attr[0..8], allowed, .little);
    std.mem.writeInt(i32, attr[8..12], fd, .little);
    _ = try ok(linux.syscall4(.landlock_add_rule, @bitCast(@as(isize, ruleset)), RULE_PATH_BENEATH, @intFromPtr(&attr), 0));
}

const O_RDONLY = 0;
const O_DIRECTORY = 0o200000;
const O_NOFOLLOW = 0o400000;
const O_CLOEXEC = 0o2000000;
const O_PATH = 0o10000000;
const AT_FDCWD: isize = -100;

fn openat(dirfd: i32, name: [*:0]const u8, flags: u32) ?i32 {
    const rc = linux.syscall4(.openat, @bitCast(@as(isize, dirfd)), @intFromPtr(name), flags, 0);
    const s: isize = @bitCast(rc);
    if (s < 0) return null;
    return @intCast(s);
}

fn close(fd: i32) void {
    _ = linux.syscall1(.close, @bitCast(@as(isize, fd)));
}

fn modeOf(fd: i32) ?u32 {
    var stx: [256]u8 align(8) = undefined;
    const rc = linux.syscall5(.statx, @bitCast(@as(isize, fd)), @intFromPtr(""), 0x1000 | 0x100, 0x1, @intFromPtr(&stx));
    const s: isize = @bitCast(rc);
    if (s < 0) return null;
    return std.mem.readInt(u16, stx[28..30], .little);
}

/// Build a ruleset granting the handled write rights everywhere except
/// beneath `protected` (absolute, canonical, not "/").
pub fn buildAllExcept(protected: []const u8, abi: i32) Error!Ruleset {
    if (decide(abi) != .usable) return error.Unsupported;
    if (protected.len < 2 or protected[0] != '/') return error.Unsupported;
    const t0 = now();
    const handled = handledFor(abi);
    var attr: [8]u8 = undefined;
    std.mem.writeInt(u64, &attr, handled, .little);
    const rs: i32 = @intCast(try ok(linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), 8, 0)));
    errdefer close(rs);

    var rules: u32 = 0;
    var anc_buf: [4096]u8 = undefined;
    var anc_len: usize = 1;
    anc_buf[0] = '/';
    var it = std.mem.tokenizeScalar(u8, protected, '/');
    while (it.next()) |next| {
        if (anc_len + 1 >= anc_buf.len) return error.PathTooLong;
        anc_buf[anc_len] = 0;
        const anc_z: [*:0]const u8 = @ptrCast(&anc_buf);
        const dfd = openat(@intCast(AT_FDCWD), anc_z, O_RDONLY | O_DIRECTORY | O_CLOEXEC) orelse return error.Syscall;
        defer close(dfd);
        var buf: [8192]u8 align(8) = undefined;
        while (true) {
            const n = linux.syscall3(.getdents64, @bitCast(@as(isize, dfd)), @intFromPtr(&buf), buf.len);
            const sn: isize = @bitCast(n);
            if (sn < 0) return error.Syscall;
            if (sn == 0) break;
            var pos: usize = 0;
            while (pos < n) {
                const reclen = std.mem.readInt(u16, buf[pos + 16 ..][0..2], .little);
                const name_z: [*:0]const u8 = @ptrCast(buf[pos + 19 ..].ptr);
                pos += reclen;
                const name = std.mem.span(name_z);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, next)) continue;
                const efd = openat(dfd, name_z, O_PATH | O_NOFOLLOW | O_CLOEXEC) orelse continue;
                defer close(efd);
                const mode = modeOf(efd) orelse continue;
                const fmt = mode & 0o170000;
                if (fmt == 0o120000) continue; // symlink: the target's own rule applies
                const allowed = if (fmt == 0o040000) handled else handled & FILE_RIGHTS;
                if (allowed == 0) continue;
                addRule(rs, efd, allowed) catch continue;
                rules += 1;
            }
        }
        // Descend.
        if (anc_len > 1) {
            anc_buf[anc_len] = '/';
            anc_len += 1;
        }
        if (anc_len + next.len >= anc_buf.len) return error.PathTooLong;
        @memcpy(anc_buf[anc_len .. anc_len + next.len], next);
        anc_len += next.len;
    }
    return .{ .fd = rs, .rules = rules, .handled = handled, .build_ns = now() - t0 };
}

/// Apply in the calling process (inherited by children, cannot be lifted).
/// Needs NO_NEW_PRIVS or CAP_SYS_ADMIN.
pub fn restrictSelf(ruleset_fd: i32) Error!void {
    _ = try ok(linux.syscall2(.landlock_restrict_self, @bitCast(@as(isize, ruleset_fd)), 0));
}

test "handled rights grow with the ABI" {
    try std.testing.expect(handledFor(1) & FS_REFER == 0);
    try std.testing.expect(handledFor(2) & FS_REFER != 0);
    try std.testing.expect(handledFor(2) & FS_TRUNCATE == 0);
    try std.testing.expect(handledFor(3) & FS_TRUNCATE != 0);
    try std.testing.expect(handledFor(8) & (FS_READ_FILE | FS_EXECUTE | FS_READ_DIR) == 0);
    try std.testing.expectEqual(Decision.unusable_abi1, decide(1));
    try std.testing.expectEqual(Decision.usable, decide(2));
    try std.testing.expectEqual(Decision.unavailable, decide(0));
}
