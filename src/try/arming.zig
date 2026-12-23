//! Arming a `try` (phase 3 step 5, D14), in the supervisor before the
//! session command exists. In this order, and nothing runs without all
//! of it:
//! 1. the `armed` record (try.jsonl) and the marker
//!    (/var/lib/hostgraph/armed/<txid>), durable: the write-ahead rule of
//!    `try`, nothing can change before the marker is;
//! 2. the backstop's timer started (its unit files installed first, with
//!    the boot units and the binary's copy);
//! 3. the watcher started (`systemd-run`, units.zig), and its `watcher`
//!    record awaited (10 s);
//! 4. only then does the caller start the command.
//! A failure in 2 or 3 aborts: the marker goes, `aborted` is recorded,
//! and the command never runs ("no watcher: nothing was run").

const std = @import("std");
const sys = @import("../linux/sys.zig");
const jsonread = @import("../view/jsonread.zig");
const Value = jsonread.Value;
const arm = @import("arm.zig");
const record = @import("record.zig");
const decision = @import("decision.zig");
const units = @import("units.zig");
const login = @import("login.zig");
const watch = @import("watch.zig");
const checks = @import("checks.zig");
const keepalive = @import("keepalive.zig");
const sockdiag = @import("../linux/sockdiag.zig");
const tools = @import("../net/tools.zig");
const rollback_cmd = @import("../cmd/rollback.zig");

pub const WATCHER_WAIT_MS: u64 = 10_000;
/// The shells' maximum duration where (e) is refused or no login socket
/// was found (step 1 review).
pub const SHELL_MAX_FALLBACK_MS: u64 = 4 * 3_600_000;

pub const Opts = struct {
    confirm_ms: u64,
    /// 0: none (`try -- CMD`).
    idle_ms: u64 = 0,
    /// 0: none given.
    max_ms: u64 = 0,
    keepalive: bool = true,
    shell: bool,
    /// The login `try` runs from, if any (its per-connection sshd).
    login: ?watch.Login = null,
    login_peer: []const u8 = "",
    /// The session's terminal for the watcher's warnings.
    tty: []const u8 = "",
    /// Test failpoint (`--test-no-watcher`): the watcher is not started.
    test_no_watcher: bool = false,
    /// Test failpoint (`--test-crash-at watcher-after-decision`).
    test_crash_after_decision: bool = false,
    /// Test failpoint (`--test-crash-at after-marker`): the supervisor
    /// crashes once the armed marker is durable, before the backstop, the
    /// watcher and the session's first change.
    test_crash_after_marker: bool = false,
    /// `--test-crash-mode sysrq`: those crashes reboot the machine.
    test_crash_sysrq: bool = false,
    /// `--test-rollback-crash-at`, `--test-rollback-crash-wait`: the
    /// watcher's rollback crashes (sysrq) at that failpoint.
    test_rollback_crash: []const u8 = "",
    test_rollback_wait: []const u8 = "",
    /// Test failpoints (`--test-watcher-slow`, `--test-refuse-getfd`):
    /// arm.Marker.
    test_watcher_slow: bool = false,
    test_refuse_getfd: bool = false,
    /// Health checks (phase 3 step 6): what runs, the ssh port set and
    /// the runs before the session (recorded once the tx dir exists).
    checks: checks.Config = .{},
    check_ports: []const u8 = "",
    check_before: []const checks.Result = &.{},
};

/// Finds the login `try` runs from: the per-connection sshd above this
/// process and its established TCP socket.
pub fn findLogin(a: std.mem.Allocator) struct { login: ?watch.Login, peer: []const u8, tty: []const u8 } {
    var tty: []const u8 = "";
    var lb: [256]u8 = undefined;
    if (sys.readlinkat(sys.AT_FDCWD, "/proc/self/fd/0", &lb)) |l| {
        if (std.mem.startsWith(u8, l, "/dev/pts/") or std.mem.startsWith(u8, l, "/dev/tty")) tty = a.dupe(u8, l) catch "";
    } else |_| {}
    const chain = login.chainOf(a, @intCast(sys.getpid())) catch return .{ .login = null, .peer = "", .tty = tty };
    const idx = login.perConnection(chain) orelse return .{ .login = null, .peer = "", .tty = tty };
    const p = chain[idx];
    // The per-connection process (or, on 9.6, one of the sshd processes
    // of the connection below it) holds the client's socket.
    var k: usize = idx + 1;
    while (k > 0) {
        k -= 1;
        const q = chain[k];
        if (!std.mem.startsWith(u8, q.comm, "sshd")) continue;
        const inodes = keepalive.socketInodes(a, q.pid) catch continue;
        for ([_]u8{ sockdiag.AF_INET, sockdiag.AF_INET6 }) |fam| {
            const socks = sockdiag.dump(a, fam, sockdiag.stateBit(sockdiag.TCP_ESTABLISHED), false) catch continue;
            for (socks) |s| for (inodes) |n| if (s.inode == n) {
                var ab: [64]u8 = undefined;
                const peer = std.fmt.allocPrint(a, "{s} port {d}", .{ sockdiag.fmtAddr(&ab, s.family, s.dstAddr()), s.dport }) catch "";
                return .{ .login = .{ .pid = q.pid, .start_ticks = q.start_ticks, .inode = s.inode }, .peer = peer, .tty = tty };
            };
        }
    }
    _ = p;
    return .{ .login = null, .peer = "", .tty = tty };
}

pub fn selfStartTicks() u64 {
    var sb: [1024]u8 = undefined;
    const body = sys.readFile("/proc/self/stat", &sb) catch return 0;
    return (login.parseStat(body) orelse return 0).start_ticks;
}

/// The session's network namespace as a path the watcher's unit can
/// join: empty for PID 1's (the host's), a /run/netns entry with the
/// same inode, else this process's own (valid while it lives).
fn netnsPath(a: std.mem.Allocator) []const u8 {
    var sx: sys.Statx = undefined;
    var px: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, "/proc/self/ns/net", 0, &sx) catch return "";
    sys.statx(sys.AT_FDCWD, "/proc/1/ns/net", 0, &px) catch return "";
    if (sx.ino == px.ino and sx.dev_minor == px.dev_minor and sx.dev_major == px.dev_major) return "";
    if (sys.open("/run/netns", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |dfd| {
        defer sys.close(dfd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = dfd };
        while (it.next() catch null) |e| {
            var nb: [300]u8 = undefined;
            var ex: sys.Statx = undefined;
            sys.statx(dfd, sys.bufPrintZ(&nb, "{s}", .{e.name}), 0, &ex) catch continue;
            if (ex.ino == sx.ino) return std.fmt.allocPrint(a, "/run/netns/{s}", .{e.name}) catch "";
        }
    } else |_| {}
    return std.fmt.allocPrint(a, "/proc/{d}/ns/net", .{sys.getpid()}) catch "";
}

fn bootId(buf: []u8) []const u8 {
    return std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", buf) catch "", "\n");
}

fn systemctl(a: std.mem.Allocator, args: []const []const u8) bool {
    var ob: [1024]u8 = undefined;
    const r = tools.run(a, "systemctl", args, &ob, true) catch return false;
    return r.status == 0;
}

pub const Armed = struct {
    unit: []const u8,
    /// What covers the session, for `try` to print.
    keepalive_set: bool,
    keepalive_errno: i64 = 0,
};

/// Steps 1-3. Null after an abort (already reported and recorded).
pub fn armSession(a: std.mem.Allocator, o: Opts, txid: []const u8, txdir: []const u8, state_dir: []const u8) ?Armed {
    var bb: [64]u8 = undefined;
    var ub: [64]u8 = undefined;
    const unit = a.dupe(u8, units.watcherUnit(&ub, watch.shortId(txid))) catch return null;
    const start_ns = watch.bootNs();
    // 1. The record of what was asked, then the marker, durable.
    {
        const f = record.Fields.init(a);
        f.w.fieldInt("confirm_ms", o.confirm_ms) catch {};
        f.w.fieldInt("idle_ms", o.idle_ms) catch {};
        f.w.fieldInt("max_ms", o.max_ms) catch {};
        if (o.shell and o.max_ms == 0) f.w.fieldInt("max_fallback_ms", SHELL_MAX_FALLBACK_MS) catch {};
        f.w.fieldBool("keepalive", o.keepalive) catch {};
        f.w.fieldBool("shell", o.shell) catch {};
        f.w.fieldInt("start_boot_ns", start_ns) catch {};
        f.w.fieldStr("tty", o.tty) catch {};
        f.w.fieldStr("unit", unit) catch {};
        if (o.login) |l| {
            f.w.key("login") catch {};
            f.w.beginObject() catch {};
            f.w.fieldInt("pid", l.pid) catch {};
            f.w.fieldInt("start_ticks", l.start_ticks) catch {};
            f.w.fieldInt("inode", l.inode) catch {};
            f.w.fieldStr("peer", o.login_peer) catch {};
            f.w.endObject() catch {};
        } else f.w.fieldNull("login") catch {};
        _ = record.append(a, txdir, .armed, f, true) catch |e| {
            sys.stderrPrint("hostgraph: try: cannot write {s}/" ++ record.NAME ++ " ({s}, errno {d}); nothing was run\n", .{ txdir, @errorName(e), sys.last_errno });
            return null;
        };
    }
    // The health checks: what the watcher and confirm run, then the runs
    // before the session (`try` ran them before the tx dir existed).
    if (o.checks.any()) {
        checks.save(a, txdir, o.checks, o.check_ports) catch |e| {
            sys.stderrPrint("hostgraph: try: cannot write {s}/" ++ checks.FILE ++ " ({s}, errno {d}); nothing was run\n", .{ txdir, @errorName(e), sys.last_errno });
            return null;
        };
        checks.recordAll(a, txdir, .before, o.check_before);
    }
    arm.write(a, arm.ARMED_DIR, .{
        .tx = txid,
        .state_dir = state_dir,
        .confirm_ms = o.confirm_ms,
        .idle_ms = o.idle_ms,
        .max_ms = o.max_ms,
        .pid = @intCast(sys.getpid()),
        .start_ticks = selfStartTicks(),
        .boot = bootId(&bb),
        .netns = netnsPath(a),
        .unit = unit,
        .test_crash_after_decision = o.test_crash_after_decision,
        .test_watcher_slow = o.test_watcher_slow,
        .test_refuse_getfd = o.test_refuse_getfd,
        .test_crash_sysrq = o.test_crash_sysrq,
        .test_rollback_crash = o.test_rollback_crash,
        .test_rollback_wait = o.test_rollback_wait,
    }) catch |e| {
        sys.stderrPrint("hostgraph: try: cannot write the marker {s}/{s} ({s}, errno {d}); nothing was run\n", .{ arm.ARMED_DIR, txid, @errorName(e), sys.last_errno });
        abort(a, txid, txdir, "no marker");
        return null;
    };
    const m = arm.readMarker(a, arm.ARMED_DIR, txid).orNull() orelse {
        abort(a, txid, txdir, "the marker cannot be read back");
        return null;
    };
    if (o.test_crash_after_marker) {
        // The marker is durable (arm.write syncs it and its directory).
        sys.stderrPrint("hostgraph: test: crash after the armed marker (--test-crash-at after-marker{s})\n", .{if (o.test_crash_sysrq) ", sysrq" else ""});
        crashNow(o.test_crash_sysrq);
    }
    // 2. The backstop: its units (with the boot units and the binary's
    // copy, which the watcher runs), then its timer.
    if (rollback_cmd.installUnit(a)) |line| sys.stderrPrint("{s}\n", .{line});
    installBackstop(a);
    if (!systemctl(a, &.{ "start", units.TIMER })) {
        sys.stderrPrint("hostgraph: try: cannot start {s}; nothing was run\n", .{units.TIMER});
        abort(a, txid, txdir, "the backstop's timer did not start");
        return null;
    }
    // 3. The watcher.
    if (o.test_no_watcher) {
        sys.stderrPrint("hostgraph: test: the watcher is not started (--test-no-watcher)\n", .{});
    } else {
        _ = systemctl(a, &.{ "reset-failed", unit });
        const argv = units.watcherArgv(a, .{ .unit = unit, .exe = rollback_cmd.COPY, .txid = txid, .netns_path = m.netns }) catch return null;
        var ob: [2048]u8 = undefined;
        const r = tools.run(a, "systemd-run", argv[1..], &ob, true) catch |e| {
            sys.stderrPrint("hostgraph: try: systemd-run failed ({s}); nothing was run\n", .{@errorName(e)});
            abort(a, txid, txdir, "no watcher");
            return null;
        };
        if (r.status != 0) {
            sys.stderrPrint("hostgraph: try: systemd-run failed (exit {d}): {s}; nothing was run\n", .{ r.status, std.mem.trimEnd(u8, r.out, "\n") });
            abort(a, txid, txdir, "no watcher");
            return null;
        }
    }
    // The watcher's record (it sets keepalive first).
    var waited: u64 = 0;
    while (waited < WATCHER_WAIT_MS) : (waited += 100) {
        const recs = record.readAll(a, txdir) catch &.{};
        if (record.last(recs, .watcher) != null) {
            var res: Armed = .{ .unit = unit, .keepalive_set = false };
            if (record.last(recs, .keepalive)) |k| {
                if (k.get("new")) |_| res.keepalive_set = true else res.keepalive_errno = Value.int(k.get("errno")) orelse 0;
            }
            return res;
        }
        var pf = [0]sys.pollfd{};
        _ = sys.poll(&pf, 100) catch {};
    }
    sys.stderrPrint("hostgraph: try: no watcher within {d} s ({s}): nothing was run\n", .{ WATCHER_WAIT_MS / 1000, unit });
    _ = systemctl(a, &.{ "stop", unit });
    // A watcher that set keepalive before it was stopped: the old values
    // go back from its record (written before the change).
    watch.restoreKeepaliveOf(a, txdir, "try");
    abort(a, txid, txdir, "no watcher");
    return null;
}

/// The backstop's timer and service in /etc/systemd/system, where they
/// differ (daemon-reload then). Never enabled.
pub fn installBackstop(a: std.mem.Allocator) void {
    var lb: [4096]u8 = undefined;
    const bin = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &lb) catch return;
    const svc = (units.backstopText(a, rollback_cmd.COPY, bin) catch return) orelse return;
    var changed = false;
    var first = false;
    for ([_][2][]const u8{ .{ units.TIMER, units.timerText() }, .{ units.BACKSTOP, svc } }) |u| {
        const p = std.fmt.allocPrint(a, "/etc/systemd/system/{s}", .{u[0]}) catch return;
        const have = @import("../cmd/view.zig").readAll(a, p, 1 << 16) catch "";
        if (have.len == 0) first = true;
        if (std.mem.eql(u8, have, u[1])) continue;
        writeEtcUnit(a, u[0], u[1]) catch |e| {
            sys.stderrPrint("hostgraph: try: cannot write {s} ({s}, errno {d})\n", .{ p, @errorName(e), sys.last_errno });
            return;
        };
        changed = true;
    }
    if (changed) _ = systemctl(a, &.{"daemon-reload"});
    // Once, when they are new (docs/try.md -> The backstop).
    if (first) sys.stderrPrint("hostgraph: installed {s} and {s} in /etc/systemd/system (try's backstop, started only while a try is armed; docs/try.md says how to remove them)\n", .{ units.TIMER, units.BACKSTOP });
}

fn writeEtcUnit(a: std.mem.Allocator, name: []const u8, text: []const u8) !void {
    const etc = try sys.open("/etc/systemd/system", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(etc);
    const tmp = try std.fmt.allocPrintSentinel(a, ".{s}.tmp", .{name}, 0);
    const nz = try a.dupeSentinel(u8, name, 0);
    const fd = try sys.openat(etc, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o644);
    {
        defer sys.close(fd);
        try sys.writeAll(fd, text);
        try sys.fsync(fd);
    }
    try sys.renameat(etc, tmp, etc, nz);
    try sys.fsync(etc);
}

/// `confirm` decided (`d`): what it may not have finished, because it was
/// killed after its decision, done as it would have done it. The
/// `confirmed` record (with `recovered`, by `who`) if try.jsonl lacks it,
/// the marker removed, the timer stopped with the last marker. Keepalive
/// and the watcher are the caller's.
/// A `confirm` that decided and still runs does all of it itself: this
/// then does nothing (false), and whoever comes next finds the decision
/// again if that `confirm` dies.
pub fn followConfirmed(a: std.mem.Allocator, txid: []const u8, txdir: []const u8, d: decision.Decision, who: []const u8) bool {
    if (decision.deciderAlive(d)) return false;
    const f = record.Fields.init(a);
    f.w.fieldStr("by", d.by) catch {};
    f.w.fieldStr("decided_at", d.ts) catch {};
    f.w.fieldStr("recovered", who) catch {};
    _ = record.appendUnless(a, txdir, .confirmed, f, true, &.{.confirmed}) catch {};
    _ = arm.remove(a, arm.ARMED_DIR, txid) catch {};
    const left = arm.list(a, arm.ARMED_DIR) catch return true;
    if (left.len == 0) _ = systemctl(a, &.{ "stop", "--no-block", units.TIMER });
    return true;
}

/// `aborted` recorded, the marker removed, the timer stopped with the
/// last marker. Only before anything ran (arming failed): no watcher, so
/// no deadline; a `confirm` that found the marker meanwhile agrees with it.
pub fn abort(a: std.mem.Allocator, txid: []const u8, txdir: []const u8, why: []const u8) void {
    const f = record.Fields.init(a);
    f.w.fieldStr("why", why) catch {};
    _ = record.append(a, txdir, .aborted, f, true) catch {};
    _ = arm.remove(a, arm.ARMED_DIR, txid) catch {};
    const left = arm.list(a, arm.ARMED_DIR) catch return;
    if (left.len == 0) _ = systemctl(a, &.{ "stop", "--no-block", units.TIMER });
}

/// The session's root exited (the supervisor reaped it): the watcher
/// starts the `exit` clock from this record.
pub fn rootExit(a: std.mem.Allocator, txdir: []const u8, status: u8) void {
    const f = record.Fields.init(a);
    f.w.fieldInt("boot_ns", watch.bootNs()) catch {};
    f.w.fieldInt("status", status) catch {};
    _ = record.append(a, txdir, .root_exit, f, true) catch |e| sys.stderrPrint("hostgraph: try: cannot record the root's exit ({s}, errno {d}); the watcher sees the session's end instead\n", .{ @errorName(e), sys.last_errno });
}

test {
    std.testing.refAllDecls(@This());
}

/// A test crash: sysrq b (an immediate reboot, no sync), else SIGKILL.
pub fn crashNow(sysrq: bool) noreturn {
    if (sysrq) {
        if (sys.open("/proc/sysrq-trigger", sys.O_WRONLY | sys.O_CLOEXEC, 0)) |fd| {
            _ = sys.writeAll(fd, "b") catch {};
        } else |_| {}
    }
    _ = sys.kill(sys.getpid(), sys.SIGKILL) catch {};
    sys.exit(137);
}
