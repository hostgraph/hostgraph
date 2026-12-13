//! Kernel feature probe: `hostgraph probe`, and the `probe` object of every
//! meta.json. Every feature is detected by trying it, never by parsing the
//! kernel version (invariant 9).

const std = @import("std");
const sys = @import("linux/sys.zig");
const json = @import("events/json.zig");
const filter = @import("supervisor/filter.zig");
const X64 = std.os.linux.syscalls.X64;

pub const Tri = enum { yes, no, unknown };

pub const Probe = struct {
    kernel: [65]u8 = @splat(0),
    seccomp_user_notif: bool = false,
    seccomp_notif_continue: Tri = .unknown,
    seccomp_notif_continue_detail: []const u8 = "",
    openat2: bool = false,
    clone_into_cgroup: Tri = .unknown,
    clone_into_cgroup_detail: []const u8 = "",
    cgroup_v2: bool = false,
    landlock_abi: i32 = 0,
    landlock_state: []const u8 = "",
    lsm: [256]u8 = @splat(0),
    bpf_lsm: bool = false,
    lockdown: [32]u8 = @splat(0),
    fchmodat2: bool = false,
    setxattrat: bool = false,
    file_setattr: bool = false,
    pidfd_open: bool = false,
    cap_sys_admin: bool = false,

    pub fn kernelStr(p: *const Probe) []const u8 {
        return std.mem.sliceTo(&p.kernel, 0);
    }
    pub fn lsmStr(p: *const Probe) []const u8 {
        return std.mem.sliceTo(&p.lsm, 0);
    }
    pub fn lockdownStr(p: *const Probe) []const u8 {
        return std.mem.sliceTo(&p.lockdown, 0);
    }

    /// Hard requirements for `trace`. Returns the missing feature or null.
    pub fn missingRequirement(p: *const Probe) ?[]const u8 {
        if (!p.seccomp_user_notif) return "seccomp user notification (5.0)";
        if (p.seccomp_notif_continue == .no) return "SECCOMP_USER_NOTIF_FLAG_CONTINUE (5.5)";
        // Not always the kernel: `ip netns exec` remounts /sys in a new
        // mount namespace, which hides the cgroup2 mount.
        if (!p.cgroup_v2) return "cgroup v2 mounted at /sys/fs/cgroup (in this mount namespace: `ip netns exec` remounts /sys; `nsenter --net` does not)";
        if (p.clone_into_cgroup == .no) return "clone3 with CLONE_INTO_CGROUP (5.7)";
        if (!p.openat2) return "openat2 (5.6)";
        return null;
    }
};

/// errno of a raw syscall with junk arguments: ENOSYS means "not there".
fn exists(nr: X64, a: [6]usize) bool {
    const rc = std.os.linux.syscall6(@enumFromInt(@intFromEnum(nr)), a[0], a[1], a[2], a[3], a[4], a[5]);
    return sys.errnoOf(rc) != sys.ENOSYS;
}

const minus1: usize = @bitCast(@as(isize, -1));

pub fn run(p: *Probe) void {
    var u: sys.Utsname = undefined;
    sys.uname(&u);
    @memcpy(p.kernel[0..65], &u.release);

    p.cap_sys_admin = sys.hasCap(sys.CAP_SYS_ADMIN);

    var action: u32 = filter.RET_USER_NOTIF;
    p.seccomp_user_notif = if (sys.seccomp(sys.SECCOMP_GET_ACTION_AVAIL, 0, @intFromPtr(&action))) |_| true else |_| false;
    if (p.seccomp_user_notif) probeContinue(p);

    const how = sys.OpenHow{ .flags = sys.O_PATH | sys.O_CLOEXEC, .mode = 0, .resolve = 0 };
    if (sys.openat2(sys.AT_FDCWD, "/", &how)) |fd| {
        sys.close(fd);
        p.openat2 = true;
    } else |_| p.openat2 = sys.last_errno != sys.ENOSYS;

    p.cgroup_v2 = if (sys.statfsType("/sys/fs/cgroup")) |t| t == 0x63677270 else |_| false;
    if (p.cgroup_v2) probeCloneIntoCgroup(p) else {
        p.clone_into_cgroup = .unknown;
        p.clone_into_cgroup_detail = "no cgroup v2";
    }

    const rc = std.os.linux.syscall3(.landlock_create_ruleset, 0, 0, 1); // LANDLOCK_CREATE_RULESET_VERSION
    switch (sys.errnoOf(rc)) {
        0 => {
            p.landlock_abi = @intCast(rc);
            p.landlock_state = "enabled";
        },
        sys.EOPNOTSUPP => p.landlock_state = "disabled at boot (not in lsm= list)",
        sys.ENOSYS => p.landlock_state = "not built into this kernel",
        else => p.landlock_state = "unknown",
    }

    if (sys.readFile("/sys/kernel/security/lsm", p.lsm[0 .. p.lsm.len - 1])) |s| {
        const t = std.mem.trimEnd(u8, s, "\n");
        p.lsm[t.len] = 0;
        var it = std.mem.splitScalar(u8, t, ',');
        while (it.next()) |l| if (std.mem.eql(u8, l, "bpf")) {
            p.bpf_lsm = true;
        };
    } else |_| {}

    var lbuf: [128]u8 = undefined;
    if (sys.readFile("/sys/kernel/security/lockdown", &lbuf)) |s| {
        if (std.mem.findScalar(u8, s, '[')) |a| if (std.mem.findScalarPos(u8, s, a, ']')) |b| {
            const w = s[a + 1 .. b];
            const n = @min(w.len, p.lockdown.len - 1);
            @memcpy(p.lockdown[0..n], w[0..n]);
        };
    } else |_| {
        @memcpy(p.lockdown[0..7], "unknown");
    }

    p.fchmodat2 = exists(.fchmodat2, .{ minus1, 0, 0, 0, 0, 0 });
    p.setxattrat = exists(.setxattrat, .{ minus1, 0, 0, 0, 0, 0 });
    p.file_setattr = exists(.file_setattr, .{ minus1, 0, 0, 0, 0, 0 });
    const pfd = std.os.linux.syscall2(.pidfd_open, @intCast(sys.getpid()), 0);
    p.pidfd_open = sys.errnoOf(pfd) == 0;
    if (p.pidfd_open) sys.close(@intCast(pfd));
}

/// Fork a child that installs a filter notifying on getppid, answer it with
/// SECCOMP_USER_NOTIF_FLAG_CONTINUE and check that the real getppid ran.
fn probeContinue(p: *Probe) void {
    const prog = [_]filter.Insn{
        .{ .code = 0x20, .jt = 0, .jf = 0, .k = 0 }, // ld nr
        .{ .code = 0x15, .jt = 0, .jf = 1, .k = @intFromEnum(X64.getppid) },
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = filter.RET_USER_NOTIF },
        .{ .code = 0x06, .jt = 0, .jf = 0, .k = filter.RET_ALLOW },
    };
    const fprog = filter.Prog{ .len = prog.len, .filter = &prog };
    var sp: [2]sys.fd_t = undefined;
    sys.socketpair(sys.AF_UNIX, sys.SOCK_SEQPACKET | sys.SOCK_CLOEXEC, 0, &sp) catch {
        p.seccomp_notif_continue_detail = "socketpair failed";
        return;
    };
    const parent_pid = sys.getpid();
    const pid = sys.fork() catch {
        sys.close(sp[0]);
        sys.close(sp[1]);
        p.seccomp_notif_continue_detail = "fork failed";
        return;
    };
    if (pid == 0) {
        sys.close(sp[0]);
        sys.prctl(sys.PR_SET_NO_NEW_PRIVS, 1) catch sys.exit(2);
        const l = sys.seccomp(sys.SECCOMP_SET_MODE_FILTER, sys.SECCOMP_FILTER_FLAG_NEW_LISTENER, @intFromPtr(&fprog)) catch sys.exit(3);
        sys.sendFd(sp[1], @intCast(l)) catch sys.exit(4);
        sys.close(@intCast(l));
        const pp: i32 = @intCast(std.os.linux.syscall0(.getppid));
        sys.exit(if (pp == parent_pid) 0 else 1);
    }
    sys.close(sp[1]);
    defer sys.close(sp[0]);
    var info: sys.SigInfo = undefined;
    const listener = sys.recvFd(sp[0]) catch {
        sys.waitid(sys.P_PID, pid, &info, sys.WEXITED) catch {};
        p.seccomp_notif_continue = .no;
        p.seccomp_notif_continue_detail = "child could not install a listener filter";
        return;
    };
    defer sys.close(listener);
    var n = std.mem.zeroes(sys.SeccompNotif);
    if (sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_RECV, @intFromPtr(&n))) |_| {
        var resp = sys.SeccompNotifResp{ .id = n.id, .val = 0, .err = 0, .flags = sys.SECCOMP_USER_NOTIF_FLAG_CONTINUE };
        if (sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_SEND, @intFromPtr(&resp))) |_| {} else |_| {
            // No CONTINUE support: answer with a fake value so the child exits.
            resp = .{ .id = n.id, .val = -1, .err = 0, .flags = 0 };
            _ = sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_SEND, @intFromPtr(&resp)) catch {};
        }
    } else |_| {}
    sys.waitid(sys.P_PID, pid, &info, sys.WEXITED) catch {};
    if (info.code == sys.CLD_EXITED and info.status == 0) {
        p.seccomp_notif_continue = .yes;
    } else {
        p.seccomp_notif_continue = .no;
        p.seccomp_notif_continue_detail = "CONTINUE response rejected";
    }
}

/// clone3(CLONE_INTO_CGROUP) into a scratch cgroup; needs root.
fn probeCloneIntoCgroup(p: *Probe) void {
    if (!p.cap_sys_admin) {
        p.clone_into_cgroup = .unknown;
        p.clone_into_cgroup_detail = "needs root to test";
        return;
    }
    sys.mkdirat(sys.AT_FDCWD, "/sys/fs/cgroup/hostgraph", 0o755) catch {
        if (sys.last_errno != sys.EEXIST) {
            p.clone_into_cgroup_detail = "cannot create /sys/fs/cgroup/hostgraph";
            return;
        }
    };
    var buf: [96]u8 = undefined;
    const path = sys.bufPrintZ(&buf, "/sys/fs/cgroup/hostgraph/probe-{d}", .{sys.getpid()});
    sys.mkdirat(sys.AT_FDCWD, path, 0o755) catch {
        p.clone_into_cgroup_detail = "cannot create a probe cgroup";
        return;
    };
    defer sys.unlinkat(sys.AT_FDCWD, path, sys.AT_REMOVEDIR) catch {};
    const cg = sys.open(path, sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(cg);
    var args = sys.CloneArgs{ .flags = sys.CLONE_INTO_CGROUP, .exit_signal = sys.SIGCHLD, .cgroup = @intCast(cg) };
    const pid = sys.clone3(&args) catch {
        p.clone_into_cgroup = if (sys.last_errno == sys.ENOSYS or sys.last_errno == sys.EINVAL or sys.last_errno == sys.E2BIG) .no else .unknown;
        p.clone_into_cgroup_detail = "clone3 failed";
        return;
    };
    if (pid == 0) sys.exit(0);
    var info: sys.SigInfo = undefined;
    sys.waitid(sys.P_PID, pid, &info, sys.WEXITED) catch {};
    p.clone_into_cgroup = .yes;
}

pub fn writeJson(p: *const Probe, w: *json.W) !void {
    try w.beginObject();
    try w.fieldStr("kernel", p.kernelStr());
    try w.fieldBool("seccomp_user_notif", p.seccomp_user_notif);
    try w.fieldStr("seccomp_notif_continue", @tagName(p.seccomp_notif_continue));
    try w.fieldBool("openat2", p.openat2);
    try w.fieldBool("cgroup_v2", p.cgroup_v2);
    try w.fieldStr("clone_into_cgroup", @tagName(p.clone_into_cgroup));
    try w.fieldInt("landlock_abi", p.landlock_abi);
    try w.fieldStr("landlock_state", p.landlock_state);
    try w.fieldStr("landlock_state_dir_protection", @import("landlock.zig").decisionText(p.landlock_abi));
    try w.fieldStr("lsm", p.lsmStr());
    try w.fieldBool("bpf_lsm", p.bpf_lsm);
    try w.fieldStr("lockdown", p.lockdownStr());
    try w.fieldBool("fchmodat2", p.fchmodat2);
    try w.fieldBool("setxattrat", p.setxattrat);
    try w.fieldBool("file_setattr", p.file_setattr);
    try w.fieldBool("pidfd_open", p.pidfd_open);
    try w.fieldBool("cap_sys_admin", p.cap_sys_admin);
    try w.endObject();
}

pub fn printHuman(p: *const Probe) void {
    const yn = struct {
        fn f(b: bool) []const u8 {
            return if (b) "yes" else "no";
        }
    }.f;
    var out: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&out,
        \\kernel                     {s}
        \\seccomp user notification  {s}
        \\  FLAG_CONTINUE            {s} {s}
        \\openat2                    {s}
        \\cgroup v2                  {s}
        \\clone3 CLONE_INTO_CGROUP   {s} {s}
        \\landlock                   ABI {d} ({s})
        \\  state dir protection     {s}
        \\lsm list                   {s}
        \\bpf lsm                    {s}
        \\lockdown                   {s}
        \\fchmodat2 (6.6)            {s}
        \\setxattrat (6.13)          {s}
        \\file_setattr (6.17)        {s}
        \\pidfd_open                 {s}
        \\CAP_SYS_ADMIN              {s}
        \\
    , .{
        p.kernelStr(),
        yn(p.seccomp_user_notif),
        @tagName(p.seccomp_notif_continue),
        p.seccomp_notif_continue_detail,
        yn(p.openat2),
        yn(p.cgroup_v2),
        @tagName(p.clone_into_cgroup),
        p.clone_into_cgroup_detail,
        p.landlock_abi,
        p.landlock_state,
        @import("landlock.zig").decisionText(p.landlock_abi),
        p.lsmStr(),
        yn(p.bpf_lsm),
        p.lockdownStr(),
        yn(p.fchmodat2),
        yn(p.setxattrat),
        yn(p.file_setattr),
        yn(p.pidfd_open),
        yn(p.cap_sys_admin),
    }) catch out[0..0];
    _ = sys.write(1, s) catch {};
}
