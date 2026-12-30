//! External network tools (nft, iptables-*-save/-restore, ipset, ip):
//! found through PATH as the process received it (default: the system
//! directories), so a test can hide one (`nft` on default Debian 13). They
//! run with LC_ALL=C and that PATH.
const std = @import("std");
const sys = @import("../linux/sys.zig");

const default_path = "/usr/sbin:/usr/bin:/sbin:/bin";

var path_buf: [4096]u8 = undefined;
var path: []const u8 = default_path;
var env_path: [4096 + 5:0]u8 = undefined;
var env: [3:null]?[*:0]const u8 = .{ "PATH=" ++ default_path, "LC_ALL=C", null };

/// Take PATH from the process environment (main, once).
pub fn setPath(proc_env: [*:null]const ?[*:0]const u8) void {
    var i: usize = 0;
    while (proc_env[i]) |e| : (i += 1) {
        const v = std.mem.sliceTo(e, 0);
        if (!std.mem.startsWith(u8, v, "PATH=")) continue;
        const p = v[5..];
        if (p.len == 0 or p.len > path_buf.len) return;
        @memcpy(path_buf[0..p.len], p);
        path = path_buf[0..p.len];
        const ep = sys.bufPrintZ(&env_path, "PATH={s}", .{p});
        env[0] = ep.ptr;
        return;
    }
}

pub fn envp() [*:null]const ?[*:0]const u8 {
    return &env;
}

/// The absolute path of `name` in PATH (an executable regular file), or null.
pub fn find(a: std.mem.Allocator, name: []const u8) ?[:0]const u8 {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |d| {
        if (d.len == 0 or d[0] != '/') continue;
        const p = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ d, name }, 0) catch return null;
        var st: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, p, 0, &st) catch continue;
        if (st.mode & sys.S_IFMT != sys.S_IFREG or st.mode & 0o111 == 0) continue;
        return p;
    }
    return null;
}

pub const Out = struct { status: u8, out: []u8, timed_out: bool };

/// Run tool `name` with `args`; stdout only (stderr to /dev/null unless
/// `stderr`). error.NoTool when it is not in PATH.
/// `ob` receives the output (what does not fit is dropped): callers that
/// run several tools reuse one buffer from the page allocator (untouched
/// pages cost nothing; a safe build fills arena memory).
pub fn run(a: std.mem.Allocator, name: []const u8, args: []const []const u8, ob: []u8, stderr: bool) !Out {
    const exe = find(a, name) orelse return error.NoTool;
    const argv = try a.allocSentinel(?[*:0]const u8, args.len + 1, null);
    argv[0] = exe.ptr;
    for (args, 1..) |x, i| argv[i] = (try a.dupeSentinel(u8, x, 0)).ptr;
    const r = try sys.runCaptureOpt(argv.ptr, envp(), null, ob, 20_000, stderr);
    return .{ .status = r.status, .out = r.out, .timed_out = r.timed_out };
}

/// systemctl's exit code; 127: it could not be run.
pub fn systemctl(a: std.mem.Allocator, args: []const []const u8) u8 {
    var ob: [1024]u8 = undefined;
    return (run(a, "systemctl", args, &ob, false) catch return 127).status;
}

/// `name` with `args`, stdin from `stdin_fd`, stdout and stderr in `ob`.
pub fn runIn(a: std.mem.Allocator, name: []const u8, args: []const []const u8, ob: []u8, stdin_fd: ?sys.fd_t, timeout_ms: u64) !Out {
    const exe = find(a, name) orelse return error.NoTool;
    const argv = try a.allocSentinel(?[*:0]const u8, args.len + 1, null);
    argv[0] = exe.ptr;
    for (args, 1..) |x, i| argv[i] = (try a.dupeSentinel(u8, x, 0)).ptr;
    const r = try sys.runCaptureIn(argv.ptr, envp(), null, ob, timeout_ms, true, stdin_fd);
    return .{ .status = r.status, .out = r.out, .timed_out = r.timed_out };
}

/// A tool run of runAll: output in `out` (page-allocator memory: free with
/// deinit), `err` when it could not be started.
pub const Job = struct {
    tool: []const u8,
    args: []const []const u8,
    out: std.ArrayList(u8) = .empty,
    status: u8 = 0,
    timed_out: bool = false,
    err: ?[]const u8 = null,
    truncated: bool = false,
    pid: i32 = 0,
    fd: sys.fd_t = -1,

    pub fn deinit(j: *Job) void {
        j.out.deinit(std.heap.page_allocator);
    }
};

/// Run every job at once (stdout only, stderr to /dev/null, stdin from
/// /dev/null, each in its own process group) and wait for all; after
/// `timeout_ms` the ones still running are killed. Output beyond `max_out`
/// bytes is dropped and marked `truncated`.
pub fn runAll(a: std.mem.Allocator, jobs: []Job, max_out: usize, timeout_ms: u64) void {
    const linux = std.os.linux;
    const pa = std.heap.page_allocator;
    for (jobs) |*j| {
        const exe = find(a, j.tool) orelse {
            j.err = "not found";
            continue;
        };
        const argv = a.allocSentinel(?[*:0]const u8, j.args.len + 1, null) catch {
            j.err = "out of memory";
            continue;
        };
        argv[0] = exe.ptr;
        for (j.args, 1..) |x, i| argv[i] = (a.dupeSentinel(u8, x, 0) catch {
            j.err = "out of memory";
            break;
        }).ptr;
        if (j.err != null) continue;
        var p: [2]sys.fd_t = undefined;
        if (sys.errnoOf(linux.syscall2(.pipe2, @intFromPtr(&p), sys.O_CLOEXEC)) != 0) {
            j.err = "pipe failed";
            continue;
        }
        const pid = sys.fork() catch {
            sys.close(p[0]);
            sys.close(p[1]);
            j.err = "fork failed";
            continue;
        };
        if (pid == 0) {
            _ = linux.syscall2(.setpgid, 0, 0);
            if (sys.open("/dev/null", sys.O_RDWR | sys.O_CLOEXEC, 0)) |n| {
                _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 0);
                _ = linux.syscall2(.dup2, @bitCast(@as(isize, n)), 2);
            } else |_| {}
            _ = linux.syscall2(.dup2, @bitCast(@as(isize, p[1])), 1);
            sys.execve(argv[0].?, argv.ptr, envp()) catch {};
            sys.exit(127);
        }
        _ = linux.syscall2(.setpgid, @bitCast(@as(isize, pid)), @bitCast(@as(isize, pid)));
        sys.close(p[1]);
        j.pid = pid;
        j.fd = p[0];
    }
    const t0 = sys.clockMonotonic();
    const start_ms: u64 = @as(u64, @intCast(t0.sec)) * 1000 + @as(u64, @intCast(t0.nsec)) / 1_000_000;
    var buf: [65536]u8 = undefined;
    while (true) {
        var pf: [32]sys.pollfd = undefined;
        var idx: [32]usize = undefined;
        var n: usize = 0;
        for (jobs, 0..) |j, i| if (j.fd >= 0 and n < pf.len) {
            pf[n] = .{ .fd = j.fd, .events = sys.POLLIN, .revents = 0 };
            idx[n] = i;
            n += 1;
        };
        if (n == 0) break;
        const t = sys.clockMonotonic();
        const now: u64 = @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
        if (now - start_ms >= timeout_ms) {
            for (pf[0..n], idx[0..n]) |_, i| {
                jobs[i].timed_out = true;
                sys.close(jobs[i].fd);
                jobs[i].fd = -1;
                sys.kill(-jobs[i].pid, sys.SIGKILL) catch {};
                sys.kill(jobs[i].pid, sys.SIGKILL) catch {};
            }
            break;
        }
        _ = sys.poll(pf[0..n], @intCast(@min(timeout_ms - (now - start_ms), 1 << 30))) catch break;
        for (pf[0..n], idx[0..n]) |f, i| {
            if (f.revents == 0) continue;
            const j = &jobs[i];
            const k = sys.read(j.fd, &buf) catch 0;
            if (k == 0) {
                sys.close(j.fd);
                j.fd = -1;
                continue;
            }
            if (j.out.items.len + k > max_out) {
                j.truncated = true;
                continue;
            }
            j.out.appendSlice(pa, buf[0..k]) catch {
                j.truncated = true;
            };
        }
    }
    for (jobs) |*j| {
        if (j.pid <= 0) continue;
        var info: sys.SigInfo = undefined;
        while (true) {
            sys.waitid(sys.P_PID, j.pid, &info, sys.WEXITED) catch {
                if (sys.last_errno == sys.EINTR) continue;
                break;
            };
            j.status = if (info.code == 1) @intCast(info.status & 0xff) else @intCast(128 + @as(u32, @intCast(info.status & 0x7f)));
            break;
        }
    }
}
