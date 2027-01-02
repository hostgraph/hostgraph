//! Thin raw-syscall layer for x86_64 Linux.
//!
//! We call `std.os.linux.syscallN` directly with plain integers and our own
//! kernel-ABI structs instead of the typed std wrappers: the kernel ABI is
//! stable, the std wrappers change between Zig releases. Everything here is
//! x86_64-specific on purpose (CLAUDE.md: x86_64 only for now).
//!
//! Errors: every wrapper returns `error.Sys` and stores the errno in
//! `last_errno`, one per thread (a rollback's hash workers, hashpool.zig).

const std = @import("std");
const linux = std.os.linux;
const SYS = linux.SYS;

pub threadlocal var last_errno: u16 = 0;
pub const Error = error{Sys};

pub inline fn check(rc: usize) Error!usize {
    const s: isize = @bitCast(rc);
    if (s < 0 and s > -4096) {
        last_errno = @intCast(-s);
        return error.Sys;
    }
    return rc;
}

/// errno of a raw return value, 0 if it is not an error.
pub inline fn errnoOf(rc: usize) u16 {
    const s: isize = @bitCast(rc);
    return if (s < 0 and s > -4096) @intCast(-s) else 0;
}

pub const fd_t = i32;

// ---------------------------------------------------------------- errno
pub const EPERM = 1;
pub const ENOENT = 2;
pub const ESRCH = 3;
pub const ENODEV = 19;
pub const EINTR = 4;
pub const EIO = 5;
pub const E2BIG = 7;
pub const EBADF = 9;
pub const EAGAIN = 11;
pub const ENOMEM = 12;
pub const ENFILE = 23;
pub const EMFILE = 24;
pub const EACCES = 13;
pub const EFAULT = 14;
pub const EBUSY = 16;
pub const EEXIST = 17;
pub const EXDEV = 18;
pub const ENOTDIR = 20;
pub const EISDIR = 21;
pub const EINVAL = 22;
pub const ENOSPC = 28;
pub const ETIMEDOUT = 110;
pub const ERANGE = 34;
pub const ENAMETOOLONG = 36;
pub const ENOSYS = 38;
pub const ENOTEMPTY = 39;
pub const ELOOP = 40;
pub const ENODATA = 61;
pub const EOPNOTSUPP = 95;
pub const EDQUOT = 122;

// ---------------------------------------------------------------- open flags
pub const O_RDONLY: u32 = 0o0;
pub const O_WRONLY: u32 = 0o1;
pub const O_RDWR: u32 = 0o2;
pub const O_ACCMODE: u32 = 0o3;
pub const O_CREAT: u32 = 0o100;
pub const O_EXCL: u32 = 0o200;
pub const O_NOCTTY: u32 = 0o400;
pub const O_TRUNC: u32 = 0o1000;
pub const O_APPEND: u32 = 0o2000;
pub const O_NONBLOCK: u32 = 0o4000;
pub const O_DIRECTORY: u32 = 0o200000;
pub const O_NOFOLLOW: u32 = 0o400000;
/// _IOR('v', 1, long): inode generation (ext2/3/4, btrfs, ...).
pub const FS_IOC_GETVERSION: u32 = 0x80087601;
/// _IOR('f', 1, long) / _IOW('f', 2, long): inode flags (chattr). The
/// kernel copies an int, despite the `long` in the macro.
pub const FS_IOC_GETFLAGS: u32 = 0x80086601;
pub const FS_IOC_SETFLAGS: u32 = 0x40086602;
/// _IOR('X', 31, struct fsxattr) / _IOW('X', 32, ...): xflags, project id.
pub const FS_IOC_FSGETXATTR: u32 = 0x801c581f;
pub const FS_IOC_FSSETXATTR: u32 = 0x401c5820;
/// struct fsxattr (28 bytes).
pub const FsXattr = extern struct {
    xflags: u32 = 0,
    extsize: u32 = 0,
    nextents: u32 = 0,
    projid: u32 = 0,
    cowextsize: u32 = 0,
    pad: [8]u8 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(FsXattr) == 28);
}
/// utimensat: tv_nsec values with a special meaning.
pub const UTIME_NOW: i64 = (1 << 30) - 1;
pub const UTIME_OMIT: i64 = (1 << 30) - 2;
pub const O_NOATIME: u32 = 0o1000000;
pub const O_CLOEXEC: u32 = 0o2000000;
pub const O_PATH: u32 = 0o10000000;
pub const O_TMPFILE_FLAG: u32 = 0o20000000; // __O_TMPFILE
pub const O_TMPFILE: u32 = O_TMPFILE_FLAG | O_DIRECTORY;

/// Flags that make an open() a potential mutation.
pub const O_WRITE_MASK: u32 = O_WRONLY | O_RDWR | O_TRUNC | O_CREAT;

pub const AT_FDCWD: i32 = -100;
pub const AT_SYMLINK_NOFOLLOW: u32 = 0x100;
/// What the kernel has: a silent file server is not asked.
pub const AT_STATX_DONT_SYNC: u32 = 0x4000;
pub const AT_REMOVEDIR: u32 = 0x200;
pub const AT_SYMLINK_FOLLOW: u32 = 0x400;
pub const AT_EMPTY_PATH: u32 = 0x1000;

pub const RENAME_NOREPLACE: u32 = 1;
pub const RENAME_EXCHANGE: u32 = 2;

pub const RESOLVE_NO_SYMLINKS: u64 = 0x04;
pub const RESOLVE_IN_ROOT: u64 = 0x10;

pub const S_IFMT: u32 = 0o170000;
pub const S_IFSOCK: u32 = 0o140000;
pub const S_IFLNK: u32 = 0o120000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFBLK: u32 = 0o060000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFIFO: u32 = 0o010000;

pub const F_GETFL: i32 = 3;

// ---------------------------------------------------------------- structs
pub const Statx = extern struct {
    mask: u32,
    blksize: u32,
    attributes: u64,
    nlink: u32,
    uid: u32,
    gid: u32,
    mode: u16,
    _spare0: u16,
    ino: u64,
    size: u64,
    blocks: u64,
    attributes_mask: u64,
    atime: [16]u8,
    btime: [16]u8,
    ctime: [16]u8,
    mtime: [16]u8,
    rdev_major: u32,
    rdev_minor: u32,
    dev_major: u32,
    dev_minor: u32,
    _rest: [112]u8,
};
comptime {
    std.debug.assert(@sizeOf(Statx) == 256);
}
pub const STATX_BASIC_STATS: u32 = 0x7ff;
pub const STATX_BTIME: u32 = 0x800;

pub const iovec = extern struct { base: usize, len: usize };

pub const pollfd = extern struct { fd: i32, events: i16, revents: i16 };
pub const POLLIN: i16 = 0x1;
pub const POLLPRI: i16 = 0x2;
pub const POLLERR: i16 = 0x8;
pub const POLLHUP: i16 = 0x10;
pub const POLLNVAL: i16 = 0x20;

pub const timespec = extern struct { sec: i64, nsec: i64 };

pub const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };

pub const CloneArgs = extern struct {
    flags: u64 = 0,
    pidfd: u64 = 0,
    child_tid: u64 = 0,
    parent_tid: u64 = 0,
    exit_signal: u64 = 0,
    stack: u64 = 0,
    stack_size: u64 = 0,
    tls: u64 = 0,
    set_tid: u64 = 0,
    set_tid_size: u64 = 0,
    cgroup: u64 = 0,
};
pub const CLONE_INTO_CGROUP: u64 = 0x200000000;

// ---------------------------------------------------------------- signals
pub const SIGHUP = 1;
pub const SIGINT = 2;
pub const SIGQUIT = 3;
pub const SIGKILL = 9;
pub const SIGPIPE = 13;
pub const SIGTERM = 15;
pub const SIGCHLD = 17;
pub const SIGTSTP = 20;
pub const SIGTTIN = 21;
pub const SIGTTOU = 22;

pub const SIG_DFL: usize = 0;
pub const SIG_IGN: usize = 1;
pub const SIG_BLOCK: u32 = 0;
pub const SIG_SETMASK: u32 = 2;

const KSigaction = extern struct { handler: usize, flags: u64, restorer: usize, mask: u64 };

/// Set a signal to SIG_DFL or SIG_IGN (a handler: setHandler).
pub fn setSignal(sig: u32, disposition: usize) Error!void {
    std.debug.assert(disposition == SIG_DFL or disposition == SIG_IGN);
    var act: KSigaction = .{ .handler = disposition, .flags = 0, .restorer = 0, .mask = 0 };
    _ = try check(linux.syscall4(.rt_sigaction, sig, @intFromPtr(&act), 0, 8));
}

pub fn isIgnored(sig: u32) bool {
    var act = std.mem.zeroes(KSigaction);
    _ = check(linux.syscall4(.rt_sigaction, sig, 0, @intFromPtr(&act), 8)) catch return false;
    return act.handler == SIG_IGN;
}

pub const SA_RESTORER: u64 = 0x04000000;

/// A handler that never returns (it ends the process): the restorer the
/// kernel requires on x86_64 is std's, never reached.
pub fn setHandler(sig: u32, h: *const fn (i32) callconv(.c) void) Error!void {
    var act: KSigaction = .{ .handler = @intFromPtr(h), .flags = SA_RESTORER, .restorer = @intFromPtr(&linux.restore_rt), .mask = 0 };
    _ = try check(linux.syscall4(.rt_sigaction, sig, @intFromPtr(&act), 0, 8));
}

/// Sleep while `*at` is `val` (returns early on a signal or a wake).
pub fn futexWait(at: *const u32, val: u32) void {
    _ = linux.syscall4(.futex, @intFromPtr(at), 128, val, 0); // FUTEX_WAIT_PRIVATE
}

pub fn futexWake(at: *const u32) void {
    _ = linux.syscall3(.futex, @intFromPtr(at), 129, std.math.maxInt(i32)); // FUTEX_WAKE_PRIVATE
}

pub const SIGBUS = 7;

/// `size` bytes of `fd`, read-only and private, for the life of the process.
pub fn mapRead(fd: fd_t, size: usize) Error![]const u8 {
    const PROT_READ = 1;
    const MAP_PRIVATE = 2;
    const p = try check(linux.syscall6(.mmap, 0, size, PROT_READ, MAP_PRIVATE, @bitCast(@as(isize, fd)), 0));
    return @as([*]const u8, @ptrFromInt(p))[0..size];
}

pub fn sigmask(sig: u32) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

pub fn sigprocmask(how: u32, set: ?*const u64, old: ?*u64) Error!void {
    _ = try check(linux.syscall4(.rt_sigprocmask, how, @intFromPtr(set), @intFromPtr(old), 8));
}

pub const SFD_NONBLOCK: u32 = 0o4000;
pub const SFD_CLOEXEC: u32 = 0o2000000;

pub fn signalfd(mask: *const u64, flags: u32) Error!fd_t {
    return @intCast(try check(linux.syscall4(.signalfd4, @bitCast(@as(isize, -1)), @intFromPtr(mask), 8, flags)));
}

pub fn kill(pid: i32, sig: u32) Error!void {
    _ = try check(linux.syscall2(.kill, @bitCast(@as(isize, pid)), sig));
}

// ---------------------------------------------------------------- wait
pub const P_ALL: u32 = 0;
pub const P_PID: u32 = 1;
pub const WNOHANG: u32 = 1;
pub const WEXITED: u32 = 4;
pub const CLD_EXITED: i32 = 1;
pub const CLD_KILLED: i32 = 2;
pub const CLD_DUMPED: i32 = 3;

pub const SigInfo = extern struct {
    signo: i32,
    errno_: i32,
    code: i32,
    _pad: i32,
    pid: i32,
    uid: u32,
    status: i32,
    _rest: [100]u8,
};
comptime {
    std.debug.assert(@sizeOf(SigInfo) == 128);
}

pub fn waitid(idtype: u32, id: i32, info: *SigInfo, options: u32) Error!void {
    _ = try check(linux.syscall5(.waitid, idtype, @bitCast(@as(isize, id)), @intFromPtr(info), options, 0));
}

/// Exit status in shell convention: code, or 128 + signal.
pub fn shellStatus(info: *const SigInfo) u8 {
    return switch (info.code) {
        CLD_EXITED => @truncate(@as(u32, @bitCast(info.status))),
        CLD_KILLED, CLD_DUMPED => @truncate(128 + @as(u32, @bitCast(info.status))),
        else => 1,
    };
}

// ---------------------------------------------------------------- files
pub fn openat(dirfd: fd_t, path: [*:0]const u8, flags: u32, mode: u32) Error!fd_t {
    while (true) return @intCast(check(linux.syscall4(.openat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), flags, mode)) catch |e| if (room(-1)) continue else return e);
}

pub fn open(path: [*:0]const u8, flags: u32, mode: u32) Error!fd_t {
    return openat(AT_FDCWD, path, flags, mode);
}

pub fn openat2(dirfd: fd_t, path: [*:0]const u8, how: *const OpenHow) Error!fd_t {
    return @intCast(try check(linux.syscall4(.openat2, @bitCast(@as(isize, dirfd)), @intFromPtr(path), @intFromPtr(how), @sizeOf(OpenHow))));
}

pub fn close(fd: fd_t) void {
    _ = linux.syscall1(.close, @bitCast(@as(isize, fd)));
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) {
        const rc = linux.syscall3(.read, @bitCast(@as(isize, fd)), @intFromPtr(buf.ptr), buf.len);
        if (errnoOf(rc) == EINTR) continue;
        return check(rc);
    }
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    while (true) {
        const rc = linux.syscall3(.write, @bitCast(@as(isize, fd)), @intFromPtr(buf.ptr), buf.len);
        if (errnoOf(rc) == EINTR) continue;
        return check(rc);
    }
}

pub fn writeAll(fd: fd_t, buf: []const u8) Error!void {
    var off: usize = 0;
    while (off < buf.len) off += write(fd, buf[off..]) catch |e| if (fd > 2 and room(fd)) continue else return e;
}

/// The state dir this command works in. Its `reserve`, 64 MiB made at a
/// session's start, is for Hostgraph's own records: on a full disk a
/// session is still recorded, and can be rolled back. Every record has it:
/// `writeAll`, `openat`, `mkdirat` and `renameat` try again while `room`
/// finds some (docs/rollback.md -> The reserve).
pub var state_dir: []const u8 = "";
/// What this thread must leave in the reserve: nothing for a record, half
/// for a session's small original, all of it for what has no fixed size
/// (other copies, restored files, packages).
pub threadlocal var keep: u64 = 0;
pub const RESERVE: u64 = 64 << 20;
const SLICE: u64 = 4 << 20;

fn openReserve(flags: u32) Error!fd_t {
    var b: [4096]u8 = undefined;
    if (state_dir.len == 0) return error.Sys;
    return open(bufPrintZ(&b, "{s}/reserve", .{state_dir}), O_RDWR | O_NOFOLLOW | O_CLOEXEC | flags, 0o600);
}

/// After a call that failed: 4 MiB cut off the reserve, if it failed for
/// lack of room and there are any. For a log (`fd`, O_APPEND) they are
/// taken at once, before whoever fills the disk has them; a log always may.
fn room(fd: fd_t) bool {
    const e = last_errno;
    if (e != ENOSPC and e != EDQUOT) return false;
    defer last_errno = e;
    const log = fd >= 0 and (fcntl(fd, F_GETFL, 0) catch 0) & O_APPEND != 0;
    const r = openReserve(0) catch return false;
    defer close(r);
    var st: Statx = undefined;
    fstatx(r, &st) catch return false;
    if (st.size <= if (log) 0 else keep) return false;
    ftruncate(r, st.size -| SLICE) catch return false;
    const KEEP_SIZE = 1;
    if (log) fallocate(fd, KEEP_SIZE, lseek(fd, 0, 2) catch 0, SLICE) catch {};
    return true;
}

/// The reserve, whole again; false: no room for it (`last_errno`), what was
/// there stays.
pub fn makeReserve() bool {
    keep = RESERVE;
    defer keep = 0;
    const r = openReserve(O_CREAT) catch return false;
    defer close(r);
    var st: Statx = undefined;
    fstatx(r, &st) catch return false;
    if (st.blocks * 512 >= RESERVE) return true;
    const zeros: [1 << 16]u8 = @splat(0);
    const full = if (fallocate(r, 0, 0, RESERVE)) |_| true else |_| last_errno == EOPNOTSUPP and for (0..RESERVE / zeros.len) |_| {
        writeAll(r, &zeros) catch break false;
    } else true;
    if (!full) ftruncate(r, st.size) catch {};
    return full and if (fsync(r)) |_| true else |_| false;
}

pub fn pread(fd: fd_t, buf: []u8, off: u64) Error!usize {
    return check(linux.syscall4(.pread64, @bitCast(@as(isize, fd)), @intFromPtr(buf.ptr), buf.len, off));
}

pub fn lseek(fd: fd_t, off: i64, whence: u32) Error!u64 {
    return check(linux.syscall3(.lseek, @bitCast(@as(isize, fd)), @bitCast(off), whence));
}

pub fn fsync(fd: fd_t) Error!void {
    _ = try check(linux.syscall1(.fsync, @bitCast(@as(isize, fd))));
}

pub fn fdatasync(fd: fd_t) Error!void {
    _ = try check(linux.syscall1(.fdatasync, @bitCast(@as(isize, fd))));
}

/// Write back and commit everything of the filesystem holding `fd`.
/// Reports writeback errors since 5.8 (our floor is 5.15).
pub fn syncfs(fd: fd_t) Error!void {
    _ = try check(linux.syscall1(.syncfs, @bitCast(@as(isize, fd))));
}

pub fn statx(dirfd: fd_t, path: [*:0]const u8, flags: u32, buf: *Statx) Error!void {
    _ = try check(linux.syscall5(.statx, @bitCast(@as(isize, dirfd)), @intFromPtr(path), flags, STATX_BASIC_STATS | STATX_BTIME, @intFromPtr(buf)));
}

/// stat of an fd (including O_PATH fds), never following a final symlink.
pub fn fstatx(fd: fd_t, buf: *Statx) Error!void {
    return statx(fd, "", AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW, buf);
}

pub fn fstatfsType(fd: fd_t) Error!u64 {
    var buf: [120]u8 align(8) = undefined;
    _ = try check(linux.syscall2(.fstatfs, @bitCast(@as(isize, fd)), @intFromPtr(&buf)));
    return std.mem.readInt(u64, buf[0..8], .little);
}

/// What root can still write on the filesystem of `fd`: what `df` shows, or
/// on ext4 all free blocks but 4096, if more (it keeps at most those from root).
pub fn available(fd: fd_t) Error!u64 {
    var buf: [120]u8 align(8) = undefined;
    _ = try check(linux.syscall2(.fstatfs, @bitCast(@as(isize, fd)), @intFromPtr(&buf)));
    const ext4 = std.mem.readInt(u64, buf[0..8], .little) == 0xef53;
    return @max(std.mem.readInt(u64, buf[32..40], .little), if (ext4) std.mem.readInt(u64, buf[24..32], .little) -| 4096 else 0) *| std.mem.readInt(u64, buf[72..80], .little);
}

pub fn statfsType(path: [*:0]const u8) Error!u64 {
    var buf: [120]u8 align(8) = undefined;
    _ = try check(linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&buf)));
    return std.mem.readInt(u64, buf[0..8], .little);
}

pub fn readlinkat(dirfd: fd_t, path: [*:0]const u8, buf: []u8) Error![]u8 {
    const n = try check(linux.syscall4(.readlinkat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), @intFromPtr(buf.ptr), buf.len));
    if (n == buf.len) {
        last_errno = ENAMETOOLONG;
        return error.Sys;
    }
    return buf[0..n];
}

pub fn mkdirat(dirfd: fd_t, path: [*:0]const u8, mode: u32) Error!void {
    while (true) return if (check(linux.syscall3(.mkdirat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), mode))) |_| {} else |e| if (room(-1)) continue else e;
}

pub fn unlinkat(dirfd: fd_t, path: [*:0]const u8, flags: u32) Error!void {
    _ = try check(linux.syscall3(.unlinkat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), flags));
}

pub fn renameat(olddir: fd_t, old: [*:0]const u8, newdir: fd_t, new: [*:0]const u8) Error!void {
    while (true) return renameat2(olddir, old, newdir, new, 0) catch |e| if (room(-1)) continue else e;
}

pub fn renameat2(olddir: fd_t, old: [*:0]const u8, newdir: fd_t, new: [*:0]const u8, flags: u32) Error!void {
    _ = try check(linux.syscall5(.renameat2, @bitCast(@as(isize, olddir)), @intFromPtr(old), @bitCast(@as(isize, newdir)), @intFromPtr(new), flags));
}

pub fn linkat(olddir: fd_t, old: [*:0]const u8, newdir: fd_t, new: [*:0]const u8, flags: u32) Error!void {
    _ = try check(linux.syscall5(.linkat, @bitCast(@as(isize, olddir)), @intFromPtr(old), @bitCast(@as(isize, newdir)), @intFromPtr(new), flags));
}

/// A file's handle: it finds the file whatever its names are, and no other one that got
/// its inode number later (ESTALE). Kernel: `struct file_handle`.
pub const Handle = extern struct { len: u32 = 128, type: i32 = 0, bytes: [128]u8 = undefined };

pub fn nameToHandle(fd: fd_t, h: *Handle) Error!void {
    var mount: i32 = 0;
    _ = try check(linux.syscall5(.name_to_handle_at, @bitCast(@as(isize, fd)), @intFromPtr(""), @intFromPtr(h), @intFromPtr(&mount), AT_EMPTY_PATH));
}

/// `at`: any open file or directory on the same filesystem.
pub fn openByHandle(at: fd_t, h: *const Handle, flags: u32) Error!fd_t {
    return @intCast(try check(linux.syscall3(.open_by_handle_at, @bitCast(@as(isize, at)), @intFromPtr(h), flags)));
}

pub fn symlinkat(target: [*:0]const u8, dirfd: fd_t, path: [*:0]const u8) Error!void {
    _ = try check(linux.syscall3(.symlinkat, @intFromPtr(target), @bitCast(@as(isize, dirfd)), @intFromPtr(path)));
}

pub fn mknodat(dirfd: fd_t, path: [*:0]const u8, mode: u32, dev: u64) Error!void {
    _ = try check(linux.syscall4(.mknodat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), mode, dev));
}

pub fn fchownat(dirfd: fd_t, path: [*:0]const u8, uid: u32, gid: u32, flags: u32) Error!void {
    _ = try check(linux.syscall5(.fchownat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), uid, gid, flags));
}

/// chmod of `path` relative to `dirfd` (follows a final symlink: callers
/// never pass one).
pub fn fchmodat(dirfd: fd_t, path: [*:0]const u8, mode: u32) Error!void {
    _ = try check(linux.syscall3(.fchmodat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), mode));
}

pub fn lsetxattr(path: [*:0]const u8, name: [*:0]const u8, value: []const u8) Error!void {
    _ = try check(linux.syscall5(.lsetxattr, @intFromPtr(path), @intFromPtr(name), @intFromPtr(value.ptr), value.len, 0));
}

pub fn lremovexattr(path: [*:0]const u8, name: [*:0]const u8) Error!void {
    _ = try check(linux.syscall2(.lremovexattr, @intFromPtr(path), @intFromPtr(name)));
}

/// utimensat with two timespecs (atime, mtime).
pub fn utimensat(dirfd: fd_t, path: [*:0]const u8, times: *const [2]timespec, flags: u32) Error!void {
    _ = try check(linux.syscall4(.utimensat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), @intFromPtr(times), flags));
}

pub const LOCK_EX: u32 = 2;
pub const LOCK_NB: u32 = 4;
pub const LOCK_UN: u32 = 8;

pub fn flock(fd: fd_t, op: u32) Error!void {
    _ = try check(linux.syscall2(.flock, @bitCast(@as(isize, fd)), op));
}

pub const F_DUPFD_CLOEXEC = 1030;

pub fn dup2(old: fd_t, new: fd_t) Error!void {
    _ = try check(linux.syscall2(.dup2, @bitCast(@as(isize, old)), @bitCast(@as(isize, new))));
}

pub fn fcntl(fd: fd_t, cmd: i32, arg: usize) Error!usize {
    return check(linux.syscall3(.fcntl, @bitCast(@as(isize, fd)), @bitCast(@as(isize, cmd)), arg));
}

pub fn lgetxattr(path: [*:0]const u8, name: [*:0]const u8, buf: []u8) Error!usize {
    return check(linux.syscall4(.lgetxattr, @intFromPtr(path), @intFromPtr(name), @intFromPtr(buf.ptr), buf.len));
}

/// Names of the xattrs of `path` (not following a final symlink), NUL
/// separated. A zero-length buffer asks for the size.
pub fn llistxattr(path: [*:0]const u8, buf: []u8) Error!usize {
    return check(linux.syscall3(.llistxattr, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len));
}

/// Seconds and nanoseconds of a statx timestamp field (struct statx_timestamp).
pub fn statxTime(t: *const [16]u8) timespec {
    return .{ .sec = std.mem.readInt(i64, t[0..8], .little), .nsec = std.mem.readInt(u32, t[8..12], .little) };
}

pub const DirEnt = struct { name: []const u8, kind: u8 };

/// getdents64 into `buf`; returns the number of bytes filled (0 at end).
pub fn getdents(fd: fd_t, buf: []u8) Error!usize {
    return check(linux.syscall3(.getdents64, @bitCast(@as(isize, fd)), @intFromPtr(buf.ptr), buf.len));
}

pub const DirIter = struct {
    buf: []u8,
    len: usize = 0,
    pos: usize = 0,
    fd: fd_t,

    pub fn next(it: *DirIter) Error!?DirEnt {
        while (true) {
            if (it.pos >= it.len) {
                it.len = try getdents(it.fd, it.buf);
                it.pos = 0;
                if (it.len == 0) return null;
            }
            const rec = it.buf[it.pos..];
            const reclen = std.mem.readInt(u16, rec[16..18], .little);
            const kind = rec[18];
            const name_z: [*:0]const u8 = @ptrCast(rec[19..].ptr);
            it.pos += reclen;
            const name = std.mem.span(name_z);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .kind = kind };
        }
    }
};

// ---------------------------------------------------------------- process
pub fn geteuid() u32 {
    return @truncate(linux.syscall0(.geteuid));
}

pub fn getpid() i32 {
    return @intCast(linux.syscall0(.getpid));
}

pub fn exit(code: u8) noreturn {
    _ = linux.syscall1(.exit_group, code);
    unreachable;
}

pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) Error!void {
    _ = try check(linux.syscall3(.execve, @intFromPtr(path), @intFromPtr(argv), @intFromPtr(envp)));
}

pub fn clone3(args: *CloneArgs) Error!i32 {
    return @intCast(try check(linux.syscall2(.clone3, @intFromPtr(args), @sizeOf(CloneArgs))));
}

pub fn fork() Error!i32 {
    return @intCast(try check(linux.syscall0(.fork)));
}

pub fn fallocate(fd: fd_t, mode: u32, off: u64, len: u64) Error!void {
    _ = try check(linux.syscall4(.fallocate, @bitCast(@as(isize, fd)), mode, off, len));
}

pub fn ftruncate(fd: fd_t, len: u64) Error!void {
    _ = try check(linux.syscall2(.ftruncate, @bitCast(@as(isize, fd)), len));
}

/// How a child ended: its exit status, 128+signal when killed.
pub const End = struct { status: u8, timed_out: bool = false };

/// Wait for child `pid`, in a process group of its own, at most `ms` (0: no
/// limit, a whole rollback). Then the group is killed, and after 2 s more it
/// goes on without the child (one in the kernel, on a disk that hangs).
pub fn waitEnd(pid: i32, ms: u64) Error!End {
    var info: SigInfo = undefined;
    const t0 = monoMs();
    var end = End{ .status = 128 + SIGKILL };
    var nap: i32 = 1;
    while (true) : (nap = @min(nap * 2, 50)) {
        info.pid = 0;
        waitid(P_PID, pid, &info, WEXITED | if (ms == 0) 0 else WNOHANG) catch |e| if (last_errno == EINTR) continue else return e;
        if (info.pid != 0) break;
        const t = monoMs() - t0;
        if (t >= ms and !end.timed_out) {
            end.timed_out = true;
            kill(-pid, SIGKILL) catch {};
            kill(pid, SIGKILL) catch {};
        } else if (t >= ms + 2000) return end;
        sleepMs(nap);
    }
    end.status = shellStatus(&info);
    return end;
}

/// Run `argv` (absolute path in argv[0]) with `envp`, stdin from
/// /dev/null, and wait for it (waitEnd). Returns its exit status; error if
/// it cannot be started.
pub fn runWait(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, ms: u64) Error!u8 {
    const pid = try fork();
    if (pid == 0) {
        if (ms > 0) _ = linux.syscall2(.setpgid, 0, 0);
        if (open("/dev/null", O_RDONLY | O_CLOEXEC, 0)) |n| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 0);
        } else |_| {}
        execve(argv[0].?, argv, envp) catch {};
        exit(127);
    }
    return (try waitEnd(pid, ms)).status;
}

pub const RunResult = struct {
    /// Exit status, 128+signal when killed.
    status: u8,
    /// What it wrote to stdout and stderr, up to the buffer's size.
    out: []u8,
    /// Killed (with its process group) at the deadline.
    timed_out: bool,
    /// Killed (with its process group) because `Cancel` said so.
    cancelled: bool = false,
};

/// Run `argv` (absolute path in argv[0]) with `envp` in its own process
/// group: stdin from /dev/null, stdout and stderr into `out` (what does
/// not fit is read and dropped), in directory `cwd` if given. After
/// `timeout_ms` (0: none) the whole group is killed (apt-get's download
/// methods are its children). Error if it cannot be started.
pub fn runCapture(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8, out: []u8, timeout_ms: u64) Error!RunResult {
    return runCaptureOpt(argv, envp, cwd, out, timeout_ms, true);
}

/// runCapture with room for `max` bytes of output, given back at once: what
/// is kept (in `a`) is as large as the output.
pub fn runCaptureMax(a: std.mem.Allocator, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8, max: usize, timeout_ms: u64) (Error || std.mem.Allocator.Error)!RunResult {
    const ob = try a.alloc(u8, max);
    defer a.free(ob);
    var r = try runCapture(argv, envp, cwd, ob, timeout_ms);
    r.out = try a.dupe(u8, r.out);
    return r;
}

/// runCapture with stderr to /dev/null unless `with_stderr`: output that
/// is parsed must not carry a tool's warnings.
pub fn runCaptureOpt(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8, out: []u8, timeout_ms: u64, with_stderr: bool) Error!RunResult {
    return runCaptureIn(argv, envp, cwd, out, timeout_ms, with_stderr, null);
}

/// runCaptureOpt with stdin from `stdin_fd` (null: /dev/null).
pub fn runCaptureIn(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8, out: []u8, timeout_ms: u64, with_stderr: bool, stdin_fd: ?fd_t) Error!RunResult {
    return runCaptureCancel(argv, envp, cwd, out, timeout_ms, with_stderr, stdin_fd, null);
}

/// Asked at least every 250 ms while a program runs: true kills it (its
/// whole process group), as the deadline does (`RunResult.cancelled`).
pub const Cancel = struct {
    ctx: ?*anyopaque = null,
    f: *const fn (ctx: ?*anyopaque) bool,
};

/// runCaptureIn that `cancel` can end early.
pub fn runCaptureCancel(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8, out: []u8, timeout_ms: u64, with_stderr: bool, stdin_fd: ?fd_t, cancel: ?Cancel) Error!RunResult {
    var p: [2]fd_t = undefined;
    _ = try check(linux.syscall2(.pipe2, @intFromPtr(&p), O_CLOEXEC));
    const pid = fork() catch |e| {
        close(p[0]);
        close(p[1]);
        return e;
    };
    if (pid == 0) {
        _ = linux.syscall2(.setpgid, 0, 0);
        if (stdin_fd) |f| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, f)), 0);
        } else if (open("/dev/null", O_RDONLY | O_CLOEXEC, 0)) |n| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 0);
        } else |_| {}
        _ = linux.syscall2(.dup2, @bitCast(@as(isize, p[1])), 1);
        if (with_stderr) {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, p[1])), 2);
        } else if (open("/dev/null", O_WRONLY | O_CLOEXEC, 0)) |n| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 2);
        } else |_| {}
        if (cwd) |d| if (errnoOf(linux.syscall1(.chdir, @intFromPtr(d))) != 0) exit(126);
        execve(argv[0].?, argv, envp) catch {};
        exit(127);
    }
    _ = linux.syscall2(.setpgid, @bitCast(@as(isize, pid)), @bitCast(@as(isize, pid)));
    close(p[1]);
    const start_ms = monoMs();
    var n: usize = 0;
    var timed_out = false;
    var cancelled = false;
    var drop: [4096]u8 = undefined;
    while (true) {
        var wait: i32 = -1;
        if (timeout_ms > 0) {
            const now = monoMs();
            if (now - start_ms >= timeout_ms) {
                timed_out = true;
                break;
            }
            wait = @intCast(@min(timeout_ms - (now - start_ms), 1 << 30));
        }
        if (cancel) |c| {
            if (c.f(c.ctx)) {
                cancelled = true;
                break;
            }
            if (wait < 0 or wait > 250) wait = 250;
        }
        var pf = [1]pollfd{.{ .fd = p[0], .events = POLLIN, .revents = 0 }};
        const r = poll(&pf, wait) catch break;
        if (r == 0) continue;
        const dst = if (n < out.len) out[n..] else drop[0..];
        const k = read(p[0], dst) catch break;
        if (k == 0) break;
        if (n < out.len) n += k;
    }
    close(p[0]);
    // (It may have closed its output and run on: the time that is left.)
    const end = try waitEnd(pid, if (timed_out or cancelled) 1 else if (timeout_ms > 0) (start_ms + timeout_ms) -| monoMs() + 1 else 0);
    return .{ .status = end.status, .out = out[0..n], .timed_out = timed_out or end.timed_out and !cancelled, .cancelled = cancelled };
}

/// Start `argv` in its own process group: stdin /dev/null, stdout into a
/// pipe whose read end is returned (close-on-exec), stderr into
/// `err_fd` (null: /dev/null). Reap it with waitEnd.
pub fn spawnPipe(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, err_fd: ?fd_t) Error!struct { pid: i32, fd: fd_t } {
    var p: [2]fd_t = undefined;
    _ = try check(linux.syscall2(.pipe2, @intFromPtr(&p), O_CLOEXEC));
    const pid = fork() catch |e| {
        close(p[0]);
        close(p[1]);
        return e;
    };
    if (pid == 0) {
        _ = linux.syscall2(.setpgid, 0, 0);
        if (open("/dev/null", O_RDONLY | O_CLOEXEC, 0)) |n| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 0);
        } else |_| {}
        _ = linux.syscall2(.dup2, @bitCast(@as(isize, p[1])), 1);
        if (err_fd) |f| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, f)), 2);
        } else if (open("/dev/null", O_WRONLY | O_CLOEXEC, 0)) |n| {
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 2);
        } else |_| {}
        execve(argv[0].?, argv, envp) catch {};
        exit(127);
    }
    _ = linux.syscall2(.setpgid, @bitCast(@as(isize, pid)), @bitCast(@as(isize, pid)));
    close(p[1]);
    return .{ .pid = pid, .fd = p[0] };
}

pub const PR_SET_NO_NEW_PRIVS = 38;
pub const PR_SET_CHILD_SUBREAPER = 36;

pub fn prctl(option: u32, arg2: usize) Error!void {
    _ = try check(linux.syscall5(.prctl, option, arg2, 0, 0, 0));
}

pub fn processVmRead(pid: i32, local: []u8, remote: usize) Error!usize {
    const l = iovec{ .base = @intFromPtr(local.ptr), .len = local.len };
    const r = iovec{ .base = remote, .len = local.len };
    return check(linux.syscall6(.process_vm_readv, @bitCast(@as(isize, pid)), @intFromPtr(&l), 1, @intFromPtr(&r), 1, 0));
}

/// Sleep (poll with no fds).
pub fn sleepMs(ms: i32) void {
    var none: [0]pollfd = .{};
    _ = poll(&none, ms) catch {};
}

pub fn poll(fds: []pollfd, timeout_ms: i32) Error!usize {
    while (true) {
        const rc = linux.syscall3(.poll, @intFromPtr(fds.ptr), fds.len, @bitCast(@as(isize, timeout_ms)));
        if (errnoOf(rc) == EINTR) continue;
        return check(rc);
    }
}

/// pidfd_open(2) (5.3): readable (POLLIN) when the process exits.
pub fn pidfdOpen(pid: i32) Error!fd_t {
    return @intCast(try check(linux.syscall2(.pidfd_open, @bitCast(@as(isize, pid)), 0)));
}

/// pidfd_send_signal(2) (5.1): a signal to the process the pidfd names,
/// never to a reused pid.
pub fn pidfdSendSignal(pidfd: fd_t, sig: u32) Error!void {
    _ = try check(linux.syscall4(.pidfd_send_signal, @bitCast(@as(isize, pidfd)), sig, 0, 0));
}

/// memfd_create(2), MFD_CLOEXEC.
pub fn memfdCreate(name: [*:0]const u8) Error!fd_t {
    return @intCast(try check(linux.syscall2(.memfd_create, @intFromPtr(name), 1)));
}

pub fn ioctl(fd: fd_t, req: u32, arg: usize) Error!usize {
    return check(linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), req, arg));
}

pub fn clockRealtime() timespec {
    var ts: timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 0, @intFromPtr(&ts));
    return ts;
}

/// CLOCK_REALTIME_COARSE (5): the clock file timestamps come from.
pub fn clockRealtimeCoarse() timespec {
    var ts: timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 5, @intFromPtr(&ts));
    return ts;
}

/// Resolution of CLOCK_REALTIME_COARSE (5), the clock file timestamps
/// come from: one jiffy. 0 if unknown.
pub fn coarseResolutionNs() i64 {
    var ts: timespec = .{ .sec = 0, .nsec = 0 };
    if (errnoOf(linux.syscall2(.clock_getres, 5, @intFromPtr(&ts))) != 0) return 0;
    return ts.sec * 1_000_000_000 + ts.nsec;
}

/// CLOCK_BOOTTIME (7): since boot, suspend included.
pub fn clockBoottime() timespec {
    var ts: timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 7, @intFromPtr(&ts));
    return ts;
}

pub fn clockMonotonic() timespec {
    var ts: timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 1, @intFromPtr(&ts));
    return ts;
}

pub fn ns(t: timespec) i64 {
    return @as(i64, t.sec) * 1_000_000_000 + t.nsec;
}

/// CLOCK_MONOTONIC in ms.
pub fn monoMs() u64 {
    const t = clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}

/// This boot's id ("": cannot be read). The text stays.
pub fn bootId() []const u8 {
    const S = struct {
        var b: [64]u8 = undefined;
    };
    return std.mem.trimEnd(u8, readFile("/proc/sys/kernel/random/boot_id", &S.b) catch "", "\n");
}

/// A whole file of at most `max` bytes, read to its end (also in /proc);
/// null: there is none, it cannot be read or is larger.
pub fn readAllAt(a: std.mem.Allocator, dirfd: fd_t, name: [*:0]const u8, max: usize) ?[]u8 {
    const fd = openat(dirfd, name, O_RDONLY | O_CLOEXEC, 0) catch return null;
    defer close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = read(fd, &buf) catch return null;
        if (n == 0) break;
        if (out.items.len + n > max) return null;
        out.appendSlice(a, buf[0..n]) catch return null;
    }
    return out.items;
}

pub fn getrandom(buf: []u8) void {
    _ = linux.syscall3(.getrandom, @intFromPtr(buf.ptr), buf.len, 0);
}

pub const Utsname = extern struct {
    sysname: [65]u8,
    nodename: [65]u8,
    release: [65]u8,
    version: [65]u8,
    machine: [65]u8,
    domainname: [65]u8,
};

pub fn uname(u: *Utsname) void {
    _ = linux.syscall1(.uname, @intFromPtr(u));
}

/// Effective capability check for the calling process.
pub fn hasCap(cap: u5) bool {
    const Hdr = extern struct { version: u32, pid: i32 };
    const Data = extern struct { effective: u32, permitted: u32, inheritable: u32 };
    var hdr = Hdr{ .version = 0x20080522, .pid = 0 };
    var data: [2]Data = undefined;
    const rc = linux.syscall2(.capget, @intFromPtr(&hdr), @intFromPtr(&data));
    if (errnoOf(rc) != 0) return false;
    return (data[0].effective >> cap) & 1 == 1;
}
pub const CAP_SYS_ADMIN: u5 = 21;

// ---------------------------------------------------------------- sockets
pub const AF_UNIX = 1;
pub const SOCK_STREAM = 1;
pub const SOCK_DGRAM = 2;
pub const SOCK_SEQPACKET = 5;
pub const SOCK_CLOEXEC: u32 = 0o2000000;
pub const SOCK_NONBLOCK: u32 = 0o4000;
pub const SOL_SOCKET = 1;
pub const SO_PEERCRED = 17;
pub const SCM_RIGHTS = 1;
pub const ECONNREFUSED = 111;

pub const SockaddrUn = extern struct { family: u16 = AF_UNIX, path: [108]u8 = @splat(0) };
pub const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// sockaddr_un for an abstract name (leading NUL, not NUL-terminated).
/// Returns the address length to pass to bind/connect.
pub fn abstractAddr(addr: *SockaddrUn, name: []const u8) u32 {
    const n = @min(name.len, addr.path.len - 1);
    addr.* = .{};
    @memcpy(addr.path[1 .. 1 + n], name[0..n]);
    return @intCast(@sizeOf(u16) + 1 + n);
}

pub fn socket(domain: u32, typ: u32, proto: u32) Error!fd_t {
    return @intCast(try check(linux.syscall3(.socket, domain, typ, proto)));
}

pub fn bind(fd: fd_t, addr: *const SockaddrUn, len: u32) Error!void {
    _ = try check(linux.syscall3(.bind, @bitCast(@as(isize, fd)), @intFromPtr(addr), len));
}

pub fn listen(fd: fd_t, backlog: u32) Error!void {
    _ = try check(linux.syscall2(.listen, @bitCast(@as(isize, fd)), backlog));
}

pub fn accept4(fd: fd_t, flags: u32) Error!fd_t {
    return @intCast(try check(linux.syscall4(.accept4, @bitCast(@as(isize, fd)), 0, 0, flags)));
}

pub fn connect(fd: fd_t, addr: *const SockaddrUn, len: u32) Error!void {
    while (true) {
        const rc = linux.syscall3(.connect, @bitCast(@as(isize, fd)), @intFromPtr(addr), len);
        if (errnoOf(rc) == EINTR) continue;
        _ = try check(rc);
        return;
    }
}

pub fn peerCred(fd: fd_t) Error!Ucred {
    var c: Ucred = undefined;
    var len: u32 = @sizeOf(Ucred);
    _ = try check(linux.syscall5(.getsockopt, @bitCast(@as(isize, fd)), SOL_SOCKET, SO_PEERCRED, @intFromPtr(&c), @intFromPtr(&len)));
    return c;
}

/// The network namespace this process is in (SO_NETNS_COOKIE, 5.14): never
/// given twice in a boot, as inode numbers are. null: not known.
pub fn netnsCookie() ?i64 {
    const fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0) catch return null;
    defer close(fd);
    var c: i64 = 0;
    var len: u32 = @sizeOf(i64);
    const SO_NETNS_COOKIE = 71;
    return if (errnoOf(linux.syscall5(.getsockopt, @bitCast(@as(isize, fd)), SOL_SOCKET, SO_NETNS_COOKIE, @intFromPtr(&c), @intFromPtr(&len))) == 0) c else null;
}

// ---------------------------------------------------------------- terminal
const TCGETS: u32 = 0x5401;
const TIOCGPGRP: u32 = 0x540F;
const TIOCSPGRP: u32 = 0x5410;

pub fn isatty(fd: fd_t) bool {
    var t: [60]u8 = undefined;
    return errnoOf(linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), TCGETS, @intFromPtr(&t))) == 0;
}

/// Columns of the terminal on `fd` (TIOCGWINSZ), null if not a terminal.
pub fn termCols(fd: fd_t) ?u16 {
    var ws: [4]u16 = undefined; // rows, cols, xpixel, ypixel
    if (errnoOf(linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), 0x5413, @intFromPtr(&ws))) != 0) return null;
    return if (ws[1] == 0) null else ws[1];
}

pub fn getpgrp() i32 {
    return @intCast(linux.syscall1(.getpgid, 0));
}

pub fn tcgetpgrp(fd: fd_t) Error!i32 {
    var pg: i32 = 0;
    _ = try check(linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), TIOCGPGRP, @intFromPtr(&pg)));
    return pg;
}

/// Needs SIGTTOU ignored or blocked when called from a background group.
pub fn tcsetpgrp(fd: fd_t, pg: i32) Error!void {
    var p = pg;
    _ = try check(linux.syscall3(.ioctl, @bitCast(@as(isize, fd)), TIOCSPGRP, @intFromPtr(&p)));
}

pub fn socketpair(domain: u32, typ: u32, proto: u32, fds: *[2]fd_t) Error!void {
    _ = try check(linux.syscall4(.socketpair, domain, typ, proto, @intFromPtr(fds)));
}

const MsgHdr = extern struct {
    name: usize = 0,
    namelen: u32 = 0,
    _pad0: u32 = 0,
    iov: usize,
    iovlen: usize,
    control: usize,
    controllen: usize,
    flags: i32 = 0,
    _pad1: u32 = 0,
};

const CmsgFd = extern struct {
    len: usize,
    level: i32,
    typ: i32,
    fd: i32,
    _pad: u32 = 0,
};

/// Send one fd over a unix socket (SCM_RIGHTS) with a one-byte payload.
pub fn sendFd(sock: fd_t, fd: fd_t) Error!void {
    var byte: u8 = 'F';
    var iov = iovec{ .base = @intFromPtr(&byte), .len = 1 };
    var cm = CmsgFd{ .len = 20, .level = SOL_SOCKET, .typ = SCM_RIGHTS, .fd = fd };
    const msg = MsgHdr{ .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&cm), .controllen = @sizeOf(CmsgFd) };
    _ = try check(linux.syscall3(.sendmsg, @bitCast(@as(isize, sock)), @intFromPtr(&msg), 0));
}

/// Receive one fd sent by sendFd. Returns error with EIO if the peer closed
/// without sending one.
pub fn recvFd(sock: fd_t) Error!fd_t {
    var byte: u8 = 0;
    var iov = iovec{ .base = @intFromPtr(&byte), .len = 1 };
    var cm = std.mem.zeroes(CmsgFd);
    var msg = MsgHdr{ .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&cm), .controllen = @sizeOf(CmsgFd) };
    const MSG_CMSG_CLOEXEC = 0x40000000;
    while (true) {
        const rc = linux.syscall3(.recvmsg, @bitCast(@as(isize, sock)), @intFromPtr(&msg), MSG_CMSG_CLOEXEC);
        if (errnoOf(rc) == EINTR) continue;
        const n = try check(rc);
        if (n == 0 or cm.level != SOL_SOCKET or cm.typ != SCM_RIGHTS or cm.len < 20) {
            last_errno = EIO;
            return error.Sys;
        }
        return cm.fd;
    }
}

// ---------------------------------------------------------------- seccomp
pub const SECCOMP_SET_MODE_FILTER = 1;
pub const SECCOMP_GET_ACTION_AVAIL = 2;
pub const SECCOMP_FILTER_FLAG_NEW_LISTENER: u32 = 1 << 3;
pub const SECCOMP_USER_NOTIF_FLAG_CONTINUE: u32 = 1;
pub const SECCOMP_IOCTL_NOTIF_RECV: u32 = 0xc0502100;
pub const SECCOMP_IOCTL_NOTIF_SEND: u32 = 0xc0182101;
pub const SECCOMP_IOCTL_NOTIF_ID_VALID: u32 = 0x40082102;

pub const SeccompData = extern struct {
    nr: i32,
    arch: u32,
    ip: u64,
    args: [6]u64,
};
pub const SeccompNotif = extern struct {
    id: u64,
    pid: u32,
    flags: u32,
    data: SeccompData,
};
pub const SeccompNotifResp = extern struct {
    id: u64,
    val: i64,
    err: i32,
    flags: u32,
};
comptime {
    std.debug.assert(@sizeOf(SeccompNotif) == 80);
    std.debug.assert(@sizeOf(SeccompNotifResp) == 24);
}

pub fn seccomp(op: u32, flags: u32, args: usize) Error!usize {
    return check(linux.syscall3(.seccomp, op, flags, args));
}

// ---------------------------------------------------------------- misc helpers

/// Format into a buffer and NUL-terminate. Panics on overflow (callers pass
/// buffers sized for PATH_MAX).
pub fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch {
        buf[0] = 0;
        return buf[0..0 :0];
    };
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

/// Read a whole small file (procfs, sysfs) into buf.
/// Whether two threads share one table of fds. False when the kernel
/// does not say (no kcmp, a thread gone).
pub fn sameFiles(a: i32, b: i32) bool {
    const KCMP_FILES = 2;
    return linux.syscall5(.kcmp, @intCast(a), @intCast(b), KCMP_FILES, 0, 0) == 0;
}

pub fn readFile(path: [*:0]const u8, buf: []u8) Error![]u8 {
    const fd = try open(path, O_RDONLY | O_CLOEXEC, 0);
    defer close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = try read(fd, buf[n..]);
        if (r == 0) break;
        n += r;
    }
    return buf[0..n];
}

pub fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    // Ignore errors: stderr may be a hung-up terminal after a lost SSH session.
    _ = write(2, s) catch {};
}

test "the reserve: 4 MiB for a record without room, until it is empty" {
    const t = std.testing;
    var nb: [64]u8 = undefined;
    state_dir = bufPrintZ(&nb, "/tmp/hg-reserve-{d}", .{getpid()});
    defer state_dir = "";
    last_errno = ENOSPC;
    try t.expect(!room(-1)); // none there
    try mkdirat(AT_FDCWD, @ptrCast(state_dir.ptr), 0o700);
    defer unlinkat(AT_FDCWD, @ptrCast(state_dir.ptr), AT_REMOVEDIR) catch {};
    const r = try openReserve(O_CREAT);
    defer close(r);
    var pb: [80]u8 = undefined;
    defer unlinkat(AT_FDCWD, bufPrintZ(&pb, "{s}/reserve", .{state_dir}), 0) catch {};
    try ftruncate(r, 2 * SLICE + 1);
    last_errno = EACCES;
    try t.expect(!room(-1));
    last_errno = ENOSPC;
    keep = RESERVE;
    try t.expect(!room(-1));
    keep = SLICE;
    for ([_]bool{ true, true, false }) |x| try t.expectEqual(x, room(-1));
    try ftruncate(r, 2 * SLICE + 1);
    keep = 0;
    for ([_]bool{ true, true, true, false }) |x| try t.expectEqual(x, room(-1));
    try t.expectEqual(@as(u16, ENOSPC), last_errno);
}
