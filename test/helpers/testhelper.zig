//! hg-testhelper: issues syscalls that coreutils does not, for e2e scenarios.
//! Exit codes: 0 ok, 1 unexpected result, 2 usage, 77 not supported by this
//! kernel (scenario is skipped).

const std = @import("std");
const sys = @import("sys");
const landlock = @import("landlock");
const linux = std.os.linux;

fn out(comptime fmt: []const u8, args: anytype) void {
    var b: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    _ = sys.write(1, s) catch {};
}

fn fail(comptime what: []const u8) noreturn {
    out("{s} failed: errno={d}\n", .{ what, sys.last_errno });
    sys.exit(1);
}

fn z(buf: []u8, s: []const u8) [:0]const u8 {
    return sys.bufPrintZ(buf, "{s}", .{s});
}

fn raw(nr: linux.syscalls.X64, a: anytype) usize {
    const A = @TypeOf(a);
    var v: [6]usize = @splat(0);
    inline for (@typeInfo(A).@"struct".field_names, 0..) |name, i| {
        const x = @field(a, name);
        v[i] = switch (@typeInfo(@TypeOf(x))) {
            .pointer => @intFromPtr(x),
            .int, .comptime_int => if (@TypeOf(x) == i32 or (@TypeOf(x) == comptime_int and x < 0)) @bitCast(@as(isize, x)) else x,
            else => @compileError("bad arg"),
        };
    }
    return linux.syscall6(@enumFromInt(@intFromEnum(nr)), v[0], v[1], v[2], v[3], v[4], v[5]);
}

fn chk(rc: usize, comptime what: []const u8) usize {
    return sys.check(rc) catch fail(what);
}

fn skipIfNosys(rc: usize) void {
    if (sys.errnoOf(rc) == sys.ENOSYS) {
        out("ENOSYS: not supported by this kernel\n", .{});
        sys.exit(77);
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    if (args.len < 2) return 2;
    const cmd = std.mem.span(args[1]);
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    var b3: [4096]u8 = undefined;
    const a = struct {
        fn get(v: []const [*:0]const u8, i: usize) []const u8 {
            if (i >= v.len) {
                out("missing argument {d}\n", .{i});
                sys.exit(2);
            }
            return std.mem.span(v[i]);
        }
    }.get;

    if (std.mem.eql(u8, cmd, "openat2-write")) {
        const how = sys.OpenHow{ .flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, .mode = 0o644, .resolve = 0 };
        const fd = sys.openat2(sys.AT_FDCWD, z(&b1, a(args, 2)), &how) catch fail("openat2");
        sys.writeAll(fd, a(args, 3)) catch fail("write");
        sys.close(fd);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "openat2-inroot")) {
        // openat2(dirfd, "/name", RESOLVE_IN_ROOT): "/" means dirfd.
        const dfd = sys.open(z(&b1, a(args, 2)), sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open dir");
        const how = sys.OpenHow{ .flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, .mode = 0o644, .resolve = sys.RESOLVE_IN_ROOT };
        const fd = sys.openat2(dfd, z(&b2, a(args, 3)), &how) catch fail("openat2");
        sys.writeAll(fd, a(args, 4)) catch fail("write");
        sys.close(fd);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "tmpfile-link")) {
        // tmpfile-link DIR NEWPATH CONTENT empty|proc
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_TMPFILE | sys.O_WRONLY | sys.O_CLOEXEC, 0o644) catch fail("open O_TMPFILE");
        sys.writeAll(fd, a(args, 4)) catch fail("write");
        const new = z(&b2, a(args, 3));
        if (std.mem.eql(u8, a(args, 5), "empty")) {
            _ = chk(raw(.linkat, .{ fd, "", sys.AT_FDCWD, new.ptr, sys.AT_EMPTY_PATH }), "linkat AT_EMPTY_PATH");
        } else {
            const p = sys.bufPrintZ(&b3, "/proc/self/fd/{d}", .{fd});
            _ = chk(raw(.linkat, .{ sys.AT_FDCWD, p.ptr, sys.AT_FDCWD, new.ptr, sys.AT_SYMLINK_FOLLOW }), "linkat /proc/self/fd");
        }
        sys.close(fd);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "io-uring")) {
        var params: [120]u8 = @splat(0);
        const rc = raw(.io_uring_setup, .{ @as(usize, 4), &params });
        const e = sys.errnoOf(rc);
        out("io_uring_setup errno={d}\n", .{e});
        if (e == 0) sys.close(@intCast(rc));
        return if (e == sys.EPERM) 0 else 1;
    }
    if (std.mem.eql(u8, cmd, "write-loop")) {
        // write-loop PATH COUNT INTERVAL_MS: append a line COUNT times.
        const path = z(&b1, a(args, 2));
        const count = std.fmt.parseInt(u32, a(args, 3), 10) catch return 2;
        const ms = std.fmt.parseInt(u32, a(args, 4), 10) catch return 2;
        out("ready pid={d}\n", .{sys.getpid()});
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const fd = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND | sys.O_CLOEXEC, 0o644) catch {
                out("open errno={d} after {d} writes\n", .{ sys.last_errno, i });
                return 3;
            };
            sys.writeAll(fd, "line\n") catch {};
            sys.close(fd);
            const ts = sys.timespec{ .sec = ms / 1000, .nsec = @as(i64, ms % 1000) * 1_000_000 };
            _ = linux.syscall2(.nanosleep, @intFromPtr(&ts), 0);
        }
        out("done {d} writes\n", .{count});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "fchmod-ro")) {
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open");
        const mode = std.fmt.parseInt(u32, a(args, 3), 8) catch return 2;
        _ = chk(raw(.fchmod, .{ fd, mode }), "fchmod");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "fchown-ro")) {
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open");
        const uid = std.fmt.parseInt(u32, a(args, 3), 10) catch return 2;
        const gid = std.fmt.parseInt(u32, a(args, 4), 10) catch return 2;
        _ = chk(raw(.fchown, .{ fd, uid, gid }), "fchown");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "fsetxattr-ro")) {
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open");
        const v = a(args, 4);
        _ = chk(raw(.fsetxattr, .{ fd, z(&b2, a(args, 3)).ptr, v.ptr, v.len, @as(usize, 0) }), "fsetxattr");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "fremovexattr-ro")) {
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open");
        _ = chk(raw(.fremovexattr, .{ fd, z(&b2, a(args, 3)).ptr }), "fremovexattr");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "setxattrat")) {
        // struct xattr_args { __aligned_u64 value; __u32 size; __u32 flags; }
        const v = a(args, 4);
        var xa: extern struct { value: u64, size: u32, flags: u32 } = .{ .value = @intFromPtr(v.ptr), .size = @intCast(v.len), .flags = 0 };
        const rc = raw(.setxattrat, .{ sys.AT_FDCWD, z(&b1, a(args, 2)).ptr, @as(usize, 0), z(&b2, a(args, 3)).ptr, &xa, @as(usize, 16) });
        skipIfNosys(rc);
        _ = chk(rc, "setxattrat");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "removexattrat")) {
        const rc = raw(.removexattrat, .{ sys.AT_FDCWD, z(&b1, a(args, 2)).ptr, @as(usize, 0), z(&b2, a(args, 3)).ptr });
        skipIfNosys(rc);
        _ = chk(rc, "removexattrat");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "file-setattr")) {
        // struct file_attr { u64 fa_xflags; u32 fa_extsize, fa_nextents, fa_projid, fa_cowextsize; } (24 bytes)
        const FileAttr = extern struct { xflags: u64, extsize: u32, nextents: u32, projid: u32, cowextsize: u32 };
        var fa = std.mem.zeroes(FileAttr);
        const path = z(&b1, a(args, 2));
        const g = raw(.file_getattr, .{ sys.AT_FDCWD, path.ptr, &fa, @as(usize, 24), @as(usize, 0) });
        skipIfNosys(g);
        _ = chk(g, "file_getattr");
        fa.xflags |= 0x80; // FS_XFLAG_NODUMP
        fa.nextents = 0; // must be zero on set
        const rc = raw(.file_setattr, .{ sys.AT_FDCWD, path.ptr, &fa, @as(usize, 24), @as(usize, 0) });
        _ = chk(rc, "file_setattr");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "mknod-fifo")) {
        _ = chk(raw(.mknodat, .{ sys.AT_FDCWD, z(&b1, a(args, 2)).ptr, @as(usize, sys.S_IFIFO | 0o640), @as(usize, 0) }), "mknodat");
        _ = chk(raw(.mknod, .{ z(&b2, a(args, 3)).ptr, @as(usize, sys.S_IFIFO | 0o600), @as(usize, 0) }), "mknod");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "handle-write")) {
        // handle-write PATH CONTENT: name_to_handle_at + open_by_handle_at(O_WRONLY|O_TRUNC)
        const path = z(&b1, a(args, 2));
        var fh: [8 + 128]u8 align(8) = @splat(0);
        std.mem.writeInt(u32, fh[0..4], 128, .little);
        var mount_id: i32 = 0;
        _ = chk(raw(.name_to_handle_at, .{ sys.AT_FDCWD, path.ptr, &fh, &mount_id, @as(usize, 0) }), "name_to_handle_at");
        const sp = std.mem.findScalarLast(u8, path, '/') orelse return 2;
        const dir = sys.bufPrintZ(&b2, "{s}", .{if (sp == 0) "/" else path[0..sp]});
        const mfd = sys.open(dir, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open mount dir");
        const fd: i32 = @intCast(chk(raw(.open_by_handle_at, .{ mfd, &fh, @as(usize, sys.O_WRONLY | sys.O_TRUNC | sys.O_CLOEXEC) }), "open_by_handle_at"));
        sys.writeAll(fd, a(args, 3)) catch fail("write");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "rename-exchange")) {
        _ = chk(raw(.renameat2, .{ sys.AT_FDCWD, z(&b1, a(args, 2)).ptr, sys.AT_FDCWD, z(&b2, a(args, 3)).ptr, @as(usize, sys.RENAME_EXCHANGE) }), "renameat2 RENAME_EXCHANGE");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "raw-syscalls")) return rawSyscalls(a(args, 2));
    if (std.mem.eql(u8, cmd, "landlock-run")) {
        // landlock-run DIR CMD ARGS...: protect DIR with the same ruleset as
        // `trace --landlock`, without the supervisor, and exec CMD.
        const abi = landlock.abiVersion();
        const r = landlock.buildAllExcept(a(args, 2), abi) catch {
            out("{s}\n", .{landlock.decisionText(abi)});
            sys.exit(77);
        };
        out("landlock abi={d} rules={d} build_us={d}\n", .{ abi, r.rules, r.build_ns / 1000 });
        landlock.restrictSelf(r.fd) catch fail("landlock_restrict_self");
        const exe = z(&b1, a(args, 3));
        const envp = [_:null]?[*:0]const u8{};
        _ = raw(.execve, .{ exe.ptr, args[3..].ptr, &envp });
        fail("execve");
    }
    if (std.mem.eql(u8, cmd, "fsync-pattern")) {
        // fsync-pattern DIR N seq|conc|event: see fsyncPattern.
        const n = std.fmt.parseInt(u32, a(args, 3), 10) catch return 2;
        return fsyncPattern(a(args, 2), n, a(args, 4));
    }
    if (std.mem.eql(u8, cmd, "execveat")) {
        // execveat(AT_FDCWD, PATH, [PATH], envp, 0)
        const path = z(&b1, a(args, 2));
        const argv = [_:null]?[*:0]const u8{path.ptr};
        const envp = [_:null]?[*:0]const u8{};
        const rc = raw(.execveat, .{ sys.AT_FDCWD, path.ptr, &argv, &envp, @as(usize, 0) });
        out("execveat failed: errno={d}\n", .{sys.errnoOf(rc)});
        return 1;
    }
    if (std.mem.eql(u8, cmd, "setxattr-hex")) {
        // setxattr-hex PATH NAME HEX: raw setxattr with a binary value
        // (POSIX ACLs, file capabilities), no tools needed.
        const hex = a(args, 4);
        const v = std.fmt.hexToBytes(&b3, hex) catch return 2;
        _ = chk(raw(.setxattr, .{ z(&b1, a(args, 2)).ptr, z(&b2, a(args, 3)).ptr, v.ptr, v.len, @as(usize, 0) }), "setxattr");
        return 0;
    }
    if (std.mem.eql(u8, cmd, "utimes-all")) return utimesAll(a(args, 2));
    if (std.mem.eql(u8, cmd, "ioctl-raw")) {
        // ioctl-raw PATH HEXREQ: ioctl(open(PATH), REQ, zeroed 4 KiB) and
        // print its result; exit 0 whatever the kernel says (the scenario
        // checks the events). For request numbers the kernel may refuse.
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch fail("open");
        const req = std.fmt.parseInt(u32, a(args, 3), 16) catch return 2;
        var buf: [4096]u8 align(8) = @splat(0);
        const rc = raw(.ioctl, .{ fd, @as(usize, req), &buf });
        out("ioctl {x}: errno={d}\n", .{ req, sys.errnoOf(rc) });
        return 0;
    }
    if (std.mem.eql(u8, cmd, "risk-bench")) return @import("riskbench.zig").main(a(args, 2), a(args, 3), a(args, 4));
    if (std.mem.eql(u8, cmd, "net-ioctls")) {
        // net-ioctls: on an AF_INET socket, SIOCADDRT then SIOCDELRT of
        // 10.77.0.0/16 dev lo, then SIOCGIFFLAGS (not notified) and
        // SIOCSIFFLAGS of lo with its flags unchanged. Run it in a private
        // network namespace with lo up.
        const s = chk(raw(.socket, .{ @as(usize, 2), @as(usize, 2 | 0o2000000), @as(usize, 0) }), "socket");
        // struct rtentry (x86_64): rt_dst at 8, rt_genmask at 40 (struct
        // sockaddr_in: family, port, address), rt_flags at 56, rt_dev at 88.
        var rt: [120]u8 align(8) = @splat(0);
        rt[8] = 2;
        rt[12..16].* = .{ 10, 77, 0, 0 };
        rt[40] = 2;
        rt[44..48].* = .{ 255, 255, 0, 0 };
        std.mem.writeInt(u16, rt[56..58], 0x1, .little); // RTF_UP
        const dev: [*:0]const u8 = "lo";
        std.mem.writeInt(usize, rt[88..96], @intFromPtr(dev), .little);
        _ = chk(raw(.ioctl, .{ s, @as(usize, 0x890B), &rt }), "SIOCADDRT");
        _ = chk(raw(.ioctl, .{ s, @as(usize, 0x890C), &rt }), "SIOCDELRT");
        // struct ifreq: name[16], then ifr_flags.
        var ifr: [40]u8 align(8) = @splat(0);
        @memcpy(ifr[0..2], "lo");
        _ = chk(raw(.ioctl, .{ s, @as(usize, 0x8913), &ifr }), "SIOCGIFFLAGS");
        _ = chk(raw(.ioctl, .{ s, @as(usize, 0x8914), &ifr }), "SIOCSIFFLAGS");
        out("net-ioctls ok\n", .{});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "chattr-ioctl")) {
        // chattr-ioctl PATH: FS_IOC_SETFLAGS adds FS_NODUMP_FL (the request
        // with garbage in the upper 32 bits, which the kernel ignores), then
        // FS_IOC_FSSETXATTR adds FS_XFLAG_NOATIME. The GET requests before
        // them must not be notified.
        const fd = sys.open(z(&b1, a(args, 2)), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open");
        var fl: u32 = 0;
        _ = chk(raw(.ioctl, .{ fd, @as(usize, sys.FS_IOC_GETFLAGS), &fl }), "FS_IOC_GETFLAGS");
        fl |= 0x40; // FS_NODUMP_FL
        _ = chk(raw(.ioctl, .{ fd, @as(usize, sys.FS_IOC_SETFLAGS) | (@as(usize, 0xdead) << 32), &fl }), "FS_IOC_SETFLAGS");
        var fx = std.mem.zeroes(sys.FsXattr);
        _ = chk(raw(.ioctl, .{ fd, @as(usize, sys.FS_IOC_FSGETXATTR), &fx }), "FS_IOC_FSGETXATTR");
        fx.xflags |= 0x40; // FS_XFLAG_NOATIME
        _ = chk(raw(.ioctl, .{ fd, @as(usize, sys.FS_IOC_FSSETXATTR), &fx }), "FS_IOC_FSSETXATTR");
        out("ok\n", .{});
        return 0;
    }
    out("unknown command {s}\n", .{cmd});
    return 2;
}

/// utimes-all DIR: every way to set file times, on DIR/t1..t7 and the
/// symlink DIR/lnk (all must exist):
///   t1 utime(times)          t2 utime(NULL)
///   t3 utimes(timeval)       t4 futimesat(AT_FDCWD, NULL)
///   t5 utimensat(atime omitted, mtime set)
///   t6 utimensat(fd, NULL path, now/now) (futimens)
///   t7 futimesat(dirfd, relative name, timeval)
///   lnk utimensat(AT_SYMLINK_NOFOLLOW): the symlink's own times
fn utimesAll(dir: []const u8) u8 {
    var p: [9][4096]u8 = undefined;
    var t: [8][:0]const u8 = undefined;
    for (0..7) |i| t[i + 1] = sys.bufPrintZ(&p[i], "{s}/t{d}", .{ dir, i + 1 });
    const lnk = sys.bufPrintZ(&p[7], "{s}/lnk", .{dir});
    const at = sys.AT_FDCWD;
    const Utimbuf = extern struct { actime: i64, modtime: i64 };
    const Timeval = extern struct { sec: i64, usec: i64 };
    const Timespec = extern struct { sec: i64, nsec: i64 };
    const ub = Utimbuf{ .actime = 1000, .modtime = 2000 };
    _ = chk(raw(.utime, .{ t[1].ptr, &ub }), "utime");
    _ = chk(raw(.utime, .{ t[2].ptr, @as(usize, 0) }), "utime NULL");
    const tv = [2]Timeval{ .{ .sec = 3000, .usec = 5 }, .{ .sec = 4000, .usec = 6 } };
    _ = chk(raw(.utimes, .{ t[3].ptr, &tv }), "utimes");
    _ = chk(raw(.futimesat, .{ at, t[4].ptr, @as(usize, 0) }), "futimesat NULL");
    const ts5 = [2]Timespec{ .{ .sec = 0, .nsec = sys.UTIME_OMIT }, .{ .sec = 6000, .nsec = 7 } };
    _ = chk(raw(.utimensat, .{ at, t[5].ptr, &ts5, @as(usize, 0) }), "utimensat");
    const fd = sys.open(t[6], sys.O_RDONLY | sys.O_CLOEXEC, 0) catch fail("open t6");
    const now = [2]Timespec{ .{ .sec = 0, .nsec = sys.UTIME_NOW }, .{ .sec = 0, .nsec = sys.UTIME_NOW } };
    _ = chk(raw(.utimensat, .{ fd, @as(usize, 0), &now, @as(usize, 0) }), "futimens");
    const dfd = sys.open(sys.bufPrintZ(&p[8], "{s}", .{dir}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open dir");
    const tv7 = [2]Timeval{ .{ .sec = 7000, .usec = 0 }, .{ .sec = 7001, .usec = 0 } };
    _ = chk(raw(.futimesat, .{ dfd, "t7", &tv7 }), "futimesat relative");
    const ts8 = [2]Timespec{ .{ .sec = 8000, .nsec = 0 }, .{ .sec = 9000, .nsec = 0 } };
    _ = chk(raw(.utimensat, .{ at, lnk.ptr, &ts8, @as(usize, sys.AT_SYMLINK_NOFOLLOW) }), "utimensat nofollow");
    out("ok\n", .{});
    return 0;
}

/// Exercise the legacy (non-*at) and *at syscall numbers in DIR with raw
/// syscalls, so the test does not depend on which variant libc picks.
/// DIR/existing must exist with some content.
fn rawSyscalls(dir: []const u8) u8 {
    var p: [16][512]u8 = undefined;
    const ex = sys.bufPrintZ(&p[0], "{s}/existing", .{dir});
    const cr = sys.bufPrintZ(&p[1], "{s}/creat.txt", .{dir});
    const op = sys.bufPrintZ(&p[2], "{s}/open.txt", .{dir});
    const rn = sys.bufPrintZ(&p[3], "{s}/renamed.txt", .{dir});
    const hd = sys.bufPrintZ(&p[4], "{s}/hard", .{dir});
    const sy = sys.bufPrintZ(&p[5], "{s}/sym", .{dir});
    const dd = sys.bufPrintZ(&p[6], "{s}/d", .{dir});

    const fd1: i32 = @intCast(chk(raw(.creat, .{ cr.ptr, @as(usize, 0o644) }), "creat"));
    sys.writeAll(fd1, "c") catch {};
    sys.close(fd1);
    const fd2: i32 = @intCast(chk(raw(.open, .{ op.ptr, @as(usize, sys.O_CREAT | sys.O_WRONLY), @as(usize, 0o644) }), "open"));
    sys.writeAll(fd2, "o") catch {};
    sys.close(fd2);
    _ = chk(raw(.truncate, .{ ex.ptr, @as(usize, 1) }), "truncate");
    _ = chk(raw(.chmod, .{ ex.ptr, @as(usize, 0o600) }), "chmod");
    _ = chk(raw(.chown, .{ ex.ptr, @as(usize, 0), @as(usize, 0) }), "chown");
    _ = chk(raw(.setxattr, .{ ex.ptr, "user.hg", "1", @as(usize, 1), @as(usize, 0) }), "setxattr");
    _ = chk(raw(.lsetxattr, .{ ex.ptr, "user.hg2", "2", @as(usize, 1), @as(usize, 0) }), "lsetxattr");
    _ = chk(raw(.removexattr, .{ ex.ptr, "user.hg" }), "removexattr");
    _ = chk(raw(.lremovexattr, .{ ex.ptr, "user.hg2" }), "lremovexattr");
    _ = chk(raw(.link, .{ ex.ptr, hd.ptr }), "link");
    _ = chk(raw(.symlink, .{ "existing", sy.ptr }), "symlink");
    _ = chk(raw(.lchown, .{ sy.ptr, @as(usize, 0), @as(usize, 0) }), "lchown");
    _ = chk(raw(.mkdir, .{ dd.ptr, @as(usize, 0o755) }), "mkdir");
    _ = chk(raw(.rmdir, .{dd.ptr}), "rmdir");
    _ = chk(raw(.rename, .{ op.ptr, rn.ptr }), "rename");
    _ = chk(raw(.unlink, .{cr.ptr}), "unlink");

    const d2 = sys.bufPrintZ(&p[7], "{s}/d2", .{dir});
    const hd2 = sys.bufPrintZ(&p[8], "{s}/hard2", .{dir});
    const sy2 = sys.bufPrintZ(&p[9], "{s}/sym2", .{dir});
    const rn2 = sys.bufPrintZ(&p[10], "{s}/renamed2.txt", .{dir});
    const at = sys.AT_FDCWD;
    _ = chk(raw(.mkdirat, .{ at, d2.ptr, @as(usize, 0o755) }), "mkdirat");
    _ = chk(raw(.unlinkat, .{ at, d2.ptr, @as(usize, sys.AT_REMOVEDIR) }), "unlinkat AT_REMOVEDIR");
    _ = chk(raw(.fchmodat, .{ at, ex.ptr, @as(usize, 0o640) }), "fchmodat");
    const f2 = raw(.fchmodat2, .{ at, ex.ptr, @as(usize, 0o644), @as(usize, 0) });
    if (sys.errnoOf(f2) == sys.ENOSYS) out("fchmodat2: ENOSYS\n", .{}) else _ = chk(f2, "fchmodat2");
    _ = chk(raw(.fchownat, .{ at, ex.ptr, @as(usize, 0), @as(usize, 0), @as(usize, 0) }), "fchownat");
    _ = chk(raw(.linkat, .{ at, ex.ptr, at, hd2.ptr, @as(usize, 0) }), "linkat");
    _ = chk(raw(.symlinkat, .{ "existing", at, sy2.ptr }), "symlinkat");
    _ = chk(raw(.renameat, .{ at, rn.ptr, at, rn2.ptr }), "renameat");
    _ = chk(raw(.unlinkat, .{ at, hd2.ptr, @as(usize, 0) }), "unlinkat");
    out("ok\n", .{});
    return 0;
}

// fsync-pattern: the durability pattern of one capture, outside the
// supervisor, to see what concurrent syncs buy (docs/notes.md, fsync cost).
// Per capture: write a 4 KiB blob to undo/.tmp, rename it to undo/xx/<name>
// (undo/00..ff exist), append a 200-byte line to events.jsonl, and make all
// three durable:
//   seq    fsync blob, rename, fsync undo/xx, append, fdatasync log (today)
//   conc   rename, append, then fsync blob, fsync undo/xx and fdatasync log
//          at the same time (two worker threads + this one), wait for all
//   event  append, fdatasync log only (the floor: one journal commit)
// Prints latency per capture in microseconds (median, p90, p99, mean).

const Shared = struct {
    gen: std.atomic.Value(u32) = .init(0),
    done: std.atomic.Value(u32) = .init(0),
    /// fd for each worker this round; -2 stops it.
    fds: [2]i32 = .{ -1, -1 },
};

fn futexWait(p: *const u32, v: u32) void {
    _ = linux.futex_4arg(p, .{ .cmd = .WAIT, .private = true }, v, null);
}

fn futexWake(p: *const u32) void {
    _ = linux.futex_3arg(p, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
}

fn syncWorker(sh: *Shared, i: usize) void {
    var seen: u32 = 0;
    while (true) {
        var g = sh.gen.load(.acquire);
        while (g == seen) {
            futexWait(&sh.gen.raw, seen);
            g = sh.gen.load(.acquire);
        }
        seen = g;
        const fd = sh.fds[i];
        if (fd == -2) return;
        _ = linux.fsync(fd);
        _ = sh.done.fetchAdd(1, .release);
        futexWake(&sh.done.raw);
    }
}

fn nowNs() u64 {
    const t = sys.clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

fn fsyncPattern(dir: []const u8, n: u32, mode: []const u8) u8 {
    const Mode = enum { seq, conc, event };
    const m: Mode = if (std.mem.eql(u8, mode, "seq")) .seq else if (std.mem.eql(u8, mode, "conc")) .conc else if (std.mem.eql(u8, mode, "event")) .event else return 2;
    if (n == 0 or n > 100_000) return 2;
    var pb: [512]u8 = undefined;
    _ = sys.mkdirat(sys.AT_FDCWD, z(&pb, dir), 0o700) catch {};
    const root = sys.open(z(&pb, dir), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open DIR");
    sys.mkdirat(root, "undo", 0o700) catch {};
    const undo = sys.openat(root, "undo", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open undo");
    var subs: [256]sys.fd_t = undefined;
    for (&subs, 0..) |*f, i| {
        var nb: [3]u8 = undefined;
        const name = sys.bufPrintZ(&nb, "{x:0>2}", .{i});
        sys.mkdirat(undo, name, 0o700) catch {};
        f.* = sys.openat(undo, name, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch fail("open undo/xx");
        sys.fsync(f.*) catch {};
    }
    sys.fsync(undo) catch {};
    const log = sys.openat(root, "events.jsonl", sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND | sys.O_CLOEXEC, 0o600) catch fail("open log");
    sys.fsync(log) catch {};
    sys.fsync(root) catch {};

    var sh = Shared{};
    var workers: [2]?std.Thread = .{ null, null };
    if (m == .conc) {
        for (&workers, 0..) |*w, i| w.* = std.Thread.spawn(.{}, syncWorker, .{ &sh, i }) catch fail("spawn");
    }

    var blob: [4096]u8 = undefined;
    var line: [200]u8 = undefined;
    @memset(&line, 'e');
    line[199] = '\n';
    var lat: [100_000]u64 = undefined;
    var seed: [8]u8 = undefined;
    sys.getrandom(&seed);
    const t_all = nowNs();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        // Unique content per capture and run.
        for (&blob, 0..) |*c, k| c.* = @truncate(k *% 31 +% i *% 7 +% seed[k % 8]);
        std.mem.writeInt(u32, blob[0..4], i, .little);
        const t0 = nowNs();
        if (m != .event) {
            const tmp = sys.openat(undo, ".tmp", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch fail("open tmp");
            sys.writeAll(tmp, &blob) catch fail("write blob");
            const sub = subs[i % 256];
            var fb: [64]u8 = undefined;
            const final = sys.bufPrintZ(&fb, "{x:0>2}/{x:0>2}{x:0>8}{x:0>16}", .{ i % 256, i % 256, i, std.mem.readInt(u64, &seed, .little) });
            if (m == .seq) {
                sys.fsync(tmp) catch fail("fsync blob");
                sys.renameat(undo, ".tmp", undo, final) catch fail("rename");
                sys.fsync(sub) catch fail("fsync dir");
                sys.writeAll(log, &line) catch fail("append");
                sys.fdatasync(log) catch fail("fdatasync");
            } else {
                sys.renameat(undo, ".tmp", undo, final) catch fail("rename");
                sys.writeAll(log, &line) catch fail("append");
                sh.done.store(0, .release);
                sh.fds = .{ tmp, sub };
                _ = sh.gen.fetchAdd(1, .release);
                futexWake(&sh.gen.raw);
                sys.fdatasync(log) catch fail("fdatasync");
                var d = sh.done.load(.acquire);
                while (d < 2) {
                    futexWait(&sh.done.raw, d);
                    d = sh.done.load(.acquire);
                }
            }
            sys.close(tmp);
        } else {
            sys.writeAll(log, &line) catch fail("append");
            sys.fdatasync(log) catch fail("fdatasync");
        }
        lat[i] = nowNs() - t0;
    }
    const total = nowNs() - t_all;
    if (m == .conc) {
        sh.fds = .{ -2, -2 };
        _ = sh.gen.fetchAdd(1, .release);
        futexWake(&sh.gen.raw);
        for (workers) |w| if (w) |t| t.join();
    }
    const l = lat[0..n];
    std.mem.sort(u64, l, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (l) |x| sum += x;
    out("mode={s} n={d} median_us={d} p90_us={d} p99_us={d} mean_us={d} total_ms={d}\n", .{
        mode, n, l[n / 2] / 1000, l[n * 9 / 10] / 1000, l[@min(n - 1, n * 99 / 100)] / 1000, sum / n / 1000, total / 1_000_000,
    });
    return 0;
}
