//! Armed markers (phase 3 step 5, D14): `/var/lib/hostgraph/armed/<txid>`,
//! one per `try` waiting for confirmation. Plain `key=value` lines, as
//! the pending markers are, so the boot unit's fallback can read them
//! with sed. Written durably before anything in the session can change
//! (the write-ahead rule of `try`), removed durably by whatever ends the
//! wait (`confirm`, the unattended rollback, `recover`).
//!
//! Formatting and parsing are pure; the file functions take the
//! directory so tests can use a temp dir.

const std = @import("std");
const sys = @import("../linux/sys.zig");

pub const ARMED_DIR = "/var/lib/hostgraph/armed";

pub const Marker = struct {
    tx: []const u8,
    state_dir: []const u8,
    /// `--confirm DUR`.
    confirm_ms: u64,
    /// `--idle DUR` (0: none, `try -- CMD`).
    idle_ms: u64 = 0,
    /// `--max-duration DUR` (0: none).
    max_ms: u64 = 0,
    /// The supervisor: pid and start time (`/proc/PID/stat` field 22,
    /// clock ticks since boot), so a reused pid is never taken for it.
    pid: u32,
    start_ticks: u64,
    boot: []const u8,
    /// The session's network namespace (`/proc/PID/ns/net` of the
    /// supervisor: `net:[INODE]`), for the watcher's
    /// `NetworkNamespacePath`.
    netns: []const u8 = "",
    /// The watcher's unit (`hostgraph-try-<short id>.service`).
    unit: []const u8 = "",
    /// Test only (`try --test-crash-at watcher-after-decision`, a
    /// -Dtest-hooks build): the watcher kills itself once its decision is
    /// durable, before the rollback.
    test_crash_after_decision: bool = false,
    /// Test only (`try --test-watcher-slow`): the first watcher writes
    /// its `watcher` record after `try` gave up waiting (keepalive set).
    test_watcher_slow: bool = false,
    /// Test only (`try --test-refuse-getfd`): the watcher's
    /// `pidfd_getfd` of the login socket fails (EPERM), as under Yama
    /// `ptrace_scope` 3.
    test_refuse_getfd: bool = false,
    /// Test only (`try --test-crash-mode sysrq`): the watcher's crash
    /// after its decision reboots the machine (sysrq b) instead of
    /// killing itself.
    test_crash_sysrq: bool = false,
    /// Test only (`try --test-rollback-crash-at POINT[:N]`,
    /// `--test-rollback-crash-wait FILE`): the watcher's rollback gets
    /// `--test-crash-at POINT[:N] --test-crash-mode sysrq` (and the wait).
    test_rollback_crash: []const u8 = "",
    test_rollback_wait: []const u8 = "",
};

pub const ParseError = error{ BadMarker, OutOfMemory };

fn badValue(s: []const u8) bool {
    return std.mem.findAny(u8, s, "\n") != null;
}

pub fn format(a: std.mem.Allocator, m: Marker) ![]u8 {
    for ([_][]const u8{ m.tx, m.state_dir, m.boot, m.netns, m.unit, m.test_rollback_crash, m.test_rollback_wait }) |v| if (badValue(v)) return error.BadMarker;
    var t: std.ArrayList(u8) = .empty;
    if (m.test_crash_after_decision) try t.appendSlice(a, "test_crash=watcher-after-decision\n");
    if (m.test_crash_sysrq) try t.appendSlice(a, "test_crash_mode=sysrq\n");
    if (m.test_watcher_slow) try t.appendSlice(a, "test_watcher=slow\n");
    if (m.test_refuse_getfd) try t.appendSlice(a, "test_getfd=refused\n");
    if (m.test_rollback_crash.len > 0) try t.print(a, "test_rollback_crash={s}\n", .{m.test_rollback_crash});
    if (m.test_rollback_wait.len > 0) try t.print(a, "test_rollback_wait={s}\n", .{m.test_rollback_wait});
    return std.fmt.allocPrint(a, "v=1\ntx={s}\nstate_dir={s}\nconfirm_ms={d}\nidle_ms={d}\nmax_ms={d}\npid={d}\nstart_ticks={d}\nboot={s}\nnetns={s}\nunit={s}\n{s}", .{
        m.tx, m.state_dir, m.confirm_ms, m.idle_ms, m.max_ms, m.pid, m.start_ticks, m.boot, m.netns, m.unit, t.items,
    });
}

/// Values are slices of `body`.
pub fn parse(body: []const u8) ParseError!Marker {
    var m: Marker = .{ .tx = "", .state_dir = "", .confirm_ms = 0, .pid = 0, .start_ticks = 0, .boot = "" };
    var v1 = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const eq = std.mem.findScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = l[eq + 1 ..];
        if (std.mem.eql(u8, k, "v")) {
            v1 = std.mem.eql(u8, v, "1");
        } else if (std.mem.eql(u8, k, "tx")) {
            m.tx = v;
        } else if (std.mem.eql(u8, k, "state_dir")) {
            m.state_dir = v;
        } else if (std.mem.eql(u8, k, "confirm_ms")) {
            m.confirm_ms = std.fmt.parseInt(u64, v, 10) catch return error.BadMarker;
        } else if (std.mem.eql(u8, k, "idle_ms")) {
            m.idle_ms = std.fmt.parseInt(u64, v, 10) catch return error.BadMarker;
        } else if (std.mem.eql(u8, k, "max_ms")) {
            m.max_ms = std.fmt.parseInt(u64, v, 10) catch return error.BadMarker;
        } else if (std.mem.eql(u8, k, "pid")) {
            m.pid = std.fmt.parseInt(u32, v, 10) catch return error.BadMarker;
        } else if (std.mem.eql(u8, k, "start_ticks")) {
            m.start_ticks = std.fmt.parseInt(u64, v, 10) catch return error.BadMarker;
        } else if (std.mem.eql(u8, k, "boot")) {
            m.boot = v;
        } else if (std.mem.eql(u8, k, "netns")) {
            m.netns = v;
        } else if (std.mem.eql(u8, k, "unit")) {
            m.unit = v;
        } else if (std.mem.eql(u8, k, "test_crash")) {
            m.test_crash_after_decision = std.mem.eql(u8, v, "watcher-after-decision");
        } else if (std.mem.eql(u8, k, "test_watcher")) {
            m.test_watcher_slow = std.mem.eql(u8, v, "slow");
        } else if (std.mem.eql(u8, k, "test_getfd")) {
            m.test_refuse_getfd = std.mem.eql(u8, v, "refused");
        } else if (std.mem.eql(u8, k, "test_crash_mode")) {
            m.test_crash_sysrq = std.mem.eql(u8, v, "sysrq");
        } else if (std.mem.eql(u8, k, "test_rollback_crash")) {
            m.test_rollback_crash = v;
        } else if (std.mem.eql(u8, k, "test_rollback_wait")) {
            m.test_rollback_wait = v;
        }
    }
    if (!v1 or m.tx.len == 0 or m.state_dir.len == 0 or m.confirm_ms == 0) return error.BadMarker;
    return m;
}

/// `90s`, `5m`, `1h`, `1h30m`, `2m30s`: milliseconds. A bare number is
/// refused (seconds or minutes is a guess). Null on anything else.
pub fn parseDur(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var total: u64 = 0;
    var i: usize = 0;
    var last_unit: u8 = 0;
    while (i < s.len) {
        const start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
        if (i == start or i == s.len) return null;
        const n = std.fmt.parseInt(u64, s[start..i], 10) catch return null;
        const mult: u64 = switch (s[i]) {
            'h' => 3_600_000,
            'm' => 60_000,
            's' => 1_000,
            else => return null,
        };
        // Units in order, each once: h, then m, then s.
        const rank: u8 = switch (s[i]) {
            'h' => 1,
            'm' => 2,
            else => 3,
        };
        if (rank <= last_unit) return null;
        last_unit = rank;
        total = std.math.add(u64, total, std.math.mul(u64, n, mult) catch return null) catch return null;
        i += 1;
    }
    return total;
}

/// "1h30m", "5m", "90s" -> as short as the value allows, for messages.
pub fn fmtDur(buf: []u8, ms: u64) []const u8 {
    const s = ms / 1000;
    const h = s / 3600;
    const m = (s % 3600) / 60;
    const sec = s % 60;
    var w: std.Io.Writer = .fixed(buf);
    if (h > 0) w.print("{d}h", .{h}) catch {};
    if (m > 0) w.print("{d}m", .{m}) catch {};
    if (sec > 0 or s == 0) w.print("{d}s", .{sec}) catch {};
    return w.buffered();
}

/// Writes `<dir>/<tx>` durably: temp name, fsync, rename, fsync of the
/// directory and of its parent (the directory may be new).
pub fn write(a: std.mem.Allocator, dir: []const u8, m: Marker) !void {
    const body = try format(a, m);
    const dz = try a.dupeSentinel(u8, dir, 0);
    sys.mkdirat(sys.AT_FDCWD, dz, 0o700) catch |e| if (sys.last_errno != sys.EEXIST) return e;
    const dfd = try sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dfd);
    const tmp = try std.fmt.allocPrintSentinel(a, ".{s}.tmp", .{m.tx}, 0);
    const name = try a.dupeSentinel(u8, m.tx, 0);
    const fd = try sys.openat(dfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600);
    {
        defer sys.close(fd);
        try sys.writeAll(fd, body);
        try sys.fsync(fd);
    }
    try sys.renameat(dfd, tmp, dfd, name);
    try sys.fsync(dfd);
    const parent = try a.dupeSentinel(u8, std.fs.path.dirname(dir) orelse "/", 0);
    const pfd = try sys.open(parent, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(pfd);
    try sys.fsync(pfd);
}

/// Removes `<dir>/<tx>` durably. False if it was not there.
pub fn remove(a: std.mem.Allocator, dir: []const u8, tx: []const u8) !bool {
    const dz = try a.dupeSentinel(u8, dir, 0);
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch |e| {
        if (sys.last_errno == sys.ENOENT) return false;
        return e;
    };
    defer sys.close(dfd);
    const name = try a.dupeSentinel(u8, tx, 0);
    sys.unlinkat(dfd, name, 0) catch |e| {
        if (sys.last_errno == sys.ENOENT) return false;
        return e;
    };
    try sys.fsync(dfd);
    return true;
}

/// The txids armed in `dir`, sorted (temp names skipped). Empty when the
/// directory does not exist.
pub fn list(a: std.mem.Allocator, dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const dz = try a.dupeSentinel(u8, dir, 0);
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch |e| {
        if (sys.last_errno == sys.ENOENT) return out.items;
        return e;
    };
    defer sys.close(dfd);
    var buf: [8192]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = dfd };
    while (try it.next()) |d| {
        if (d.name.len == 0 or d.name[0] == '.') continue;
        try out.append(a, try a.dupe(u8, d.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.items;
}

/// The marker of `tx` in `dir`, read and parsed (values owned by `a`).
pub fn read(a: std.mem.Allocator, dir: []const u8, tx: []const u8) !Marker {
    const p = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, tx }, 0);
    const fd = try sys.open(p, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = try sys.read(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    return parse(try a.dupe(u8, buf[0..len]));
}

test parseDur {
    try std.testing.expectEqual(@as(?u64, 90_000), parseDur("90s"));
    try std.testing.expectEqual(@as(?u64, 300_000), parseDur("5m"));
    try std.testing.expectEqual(@as(?u64, 3_600_000), parseDur("1h"));
    try std.testing.expectEqual(@as(?u64, 5_400_000), parseDur("1h30m"));
    try std.testing.expectEqual(@as(?u64, 150_000), parseDur("2m30s"));
    try std.testing.expectEqual(@as(?u64, null), parseDur("90"));
    try std.testing.expectEqual(@as(?u64, null), parseDur("m"));
    try std.testing.expectEqual(@as(?u64, null), parseDur("5x"));
    try std.testing.expectEqual(@as(?u64, null), parseDur("30s5m"));
    try std.testing.expectEqual(@as(?u64, null), parseDur("5m5m"));
    try std.testing.expectEqual(@as(?u64, null), parseDur(""));
}

test fmtDur {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1h30m", fmtDur(&b, 5_400_000));
    try std.testing.expectEqualStrings("5m", fmtDur(&b, 300_000));
    try std.testing.expectEqualStrings("1m30s", fmtDur(&b, 90_000));
    try std.testing.expectEqualStrings("45s", fmtDur(&b, 45_000));
}

test "marker round trip" {
    const a = std.testing.allocator;
    const m: Marker = .{ .tx = "20261219T141607.739Z-184c2d", .state_dir = "/var/lib/hostgraph", .confirm_ms = 300_000, .idle_ms = 1_800_000, .pid = 4242, .start_ticks = 12345, .boot = "f338-x", .netns = "net:[4026531840]", .unit = "hostgraph-try-184c2d.service" };
    const body = try format(a, m);
    defer a.free(body);
    const p = try parse(body);
    try std.testing.expectEqualStrings(m.tx, p.tx);
    try std.testing.expectEqualStrings(m.state_dir, p.state_dir);
    try std.testing.expectEqual(m.confirm_ms, p.confirm_ms);
    try std.testing.expectEqual(m.idle_ms, p.idle_ms);
    try std.testing.expectEqual(@as(u64, 0), p.max_ms);
    try std.testing.expectEqual(m.pid, p.pid);
    try std.testing.expectEqual(m.start_ticks, p.start_ticks);
    try std.testing.expectEqualStrings(m.netns, p.netns);
    try std.testing.expectEqualStrings(m.unit, p.unit);
    try std.testing.expectError(error.BadMarker, parse("v=1\ntx=x\n"));
    try std.testing.expectError(error.BadMarker, format(a, .{ .tx = "a\nb", .state_dir = "/s", .confirm_ms = 1, .pid = 1, .start_ticks = 1, .boot = "" }));
}

test {
    std.testing.refAllDecls(@This());
}
