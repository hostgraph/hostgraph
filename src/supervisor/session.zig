//! `hostgraph trace` and `hostgraph begin`: run one process tree (a command,
//! or an interactive shell) under the seccomp supervisor.
//!
//! Sequence:
//!   1. Note writable inherited fds (before we open anything ourselves).
//!   2. Probe the kernel; refuse to run without the required features.
//!   3. Create the transaction dir and the session cgroup.
//!   4. Block SIGCHLD and SIGHUP, become child subreaper, clone3(CLONE_INTO_CGROUP).
//!   5. Child: put the caller's signal mask back, set NO_NEW_PRIVS only if we
//!      lack CAP_SYS_ADMIN, install the filter with NEW_LISTENER, send the
//!      listener fd over SCM_RIGHTS, close it, execve. Between the filter and
//!      execve the child makes no filtered syscall except execve itself.
//!   6. Parent: ignore SIGINT/QUIT/TSTP/TTIN/TTOU/PIPE (after clone, so the
//!      child never inherits them), receive the listener, run the loop until
//!      the root process has exited and the cgroup is empty. A SIGHUP is
//!      passed on to the root, unless it was ignored at our start (nohup).
//!
//! The loop also serves the control socket (control.zig): checkpoints, `end`,
//! and the bash step hooks of `begin` sessions (shellrc.zig).
//!
//! The notification loop is single-threaded: a slow copy (a large file)
//! stalls every process of the session that makes a filtered syscall at the
//! same time. Documented in docs/notes.md.

/// meta.json `rollback_data`: bump when the data rollback relies on changes
/// incompatibly (docs/events.md → meta.json). 2: directory times
/// (`parent_before`), the coarse clock's resolution.
pub const ROLLBACK_DATA = 2;

const std = @import("std");
const view = @import("../cmd/view.zig");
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
const rollback_cmd = @import("../cmd/rollback.zig");
const pkgend = @import("../pkg/end.zig");
const units = @import("../units/systemd.zig");
const sysctl = @import("../sysctl/sysctl.zig");
const netsnap = @import("../net/snapshot.zig");
const zone = @import("../risk/zone.zig");
const netlisten = @import("../net/listener.zig");
const netend = @import("../net/end.zig");
const control = @import("control.zig");
const shellrc = @import("shellrc.zig");
const procs_mod = @import("procs.zig");
const userinfo = @import("../userinfo.zig");
const fsmap = @import("../tx/fsmap.zig");
const leftovers_mod = @import("../rollback/leftovers.zig");
const capmeta = @import("../capture/meta.zig");
const arming = @import("../try/arming.zig");
const tryarm = @import("../try/arm.zig");

pub const VERSION = @import("../version.zig").version;

pub const Kind = enum { trace, shell };

pub const Shell = struct {
    /// Canonical path of $SHELL (symlinks resolved).
    path: [:0]const u8,
    kind: shellrc.Kind,
};

pub const Options = struct {
    kind: Kind = .trace,
    /// `begin`: the session shell. argv is built by run().
    shell: ?Shell = null,
    /// Canonical path of this binary (bash step hooks call it).
    self_exe: []const u8 = "",
    state_dir: []const u8,
    max_copy_size: u64,
    fsync_policy: capture.FsyncPolicy = .group,
    /// Group-commit interval for events that need not be synced first.
    fsync_interval_ms: u32 = 50,
    /// Experimental: Landlock ruleset protecting the state dir (ABI >= 2).
    landlock: bool = false,
    /// `trace`: the command. Empty for `begin`.
    argv: []const [*:0]const u8 = &.{},
    /// Risk zones (canonical directories; `--risk-zone`, default /etc,
    /// none with `--risk-zone none`): pre-copied at start, rescanned at
    /// checkpoints and at the end (phase 2 step 14, src/risk/zone.zig).
    risk_zones: []const []const u8 = &.{zone.DEFAULT},
    envp: [*:null]const ?[*:0]const u8,
    /// `hostgraph try` (phase 3 step 5): armed before the command starts
    /// (try/arming.zig); meta.json `kind: "try"`.
    try_: ?arming.Opts = null,
    /// Test only (`--test-apt-config FILE`): APT_CONFIG for session end's
    /// `apt-get download` (a private source list: a mirror that hangs).
    test_apt_config: ?[]const u8 = null,
    /// Test only (`--test-hang-end`): session end hangs before its
    /// `final` events, or after them and before `finished`.
    test_hang_end: HangEnd = .none,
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
    argv: []const [*:0]const u8,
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
    end_reason: ?[]const u8 = null,
    checkpoints: u32 = 0,
    user: User = .{},
    boot_id: []const u8 = "",
    /// Devices named by event ids (capture.Handler.devs), mapped to
    /// filesystems in meta.json, rewritten when a new one appears.
    devs: ?*const std.AutoHashMapUnmanaged(u64, capture.DevSeen) = null,
    /// `packages` (src/pkg/end.zig), raw JSON, once the session ended.
    packages_json: ?[]const u8 = null,
    /// Why a systemd snapshot is missing (src/units/systemd.zig), if one is.
    systemd_before: ?[]const u8 = null,
    systemd_after: ?[]const u8 = null,
    systemd_taken: bool = false,
    /// The risk-zone pre-copy (meta.json `risk_zone`), once loaded.
    risk: ?*const zone.Manifest = null,
    /// Why a sysctl snapshot is missing (src/sysctl/sysctl.zig), if one is.
    sysctl_before: ?[]const u8 = null,
    sysctl_after: ?[]const u8 = null,
    /// Network snapshots (src/net/snapshot.zig): per part "saved" or why
    /// not; null when not taken (yet).
    net_before: ?netsnap.Result = null,
    net_after: ?netsnap.Result = null,

    fn write(m: *const Meta, gpa: std.mem.Allocator) void {
        _ = m.writeChecked(gpa);
    }

    /// false: meta.json was not written (said on stderr).
    fn writeChecked(m: *const Meta, gpa: std.mem.Allocator) bool {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        m.encode(&buf, gpa) catch return false;
        m.tx.writeMeta(buf.items) catch {
            sys.stderrPrint("hostgraph: cannot write meta.json (errno {d})\n", .{sys.last_errno});
            return false;
        };
        return true;
    }

    fn encode(m: *const Meta, buf: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
        var w = json.W{ .buf = buf, .gpa = gpa };
        var tb: [24]u8 = undefined;
        try w.beginObject();
        try w.fieldInt("v", 1);
        try w.fieldStr("txid", m.tx.id);
        try w.fieldStr("mode", "transact"); // every supervised session saves originals
        // Version of the data rollback needs (identities, full metadata,
        // `final` events, capture intervals; docs/events.md). Transactions
        // without it predate that data: rollback refuses them.
        try w.fieldInt("rollback_data", ROLLBACK_DATA);
        // File timestamps come from this clock: rollback of a crashed
        // session sizes its ctime window by it, whatever kernel runs then.
        try w.key("clock");
        try w.beginObject();
        try w.fieldInt("coarse_res_ns", sys.coarseResolutionNs());
        try w.endObject();
        try w.fieldStr("kind", if (m.opts.try_ != null) "try" else @tagName(m.opts.kind));
        try w.fieldStr("status", m.status);
        try w.key("command");
        try w.beginArray();
        for (m.argv) |a| try w.str(std.mem.span(a));
        try w.endArray();
        if (m.opts.shell) |sh| try w.fieldStr("shell", sh.path) else try w.fieldNull("shell");
        try w.fieldStr("start", json.formatTs(&tb, m.start.sec, m.start.nsec));
        if (m.end) |e| try w.fieldStr("end", json.formatTs(&tb, e.sec, e.nsec)) else try w.fieldNull("end");
        if (m.exit_code) |c| try w.fieldInt("exit_code", c) else try w.fieldNull("exit_code");
        try w.fieldOptStr("end_reason", m.end_reason);
        try w.fieldInt("checkpoints", m.checkpoints);
        try w.key("user");
        try w.beginObject();
        try w.fieldInt("uid", m.user.uid);
        try w.fieldOptStr("name", m.user.name);
        if (m.user.login_uid) |u| try w.fieldInt("login_uid", u) else try w.fieldNull("login_uid");
        try w.fieldOptStr("login_name", m.user.login_name);
        try w.fieldOptStr("sudo_user", m.user.sudo_user);
        try w.endObject();
        try w.key("host");
        try w.beginObject();
        try w.fieldStr("hostname", m.hostname);
        try w.fieldStr("os", m.os);
        try w.fieldStr("kernel", m.probe.kernelStr());
        try w.fieldStr("boot_id", m.boot_id);
        try w.endObject();
        if (m.devs) |d| {
            var devs: std.ArrayList(fsmap.Dev) = .empty;
            defer devs.deinit(gpa);
            var it = d.iterator();
            while (it.next()) |e| try devs.append(gpa, .{ .dev = e.key_ptr.*, .path = e.value_ptr.path, .subvol_id = e.value_ptr.subvol_id });
            try fsmap.write(&w, gpa, devs.items);
        }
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
        if (m.risk) |r| {
            // Per zone: the pre-copy's summary, or why there is none.
            try w.key("risk_zone");
            try w.beginArray();
            for (r.summaries) |sm| {
                if (sm.raw) |v| {
                    try w.value(v);
                } else {
                    try w.beginObject();
                    try w.fieldStr("zone", sm.zone);
                    try w.fieldStr("error", sm.err orelse "unknown");
                    try w.endObject();
                }
            }
            try w.endArray();
        }
        if (m.systemd_taken) {
            // Unit snapshots: "saved", or why not.
            try w.key("systemd");
            try w.beginObject();
            try w.fieldStr("before", m.systemd_before orelse "saved");
            if (m.end != null) try w.fieldStr("after", m.systemd_after orelse "saved");
            try w.endObject();
            try w.key("sysctl");
            try w.beginObject();
            try w.fieldStr("before", m.sysctl_before orelse "saved");
            if (m.end != null) try w.fieldStr("after", m.sysctl_after orelse "saved");
            try w.endObject();
            try w.key("net");
            try w.beginObject();
            if (sys.netnsCookie()) |c| try w.fieldInt("netns_cookie", c);
            inline for (.{ "before", "after" }) |k| if (@field(m, "net_" ++ k)) |r| {
                try w.key(k);
                try w.beginObject();
                if (r.err) |e| try w.fieldStr("error", e);
                for (netsnap.parts, 0..) |pt, i| try w.fieldStr(pt.file, r.status[i]);
                try w.endObject();
            };
            try w.endObject();
        }
        if (m.packages_json) |pj| {
            try w.key("packages");
            try w.rawValue(pj);
        }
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

/// Who started the session (see userinfo.zig).
const User = struct {
    uid: u32 = 0,
    name: ?[]const u8 = null,
    login_uid: ?u32 = null,
    login_name: ?[]const u8 = null,
    sudo_user: ?[]const u8 = null,
};

fn readUser(gpa: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8) User {
    var u = User{ .uid = sys.geteuid() };
    var lb: [32]u8 = undefined;
    if (sys.readFile("/proc/self/loginuid", &lb)) |b| u.login_uid = userinfo.parseLoginUid(b) else |_| {}
    const pw = gpa.alloc(u8, 1 << 20) catch return u;
    if (sys.readFile("/etc/passwd", pw)) |b| {
        u.name = userinfo.nameForUid(b, u.uid);
        if (u.login_uid) |l| u.login_name = userinfo.nameForUid(b, l);
    } else |_| {}
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        if (std.mem.startsWith(u8, s, "SUDO_USER=") and s.len > "SUDO_USER=".len) u.sudo_user = s["SUDO_USER=".len..];
    }
    return u;
}

pub fn readOsName(buf: []u8) []const u8 {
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

/// Environment of the session: the caller's, plus HOSTGRAPH_TX (and PS1 for a
/// POSIX sh, which has no rcfile). Built before clone: the child must not
/// allocate.
fn sessionEnv(gpa: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8, txid: []const u8, ps1: ?[]const u8) ![*:null]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const v = std.mem.span(e);
        if (std.mem.startsWith(u8, v, "HOSTGRAPH_TX=")) continue;
        if (ps1 != null and std.mem.startsWith(u8, v, "PS1=")) continue;
        try list.append(gpa, e);
    }
    try list.append(gpa, (try std.fmt.allocPrintSentinel(gpa, "HOSTGRAPH_TX={s}", .{txid}, 0)).ptr);
    if (ps1) |p| try list.append(gpa, (try std.fmt.allocPrintSentinel(gpa, "PS1={s}", .{p}, 0)).ptr);
    const out = try gpa.allocSentinel(?[*:0]const u8, list.items.len, null);
    @memcpy(out, list.items);
    return out.ptr;
}

/// Control requests from inside the session (control.zig).
const Ctl = struct {
    gpa: std.mem.Allocator,
    kind: Kind,
    handler: *capture.Handler,
    procs: *Procs,
    meta: *Meta,
    root_pid: i32 = 0,
    end_requested: bool = false,
    /// When SIGKILL follows the hangup (monoMs): a shell may ignore it.
    kill_at: ?i64 = null,
    /// History number of the last typed line (bash hooks); a repeat means
    /// the line did not reach history.
    last_hist: ?u64 = null,

    fn baseEvent(ctl: *Ctl, op: event.Op, pid: i32, step: u32, chain_buf: *[64][]const u8) event.Event {
        return .{
            .step = step,
            .pid = pid,
            .chain = ctl.procs.chain(pid, chain_buf),
            .op = op,
            .path = null,
        };
    }

    pub fn handleRequest(ctl: *Ctl, peer: i32, req: control.Request, out: []u8) control.Server.Reply {
        var cb: [64][]const u8 = undefined;
        switch (req) {
            .checkpoint => |label| {
                if (label.len == 0) return .{ .text = "err the label is empty" };
                if (label.len > control.MAX_LABEL) return .{ .text = "err the label is longer than 256 bytes" };
                // Units at the checkpoint (`rollback --to N` goes back to
                // them), before the rescan: its rule (b) asks which units
                // are up now.
                var unb: [40]u8 = undefined;
                const units_name = sys.bufPrintZ(&unb, "systemd-cp-{d}.txt", .{ctl.meta.checkpoints + 1});
                var units_ok = false;
                if (ctl.meta.systemd_before == null) {
                    if (snapshotUnits(ctl.gpa, ctl.meta.tx, ctl.handler.stats, units_name)) |why|
                        sys.stderrPrint("hostgraph: checkpoint {d}: no unit snapshot ({s})\n", .{ ctl.meta.checkpoints + 1, why })
                    else
                        units_ok = true;
                }
                // Changes outside the session (risk zone, directories it
                // created) up to now belong before the checkpoint
                // (`rollback --to N` keeps them).
                ctl.handler.units_snapshot = if (units_ok) units_name else null;
                ctl.handler.riskRescan("checkpoint");
                ctl.handler.units_snapshot = null;
                var ev = ctl.baseEvent(.checkpoint, peer, ctl.procs.stepOf(peer), &cb);
                ev.n = ctl.meta.checkpoints + 1;
                ev.label = label;
                const seq = ctl.handler.emit(ev, true) catch return .{ .text = "err cannot write the event log" };
                ctl.meta.checkpoints += 1;
                // A new capture interval, and the files held open for
                // writing right now (synced before the reply).
                capture.checkpointCapture(ctl.handler);
                // Network state at the checkpoint.
                if (ctl.meta.net_before) |b| if (b.err == null) {
                    var tb: [24]u8 = undefined;
                    const tag = std.fmt.bufPrint(&tb, "cp-{d}", .{ctl.meta.checkpoints}) catch "cp";
                    const r = snapshotNet(ctl.gpa, ctl.meta.tx, ctl.handler.stats, tag);
                    if (r.err) |why| sys.stderrPrint("hostgraph: checkpoint {d}: no network snapshot ({s})\n", .{ ctl.meta.checkpoints, why });
                };
                // Kernel parameters at the checkpoint, likewise.
                if (ctl.meta.sysctl_before == null) {
                    var nb: [40]u8 = undefined;
                    const name = sys.bufPrintZ(&nb, "sysctl-cp-{d}.txt", .{ctl.meta.checkpoints});
                    if (snapshotSysctl(ctl.gpa, ctl.meta.tx, ctl.handler.stats, name)) |why|
                        sys.stderrPrint("hostgraph: checkpoint {d}: no sysctl snapshot ({s})\n", .{ ctl.meta.checkpoints, why });
                }
                return .{ .text = std.fmt.bufPrint(out, "ok {d} {d}", .{ ctl.meta.checkpoints, seq }) catch "ok" };
            },
            .end => {
                if (ctl.kind != .shell) return .{ .text = "err 'hostgraph end' ends shell sessions (hostgraph begin); this session runs one command" };
                ctl.end_requested = true;
                return .{ .text = "ok", .wait_for_close = true };
            },
            .step_start => |st| {
                if (ctl.kind != .shell) return .{ .text = "err not a shell session" };
                const key = capture.readStartKey(peer) orelse return .{ .text = "err cannot read the caller's start time" };
                const open = ctl.procs.currentLineStep();
                if (open != 0) {
                    // The end hook did not run (removed): close the open line.
                    _ = ctl.handler.emit(ctl.baseEvent(.step_end, peer, open, &cb), false) catch {};
                }
                const step = ctl.procs.startLine(key) catch return .{ .text = "err out of memory" };
                var ev = ctl.baseEvent(.step, peer, step, &cb);
                const repeated = if (ctl.last_hist) |h| h == st.hist else false;
                ctl.last_hist = st.hist;
                if (!repeated) {
                    ev.line = st.line[0..@min(st.line.len, control.MAX_LINE)];
                    ev.line_truncated = st.line.len > control.MAX_LINE;
                }
                _ = ctl.handler.emit(ev, false) catch return .{ .text = "err cannot write the event log" };
                return .{ .text = std.fmt.bufPrint(out, "ok {d}", .{step}) catch "ok" };
            },
            .step_end => |hist| {
                // The history number after the line (also sent before the
                // first prompt): the next line is "not in history" if it
                // leaves it unchanged. Without it, a first line kept out of
                // history would be labeled with the last line of HISTFILE.
                if (hist) |h| ctl.last_hist = h;
                const key = capture.readStartKey(peer) orelse return .{ .text = "ok" };
                const step = ctl.procs.endLine(key) orelse return .{ .text = "ok" };
                _ = ctl.handler.emit(ctl.baseEvent(.step_end, peer, step, &cb), false) catch {};
                return .{ .text = "ok" };
            },
        }
    }

    pub fn endConfirmed(ctl: *Ctl) void {
        // The `hostgraph end` client has gone: hang up the session shell.
        sys.kill(ctl.root_pid, sys.SIGHUP) catch {};
        if (ctl.kill_at == null) ctl.kill_at = monoMs() + 10_000;
    }
};

/// stdin is a terminal that has been hung up (lost SSH, closed pty).
fn ttyHungUp() bool {
    var p = [_]sys.pollfd{.{ .fd = 0, .events = sys.POLLIN, .revents = 0 }};
    _ = sys.poll(&p, 0) catch return false;
    return p[0].revents & sys.POLLHUP != 0;
}

pub fn run(gpa: std.mem.Allocator, opts: Options) u8 {
    @import("../cmd/view.zig").map_logs = false;
    var inherited: [32]InheritedFd = undefined;
    const n_inherited = scanInheritedFds(&inherited);

    var probe = probe_mod.Probe{};
    probe_mod.run(&probe);
    if (probe.missingRequirement()) |what| {
        sys.stderrPrint("hostgraph: missing: {s}; run `hostgraph probe` for details\n", .{what});
        return EXIT_INTERNAL;
    }
    if (!probe.cap_sys_admin) {
        sys.stderrPrint("hostgraph: must run as root for now (cgroup creation and capture need it)\n", .{});
        return EXIT_INTERNAL;
    }

    var exe_buf: [4096]u8 = undefined;
    const exe: [:0]const u8 = if (opts.shell) |sh| sh.path else findInPath(std.mem.span(opts.argv[0]), opts.envp, &exe_buf) orelse {
        sys.stderrPrint("hostgraph: {s}: command not found\n", .{std.mem.span(opts.argv[0])});
        return 127;
    };

    var tx = Tx{};
    sys.state_dir = opts.state_dir;
    // Hidden until its first meta.json (a `try`'s says `arming`).
    tx.createStaged(opts.state_dir) catch {
        sys.stderrPrint("hostgraph: cannot create transaction directory under {s} (errno {d})\n", .{ opts.state_dir, sys.last_errno });
        return EXIT_INTERNAL;
    };

    if (!sys.makeReserve()) {
        const tr = opts.try_ != null;
        sys.stderrPrint("hostgraph: {s}no room for {s}/reserve, 64 MiB for hostgraph's own records when the disk is full (errno {d}){s}\n", .{ if (tr) "try: " else "", opts.state_dir, sys.last_errno, if (tr) "; nothing was run" else ": going on without; make room, or a full disk may prevent the rollback" });
        if (tr) return 2;
    }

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

    // Session argv and environment.
    const short_id = control.shortId(tx.id);
    var marker_buf: [64]u8 = undefined;
    const stdin_tty = sys.isatty(0);
    var argv: []const [*:0]const u8 = opts.argv;
    var ps1: ?[]const u8 = null;
    var bash_hooks = false;
    if (opts.shell) |sh| {
        var list: std.ArrayList([*:0]const u8) = .empty;
        const base = @import("../capture/pathutil.zig").basename(sh.path);
        list.append(gpa, (gpa.dupeSentinel(u8, base, 0) catch return EXIT_INTERNAL).ptr) catch return EXIT_INTERNAL;
        switch (sh.kind) {
            .bash => if (stdin_tty) {
                const rc = shellrc.bashRc(gpa, tx.id, short_id, opts.self_exe) catch return EXIT_INTERNAL;
                tx.writeFile("shellrc", rc) catch {
                    sys.stderrPrint("hostgraph: cannot write {s}/shellrc (errno {d})\n", .{ tx.dir, sys.last_errno });
                    return EXIT_INTERNAL;
                };
                const rcpath = std.fmt.allocPrintSentinel(gpa, "{s}/shellrc", .{tx.dir}, 0) catch return EXIT_INTERNAL;
                list.appendSlice(gpa, &.{ "--rcfile", rcpath.ptr, "-i" }) catch return EXIT_INTERNAL;
                bash_hooks = true;
            },
            .posix_sh => if (stdin_tty) {
                const m = shellrc.marker(&marker_buf, short_id);
                ps1 = std.fmt.allocPrint(gpa, "{s}# ", .{m}) catch return EXIT_INTERNAL;
                list.append(gpa, "-i") catch return EXIT_INTERNAL;
            },
            .other => {},
        }
        argv = list.items;
    }
    const envp = sessionEnv(gpa, opts.envp, tx.id, ps1) catch return EXIT_INTERNAL;

    var server = control.Server.listen(tx.id) catch {
        sys.stderrPrint("hostgraph: cannot create the control socket @hostgraph/{s} (errno {d})\n", .{ tx.id, sys.last_errno });
        return EXIT_INTERNAL;
    };
    defer server.close();

    var stats = Stats{};
    var writer = Writer{ .fd = tx.eventsfd, .gpa = gpa, .stats = &stats };
    // 1 MiB: originals up to this size are hashed before anything is written
    // (a duplicate costs no write and no fsync).
    const copybuf = gpa.alloc(u8, 1024 * 1024) catch return EXIT_INTERNAL;
    var store = undo.Store{ .gpa = gpa, .dirfd = tx.undofd, .max_copy_size = opts.max_copy_size, .stats = &stats, .buf = copybuf };
    const self_pid = sys.getpid();

    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var os_buf: [128]u8 = undefined;
    var meta = Meta{
        .tx = &tx,
        .opts = &opts,
        .argv = argv,
        .probe = &probe,
        .start = sys.clockRealtime(),
        .nnp = !probe.cap_sys_admin,
        .cgroup = cg_path,
        .supervisor_pid = self_pid,
        .stats = &stats,
        .hostname = std.mem.sliceTo(&uts.nodename, 0),
        .os = readOsName(&os_buf),
        .state_canon = state_canon,
        .user = readUser(gpa, opts.envp),
        .boot_id = sys.bootId(),
    };
    if (ruleset) |r| {
        meta.landlock_rules = r.rules;
        meta.landlock_build_ns = r.build_ns;
    }
    // `try`: armed before anything in the session can run (the marker is
    // the write-ahead rule of `try`); without a watcher nothing runs.
    // Before the snapshots and the risk-zone pre-copy: the units arming
    // installs and starts are part of the state before the session.
    if (opts.try_) |to| {
        // meta.json first (`arming`), then try.jsonl and the marker: no
        // reader meets a `try` without its meta.json (the directory is
        // hidden until this write, Tx.createStaged).
        meta.status = "arming";
        if (!meta.writeChecked(gpa)) {
            sys.stderrPrint("hostgraph: try: not armed, nothing was run\n", .{});
            _ = sys.unlinkat(sys.AT_FDCWD, cg_path, sys.AT_REMOVEDIR) catch {};
            return EXIT_INTERNAL;
        }
        meta.status = "running";
        const ar = arming.armSession(gpa, to, tx.id, tx.dir, opts.state_dir) orelse {
            meta.status = "aborted";
            meta.end = sys.clockRealtime();
            meta.write(gpa);
            _ = sys.unlinkat(sys.AT_FDCWD, cg_path, sys.AT_REMOVEDIR) catch {};
            return 2;
        };
        var db: [32]u8 = undefined;
        sys.stderrPrint("hostgraph: try {s}: rolled back unless confirmed within {s} of {s} (hostgraph confirm {s}, from a new SSH login)\n", .{
            short_id, tryarm.fmtDur(&db, to.confirm_ms), if (to.shell) "the shell's exit or a lost connection" else "the command's end or a lost connection", short_id,
        });
        if (to.login == null)
            sys.stderrPrint("hostgraph: try: no SSH login above this process (tmux, screen, a console): no keepalive or unacked-output signal\n", .{})
        else if (ar.keepalive_set)
            sys.stderrPrint("hostgraph: try: a lost connection is seen by keepalive probes on the login socket ({s}) and by unacked output\n", .{to.login_peer})
        else if (!to.keepalive)
            sys.stderrPrint("hostgraph: try: --no-keepalive: a lost connection is seen by unacked output and the idle limit only\n", .{})
        else
            sys.stderrPrint("hostgraph: try: keepalive refused on the login socket (errno {d}): a lost connection is seen by unacked output and the idle limit only\n", .{ar.keepalive_errno});
        if (to.shell) {
            var ib: [32]u8 = undefined;
            sys.stderrPrint("hostgraph: try: idle limit {s} at the prompt\n", .{tryarm.fmtDur(&ib, to.idle_ms)});
        }
        if (to.max_ms > 0) {
            var mb: [32]u8 = undefined;
            sys.stderrPrint("hostgraph: try: maximum duration {s}\n", .{tryarm.fmtDur(&mb, to.max_ms)});
        } else if (to.shell and !ar.keepalive_set) {
            var mb: [32]u8 = undefined;
            sys.stderrPrint("hostgraph: try: maximum duration {s} (no keepalive signal)\n", .{tryarm.fmtDur(&mb, arming.SHELL_MAX_FALLBACK_MS)});
        }
    }

    // The risk-zone pre-copy runs in a child meanwhile (src/risk/zone.zig):
    // it is durable before the session starts; a failure is recorded,
    // never fatal.
    const risk_start = zone.nowTime();
    var riskfd: sys.fd_t = -1;
    var risk_pid: i32 = -1;
    if (opts.risk_zones.len > 0) {
        if (sys.mkdirat(tx.dirfd, zone.DIR, 0o700)) |_| {} else |_| {}
        riskfd = sys.openat(tx.dirfd, zone.DIR, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch -1;
        if (riskfd >= 0) {
            sys.fsync(tx.dirfd) catch {};
            risk_pid = sys.fork() catch -1;
            if (risk_pid == 0) {
                var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                for (opts.risk_zones, 0..) |z, i| zone.precopy(ar.allocator(), riskfd, i, z, state_canon);
                sys.exit(0);
            }
            if (risk_pid < 0) {
                // No child: the same work, in turn.
                var ar = std.heap.ArenaAllocator.init(gpa);
                defer ar.deinit();
                for (opts.risk_zones, 0..) |z, i| zone.precopy(ar.allocator(), riskfd, i, z, state_canon);
            }
        }
    }
    // Units before the session (active state, enablement links): durable
    // before the session runs; its absence is recorded, never fatal.
    meta.systemd_taken = true;
    meta.systemd_before = snapshotUnits(gpa, &tx, &stats, "systemd-before.txt");
    // Kernel parameters (/proc/sys), for changes outside the tree (D6).
    meta.sysctl_before = snapshotSysctl(gpa, &tx, &stats, "sysctl-before.txt");
    // Network state (firewall, routes, links), for rollback (step 13). The
    // nf_tables listener first: a commit between the two is then seen.
    var netl = netlisten.Listener{ .gpa = gpa };
    defer netl.deinit();
    netl.start();
    meta.net_before = snapshotNet(gpa, &tx, &stats, "before");
    const mono = @import("../tx/stats.zig").monoNs;
    if (risk_pid > 0) {
        const tw = mono();
        var info = std.mem.zeroes(sys.SigInfo);
        sys.waitid(sys.P_PID, risk_pid, &info, sys.WEXITED) catch {};
        stats.risk_wait_ns += mono() - tw;
    }
    var risk_manifest: ?zone.Manifest = null;
    defer if (risk_manifest) |*rm| rm.deinit();
    if (riskfd >= 0) {
        const tl = mono();
        risk_manifest = zone.load(gpa, riskfd, opts.risk_zones, risk_start, state_canon);
        stats.risk_load_ns += mono() - tl;
        meta.risk = &risk_manifest.?;
        for (risk_manifest.?.summaries) |sm| if (sm.err) |e|
            sys.stderrPrint("hostgraph: risk zone {s}: no pre-copy ({s}); changes made there outside the session have no original\n", .{ sm.zone, e });
    } else if (opts.risk_zones.len > 0) sys.stderrPrint("hostgraph: risk zone: cannot create {s}/risk (errno {d}); no pre-copy\n", .{ tx.dir, sys.last_errno });
    var windows = zone.Windows{ .gpa = gpa };
    meta.write(gpa);

    // Writable inherited fds: writes through them are never seen.
    for (inherited[0..n_inherited]) |*f| {
        const reason = std.fmt.allocPrint(gpa, "inherited writable fd {d}: writes through it are not seen", .{f.fd}) catch "inherited writable fd";
        stats.uncaptured += 1;
        _ = writer.append(.{
            .step = 0,
            .pid = self_pid,
            .chain = &.{},
            .op = .uncaptured,
            .path = f.path[0..f.path_len],
            .for_op = .write,
            .flags = f.flags,
            .reason = reason,
            .id = capmeta.idOf(&f.stx, null),
            .before = capmeta.before(&f.stx),
        }, true) catch {};
    }

    // Child argv/envp arrays (built before clone: the child must not allocate).
    const argv_arr = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return EXIT_INTERNAL;
    for (argv, 0..) |a, i| argv_arr[i] = a;

    if (opts.kind == .shell) {
        sys.stderrPrint("hostgraph: session {s} started (short id {s}).\nhostgraph: 'exit' or 'hostgraph end' finishes it.\n", .{ tx.id, short_id });
        if (opts.shell.?.kind == .other)
            sys.stderrPrint("hostgraph: no prompt marker for {s} (bash and sh have one); $HOSTGRAPH_TX holds the txid.\n", .{opts.shell.?.path});
    }

    var sp: [2]sys.fd_t = undefined;
    sys.socketpair(sys.AF_UNIX, sys.SOCK_SEQPACKET | sys.SOCK_CLOEXEC, 0, &sp) catch return EXIT_INTERNAL;

    // Read from the signalfd. A hangup belongs to the session (sudo-rs sends it
    // to us alone); under nohup it stays ignored. The child gets `mask` back.
    const hup = if (sys.isIgnored(sys.SIGHUP)) 0 else sys.sigmask(sys.SIGHUP);
    const sigs = sys.sigmask(sys.SIGCHLD) | hup;
    var mask: u64 = 0;
    sys.sigprocmask(sys.SIG_BLOCK, &sigs, &mask) catch return EXIT_INTERNAL;
    sys.prctl(sys.PR_SET_CHILD_SUBREAPER, 1) catch return EXIT_INTERNAL;

    var cargs = sys.CloneArgs{ .flags = sys.CLONE_INTO_CGROUP, .exit_signal = sys.SIGCHLD, .cgroup = @intCast(cgfd) };
    const pid = sys.clone3(&cargs) catch {
        sys.stderrPrint("hostgraph: clone3(CLONE_INTO_CGROUP) failed (errno {d}); run `hostgraph probe`\n", .{sys.last_errno});
        _ = sys.unlinkat(sys.AT_FDCWD, cg_path, sys.AT_REMOVEDIR) catch {};
        return EXIT_INTERNAL;
    };
    if (pid == 0) childMain(sp[1], sp[0], &mask, meta.nnp, if (ruleset) |r| r.fd else -1, exe, argv_arr.ptr, envp);
    if (ruleset) |r| sys.close(r.fd);

    // ---- parent
    sys.close(sp[1]);
    // Survive terminal signals; set only after clone so the session does not
    // inherit them.
    for ([_]u32{ sys.SIGINT, sys.SIGQUIT, sys.SIGTSTP, sys.SIGTTIN, sys.SIGTTOU, sys.SIGPIPE }) |s| sys.setSignal(s, sys.SIG_IGN) catch {};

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

    const sigfd = sys.signalfd(&sigs, sys.SFD_NONBLOCK | sys.SFD_CLOEXEC) catch return EXIT_INTERNAL;

    var procs = Procs{ .gpa = gpa, .root = pid, .supervisor = self_pid, .startup = bash_hooks };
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
        .self_exe = opts.self_exe,
        .created = .{ .gpa = gpa },
        .start = meta.start,
        .cgroup = cg_path,
        .net_hook = &netl,
        .risk = if (risk_manifest) |*rm| rm else null,
        .windows = &windows,
        .tx_dirfd = tx.dirfd,
        .clock_res_ns = @intCast(@max(sys.coarseResolutionNs(), 1)),
        .tx_id = tx.id,
    };
    // Inherited writable fds can change their files during the session:
    // their state at the end goes into `final` events too.
    for (inherited[0..n_inherited]) |*f| handler.noteInherited(f.path[0..f.path_len], capmeta.idOf(&f.stx, null));
    // The filesystem map is kept current in meta.json while the session
    // runs (a crashed session has no other). Written once here in any
    // case: the root's pid (`supervisor.root_pid`) is what `confirm`
    // ends during a `loss` or `max` clock.
    meta.devs = &handler.devs;
    handler.new_devs = false;
    meta.write(gpa);
    var ctl = Ctl{ .gpa = gpa, .kind = opts.kind, .handler = &handler, .procs = &procs, .meta = &meta, .root_pid = pid };

    var root_done = false;
    var root_status: u8 = 0;
    var root_signal: ?u32 = null;
    var hung_up = false;
    var populated = readPopulated(evfd) orelse true;
    var leftover_reported = false;
    var root_done_at: i64 = 0; // monotonic ms
    // Grace period before announcing leftovers: hooks like dpkg's status
    // logger finish within moments of the root exiting.
    const leftover_grace_ms = 1000;
    var leftovers: std.ArrayList(i32) = .empty;

    const NBASE = 4;
    const NWIN = NBASE + control.Server.NFDS;
    var fds: [NWIN + zone.Windows.SLOTS]sys.pollfd = undefined;
    fds[0] = .{ .fd = listener, .events = sys.POLLIN, .revents = 0 };
    fds[1] = .{ .fd = sigfd, .events = sys.POLLIN, .revents = 0 };
    fds[2] = .{ .fd = evfd, .events = sys.POLLPRI, .revents = 0 };
    fds[3] = .{ .fd = -1, .events = sys.POLLIN, .revents = 0 };
    const interval: i64 = opts.fsync_interval_ms;
    while (!(root_done and !populated)) {
        var timeout: i64 = if (root_done) 200 else -1;
        if (writer.msUntilDue(interval)) |due| timeout = if (timeout < 0) due else @min(timeout, due);
        if (handler.lookDue()) |due| timeout = if (timeout < 0) due else @min(timeout, due);
        if (ctl.kill_at) |t| if (!root_done) {
            const left = @max(0, t - monoMs());
            timeout = if (timeout < 0) left else @min(timeout, left);
            if (left == 0) {
                sys.kill(pid, sys.SIGKILL) catch {};
                ctl.kill_at = null;
            }
        };
        server.fillPoll(fds[NBASE..NWIN]);
        windows.fillPoll(fds[NWIN..]);
        fds[3].fd = netl.fd; // opened lazily
        _ = sys.poll(&fds, @intCast(timeout)) catch {};
        server.service(fds[NBASE..NWIN], &ctl);
        windows.service(fds[NWIN..]);
        if (fds[0].revents & sys.POLLIN != 0) {
            var n = std.mem.zeroes(sys.SeccompNotif);
            if (sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_RECV, @intFromPtr(&n))) |_| {
                handler.handle(&n);
                if (handler.new_devs) {
                    handler.new_devs = false;
                    meta.write(gpa);
                }
            } else |_| {}
        } else if (fds[0].revents & (sys.POLLHUP | sys.POLLERR | sys.POLLNVAL) != 0) {
            // No task uses the filter any more (5.8+ reports POLLHUP).
            fds[0].fd = -1;
        }
        handler.look(.timer);
        if (fds[1].revents & sys.POLLIN != 0) {
            var si: [128]u8 = undefined;
            // Not reaped yet (below), so `pid` is still the root.
            while (sys.read(sigfd, &si)) |_| {
                if (si[0] != sys.SIGHUP or root_done) continue;
                hung_up = true;
                sys.kill(pid, sys.SIGHUP) catch {};
            } else |_| {}
        }
        // nf_tables commits before reaping: a committer that has just
        // exited is still a known session process.
        netl.drain(&handler);
        // Reap every exited child (root and reparented orphans).
        while (true) {
            var info = std.mem.zeroes(sys.SigInfo);
            sys.waitid(sys.P_ALL, 0, &info, sys.WEXITED | sys.WNOHANG) catch break;
            if (info.pid == 0) break;
            if (info.pid == pid) {
                root_done = true;
                root_done_at = monoMs();
                handler.look(.now);
                root_status = sys.shellStatus(&info);
                if (info.code == sys.CLD_KILLED or info.code == sys.CLD_DUMPED) root_signal = @bitCast(info.status);
                hung_up = hung_up or (stdin_tty and ttyHungUp());
                if (opts.try_) |to| {
                    // The watcher starts the `exit` clock from this record.
                    arming.rootExit(gpa, tx.dir, root_status);
                    var db: [32]u8 = undefined;
                    if (!hung_up) sys.stderrPrint("hostgraph: try {s}: confirm within {s} from a new SSH login (hostgraph confirm {s}), or it is rolled back\n", .{ short_id, tryarm.fmtDur(&db, to.confirm_ms), short_id });
                }
            }
            procs.remove(info.pid);
        }
        if (fds[2].revents != 0 or root_done) {
            if (readPopulated(evfd)) |p| populated = p;
        }
        writer.flushIfDue(interval);
        if (root_done and populated and !leftover_reported and monoMs() - root_done_at >= leftover_grace_ms) {
            leftover_reported = true;
            handler.look(.now);
            // Units, kernel parameters, network: before L, so that a change
            // by somebody else in between is not taken for the session's.
            const snap = sys.clockRealtime();
            // Who is there now: one that ends before the walk may still
            // change something while the snapshots are taken. (One that
            // ended before this had made its changes before them.)
            var pids_arena = std.heap.ArenaAllocator.init(gpa);
            defer pids_arena.deinit();
            const there = leftovers_mod.list(pids_arena.allocator(), tx.id);
            if (meta.systemd_before == null) if (snapshotUnits(gpa, &tx, &stats, "systemd-left.txt")) |why| noSnapAtL("unit", why);
            if (meta.sysctl_before == null) if (snapshotSysctl(gpa, &tx, &stats, "sysctl-left.txt")) |why| noSnapAtL("sysctl", why);
            if (meta.net_before) |b| if (b.err == null) if (snapshotNet(gpa, &tx, &stats, "left").err) |why| noSnapAtL("network", why);
            recordLeft(gpa, tx.id, &handler, @as(i64, snap.sec) * std.time.ns_per_s + snap.nsec, there);
            for (leftovers_mod.list(pids_arena.allocator(), tx.id)) |p| leftovers.append(gpa, p.pid) catch break;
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
    handler.look(.end);
    handler.foundStats();
    netl.drain(&handler);
    if (opts.test_hang_end == .@"before-snapshots") hangForever("before its end snapshots");
    // Units at the end, before `finished`.
    meta.systemd_after = if (meta.systemd_before == null) snapshotUnits(gpa, &tx, &stats, "systemd-after.txt") else meta.systemd_before;
    meta.sysctl_after = if (meta.sysctl_before == null) snapshotSysctl(gpa, &tx, &stats, "sysctl-after.txt") else meta.sysctl_before;
    if (meta.net_before) |b| if (b.err == null) {
        meta.net_after = snapshotNet(gpa, &tx, &stats, "after");
        // What changed in the network and who changed it (`netstate`),
        // from the snapshots and the log: flushed first, it has the
        // commit events (also what others committed during the snapshots).
        netl.drain(&handler);
        if (meta.net_after.?.err == null) {
            writer.flush();
            netend.write(gpa, tx.dir, &handler);
        }
    };
    // Changes outside the session in the risk zone and in directories it
    // created (`external`), before the `final` events, which then cover
    // their paths too.
    if (meta.systemd_after == null) handler.units_snapshot = "systemd-after.txt";
    handler.riskRescan("end");
    // The end state of every touched path (rollback's expectations), then
    // one fdatasync for everything group-committed, before meta.json says
    // `finished`: a finished transaction always has its `final` events.
    if (opts.test_hang_end == .@"before-finals") hangForever("before its final events");
    // What was changed since L by nothing the session left running is not
    // its own: said in `end_state` before the `final` events hold it as if
    // it were, and once more after them, for a change in between.
    if (leftover_reported) judgeLeft(gpa, tx.dir, opts.max_copy_size);
    const ended = if (endNames(gpa, tx.dir, &handler)) |_| handler.writeFinal() else |e| e;
    writer.flush();
    ended catch |e| {
        sys.stderrPrint("hostgraph: the session's end is not recorded: what it left at {s} is not on disk ({s}, errno {d}); a rollback judges it as a crashed one\n", .{ fsmap.not_on_disk, @errorName(e), sys.last_errno });
        removeCgroup(gpa, tx.id);
        return root_status;
    };
    if (leftover_reported) judgeLeft(gpa, tx.dir, opts.max_copy_size);
    if (opts.test_hang_end == .@"after-finals") hangForever("after its final events, before finished");
    meta.devs = &handler.devs;
    meta.end = sys.clockRealtime();
    meta.status = "finished";
    meta.exit_code = root_status;
    var reason_buf: [24]u8 = undefined;
    // A rollback stopped what the root left running (step 3): it writes
    // `stopped` into the transaction directory before its signal.
    // Its second line says what: `leftovers` (the root had exited) or
    // `session` (an unattended rollback ended the whole session, SIGHUP to
    // its root first, step 4).
    var sb: [256]u8 = undefined;
    const stopped_body: ?[]const u8 = if (sys.openat(tx.dirfd, "stopped", sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NOFOLLOW, 0)) |fd| blk: {
        defer sys.close(fd);
        const n = sys.read(fd, &sb) catch 0;
        break :blk sb[0..n];
    } else |_| null;
    meta.end_reason = if (ctl.end_requested)
        "end"
    else if (stopped_body) |b|
        (if (std.mem.indexOf(u8, b, "\nsession") != null) "stopped" else "leftovers_stopped")
    else if (root_signal) |sig|
        (if (sig == sys.SIGHUP) "hangup" else std.fmt.bufPrint(&reason_buf, "signal {d}", .{sig}) catch "signal")
    else if (hung_up)
        "hangup"
    else
        "exit";
    meta.write(gpa);
    // The pre-copy's tars: what was needed is in undo/ now (the manifests
    // stay, as the record of the start).
    if (riskfd >= 0) {
        var nb: [32]u8 = undefined;
        for (opts.risk_zones, 0..) |_, i| sys.unlinkat(riskfd, sys.bufPrintZ(&nb, "{d}.tar", .{i}), 0) catch {};
        sys.fsync(riskfd) catch {};
    }
    // The packages it changed (from the saved status files), and the old
    // .debs of those whose files were not all saved. After `finished`: a
    // crash here loses only what show and rollback compute again.
    // A download is cancelled once a rollback has stopped the session
    // or started (`stopped`, `rollback-started`): a `try`'s deadline does
    // not wait for it.
    var spb: [4200]u8 = undefined;
    const txd = std.fmt.bufPrint(&spb, "{s}/tx/{s}", .{ opts.state_dir, tx.id }) catch "";
    if (pkgend.packagesJson(gpa, opts.state_dir, tx.id, .{ .apt_config = opts.test_apt_config, .cancel_dir = if (txd.len > 0) txd else null })) |pj| {
        meta.packages_json = pj;
        meta.write(gpa);
    }
    // rollback.sh: the plan as a script that needs no Hostgraph
    // (invariant 4). The session's record is complete without it.
    if (rollback_cmd.writeScript(gpa, opts.state_dir, tx.id)) |path| {
        gpa.free(path);
    } else |e| sys.stderrPrint("hostgraph: rollback.sh not written ({s}); 'hostgraph rollback {s} --script' writes it\n", .{ @errorName(e), short_id });
    if (opts.kind == .shell) {
        // An interactive shell gives the terminal back when it exits; one that
        // was killed may not. Take it back before printing (SIGTTOU is ignored).
        if (stdin_tty and !hung_up) {
            if (sys.tcgetpgrp(0)) |fg| {
                if (fg != sys.getpgrp()) sys.tcsetpgrp(0, sys.getpgrp()) catch {};
            } else |_| {}
        }
        // "ended: 3 steps with changes, 1 original saved." (the reason only
        // when it is not a plain exit: "ended (hangup): ...").
        const reason = meta.end_reason.?;
        const plain = std.mem.eql(u8, reason, "exit");
        const nsteps = handler.changed_steps.count();
        var nb: [64]u8 = undefined;
        const orig = if (view.originalsSaved(gpa, opts.state_dir, tx.id)) |n| sys.bufPrintZ(&nb, ", {d} original{s} saved", .{ n, if (n == 1) "" else "s" }) else "";
        sys.stderrPrint("hostgraph: session {s} ended{s}{s}{s}: {d} step{s} with changes{s}.\n" ++
            "hostgraph: see 'hostgraph show {s} --tree'.\n", .{
            short_id, if (plain) "" else " (",      if (plain) "" else reason, if (plain) "" else ")",
            nsteps,   if (nsteps == 1) "" else "s", orig,                      short_id,
        });
    }
    sys.close(evfd);
    sys.close(cgfd);
    removeCgroup(gpa, tx.id);
    return root_status;
}

fn snapshotUnits(gpa: std.mem.Allocator, tx: *Tx, stats: *Stats, name: [*:0]const u8) ?[]const u8 {
    const t0 = @import("../tx/stats.zig").monoNs();
    const why = units.save(gpa, tx.dirfd, name);
    if (why == null) {
        stats.systemd_snapshots += 1;
        stats.systemd_snapshot_ns += @import("../tx/stats.zig").monoNs() - t0;
    }
    return why;
}

fn snapshotNet(gpa: std.mem.Allocator, tx: *Tx, stats: *Stats, tag: []const u8) netsnap.Result {
    const t0 = @import("../tx/stats.zig").monoNs();
    const r = netsnap.save(gpa, tx.dirfd, tag);
    if (r.err == null) {
        stats.net_snapshots += 1;
        stats.net_snapshot_ns += @import("../tx/stats.zig").monoNs() - t0;
    }
    return r;
}

fn snapshotSysctl(gpa: std.mem.Allocator, tx: *Tx, stats: *Stats, name: [*:0]const u8) ?[]const u8 {
    const t0 = @import("../tx/stats.zig").monoNs();
    const why = sysctl.save(gpa, tx.dirfd, name);
    if (why == null) {
        stats.sysctl_snapshots += 1;
        stats.sysctl_snapshot_ns += @import("../tx/stats.zig").monoNs() - t0;
    }
    return why;
}

fn monoMs() i64 {
    return @intCast(sys.monoMs());
}

fn readPopulated(evfd: sys.fd_t) ?bool {
    var b: [256]u8 = undefined;
    const n = sys.pread(evfd, &b, 0) catch return null;
    return @import("../capture/pathutil.zig").cgroupPopulated(b[0..n]);
}

/// Op `left`, once: what the session's command left running and what that
/// holds open for writing, synced. Taken in the notification loop, so an
/// open by one of them is answered before it or logged after it. Not
/// logged (the handler says so): a rollback judges as without it.
fn recordLeft(gpa: std.mem.Allocator, txid: []const u8, h: *capture.Handler, snap_ns: i64, there: []const leftovers_mod.Proc) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const w = leftovers_mod.walk(a, txid);
    const pids = a.alloc(i32, w.procs.len) catch return;
    const comms = a.alloc([]const u8, w.procs.len) catch return;
    for (w.procs, pids, comms) |p, *x, *c| {
        x.* = p.pid;
        c.* = p.comm;
    }
    var ended: std.ArrayList(i32) = .empty;
    for (there) |p| if (std.mem.indexOfScalar(i32, pids, p.pid) == null) ended.append(a, p.pid) catch return;
    // After the walk: a process it did not find had ended by then.
    const rt = sys.clockRealtime();
    const bt = sys.clockBoottime();
    const boot = sys.bootId();
    _ = h.emit(.{
        .step = 0,
        .pid = h.procs.supervisor,
        .chain = &.{},
        .op = .left,
        .path = null,
        .left = .{
            .rt_ns = sys.ns(rt),
            .bt_ns = sys.ns(bt),
            .boot = boot,
            .pids = pids,
            .comms = comms,
            .held = w.held,
            .unstable = w.unstable,
            .snap_ns = snap_ns,
            .snap_pids = ended.items,
        },
    }, true) catch {};
}

fn noSnapAtL(what: []const u8, why: []const u8) void {
    sys.stderrPrint("hostgraph: no {s} snapshot at the end of the session's command ({s}): a rollback counts changes by others from now on as the session's\n", .{ what, why });
}

fn judgeLeft(gpa: std.mem.Allocator, txdir: []const u8, max_copy: u64) void {
    const endstate = @import("../rollback/endstate.zig");
    const rt = sys.clockRealtime();
    const bt = sys.clockBoottime();
    const clk = endstate.Clock{
        .rt = sys.ns(rt),
        .bt = sys.ns(bt),
        .boot = sys.bootId(),
    };
    endstate.supervisorLines(gpa, txdir, max_copy, @import("../rollback/exec.zig").ctimeWindow(sys.coarseResolutionNs()), clk) catch |e|
        sys.stderrPrint("hostgraph: cannot judge what was changed while the session's leftover processes ran ({s}, errno {d}); a rollback counts it as the session's\n", .{ @errorName(e), sys.last_errno });
}

/// The rename of a directory is one event. Where the objects beneath it are
/// at the session's end, a rollback's replay of the log says: there they get
/// their `final` events.
fn endNames(gpa: std.mem.Allocator, txdir: []const u8, h: *capture.Handler) !void {
    if (!h.moved_dir) return;
    h.writer.flush();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const meta = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}), 64 << 20);
    const m = try @import("../rollback/model.zig").load(gpa, meta, try view.mapLog(a, try std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir})));
    defer m.deinit();
    var names = m.names.keyIterator();
    while (names.next()) |p| if (p.*[0] == '/') h.noteFinalPath(p.*);
    // A rename that failed, with no later word on its directory: that is
    // still at the old name, and what was touched beneath it too.
    for (m.events) |e| {
        if (e.eff != .rename or e.failed or e.obj == null) continue;
        const to = e.to orelse continue;
        if (m.names.get(to) != e.obj) continue;
        if (sys.open(try a.dupeSentinel(u8, to, 0), sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0)) |fd| {
            defer sys.close(fd);
            var stx: sys.Statx = undefined;
            sys.fstatx(fd, &stx) catch continue;
            const k = m.obj(e.obj.?).id orelse continue;
            if (std.mem.indexOf(u8, k, try std.fmt.allocPrint(a, " {d} ", .{stx.ino})) != null) continue;
        } else |_| {}
        var l: std.ArrayList([]const u8) = .empty;
        var it = m.names.keyIterator();
        while (it.next()) |p| if (std.mem.eql(u8, p.*, to) or std.mem.startsWith(u8, p.*, to) and p.*[to.len] == '/') try l.append(a, p.*);
        for (l.items) |p| h.noteFinalPath(try std.mem.concat(a, u8, &.{ e.path.?, p[to.len..] }));
    }
}

fn removeCgroup(gpa: std.mem.Allocator, txid: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    if (!leftovers_mod.remove(arena.allocator(), txid)) sys.stderrPrint("hostgraph: cannot remove the cgroup of {s} (errno {d})\n", .{ txid, sys.last_errno });
}

/// Session child. Runs between clone3 and execve; must not allocate and, once
/// the filter is installed, must not make any filtered syscall other than the
/// final execve (the parent answers it once it has the listener fd).
fn childMain(sock: sys.fd_t, parent_sock: sys.fd_t, mask: *const u64, nnp: bool, ruleset_fd: i32, exe: [:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    sys.close(parent_sock);
    sys.sigprocmask(sys.SIG_SETMASK, mask, null) catch {};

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

pub const HangEnd = enum { none, @"before-snapshots", @"before-finals", @"after-finals" };

fn hangForever(where: []const u8) noreturn {
    sys.stderrPrint("hostgraph: test: session end hangs {s} (--test-hang-end)\n", .{where});
    while (true) {
        var pf = [0]sys.pollfd{};
        _ = sys.poll(&pf, 60_000) catch {};
    }
}
