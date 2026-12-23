//! Resolve a path argument the way the tracee sees it.
//!
//! The kernel does the resolution for us: we open /proc/<tid>/root (absolute
//! paths), /proc/<tid>/cwd (relative to cwd) or /proc/<tid>/fd/<dirfd>, open
//! the path from there with O_PATH, and then read the canonical path back
//! from /proc/self/fd/<our fd>. Using the tracee's /proc entries means its root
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

/// Not resolved: `Resolver.why` says why. What becomes of the call is
/// decided in one place (`Call.answer` in capture.zig).
pub const Error = error{Look};

/// Why the supervisor could not look at something a call names.
pub const Why = struct {
    errno: u16 = 0,
    from: From = .kernel,

    pub const From = enum {
        /// The kernel's answer to what the program itself passed (the same
        /// path from the same directory): its call gets the same.
        kernel,
        /// A limit of ours, or a step of ours the program's call does not
        /// take: its call may well succeed.
        ours,
        /// Nothing with a name: a pipe, a socket, a file without any name.
        nameless,
        /// A file that has lost the name it was opened by and still has
        /// another one: the call changes it, and nothing says which it is.
        renamed,
    };
};

/// Symbolic links the kernel follows in one path (MAXSYMLINKS).
const MAX_LINKS = 40;

pub const Resolver = struct {
    tgid: i32,
    tid: i32,
    why: Why = .{},

    fn no(r: *Resolver, from: Why.From, errno: u16) Error {
        r.why = .{ .errno = errno, .from = from };
        return error.Look;
    }

    fn ours(r: *Resolver) Error {
        return r.no(.ours, sys.last_errno);
    }

    /// Canonical path of one of our own fds.
    fn canonical(r: *Resolver, fd: sys.fd_t, out: []u8) Error![]const u8 {
        var pbuf: [48]u8 = undefined;
        const p = sys.bufPrintZ(&pbuf, "/proc/self/fd/{d}", .{fd});
        return sys.readlinkat(sys.AT_FDCWD, p, out) catch r.ours();
    }

    fn fill(r: *Resolver, fd: sys.fd_t, out: []u8) Error!Target {
        var t = Target{ .fd = fd, .exists = true };
        errdefer sys.close(fd);
        sys.fstatx(fd, &t.stx) catch return r.ours();
        t.path = try r.canonical(fd, out);
        t.fstype = sys.fstatfsType(fd) catch 0;
        return t;
    }

    /// The object behind one of the tracee's fds (fchmod, AT_EMPTY_PATH, ...).
    /// dirfd AT_FDCWD means its cwd.
    pub fn resolveFd(r: *Resolver, dirfd: i32, out: []u8) Error!Target {
        const fd = try r.openBase(dirfd, 0);
        var t = try r.fill(fd, out);
        errdefer t.deinit();
        // The kernel's text for a file whose name is gone, and a file may
        // be called that: the object says which.
        if (t.path.len == 0 or t.path[0] != '/') return r.no(.nameless, 0);
        if (std.mem.endsWith(u8, t.path, " (deleted)")) {
            var z: [PATH_MAX + 1]u8 = undefined;
            var stx: sys.Statx = undefined;
            const there = if (sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&z, "{s}", .{t.path}), sys.AT_SYMLINK_NOFOLLOW, &stx)) |_|
                stx.ino == t.stx.ino and stx.dev_major == t.stx.dev_major and stx.dev_minor == t.stx.dev_minor
            else |_|
                false;
            if (!there) return r.no(if (t.stx.nlink == 0 or t.isKind(sys.S_IFDIR)) .nameless else .renamed, 0);
        }
        return t;
    }

    /// Resolve `path` relative to the tracee's dirfd (or cwd / root).
    /// follow: follow a final symlink. resolve_flags: openat2 RESOLVE_* flags
    /// to honour (openat2 callers), 0 otherwise.
    pub fn resolve(r: *Resolver, dirfd: i32, path_in: []const u8, follow: bool, resolve_flags: u64, out: []u8) Error!Target {
        if (path_in.len == 0) return r.no(.kernel, sys.ENOENT);
        const scoped = resolve_flags & (RESOLVE_IN_ROOT | RESOLVE_BENEATH) != 0;
        var rw_buf: [PATH_MAX + 64]u8 = undefined;
        const path = pathutil.rewriteProcSelf(&rw_buf, path_in, r.tgid, r.tid) orelse
            (if (scoped) null else try r.devFd(&rw_buf, path_in, follow)) orelse path_in;

        var links: usize = 0;
        var cur_bufs: [2][PATH_MAX + 64]u8 = undefined;
        var cur: []const u8 = path;
        var base = try r.baseOf(dirfd, path, resolve_flags);
        defer sys.close(base);
        while (true) : (links += 1) {
            // The kernel followed them all just now (its answer was ENOENT):
            // only somebody changing them meanwhile gets here.
            if (links > MAX_LINKS) return r.no(.ours, sys.ELOOP);
            if (r.openAt(base, cur, sys.O_PATH | (if (follow) 0 else sys.O_NOFOLLOW), resolve_flags)) |fd| {
                return r.fill(fd, out);
            } else |_| {}
            if (r.why.errno != sys.ENOENT) {
                // Longer than the program's by our rewriting only.
                if (r.why.errno == sys.ENAMETOOLONG and cur.len > path_in.len) r.why.from = .ours;
                return error.Look;
            }

            // Does not exist: resolve the parent directory, keep the name.
            const sp = pathutil.splitParent(cur);
            if (sp.name.len == 0 or std.mem.eql(u8, sp.name, ".") or std.mem.eql(u8, sp.name, "..")) return error.Look;
            const parent = try r.openAt(base, sp.dir, sys.O_PATH | sys.O_DIRECTORY, resolve_flags);
            var parent_open = true;
            defer if (parent_open) sys.close(parent);

            // Dangling symlink with follow: the kernel would create the
            // symlink's target. Follow it ourselves.
            if (follow) follow: {
                var name_z: [256]u8 = undefined;
                if (sp.name.len >= name_z.len) break :follow;
                @memcpy(name_z[0..sp.name.len], sp.name);
                name_z[sp.name.len] = 0;
                const nz: [*:0]const u8 = @ptrCast(&name_z);
                var stx: sys.Statx = undefined;
                sys.statx(parent, nz, sys.AT_SYMLINK_NOFOLLOW, &stx) catch {
                    if (sys.last_errno == sys.ENOENT) break :follow;
                    return r.ours();
                };
                if ((stx.mode & sys.S_IFMT) != sys.S_IFLNK) break :follow;
                const buf = &cur_bufs[links % 2]; // `sp` is in the other one
                const to = sys.readlinkat(parent, nz, buf[0..PATH_MAX]) catch return r.ours();
                if (scoped) {
                    // From the dirfd again: ".." must not get out of it, nor
                    // stop at the link's directory.
                    if (to[0] != '/') {
                        if (sp.dir.len + 1 + to.len > buf.len) return r.no(.ours, sys.ENAMETOOLONG);
                        std.mem.copyBackwards(u8, buf[sp.dir.len + 1 ..][0..to.len], to);
                        @memcpy(buf[0..sp.dir.len], sp.dir);
                        buf[sp.dir.len] = '/';
                        cur = buf[0 .. sp.dir.len + 1 + to.len];
                    } else cur = to;
                    continue;
                }
                cur = to;
                if (cur[0] == '/') {
                    const root = try r.baseOf(sys.AT_FDCWD, cur, resolve_flags);
                    sys.close(base);
                    base = root;
                } else {
                    sys.close(base);
                    base = parent;
                    parent_open = false;
                }
                continue;
            }

            var dbuf: [PATH_MAX]u8 = undefined;
            const dpath = try r.canonical(parent, &dbuf);
            const full = std.fmt.bufPrint(out, "{s}/{s}", .{ if (std.mem.eql(u8, dpath, "/")) "" else dpath, sp.name }) catch
                return r.no(.ours, sys.ENAMETOOLONG);
            var t = Target{ .fd = -1, .exists = false, .path = full };
            t.fstype = sys.fstatfsType(parent) catch 0;
            return t;
        }
    }

    /// /dev/stdout, /dev/fd/N, ...: the program's own fd, if the name is
    /// that link in its root.
    fn devFd(r: *Resolver, buf: []u8, path: []const u8, follow: bool) Error!?[]const u8 {
        var name = pathutil.devFdName(path, follow) orelse return null;
        const root = try r.baseOf(sys.AT_FDCWD, "/", 0);
        defer sys.close(root);
        var cur = path;
        var hop: [PATH_MAX]u8 = undefined;
        while (true) {
            var nb: [16]u8 = undefined;
            var to: [PATH_MAX]u8 = undefined;
            const l = sys.readlinkat(root, sys.bufPrintZ(&nb, "{s}", .{name}), &to) catch return switch (sys.last_errno) {
                // Nothing there, or no link: a path like any other.
                sys.ENOENT, sys.ENOTDIR, sys.EINVAL => null,
                else => r.ours(),
            };
            if (pathutil.rewriteDevFd(buf, cur, name, l, r.tgid)) |x| return x;
            cur = pathutil.devFdHop(&hop, name, l) orelse return null;
            name = "dev/fd";
        }
    }

    /// Where a path starts, opened: the tracee's root, cwd or dirfd. Paths
    /// are resolved from there, not by a longer path through /proc, which
    /// would count against the length and the links the kernel allows.
    fn openBase(r: *Resolver, dirfd: i32, flags: u32) Error!sys.fd_t {
        var pbuf: [64]u8 = undefined;
        const p = if (dirfd == sys.AT_FDCWD)
            sys.bufPrintZ(&pbuf, "/proc/{d}/cwd", .{r.tid})
        else
            sys.bufPrintZ(&pbuf, "/proc/{d}/fd/{d}", .{ r.tid, dirfd });
        // ENOENT: no such fd (EBADF for the program). Any other answer is
        // about our way there.
        return sys.open(p, sys.O_PATH | sys.O_CLOEXEC | flags, 0) catch
            r.no(if (sys.last_errno == sys.ENOENT or sys.last_errno == sys.ENOTDIR) .kernel else .ours, sys.last_errno);
    }

    fn baseOf(r: *Resolver, dirfd: i32, path: []const u8, resolve_flags: u64) Error!sys.fd_t {
        // openat2's RESOLVE_IN_ROOT, RESOLVE_BENEATH: from the dirfd,
        // whatever the path begins with.
        if (path[0] != '/' or resolve_flags & (RESOLVE_IN_ROOT | RESOLVE_BENEATH) != 0) return r.openBase(dirfd, sys.O_DIRECTORY);
        var pbuf: [64]u8 = undefined;
        return sys.open(sys.bufPrintZ(&pbuf, "/proc/{d}/root", .{r.tid}), sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch r.ours();
    }

    const RESOLVE_BENEATH = 0x08;
    const RESOLVE_IN_ROOT = 0x10;
    /// Fails (EAGAIN) for what is not in the cache now; the program's call
    /// may find it there.
    const RESOLVE_CACHED = 0x20;

    fn openAt(r: *Resolver, base: sys.fd_t, path: []const u8, flags: u32, resolve_flags: u64) Error!sys.fd_t {
        // An absolute path starts at `base` (the tracee's root).
        const scoped = resolve_flags & (RESOLVE_IN_ROOT | RESOLVE_BENEATH) != 0;
        const rel = if (scoped) path else blk: {
            const x = std.mem.trimStart(u8, path, "/");
            break :blk if (x.len == 0) "." else x;
        };
        var zbuf: [PATH_MAX + 65]u8 = undefined;
        const z = sys.bufPrintZ(&zbuf, "{s}", .{rel});
        const f = flags | sys.O_CLOEXEC;
        if (resolve_flags == 0) return sys.openat(base, z, f, 0) catch r.no(.kernel, sys.last_errno);
        const how = sys.OpenHow{ .flags = f, .mode = 0, .resolve = resolve_flags & ~@as(u64, RESOLVE_CACHED) };
        var again: usize = 0;
        while (true) : (again += 1) {
            return sys.openat2(base, z, &how) catch {
                // A rename somewhere while ".." was resolved: as openat2(2)
                // advises, tried again.
                if (sys.last_errno == sys.EAGAIN and again < 16) continue;
                return r.no(if (sys.last_errno == sys.EAGAIN) .ours else .kernel, sys.last_errno);
            };
        }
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
