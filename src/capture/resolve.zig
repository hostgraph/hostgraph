//! Resolve a path argument the way the tracee sees it.
//!
//! The kernel does the resolution for us: we open the path with O_PATH through
//! /proc/<tid>/root (absolute paths), /proc/<tid>/cwd (relative to cwd) or
//! /proc/<tid>/fd/<dirfd>, and then read the canonical path back from
//! /proc/self/fd/<our fd>. Using the tracee's /proc entries means its root
//! (chroot) and mount namespace are used for the starting point.
//!
//! Known limits (docs/notes.md, "Known gaps"):
//! - A ".." at the tracee's root, or an absolute symlink met while resolving a
//!   relative path, is resolved against the supervisor's root, not the
//!   tracee's chroot.
//! - Resolution happens before the syscall runs; a concurrent rename can make
//!   the kernel act on a different object (TOCTOU, invariant 7).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const pathutil = @import("pathutil.zig");

pub const PATH_MAX = 4096;

pub const Target = struct {
    /// O_PATH fd of the existing object, -1 if it does not exist. Owned.
    fd: sys.fd_t = -1,
    exists: bool = false,
    stx: sys.Statx = undefined,
    /// Canonical absolute path (points into the caller's buffer).
    path: []const u8 = "",
    /// Filesystem magic of the object (or of its parent if it does not exist).
    fstype: u64 = 0,

    pub fn deinit(t: *Target) void {
        if (t.fd >= 0) sys.close(t.fd);
        t.fd = -1;
    }

    pub fn mode(t: *const Target) u32 {
        return t.stx.mode;
    }
    pub fn isKind(t: *const Target, k: u32) bool {
        return t.exists and (t.stx.mode & sys.S_IFMT) == k;
    }
};

pub const Error = error{ Unresolvable, Sys };

pub const Resolver = struct {
    tgid: i32,
    tid: i32,
    /// errno of the last failed resolution, for uncaptured reasons.
    errno_: u16 = 0,

    fn fail(r: *Resolver) Error {
        r.errno_ = sys.last_errno;
        return error.Unresolvable;
    }

    /// Canonical path of one of our own fds.
    fn canonical(fd: sys.fd_t, out: []u8) ![]const u8 {
        var pbuf: [48]u8 = undefined;
        const p = sys.bufPrintZ(&pbuf, "/proc/self/fd/{d}", .{fd});
        return sys.readlinkat(sys.AT_FDCWD, p, out);
    }

    fn fill(r: *Resolver, fd: sys.fd_t, out: []u8) Error!Target {
        var t = Target{ .fd = fd, .exists = true };
        errdefer sys.close(fd);
        sys.fstatx(fd, &t.stx) catch return r.fail();
        t.path = canonical(fd, out) catch return r.fail();
        t.fstype = sys.fstatfsType(fd) catch 0;
        return t;
    }

    /// The object behind one of the tracee's fds (fchmod, AT_EMPTY_PATH, ...).
    /// dirfd AT_FDCWD means its cwd. Returns error if the fd is not a path
    /// (pipe, socket, anon inode) or refers to an unlinked file.
    pub fn resolveFd(r: *Resolver, dirfd: i32, out: []u8) Error!Target {
        var pbuf: [64]u8 = undefined;
        const p = if (dirfd == sys.AT_FDCWD)
            sys.bufPrintZ(&pbuf, "/proc/{d}/cwd", .{r.tid})
        else
            sys.bufPrintZ(&pbuf, "/proc/{d}/fd/{d}", .{ r.tid, dirfd });
        var lbuf: [PATH_MAX]u8 = undefined;
        const l = sys.readlinkat(sys.AT_FDCWD, p, &lbuf) catch return r.fail();
        if (l.len == 0 or l[0] != '/' or std.mem.endsWith(u8, l, " (deleted)")) {
            r.errno_ = 0;
            return error.Unresolvable;
        }
        const fd = sys.open(p, sys.O_PATH | sys.O_CLOEXEC, 0) catch return r.fail();
        return r.fill(fd, out);
    }

    /// Resolve `path` relative to the tracee's dirfd (or cwd / root).
    /// follow: follow a final symlink. resolve_flags: openat2 RESOLVE_* flags
    /// to honour (openat2 callers), 0 otherwise.
    pub fn resolve(r: *Resolver, dirfd: i32, path_in: []const u8, follow: bool, resolve_flags: u64, out: []u8) Error!Target {
        if (path_in.len == 0) {
            r.errno_ = sys.ENOENT;
            return error.Unresolvable;
        }
        var rw_buf: [PATH_MAX + 64]u8 = undefined;
        const path = pathutil.rewriteProcSelf(&rw_buf, path_in, r.tgid, r.tid) orelse path_in;

        var depth: usize = 0;
        var cur_buf: [PATH_MAX + 64]u8 = undefined;
        var cur: []const u8 = path;
        var cur_dirfd = dirfd;
        while (true) : (depth += 1) {
            if (depth > 8) {
                r.errno_ = sys.ELOOP;
                return error.Unresolvable;
            }
            const res = r.tryOpen(cur_dirfd, cur, follow, resolve_flags, out);
            if (res) |t| return t else |_| {}
            if (r.errno_ != sys.ENOENT) return error.Unresolvable;

            // Does not exist: resolve the parent directory, keep the name.
            const sp = pathutil.splitParent(cur);
            if (sp.name.len == 0 or std.mem.eql(u8, sp.name, ".") or std.mem.eql(u8, sp.name, "..")) return error.Unresolvable;
            const absolute_dir = sp.dir.len > 0 and sp.dir[0] == '/';
            const parent = r.tryOpenDir(cur_dirfd, sp.dir, absolute_dir, resolve_flags) catch return error.Unresolvable;
            defer sys.close(parent);

            // Dangling symlink with follow: the kernel would create the
            // symlink's target. Follow it ourselves.
            if (follow) {
                var name_z: [256]u8 = undefined;
                if (sp.name.len < name_z.len) {
                    @memcpy(name_z[0..sp.name.len], sp.name);
                    name_z[sp.name.len] = 0;
                    var stx: sys.Statx = undefined;
                    const nz: [*:0]const u8 = @ptrCast(&name_z);
                    if (sys.statx(parent, nz, sys.AT_SYMLINK_NOFOLLOW, &stx)) |_| {
                        if ((stx.mode & sys.S_IFMT) == sys.S_IFLNK) {
                            var tbuf: [PATH_MAX]u8 = undefined;
                            const tgt = sys.readlinkat(parent, nz, &tbuf) catch return r.fail();
                            if (tgt.len > 0 and tgt[0] == '/') {
                                @memcpy(cur_buf[0..tgt.len], tgt);
                                cur = cur_buf[0..tgt.len];
                                cur_dirfd = sys.AT_FDCWD;
                            } else {
                                var dbuf: [PATH_MAX]u8 = undefined;
                                const dpath = canonical(parent, &dbuf) catch return r.fail();
                                cur = std.fmt.bufPrint(&cur_buf, "{s}/{s}", .{ if (std.mem.eql(u8, dpath, "/")) "" else dpath, tgt }) catch {
                                    r.errno_ = sys.ENAMETOOLONG;
                                    return error.Unresolvable;
                                };
                                cur_dirfd = sys.AT_FDCWD;
                            }
                            continue;
                        }
                    } else |_| {}
                }
            }

            var dbuf: [PATH_MAX]u8 = undefined;
            const dpath = canonical(parent, &dbuf) catch return r.fail();
            const full = std.fmt.bufPrint(out, "{s}/{s}", .{ if (std.mem.eql(u8, dpath, "/")) "" else dpath, sp.name }) catch {
                r.errno_ = sys.ENAMETOOLONG;
                return error.Unresolvable;
            };
            var t = Target{ .fd = -1, .exists = false, .path = full };
            t.fstype = sys.fstatfsType(parent) catch 0;
            return t;
        }
    }

    fn prefix(r: *Resolver, dirfd: i32, absolute: bool, buf: []u8) []const u8 {
        return if (absolute)
            std.fmt.bufPrint(buf, "/proc/{d}/root", .{r.tid}) catch unreachable
        else if (dirfd == sys.AT_FDCWD)
            std.fmt.bufPrint(buf, "/proc/{d}/cwd", .{r.tid}) catch unreachable
        else
            std.fmt.bufPrint(buf, "/proc/{d}/fd/{d}", .{ r.tid, dirfd }) catch unreachable;
    }

    fn tryOpen(r: *Resolver, dirfd: i32, path: []const u8, follow: bool, resolve_flags: u64, out: []u8) Error!Target {
        const flags = sys.O_PATH | sys.O_CLOEXEC | (if (follow) 0 else sys.O_NOFOLLOW);
        const fd = try r.openVia(dirfd, path, flags, resolve_flags);
        return r.fill(fd, out);
    }

    fn tryOpenDir(r: *Resolver, dirfd: i32, dir: []const u8, absolute: bool, resolve_flags: u64) Error!sys.fd_t {
        _ = absolute;
        return r.openVia(dirfd, dir, sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, resolve_flags);
    }

    fn openVia(r: *Resolver, dirfd: i32, path: []const u8, flags: u32, resolve_flags: u64) Error!sys.fd_t {
        const absolute = path.len > 0 and path[0] == '/';
        var pbuf: [64]u8 = undefined;
        if (resolve_flags != 0) {
            // openat2 semantics (RESOLVE_IN_ROOT, RESOLVE_BENEATH, ...) are
            // relative to the tracee's dirfd: open that, then let openat2 do it.
            const base_path = r.prefix(dirfd, false, &pbuf);
            var bz: [80]u8 = undefined;
            const base = sys.openat(sys.AT_FDCWD, sys.bufPrintZ(&bz, "{s}", .{base_path}), sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return r.fail();
            defer sys.close(base);
            var zbuf: [PATH_MAX + 1]u8 = undefined;
            if (path.len >= zbuf.len) {
                r.errno_ = sys.ENAMETOOLONG;
                return error.Unresolvable;
            }
            const z = sys.bufPrintZ(&zbuf, "{s}", .{path});
            const how = sys.OpenHow{ .flags = flags, .mode = 0, .resolve = resolve_flags };
            return sys.openat2(base, z, &how) catch r.fail();
        }
        const pre = r.prefix(dirfd, absolute, &pbuf);
        var fbuf: [PATH_MAX + 96]u8 = undefined;
        const full = std.fmt.bufPrint(fbuf[0 .. fbuf.len - 1], "{s}{s}{s}", .{ pre, if (absolute) "" else "/", path }) catch {
            r.errno_ = sys.ENAMETOOLONG;
            return error.Unresolvable;
        };
        fbuf[full.len] = 0;
        const z: [*:0]const u8 = @ptrCast(&fbuf);
        return sys.openat(sys.AT_FDCWD, z, flags, 0) catch r.fail();
    }
};

// Filesystem magics for which content capture makes no sense (pseudo files).
pub fn isPseudoFs(magic: u64) bool {
    return switch (magic) {
        0x9fa0, // proc
        0x62656572, // sysfs
        0x63677270, // cgroup2
        0x27e0eb, // cgroup v1
        0x64626720, // debugfs
        0x74726163, // tracefs
        0x73636673, // securityfs
        0xcafe4a11, // bpf
        0x62656570, // configfs
        0x6165676c, // pstore
        0xde5e81e4, // efivarfs
        0x1cd1, // devpts
        0xf97cff8c, // selinuxfs
        0x65735543, // fusectl
        0x42494e4d, // binfmt_misc
        0x19800202, // mqueue
        0x6e736673, // nsfs
        => true,
        else => false,
    };
}

pub fn fsName(magic: u64) []const u8 {
    return switch (magic) {
        0x9fa0 => "proc",
        0x62656572 => "sysfs",
        0x63677270 => "cgroup2",
        0x27e0eb => "cgroup",
        0x64626720 => "debugfs",
        0x74726163 => "tracefs",
        0x73636673 => "securityfs",
        0xcafe4a11 => "bpf",
        0x62656570 => "configfs",
        0x6165676c => "pstore",
        0xde5e81e4 => "efivarfs",
        0x1cd1 => "devpts",
        else => "pseudo",
    };
}
