//! `hostgraph trace`: run one command tree under the seccomp supervisor.
//!
//! Sequence:
//!   1. Note writable inherited fds (before we open anything ourselves).
//!   2. Probe the kernel; refuse to run without the required features.
//!   3. Create the transaction dir and the session cgroup.
//!   4. Block SIGCHLD, become child subreaper, clone3(CLONE_INTO_CGROUP).
//!   5. Child: reset signal dispositions and mask, set NO_NEW_PRIVS only if we
//!      lack CAP_SYS_ADMIN, install the filter with NEW_LISTENER, send the
//!      listener fd over SCM_RIGHTS, close it, execve. Between the filter and
//!      execve the child makes no filtered syscall except execve itself.
//!   6. Parent: ignore SIGHUP/INT/QUIT/TSTP/TTIN/TTOU/PIPE (after clone, so the
//!      child never inherits them), receive the listener, run the loop until
//!      the root process has exited and the cgroup is empty.
//!
//! The notification loop is single-threaded: a slow copy (a large file)
//! stalls every process of the session that makes a filtered syscall at the
//! same time. Documented in docs/notes.md.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const filter = @import("filter.zig");
const Procs = @import("procs.zig").Procs;
const probe_mod = @import("../probe.zig");
const json = @import("../events/json.zig");
const event = @import("../events/event.zig");
const Writer = @import("../events/writer.zig").Writer;
const undo = @import("../capture/undo.zig");
const capture = @import("../capture/capture.zig");
const Tx = @import("../tx/tx.zig").Tx;
const Stats = @import("../tx/stats.zig").Stats;
const landlock = @import("../landlock.zig");

pub const VERSION = "0.0.0-phase0";

pub const Options = struct {
    state_dir: []const u8,
    max_copy_size: u64,
    fsync_policy: capture.FsyncPolicy = .group,
    /// Group-commit interval for events that need not be synced first.
    fsync_interval_ms: u32 = 50,
    /// Experimental: Landlock ruleset protecting the state dir (ABI >= 2).
    landlock: bool = false,
    argv: []const [*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
};

const EXIT_INTERNAL: u8 = 125;

const InheritedFd = struct { fd: i32, path: [4096]u8, path_len: usize, stx: sys.Statx, flags: u32 };

fn scanInheritedFds(out: []InheritedFd) usize {
    const dfd = sys.open("/proc/self/fd", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return 0;
    defer sys.close(dfd);
    var buf: [2048]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = dfd };
    var n: usize = 0;
    while (it.next() catch null) |e| {
        const fd = std.fmt.parseInt(i32, e.name, 10) catch continue;
        if (fd == dfd) continue;
        const fl = sys.fcntl(fd, sys.F_GETFL, 0) catch continue;
        const flags: u32 = @truncate(fl);
        const acc = flags & sys.O_ACCMODE;
        if (acc != sys.O_WRONLY and acc != sys.O_RDWR) continue;
        if (n >= out.len) break;
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch continue;
        if ((stx.mode & sys.S_IFMT) != sys.S_IFREG) continue; // ttys, pipes, sockets: not host state
        var pb: [48]u8 = undefined;
        const l = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), &out[n].path) catch continue;
        out[n].fd = fd;
        out[n].path_len = l.len;
        out[n].stx = stx;
        out[n].flags = flags;
        n += 1;
    }
    return n;
}

fn findInPath(cmd: []const u8, envp: [*:null]const ?[*:0]const u8, out: []u8) ?[:0]const u8 {
    if (std.mem.findScalar(u8, cmd, '/') != null) return sys.bufPrintZ(out, "{s}", .{cmd});
    var path_env: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        if (std.mem.startsWith(u8, s, "PATH=")) path_env = s[5..];
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const d = if (dir.len == 0) "." else dir;
        const cand = sys.bufPrintZ(out, "{s}/{s}", .{ d, cmd });
        var stx: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, cand, 0, &stx) catch continue;
        if ((stx.mode & sys.S_IFMT) != sys.S_IFREG) continue;
        if (sys.errnoOf(std.os.linux.syscall3(.faccessat, @bitCast(@as(isize, sys.AT_FDCWD)), @intFromPtr(cand.ptr), 1)) != 0) continue;
        return cand;
    }
    return null;
}

const Meta = struct {
    tx: *Tx,
    opts: *const Options,
    probe: *const probe_mod.Probe,
    start: sys.timespec,
    end: ?sys.timespec = null,
    status: []const u8 = "running",
    exit_code: ?u8 = null,
    nnp: bool,
    cgroup: []const u8,
    supervisor_pid: i32,
    root_pid: i32 = 0,
    stats: *const Stats,
    leftover_pids: []const i32 = &.{},
    state_canon: []const u8 = "",
    landlock_rules: u32 = 0,
    landlock_build_ns: u64 = 0,
    hostname: []const u8,
    os: []const u8,

    fn write(m: *const Meta, gpa: std.mem.Allocator) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        m.encode(&buf, gpa) catch return;
        m.tx.writeMeta(buf.items) catch {
            sys.stderrPrint("hostgraph: cannot write meta.json (errno {d})\n", .{sys.last_errno});
        };
    }

    fn encode(m: *const Meta, buf: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
        var w = json.W{ .buf = buf, .gpa = gpa };
        var tb: [24]u8 = undefined;
        try w.beginObject();
        try w.fieldInt("v", 1);
        try w.fieldStr("txid", m.tx.id);
        try w.fieldStr("mode", "transact"); // every supervised session saves originals
        try w.fieldStr("status", m.status);
        try w.key("command");
        try w.beginArray();
        for (m.opts.argv) |a| try w.str(std.mem.span(a));
        try w.endArray();
        try w.fieldStr("start", json.formatTs(&tb, m.start.sec, m.start.nsec));
        if (m.end) |e| try w.fieldStr("end", json.formatTs(&tb, e.sec, e.nsec)) else try w.fieldNull("end");
        if (m.exit_code) |c| try w.fieldInt("exit_code", c) else try w.fieldNull("exit_code");
        try w.key("host");
        try w.beginObject();
        try w.fieldStr("hostname", m.hostname);
        try w.fieldStr("os", m.os);
        try w.fieldStr("kernel", m.probe.kernelStr());
        try w.endObject();
        try w.key("supervisor");
        try w.beginObject();
        try w.fieldStr("version", VERSION);
        try w.fieldInt("pid", m.supervisor_pid);
        try w.fieldInt("root_pid", m.root_pid);
        try w.fieldStr("cgroup", m.cgroup);
        try w.fieldBool("no_new_privs", m.nnp);
        try w.fieldStr("no_new_privs_reason", if (m.nnp) "no CAP_SYS_ADMIN" else "skipped: CAP_SYS_ADMIN (keeps setuid and AppArmor exec transitions working)");
        try w.fieldStr("state_dir", m.opts.state_dir);
        try w.fieldInt("max_copy_size", m.opts.max_copy_size);
        try w.fieldStr("fsync_policy", @tagName(m.opts.fsync_policy));
        try w.fieldInt("fsync_interval_ms", m.opts.fsync_interval_ms);
        try w.fieldStr("state_dir_canonical", m.state_canon);
        try w.fieldStr("state_dir_guard", "supervisor (EACCES + denied event; best effort)");
        try w.key("landlock");
        try w.beginObject();
        try w.fieldBool("enabled", m.opts.landlock);
        try w.fieldInt("abi", m.probe.landlock_abi);
        try w.fieldStr("decision", landlock.decisionText(m.probe.landlock_abi));
        if (m.opts.landlock) {
            try w.fieldInt("rules", m.landlock_rules);
            try w.fieldInt("build_us", m.landlock_build_ns / 1000);
        }
        try w.endObject();
        try w.fieldStr("notification_loop", "single-threaded");
        try w.endObject();
        try w.key("probe");
        try probe_mod.writeJson(m.probe, &w);
        try w.key("stats");
        try w.beginObject();
        inline for (@typeInfo(Stats).@"struct".field_names) |name| try w.fieldInt(name, @field(m.stats.*, name));
        try w.endObject();
        if (m.leftover_pids.len > 0) {
            try w.key("leftover_pids");
            try w.beginArray();
            for (m.leftover_pids) |p| try w.int(p);
            try w.endArray();
        }
        try w.endObject();
        try buf.append(gpa, '\n');
    }
};

fn readOsName(buf: []u8) []const u8 {
    var b: [4096]u8 = undefined;
    const s = sys.readFile("/etc/os-release", &b) catch return "unknown";
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "PRETTY_NAME=")) {
            const v = std.mem.trim(u8, line[12..], "\"");
            const n = @min(v.len, buf.len);
            @memcpy(buf[0..n], v[0..n]);
            return buf[0..n];
        }
    }
    return "unknown";
}

pub fn trace(gpa: std.mem.Allocator, opts: Options) u8 {
    var inherited: [32]InheritedFd = undefined;
    const n_inherited = scanInheritedFds(&inherited);

    var probe = probe_mod.Probe{};
    probe_mod.run(&probe);
    if (probe.missingRequirement()) |what| {
        sys.stderrPrint("hostgraph: this kernel lacks {s}; run `hostgraph probe` for details\n", .{what});
        return EXIT_INTERNAL;
    }
    if (!probe.cap_sys_admin) {
        sys.stderrPrint("hostgraph: trace must run as root in phase 0 (cgroup creation and capture need it)\n", .{});
        return EXIT_INTERNAL;
    }

    var exe_buf: [4096]u8 = undefined;
    const exe = findInPath(std.mem.span(opts.argv[0]), opts.envp, &exe_buf) orelse {
        sys.stderrPrint("hostgraph: {s}: command not found\n", .{std.mem.span(opts.argv[0])});
        return 127;
    };

    var tx = Tx{};
    tx.create(opts.state_dir) catch {
        sys.stderrPrint("hostgraph: cannot create transaction directory under {s} (errno {d})\n", .{ opts.state_dir, sys.last_errno });
        return EXIT_INTERNAL;
    };

    // Canonical state dir, as the session will see it in resolved paths.
    var canon_buf: [4096]u8 = undefined;
    const state_canon = blk: {
        var pb: [48]u8 = undefined;
        const l = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{tx.dirfd}), &canon_buf) catch break :blk opts.state_dir;
        // l is <state>/tx/<txid>: strip the last two components.
        const a = std.mem.findScalarLast(u8, l, '/') orelse break :blk opts.state_dir;
        const b = std.mem.findScalarLast(u8, l[0..a], '/') orelse break :blk opts.state_dir;
        break :blk if (b == 0) "/" else l[0..b];
    };

    var ruleset: ?landlock.Ruleset = null;
    if (opts.landlock) {
        ruleset = landlock.buildAllExcept(state_canon, probe.landlock_abi) catch {
            sys.stderrPrint("hostgraph: --landlock: {s}\n", .{landlock.decisionText(probe.landlock_abi)});
            return EXIT_INTERNAL;
        };
    }

    // Session cgroup.
    sys.mkdirat(sys.AT_FDCWD, "/sys/fs/cgroup/hostgraph", 0o755) catch if (sys.last_errno != sys.EEXIST) {
        sys.stderrPrint("hostgraph: cannot create /sys/fs/cgroup/hostgraph (errno {d})\n", .{sys.last_errno});
        return EXIT_INTERNAL;
    };
    var cg_buf: [128]u8 = undefined;
    const cg_path = sys.bufPrintZ(&cg_buf, "/sys/fs/cgroup/hostgraph/{s}", .{tx.id});
    sys.mkdirat(sys.AT_FDCWD, cg_path, 0o755) catch {
        sys.stderrPrint("hostgraph: cannot create cgroup {s} (errno {d})\n", .{ cg_path, sys.last_errno });
        return EXIT_INTERNAL;
    };
    const cgfd = sys.open(cg_path, sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return EXIT_INTERNAL;
    var ev_buf: [160]u8 = undefined;
    const evfd = sys.open(sys.bufPrintZ(&ev_buf, "{s}/cgroup.events", .{cg_path}), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return EXIT_INTERNAL;

    var stats = Stats{};
    var writer = Writer{ .fd = tx.eventsfd, .gpa = gpa, .stats = &stats };
    const copybuf = gpa.alloc(u8, 256 * 1024) catch return EXIT_INTERNAL;
    var store = undo.Store{ .dirfd = tx.undofd, .max_copy_size = opts.max_copy_size, .stats = &stats, .buf = copybuf };
    const self_pid = sys.getpid();

    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var os_buf: [128]u8 = undefined;
    var meta = Meta{
        .tx = &tx,
        .opts = &opts,
        .probe = &probe,
        .start = sys.clockRealtime(),
        .nnp = !probe.cap_sys_admin,
        .cgroup = cg_path,
        .supervisor_pid = self_pid,
        .stats = &stats,
        .hostname = std.mem.sliceTo(&uts.nodename, 0),
        .os = readOsName(&os_buf),
        .state_canon = state_canon,
    };
    if (ruleset) |r| {
        meta.landlock_rules = r.rules;
        meta.landlock_build_ns = r.build_ns;
    }
    meta.write(gpa);

    // Writable inherited fds: writes through them are never seen.
    for (inherited[0..n_inherited]) |*f| {
        const reason = std.fmt.allocPrint(gpa, "inherited writable fd {d}: writes through it are not seen", .{f.fd}) catch "inherited writable fd";
        stats.uncaptured += 1;
        _ = writer.append(.{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = 0,
            .pid = self_pid,
            .chain = &.{},
            .op = .uncaptured,
            .path = f.path[0..f.path_len],
            .for_op = .write,
            .flags = f.flags,
            .reason = reason,
            .before = .{
                .kind = .file,
                .mode = f.stx.mode & 0o7777,
                .uid = f.stx.uid,
                .gid = f.stx.gid,
                .size = f.stx.size,
                .nlink = f.stx.nlink,
                .ino = f.stx.ino,
            },
        }, true) catch {};
    }

    // Child argv/envp arrays (built before clone: the child must not allocate).
    const argv_arr = gpa.allocSentinel(?[*:0]const u8, opts.argv.len, null) catch return EXIT_INTERNAL;
    for (opts.argv, 0..) |a, i| argv_arr[i] = a;

    var sp: [2]sys.fd_t = undefined;
    sys.socketpair(sys.AF_UNIX, sys.SOCK_SEQPACKET | sys.SOCK_CLOEXEC, 0, &sp) catch return EXIT_INTERNAL;

    const chld = sys.sigmask(sys.SIGCHLD);
    sys.sigprocmask(sys.SIG_BLOCK, &chld, null) catch return EXIT_INTERNAL;
    sys.prctl(sys.PR_SET_CHILD_SUBREAPER, 1) catch return EXIT_INTERNAL;

    var cargs = sys.CloneArgs{ .flags = sys.CLONE_INTO_CGROUP, .exit_signal = sys.SIGCHLD, .cgroup = @intCast(cgfd) };
    const pid = sys.clone3(&cargs) catch {
        sys.stderrPrint("hostgraph: clone3(CLONE_INTO_CGROUP) failed (errno {d}); run `hostgraph probe`\n", .{sys.last_errno});
        _ = sys.unlinkat(sys.AT_FDCWD, cg_path, sys.AT_REMOVEDIR) catch {};
        return EXIT_INTERNAL;
    };
    if (pid == 0) childMain(sp[1], sp[0], meta.nnp, if (ruleset) |r| r.fd else -1, exe, argv_arr.ptr, opts.envp);
    if (ruleset) |r| sys.close(r.fd);

    // ---- parent
    sys.close(sp[1]);
    // Survive a lost SSH session and terminal signals; set only after clone so
    // the session does not inherit them.
    for ([_]u32{ sys.SIGHUP, sys.SIGINT, sys.SIGQUIT, sys.SIGTSTP, sys.SIGTTIN, sys.SIGTTOU, sys.SIGPIPE }) |s| sys.setSignal(s, sys.SIG_IGN) catch {};

    meta.root_pid = pid;
    const listener = sys.recvFd(sp[0]) catch {
        sys.close(sp[0]);
        var info: sys.SigInfo = undefined;
        sys.waitid(sys.P_PID, pid, &info, sys.WEXITED) catch {};
        sys.stderrPrint("hostgraph: session child failed before installing the filter (status {d})\n", .{sys.shellStatus(&info)});
        writer.flush();
        meta.status = "error";
        meta.end = sys.clockRealtime();
        meta.write(gpa);
        _ = sys.unlinkat(sys.AT_FDCWD, cg_path, sys.AT_REMOVEDIR) catch {};
        return EXIT_INTERNAL;
    };
    sys.close(sp[0]);

    const sigfd = sys.signalfd(&chld, sys.SFD_NONBLOCK | sys.SFD_CLOEXEC) catch return EXIT_INTERNAL;

    var procs = Procs{ .gpa = gpa, .root = pid, .supervisor = self_pid };
    var handler = capture.Handler{
        .gpa = gpa,
        .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .listener = listener,
        .writer = &writer,
        .store = &store,
        .procs = &procs,
        .stats = &stats,
        .fsync_policy = opts.fsync_policy,
        .state_dir = state_canon,
    };

    var root_done = false;
    var root_status: u8 = 0;
    var populated = readPopulated(evfd) orelse true;
    var leftover_reported = false;
    var root_done_at: i64 = 0; // monotonic ms
    // Grace period before announcing leftovers: hooks like dpkg's status
    // logger finish within moments of the root exiting.
    const leftover_grace_ms = 1000;
    var leftovers: std.ArrayList(i32) = .empty;

    var fds = [_]sys.pollfd{
        .{ .fd = listener, .events = sys.POLLIN, .revents = 0 },
        .{ .fd = sigfd, .events = sys.POLLIN, .revents = 0 },
        .{ .fd = evfd, .events = sys.POLLPRI, .revents = 0 },
    };
    const interval: i64 = opts.fsync_interval_ms;
    while (!(root_done and !populated)) {
        var timeout: i64 = if (root_done) 200 else -1;
        if (writer.msUntilDue(interval)) |due| timeout = if (timeout < 0) due else @min(timeout, due);
        _ = sys.poll(&fds, @intCast(timeout)) catch {};
        if (fds[0].revents & sys.POLLIN != 0) {
            var n = std.mem.zeroes(sys.SeccompNotif);
            if (sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_RECV, @intFromPtr(&n))) |_| {
                handler.handle(&n);
            } else |_| {}
        } else if (fds[0].revents & (sys.POLLHUP | sys.POLLERR | sys.POLLNVAL) != 0) {
            // No task uses the filter any more (5.8+ reports POLLHUP).
            fds[0].fd = -1;
        }
        if (fds[1].revents & sys.POLLIN != 0) {
            var si: [128]u8 = undefined;
            while (sys.read(sigfd, &si)) |_| {} else |_| {}
        }
        // Reap every exited child (root and reparented orphans).
        while (true) {
            var info = std.mem.zeroes(sys.SigInfo);
            sys.waitid(sys.P_ALL, 0, &info, sys.WEXITED | sys.WNOHANG) catch break;
            if (info.pid == 0) break;
            if (info.pid == pid) {
                root_done = true;
                root_done_at = monoMs();
                root_status = sys.shellStatus(&info);
            }
            procs.remove(info.pid);
        }
        if (fds[2].revents != 0 or root_done) {
            if (readPopulated(evfd)) |p| populated = p;
        }
        writer.flushIfDue(interval);
        if (root_done and populated and !leftover_reported and monoMs() - root_done_at >= leftover_grace_ms) {
            leftover_reported = true;
            listCgroupProcs(cg_path, gpa, &leftovers);
            meta.leftover_pids = leftovers.items;
            var lb: [1024]u8 = undefined;
            var len: usize = 0;
            for (leftovers.items) |p| {
                const s = std.fmt.bufPrint(lb[len..], " {d}", .{p}) catch break;
                len += s.len;
            }
            sys.stderrPrint("hostgraph: session command exited with status {d}; still supervising {d} leftover process(es):{s}\n" ++
                "hostgraph: the session ends when they exit (kill them to end it now)\n", .{ root_status, leftovers.items.len, lb[0..len] });
            meta.write(gpa);
        }
    }

    sys.close(listener);
    writer.flush();
    meta.end = sys.clockRealtime();
    meta.status = "finished";
    meta.exit_code = root_status;
    meta.write(gpa);
    sys.close(evfd);
    sys.close(cgfd);
    removeCgroup(cg_path);
    return root_status;
}

fn monoMs() i64 {
    const t = sys.clockMonotonic();
    return t.sec * 1000 + @divFloor(t.nsec, 1_000_000);
}

fn readPopulated(evfd: sys.fd_t) ?bool {
    var b: [256]u8 = undefined;
    const n = sys.pread(evfd, &b, 0) catch return null;
    return @import("../capture/pathutil.zig").cgroupPopulated(b[0..n]);
}

fn listCgroupProcs(cg_path: []const u8, gpa: std.mem.Allocator, out: *std.ArrayList(i32)) void {
    var pb: [160]u8 = undefined;
    var b: [8192]u8 = undefined;
    const s = sys.readFile(sys.bufPrintZ(&pb, "{s}/cgroup.procs", .{cg_path}), &b) catch return;
    var it = std.mem.tokenizeScalar(u8, s, '\n');
    while (it.next()) |l| {
        const p = std.fmt.parseInt(i32, l, 10) catch continue;
        out.append(gpa, p) catch return;
    }
}

fn removeCgroup(path: [:0]const u8) void {
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        sys.unlinkat(sys.AT_FDCWD, path, sys.AT_REMOVEDIR) catch {
            if (sys.last_errno == sys.EBUSY) {
                const ts = sys.timespec{ .sec = 0, .nsec = 20_000_000 };
                _ = std.os.linux.syscall2(.nanosleep, @intFromPtr(&ts), 0);
                continue;
            }
            sys.stderrPrint("hostgraph: cannot remove cgroup {s} (errno {d})\n", .{ path, sys.last_errno });
        };
        return;
    }
}

/// Session child. Runs between clone3 and execve; must not allocate and, once
/// the filter is installed, must not make any filtered syscall other than the
/// final execve (the parent answers it once it has the listener fd).
fn childMain(sock: sys.fd_t, parent_sock: sys.fd_t, nnp: bool, ruleset_fd: i32, exe: [:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    sys.close(parent_sock);
    var sig: u32 = 1;
    while (sig < sys.NSIG) : (sig += 1) {
        if (sig == sys.SIGKILL or sig == sys.SIGSTOP) continue;
        sys.setSignal(sig, sys.SIG_DFL) catch {};
    }
    const empty: u64 = 0;
    sys.sigprocmask(sys.SIG_SETMASK, &empty, null) catch {};

    if (nnp) sys.prctl(sys.PR_SET_NO_NEW_PRIVS, 1) catch {
        sys.stderrPrint("hostgraph: prctl(NO_NEW_PRIVS) failed (errno {d})\n", .{sys.last_errno});
        sys.exit(EXIT_INTERNAL);
    };
    if (ruleset_fd >= 0) {
        landlock.restrictSelf(ruleset_fd) catch {
            sys.stderrPrint("hostgraph: landlock_restrict_self failed\n", .{});
            sys.exit(EXIT_INTERNAL);
        };
        sys.close(ruleset_fd);
    }
    const prog = filter.fprog();
    const l = sys.seccomp(sys.SECCOMP_SET_MODE_FILTER, sys.SECCOMP_FILTER_FLAG_NEW_LISTENER, @intFromPtr(&prog)) catch {
        sys.stderrPrint("hostgraph: seccomp filter install failed (errno {d})\n", .{sys.last_errno});
        sys.exit(EXIT_INTERNAL);
    };
    sys.sendFd(sock, @intCast(l)) catch sys.exit(EXIT_INTERNAL);
    sys.close(@intCast(l));
    sys.close(sock);
    sys.execve(exe, argv, envp) catch {};
    const e = sys.last_errno;
    sys.stderrPrint("hostgraph: exec {s} failed (errno {d})\n", .{ exe, e });
    sys.exit(if (e == sys.ENOENT) 127 else 126);
}
