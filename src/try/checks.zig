//! Health checks of a `try` (phase 3 step 6, D16): the built-ins `ssh`
//! and `units`, and `--check CMD`. Run once before the session (a check
//! that already fails refuses the start), then by the watcher when an
//! `exit` or `crash` clock starts and every 10 s while it runs, and by
//! `confirm` (every check must pass). Never during a `loss` or `max`
//! clock while the root runs. A check that fails `--check-failures N`
//! times in a row (3) triggers the unattended rollback (`check-failed`);
//! the same rule at every point, the clock's start included.
//!
//! - `ssh` (on when an ssh unit is enabled or active): `sshd -T`
//!   succeeds; the service or its socket is active; every listener of the
//!   effective configuration (the socket's `Listen=` when socket-
//!   activated, else `sshd -T`'s `listenaddress`) has a listening socket
//!   (sock_diag, no connection). A port set that differs from the start
//!   is a notice, not a failure. The banner probe (a connection that
//!   reads `SSH-`, a line in auth.log) only when the clock starts and at
//!   confirm.
//! - `units`: no unit failed that was not failed at the start
//!   (`systemd-before.txt`); Hostgraph's own units (`hostgraph-try*`,
//!   `hostgraph-recover*`) do not count.
//! - `--check CMD`: `sh -c CMD`, 10 s, as root, outside the session, in
//!   the session's network namespace; exit 0 passes.
//!
//! Each run is a `check` record in try.jsonl; a notice a `notice` record.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("../linux/sys.zig");
const sockdiag = @import("../linux/sockdiag.zig");
const systemd = @import("../units/systemd.zig");
const record = @import("record.zig");
const own = @import("../own.zig");
const jsonread = @import("../view/jsonread.zig");

pub const INTERVAL_MS: u64 = 10_000;
pub const CMD_TIMEOUT_MS: u64 = 10_000;
pub const OUTPUT_MAX: usize = 4096;
pub const BANNER_TIMEOUT_MS: i32 = 5_000;
pub const DEFAULT_FAILURES: u32 = 3;

pub const Phase = enum {
    /// Once before the session: a failure refuses the start.
    before,
    /// When an `exit` or `crash` clock starts (with the banner probe).
    start,
    /// Every 10 s while that clock runs.
    interval,
    /// At `confirm` (with the banner probe): every check must pass.
    confirm,

    pub fn probe(p: Phase) bool {
        return p == .start or p == .confirm;
    }
};

pub const Config = struct {
    ssh: bool = false,
    units: bool = false,
    cmds: []const []const u8 = &.{},
    failures: u32 = DEFAULT_FAILURES,
    /// The ssh units: `SOCKET,SERVICE` (default `ssh.socket,ssh.service`;
    /// a test sshd's with `--test-ssh-units`).
    ssh_units: []const u8 = "",
    /// `sshd -T -f PATH` (a test sshd's config, `--test-sshd-config`).
    sshd_config: []const u8 = "",

    pub fn any(c: Config) bool {
        return c.ssh or c.units or c.cmds.len > 0;
    }

    pub fn socketUnit(c: Config) []const u8 {
        if (c.ssh_units.len == 0) return "ssh.socket";
        const comma = std.mem.findScalar(u8, c.ssh_units, ',') orelse return c.ssh_units;
        return c.ssh_units[0..comma];
    }

    pub fn serviceUnit(c: Config) []const u8 {
        if (c.ssh_units.len == 0) return "ssh.service";
        const comma = std.mem.findScalar(u8, c.ssh_units, ',') orelse return "";
        return c.ssh_units[comma + 1 ..];
    }

    /// The names, for the record and messages: `ssh,units,cmd1,...`.
    pub fn names(c: Config, a: std.mem.Allocator) ![]const []const u8 {
        var l: std.ArrayList([]const u8) = .empty;
        if (c.ssh) try l.append(a, "ssh");
        if (c.units) try l.append(a, "units");
        for (c.cmds) |cmd| try l.append(a, cmd);
        return l.items;
    }
};

/// `--checks LIST`: the built-ins to run (`none`, or a comma list of
/// `ssh`, `units`). Null when LIST names something else.
pub const Builtins = struct { ssh: bool, units: bool };

pub fn parseBuiltins(list: []const u8) ?Builtins {
    if (std.mem.eql(u8, list, "none")) return .{ .ssh = false, .units = false };
    var r: Builtins = .{ .ssh = false, .units = false };
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |n| {
        if (std.mem.eql(u8, n, "ssh")) r.ssh = true else if (std.mem.eql(u8, n, "units")) r.units = true else return null;
    }
    return r;
}

pub const Result = struct {
    name: []const u8,
    ok: bool,
    /// The command's exit (`--check`), else 0 or 1.
    exit: i32 = 0,
    ms: u64 = 0,
    /// What failed, or the command's output (first 4 KiB).
    output: []const u8 = "",
    /// `ssh`: the effective port set (`22`, `22,2222`).
    ports: []const u8 = "",
    /// `ssh`: a changed port set (not a failure).
    notice: ?[]const u8 = null,
};

// ------------------------------------------------------------ pure parts

/// One listener of the effective ssh configuration.
pub const Listen = struct {
    /// Empty: every address (a socket's bare port, dual-stack).
    addr: []const u8,
    port: u16,
    v6: bool,

    fn wildcard(l: Listen) bool {
        return l.addr.len == 0 or std.mem.eql(u8, l.addr, "0.0.0.0") or std.mem.eql(u8, l.addr, "::");
    }
};

/// `HOST:PORT`, `[V6]:PORT` or a bare `PORT`.
pub fn parseListen(s: []const u8) ?Listen {
    if (s.len == 0) return null;
    if (s[0] == '[') {
        const rb = std.mem.findScalar(u8, s, ']') orelse return null;
        if (rb + 1 >= s.len or s[rb + 1] != ':') return null;
        const port = std.fmt.parseInt(u16, s[rb + 2 ..], 10) catch return null;
        return .{ .addr = s[1..rb], .port = port, .v6 = true };
    }
    if (std.mem.findScalarLast(u8, s, ':')) |c| {
        const port = std.fmt.parseInt(u16, s[c + 1 ..], 10) catch return null;
        return .{ .addr = s[0..c], .port = port, .v6 = false };
    }
    const port = std.fmt.parseInt(u16, s, 10) catch return null;
    return .{ .addr = "", .port = port, .v6 = true };
}

/// `sshd -T`'s `listenaddress` lines; without any, every address on its
/// `port` lines.
pub fn parseSshdT(a: std.mem.Allocator, text: []const u8) ![]Listen {
    var ls: std.ArrayList(Listen) = .empty;
    var ports: std.ArrayList(u16) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "listenaddress ")) {
            if (parseListen(std.mem.trim(u8, line[14..], " \r"))) |l| try ls.append(a, l);
        } else if (std.mem.startsWith(u8, line, "port ")) {
            if (std.fmt.parseInt(u16, std.mem.trim(u8, line[5..], " \r"), 10)) |p| try ports.append(a, p) else |_| {}
        }
    }
    if (ls.items.len == 0) for (ports.items) |p| try ls.append(a, .{ .addr = "", .port = p, .v6 = true });
    return ls.items;
}

/// `systemctl show -p Listen --value SOCKET`: lines `[::]:22 (Stream)`.
pub fn parseSocketListen(a: std.mem.Allocator, text: []const u8) ![]Listen {
    var ls: std.ArrayList(Listen) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \r");
        const sp = std.mem.findScalar(u8, t, ' ') orelse t.len;
        if (sp < t.len and !std.mem.eql(u8, std.mem.trim(u8, t[sp..], " "), "(Stream)")) continue;
        if (parseListen(t[0..sp])) |l| try ls.append(a, l);
    }
    return ls.items;
}

/// A listening socket covers `l`: the same port, and the same address or
/// a wildcard that takes it. `[::]` takes IPv4 only when it is
/// dual-stack (sshd sets IPV6_V6ONLY on its own IPv6 listeners); a bare
/// port (a socket unit's) is taken by a wildcard of either family (a
/// host without IPv6 has only `0.0.0.0`).
pub fn covers(l: Listen, s: sockdiag.Sock) bool {
    if (s.sport != l.port) return false;
    var b: [64]u8 = undefined;
    const sa = sockdiag.fmtAddr(&b, s.family, s.srcAddr());
    const any4 = s.family == sockdiag.AF_INET and std.mem.eql(u8, sa, "0.0.0.0");
    const any6 = s.family == sockdiag.AF_INET6 and std.mem.eql(u8, sa, "::");
    const dual = any6 and !(s.v6only orelse false);
    if (l.addr.len == 0) return any4 or any6;
    const l6 = std.mem.findScalar(u8, l.addr, ':') != null;
    if (l6) {
        if (std.mem.eql(u8, l.addr, "::")) return any6;
        return any6 or (s.family == sockdiag.AF_INET6 and std.mem.eql(u8, sa, l.addr));
    }
    if (std.mem.eql(u8, l.addr, "0.0.0.0")) return any4 or dual;
    return any4 or dual or (s.family == sockdiag.AF_INET and std.mem.eql(u8, sa, l.addr));
}

/// The listeners no socket covers.
/// The listeners without the IPv6 ones (a bare port stays: either
/// family takes it).
pub fn withoutV6(a: std.mem.Allocator, ls: []const Listen) ![]Listen {
    var out: std.ArrayList(Listen) = .empty;
    for (ls) |l| if (std.mem.findScalar(u8, l.addr, ':') == null) try out.append(a, l);
    return out.items;
}

test withoutV6 {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try withoutV6(arena.allocator(), &.{ parseListen("[::]:22").?, parseListen("0.0.0.0:22").?, parseListen("2222").? });
    try t.expectEqual(@as(usize, 2), r.len);
    try t.expectEqualStrings("0.0.0.0", r[0].addr);
    try t.expectEqual(@as(u16, 2222), r[1].port);
}

/// The checker's network namespace can make an IPv6 socket (not with
/// `ipv6.disable=1`: EAFNOSUPPORT).
fn ipv6Available() bool {
    const rc = linux.syscall3(.socket, 10, sys.SOCK_STREAM | sys.SOCK_CLOEXEC, 0);
    const fd: isize = @bitCast(rc);
    if (fd < 0) return linux.errno(rc) != .AFNOSUPPORT;
    sys.close(@intCast(fd));
    return true;
}

pub fn missing(a: std.mem.Allocator, ls: []const Listen, socks: []const sockdiag.Sock) ![]Listen {
    var out: std.ArrayList(Listen) = .empty;
    outer: for (ls) |l| {
        for (socks) |s| if (covers(l, s)) continue :outer;
        try out.append(a, l);
    }
    return out.items;
}

/// The sorted, distinct ports: `22,2222`.
pub fn portSet(a: std.mem.Allocator, ls: []const Listen) ![]const u8 {
    var ps: std.ArrayList(u16) = .empty;
    for (ls) |l| if (std.mem.findScalar(u16, ps.items, l.port) == null) try ps.append(a, l.port);
    std.mem.sort(u16, ps.items, {}, std.sort.asc(u16));
    var out: std.ArrayList(u8) = .empty;
    for (ps.items, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{d}", .{p});
    }
    return out.items;
}

/// A changed port set: the notice, else null.
pub fn portNotice(a: std.mem.Allocator, start: []const u8, now: []const u8) ?[]const u8 {
    if (start.len == 0 or now.len == 0 or std.mem.eql(u8, start, now)) return null;
    return std.fmt.allocPrint(a, "ssh now listens on {s} (was {s}): confirm from a new login on {s}", .{ now, start, now }) catch null;
}

/// Failures in a row per check; `update` names the first check that
/// reached the limit with this round.
pub const Counters = struct {
    names: std.ArrayList([]const u8) = .empty,
    counts: std.ArrayList(u32) = .empty,

    pub fn update(c: *Counters, a: std.mem.Allocator, rs: []const Result, limit: u32) !?[]const u8 {
        var hit: ?[]const u8 = null;
        for (rs) |r| {
            const i = for (c.names.items, 0..) |n, k| {
                if (std.mem.eql(u8, n, r.name)) break k;
            } else blk: {
                try c.names.append(a, try a.dupe(u8, r.name));
                try c.counts.append(a, 0);
                break :blk c.names.items.len - 1;
            };
            c.counts.items[i] = if (r.ok) 0 else c.counts.items[i] + 1;
            if (hit == null and c.counts.items[i] >= limit) hit = r.name;
        }
        return hit;
    }

    pub fn count(c: *const Counters, name: []const u8) u32 {
        for (c.names.items, 0..) |n, k| if (std.mem.eql(u8, n, name)) return c.counts.items[k];
        return 0;
    }
};

// ------------------------------------------------------ the checks file

/// `<txdir>/checks`: what `try` chose (key=value lines, `cmd=` repeated),
/// written before the watcher starts; the watcher and `confirm` read it.
pub const FILE = "checks";

pub fn format(a: std.mem.Allocator, c: Config, start_ports: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "v=1\nssh={d}\nunits={d}\nfailures={d}\nssh_units={s}\nsshd_config={s}\nssh_ports={s}\n", .{
        @intFromBool(c.ssh), @intFromBool(c.units), c.failures, c.ssh_units, c.sshd_config, start_ports,
    });
    for (c.cmds) |cmd| {
        if (std.mem.findScalar(u8, cmd, '\n') != null) return error.BadCommand;
        try o.print(a, "cmd={s}\n", .{cmd});
    }
    return o.items;
}

pub const Loaded = struct { config: Config, start_ports: []const u8 };

pub fn parse(a: std.mem.Allocator, body: []const u8) !Loaded {
    var c: Config = .{};
    var ports: []const u8 = "";
    var cmds: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const eq = std.mem.findScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = l[eq + 1 ..];
        if (std.mem.eql(u8, k, "ssh")) c.ssh = std.mem.eql(u8, v, "1");
        if (std.mem.eql(u8, k, "units")) c.units = std.mem.eql(u8, v, "1");
        if (std.mem.eql(u8, k, "failures")) c.failures = std.fmt.parseInt(u32, v, 10) catch DEFAULT_FAILURES;
        if (std.mem.eql(u8, k, "ssh_units")) c.ssh_units = v;
        if (std.mem.eql(u8, k, "sshd_config")) c.sshd_config = v;
        if (std.mem.eql(u8, k, "ssh_ports")) ports = v;
        if (std.mem.eql(u8, k, "cmd")) try cmds.append(a, v);
    }
    c.cmds = cmds.items;
    return .{ .config = c, .start_ports = ports };
}

/// Absent: a `try` without checks.
pub fn load(a: std.mem.Allocator, txdir: []const u8) own.Answer(Loaded) {
    const p = std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, FILE }) catch return .{ .err = "out of memory" };
    return switch (own.read(a, p, 1 << 20)) {
        .absent => .absent,
        .err => |e| .{ .err = e },
        .there => |b| if (std.mem.startsWith(u8, b, "v=1\n")) .{ .there = parse(a, b) catch return .{ .err = "out of memory" } } else .{ .err = "damaged" },
    };
}

/// Written through a temp name, synced (the watcher reads it at start).
pub fn save(a: std.mem.Allocator, txdir: []const u8, c: Config, start_ports: []const u8) !void {
    const body = try format(a, c, start_ports);
    const dz = try a.dupeSentinel(u8, txdir, 0);
    const dirfd = try sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dirfd);
    const tmp = try std.fmt.allocPrintSentinel(a, ".{s}.{d}.tmp", .{ FILE, sys.getpid() }, 0);
    {
        const fd = try sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, body);
        try sys.fsync(fd);
    }
    try sys.renameat(dirfd, tmp, dirfd, FILE);
    try sys.fsync(dirfd);
}

test format {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c: Config = .{ .ssh = true, .units = true, .cmds = &.{ "curl -fsS http://localhost/", "true" }, .failures = 5 };
    const l = try parse(a, try format(a, c, "22"));
    try t.expect(l.config.ssh and l.config.units);
    try t.expectEqual(@as(u32, 5), l.config.failures);
    try t.expectEqual(@as(usize, 2), l.config.cmds.len);
    try t.expectEqualStrings("true", l.config.cmds[1]);
    try t.expectEqualStrings("22", l.start_ports);
    try t.expectError(error.BadCommand, format(a, .{ .cmds = &.{"a\nb"} }, ""));
}

// ------------------------------------------------------------- the runs

const env = [_:null]?[*:0]const u8{ "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "HOME=/root" };

fn monoMs() u64 {
    const t = sys.clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}

fn systemctl(a: std.mem.Allocator, args: []const []const u8, out: []u8) ?sys.RunResult {
    const sc = systemd.systemctlPath() orelse return null;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.append(a, sc) catch return null;
    for (args) |x| argv.append(a, (a.dupeSentinel(u8, x, 0) catch return null).ptr) catch return null;
    argv.append(a, null) catch return null;
    return sys.runCaptureOpt(@ptrCast(argv.items.ptr), &env, null, out, 10_000, false) catch null;
}

fn active(a: std.mem.Allocator, unit: []const u8) bool {
    if (unit.len == 0) return false;
    var ob: [256]u8 = undefined;
    const r = systemctl(a, &.{ "is-active", "--quiet", unit }, &ob) orelse return false;
    return r.status == 0;
}

fn enabled(a: std.mem.Allocator, unit: []const u8) bool {
    if (unit.len == 0) return false;
    var ob: [256]u8 = undefined;
    const r = systemctl(a, &.{ "is-enabled", "--quiet", unit }, &ob) orelse return false;
    return r.status == 0;
}

/// Whether the ssh built-in is on: an ssh unit enabled or active.
pub fn sshUnitPresent(a: std.mem.Allocator, c: Config) bool {
    for ([_][]const u8{ c.serviceUnit(), c.socketUnit() }) |u| if (active(a, u) or enabled(a, u)) return true;
    return false;
}

fn sshdPath() ?[*:0]const u8 {
    for ([_][*:0]const u8{ "/usr/sbin/sshd", "/usr/bin/sshd", "/sbin/sshd" }) |p| {
        var stx: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, p, 0, &stx)) |_| return p else |_| {}
    }
    return null;
}

/// The ssh built-in. `start_ports`: the port set before the session
/// (empty before it).
pub fn sshCheck(a: std.mem.Allocator, c: Config, phase: Phase, start_ports: []const u8) Result {
    const t0 = monoMs();
    var r = sshRun(a, c, phase, start_ports);
    r.ms = monoMs() - t0;
    return r;
}

fn sshRun(a: std.mem.Allocator, c: Config, phase: Phase, start_ports: []const u8) Result {
    const fail = struct {
        fn f(al: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Result {
            return .{ .name = "ssh", .ok = false, .exit = 1, .output = std.fmt.allocPrint(al, fmt, args) catch "out of memory" };
        }
    }.f;
    // 1. The configuration parses.
    const sshd = sshdPath() orelse return fail(a, "no sshd binary", .{});
    const ob = a.alloc(u8, 256 << 10) catch return fail(a, "out of memory", .{});
    const cfgz: [*:0]const u8 = if (c.sshd_config.len > 0) (a.dupeSentinel(u8, c.sshd_config, 0) catch return fail(a, "out of memory", .{})).ptr else "/etc/ssh/sshd_config";
    const argv = [_:null]?[*:0]const u8{ sshd, "-T", "-f", cfgz };
    const t = sys.runCapture(&argv, &env, null, ob, 10_000) catch return fail(a, "sshd -T could not run", .{});
    if (t.status != 0 or t.timed_out) {
        const out = std.mem.trim(u8, t.out[0..@min(t.out.len, 512)], " \n");
        return fail(a, "sshd -T fails (exit {d}): {s}", .{ t.status, out });
    }
    // 2. The service or its socket is active.
    const sock_active = active(a, c.socketUnit());
    if (!sock_active and !active(a, c.serviceUnit()))
        return fail(a, "neither {s} nor {s} is active", .{ c.serviceUnit(), c.socketUnit() });
    // 3. Every listener of the effective configuration listens.
    var ls: []Listen = &.{};
    if (sock_active) {
        var lb: [4096]u8 = undefined;
        if (systemctl(a, &.{ "show", "-p", "Listen", "--value", c.socketUnit() }, &lb)) |sr| {
            ls = parseSocketListen(a, sr.out) catch &.{};
        }
    }
    if (ls.len == 0) ls = parseSshdT(a, t.out) catch &.{};
    if (ls.len == 0) return fail(a, "no port in the effective configuration", .{});
    const ports = portSet(a, ls) catch "";
    // A kernel without IPv6 (`ipv6.disable=1`: no AF_INET6 socket) has
    // no `[::]` to bind: sshd goes on with the others, so do we.
    const no_v6 = !ipv6Available();
    if (no_v6) ls = withoutV6(a, ls) catch ls;
    if (ls.len == 0) return fail(a, "no IPv4 listener in the effective configuration, and this kernel has no IPv6", .{});
    const socks = sockdiag.listening(a) catch return fail(a, "the listening sockets cannot be read (sock_diag)", .{});
    const miss = missing(a, ls, socks) catch &.{};
    if (miss.len > 0) {
        var w: std.ArrayList(u8) = .empty;
        for (miss) |m| {
            if (w.items.len > 0) w.appendSlice(a, ", ") catch {};
            if (m.addr.len == 0) w.print(a, "port {d}", .{m.port}) catch {} else if (m.v6) w.print(a, "[{s}]:{d}", .{ m.addr, m.port }) catch {} else w.print(a, "{s}:{d}", .{ m.addr, m.port }) catch {};
        }
        var r = fail(a, "no listening socket for {s}", .{w.items});
        r.ports = ports;
        return r;
    }
    var r: Result = .{ .name = "ssh", .ok = true, .ports = ports, .notice = portNotice(a, start_ports, ports) };
    // 4. The banner, at the clock's start and at confirm only.
    if (phase.probe()) {
        if (banner(ls[0])) |why| {
            r.ok = false;
            r.exit = 1;
            r.output = std.fmt.allocPrint(a, "banner probe on port {d}: {s}", .{ ls[0].port, why }) catch "banner probe failed";
        } else r.output = std.fmt.allocPrint(a, "ports {s}; banner on port {d}", .{ ports, ls[0].port }) catch "";
    } else r.output = std.fmt.allocPrint(a, "ports {s}", .{ports}) catch "";
    if (no_v6 and r.ok) r.output = std.fmt.allocPrint(a, "{s} (no IPv6 in this kernel: IPv6 listeners not checked)", .{r.output}) catch r.output;
    return r;
}

/// Where the banner probe connects for a listener: its address, or
/// loopback of its family for a wildcard (sshd sets IPV6_V6ONLY on its
/// IPv6 listeners: `[::]` alone does not take 127.0.0.1); a bare port
/// (a socket unit, dual-stack or not) both.
pub const Target = struct { v6: bool, addr: []const u8 };

pub fn probeTargets(l: Listen) [2]?Target {
    if (l.addr.len == 0) return .{ .{ .v6 = false, .addr = "127.0.0.1" }, .{ .v6 = true, .addr = "::1" } };
    if (std.mem.eql(u8, l.addr, "0.0.0.0")) return .{ .{ .v6 = false, .addr = "127.0.0.1" }, null };
    if (std.mem.eql(u8, l.addr, "::")) return .{ .{ .v6 = true, .addr = "::1" }, null };
    if (std.mem.findScalar(u8, l.addr, ':') != null) return .{ .{ .v6 = true, .addr = l.addr }, null };
    return .{ .{ .v6 = false, .addr = l.addr }, null };
}

test probeTargets {
    const t = std.testing;
    const a = probeTargets(parseListen("[::]:22").?);
    try t.expect(a[0].?.v6 and a[1] == null);
    try t.expectEqualStrings("::1", a[0].?.addr);
    const b = probeTargets(parseListen("0.0.0.0:22").?);
    try t.expectEqualStrings("127.0.0.1", b[0].?.addr);
    const c = probeTargets(parseListen("22").?);
    try t.expect(!c[0].?.v6 and c[1].?.v6);
    const d = probeTargets(parseListen("10.0.0.5:22").?);
    try t.expectEqualStrings("10.0.0.5", d[0].?.addr);
}

/// The banner probe on `l`: null when a target answers `SSH-`, else why
/// the first did not.
fn banner(l: Listen) ?[]const u8 {
    var first: ?[]const u8 = null;
    for (probeTargets(l)) |t0| {
        const t = t0 orelse continue;
        const why = bannerAt(t, l.port) orelse return null;
        if (first == null) first = why;
    }
    return first;
}

fn bannerAt(t: Target, port: u16) ?[]const u8 {
    const fam: u32 = if (t.v6) 10 else 2;
    const fd_rc = linux.syscall3(.socket, fam, sys.SOCK_STREAM | sys.SOCK_CLOEXEC | sys.SOCK_NONBLOCK, 0);
    const fd_s: isize = @bitCast(fd_rc);
    if (fd_s < 0) return "socket failed";
    const fd: sys.fd_t = @intCast(fd_s);
    defer sys.close(fd);
    var rc: usize = 0;
    if (fam == 2) {
        var sa = std.mem.zeroes(linux.sockaddr.in);
        sa.family = 2;
        sa.port = std.mem.nativeToBig(u16, port);
        const ip = parse4(t.addr) orelse return "bad address";
        sa.addr = @bitCast(ip);
        rc = linux.syscall3(.connect, @intCast(fd), @intFromPtr(&sa), @sizeOf(linux.sockaddr.in));
    } else {
        var sa = std.mem.zeroes(linux.sockaddr.in6);
        sa.family = 10;
        sa.port = std.mem.nativeToBig(u16, port);
        sa.addr = parse6(t.addr) orelse return "bad address";
        rc = linux.syscall3(.connect, @intCast(fd), @intFromPtr(&sa), @sizeOf(linux.sockaddr.in6));
    }
    const e = linux.errno(rc);
    if (e != .SUCCESS and e != .INPROGRESS) return "connection refused";
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    const deadline = monoMs() + BANNER_TIMEOUT_MS;
    while (n < buf.len) {
        const now = monoMs();
        if (now >= deadline) return "no banner within 5 s";
        var fds = [_]sys.pollfd{.{ .fd = fd, .events = sys.POLLIN, .revents = 0 }};
        _ = sys.poll(&fds, @intCast(deadline - now)) catch return "poll failed";
        if (fds[0].revents == 0) continue;
        const k = sys.read(fd, buf[n..]) catch return "connection refused or reset";
        if (k == 0) return "closed before the banner";
        n += k;
        if (std.mem.findScalar(u8, buf[0..n], '\n') != null) break;
    }
    if (!std.mem.startsWith(u8, buf[0..n], "SSH-")) return "no SSH banner";
    return null;
}

fn parse4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        if (i >= 4) return null;
        out[i] = std.fmt.parseInt(u8, p, 10) catch return null;
    }
    return if (i == 4) out else null;
}

fn parse6(s: []const u8) ?[16]u8 {
    const a = std.Io.net.Ip6Address.parse(s, 0) catch return null;
    return a.bytes;
}

/// The units built-in: no unit failed that was not failed at the start.
pub fn unitsCheck(a: std.mem.Allocator, txdir: []const u8) Result {
    const t0 = monoMs();
    var r: Result = .{ .name = "units", .ok = true };
    defer r.ms = monoMs() - t0;
    const p = std.fmt.allocPrint(a, "{s}/systemd-before.txt", .{txdir}) catch return .{ .name = "units", .ok = false, .exit = 1, .output = "out of memory" };
    var before_failed: std.ArrayList([]const u8) = .empty;
    if (readAll(a, p)) |text| {
        if (systemd.parse(a, text)) |s| {
            for (s.units) |u| if (u.isFailed()) before_failed.append(a, u.name) catch {};
        } else |_| {}
    }
    const now = systemd.take(a) catch {
        r.ok = false;
        r.exit = 1;
        r.output = "systemctl list-units failed";
        return r;
    };
    var w: std.ArrayList(u8) = .empty;
    for (now.units) |u| {
        if (!u.isFailed()) continue;
        // Hostgraph's own (a watcher's restarts, the backstop, recover):
        // the try's machinery, not the host's health.
        if (std.mem.startsWith(u8, u.name, "hostgraph-try") or std.mem.startsWith(u8, u.name, "hostgraph-recover")) continue;
        var was = false;
        for (before_failed.items) |b| if (std.mem.eql(u8, b, u.name)) {
            was = true;
            break;
        };
        if (was) continue;
        if (w.items.len > 0) w.appendSlice(a, ", ") catch {};
        w.appendSlice(a, u.name) catch {};
    }
    if (w.items.len > 0) {
        r.ok = false;
        r.exit = 1;
        r.output = std.fmt.allocPrint(a, "failed since the start: {s}", .{w.items}) catch "failed units";
    }
    return r;
}

/// Before the session, the units check compares with the live state of
/// now: nothing can have failed since. Its run is the snapshot itself.
pub fn unitsBefore(a: std.mem.Allocator) Result {
    const t0 = monoMs();
    _ = systemd.take(a) catch return .{ .name = "units", .ok = false, .exit = 1, .output = "systemctl list-units failed", .ms = monoMs() - t0 };
    return .{ .name = "units", .ok = true, .ms = monoMs() - t0 };
}

fn readAll(a: std.mem.Allocator, p: []const u8) ?[]const u8 {
    const pz = a.dupeSentinel(u8, p, 0) catch return null;
    const fd = sys.open(pz, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var l: std.ArrayList(u8) = .empty;
    var b: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &b) catch return null;
        if (n == 0) break;
        l.appendSlice(a, b[0..n]) catch return null;
    }
    return l.items;
}

/// `--check CMD`: `sh -c CMD`, 10 s, output's first 4 KiB.
pub fn cmdCheck(a: std.mem.Allocator, cmd: []const u8) Result {
    const t0 = monoMs();
    const cz = a.dupeSentinel(u8, cmd, 0) catch return .{ .name = cmd, .ok = false, .exit = -1, .output = "out of memory" };
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cz };
    const ob = a.alloc(u8, OUTPUT_MAX) catch return .{ .name = cmd, .ok = false, .exit = -1, .output = "out of memory" };
    const r = sys.runCapture(&argv, &env, "/", ob, CMD_TIMEOUT_MS) catch
        return .{ .name = cmd, .ok = false, .exit = -1, .output = "could not run sh", .ms = monoMs() - t0 };
    const ms = monoMs() - t0;
    if (r.timed_out) return .{ .name = cmd, .ok = false, .exit = -1, .output = std.fmt.allocPrint(a, "{s}(killed after 10 s)", .{r.out}) catch "killed after 10 s", .ms = ms };
    return .{ .name = cmd, .ok = r.status == 0, .exit = @intCast(r.status), .output = r.out, .ms = ms };
}

/// Joins the session's network namespace (the marker's `netns`: a
/// /run/netns name or the supervisor's /proc path; empty: PID 1's) for
/// the checks of a process that runs outside it (`confirm`). Null when
/// joined or already there, else why not.
pub fn enterNetns(a: std.mem.Allocator, marker_netns: []const u8) ?[]const u8 {
    const path = if (marker_netns.len > 0) marker_netns else "/proc/1/ns/net";
    const pz = a.dupeSentinel(u8, path, 0) catch return "out of memory";
    var want: sys.Statx = undefined;
    var have: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, pz, 0, &want) catch return std.fmt.allocPrint(a, "{s} is gone", .{path}) catch "gone";
    if (sys.statx(sys.AT_FDCWD, "/proc/self/ns/net", 0, &have)) |_| {
        if (have.ino == want.ino and have.dev_major == want.dev_major and have.dev_minor == want.dev_minor) return null;
    } else |_| {}
    const fd = sys.open(pz, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return std.fmt.allocPrint(a, "{s}: errno {d}", .{ path, sys.last_errno }) catch "open";
    defer sys.close(fd);
    const CLONE_NEWNET: usize = 0x40000000;
    const e = sys.errnoOf(linux.syscall2(.setns, @intCast(fd), CLONE_NEWNET));
    if (e != 0) return std.fmt.allocPrint(a, "setns {s}: errno {d}", .{ path, e }) catch "setns";
    return null;
}

/// Every check of `c` once. `txdir`: the session's (for `units`; empty
/// before it). `start_ports`: the ssh port set at the start.
pub fn runAll(a: std.mem.Allocator, c: Config, phase: Phase, txdir: []const u8, start_ports: []const u8) []Result {
    var out: std.ArrayList(Result) = .empty;
    if (c.ssh) out.append(a, sshCheck(a, c, phase, start_ports)) catch {};
    if (c.units) out.append(a, if (phase == .before) unitsBefore(a) else unitsCheck(a, txdir)) catch {};
    for (c.cmds) |cmd| out.append(a, cmdCheck(a, cmd)) catch {};
    return out.items;
}

/// The `check` records (and a `notice` for a changed port set).
pub fn recordAll(a: std.mem.Allocator, txdir: []const u8, phase: Phase, rs: []const Result) void {
    for (rs) |r| {
        const f = record.Fields.init(a);
        f.w.fieldStr("name", r.name) catch {};
        f.w.fieldStr("phase", @tagName(phase)) catch {};
        f.w.fieldBool("ok", r.ok) catch {};
        f.w.fieldInt("exit", r.exit) catch {};
        f.w.fieldInt("ms", r.ms) catch {};
        if (r.ports.len > 0) f.w.fieldStr("ports", r.ports) catch {};
        f.w.fieldStr("output", r.output[0..@min(r.output.len, OUTPUT_MAX)]) catch {};
        _ = record.append(a, txdir, .check, f, false) catch {};
        if (r.notice) |n| {
            const g = record.Fields.init(a);
            g.w.fieldStr("check", r.name) catch {};
            g.w.fieldStr("text", n) catch {};
            _ = record.append(a, txdir, .notice, g, false) catch {};
        }
    }
}

/// The watcher's failures in a row of check `name`, from the record
/// (`check` records of its runs: `start`, `interval`; `confirm`'s runs do
/// not count, as for the watcher's own counter).
pub fn inARow(recs: []const jsonread.Value, name: []const u8) u32 {
    var n: u32 = 0;
    for (recs) |v| {
        if (!std.mem.eql(u8, jsonread.Value.str(v.get("type")) orelse "", "check")) continue;
        if (!std.mem.eql(u8, jsonread.Value.str(v.get("name")) orelse "", name)) continue;
        const ph = jsonread.Value.str(v.get("phase")) orelse "";
        if (!std.mem.eql(u8, ph, "start") and !std.mem.eql(u8, ph, "interval")) continue;
        n = if (jsonread.Value.boolean(v.get("ok"))) 0 else n + 1;
    }
    return n;
}

test inARow {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const body =
        \\{"v":1,"seq":0,"type":"check","name":"ssh","phase":"before","ok":false}
        \\{"v":1,"seq":1,"type":"check","name":"ssh","phase":"start","ok":false}
        \\{"v":1,"seq":2,"type":"check","name":"units","phase":"start","ok":false}
        \\{"v":1,"seq":3,"type":"check","name":"ssh","phase":"interval","ok":true}
        \\{"v":1,"seq":4,"type":"check","name":"ssh","phase":"interval","ok":false}
        \\{"v":1,"seq":5,"type":"check","name":"ssh","phase":"confirm","ok":false}
        \\{"v":1,"seq":6,"type":"check","name":"ssh","phase":"interval","ok":false}
        \\
    ;
    const recs = try record.parseAll(arena.allocator(), body);
    try t.expectEqual(@as(u32, 2), inARow(recs, "ssh"));
    try t.expectEqual(@as(u32, 1), inARow(recs, "units"));
    try t.expectEqual(@as(u32, 0), inARow(recs, "cmd"));
    try t.expectEqual(@as(u32, 0), inARow(recs[0..4], "ssh"));
}

/// The name of the first failing result.
pub fn firstFailingName(rs: []const Result) ?[]const u8 {
    for (rs) |r| if (!r.ok) return r.name;
    return null;
}

/// `exit N`, or for a command that did not finish `killed after 10 s`
/// (or `not run`).
pub fn exitText(buf: []u8, r: Result) []const u8 {
    if (r.exit >= 0) return std.fmt.bufPrint(buf, "exit {d}", .{r.exit}) catch "exit ?";
    if (std.mem.endsWith(u8, r.output, "(killed after 10 s)")) return "killed after 10 s";
    return "not run";
}

/// The first failing result, for a message: `NAME (exit N): OUTPUT`
/// (a built-in: `NAME: WHAT`; no output: `NAME (exit N)`).
pub fn firstFailure(a: std.mem.Allocator, rs: []const Result) ?[]const u8 {
    for (rs) |r| if (!r.ok) {
        const o0 = std.mem.trim(u8, r.output, " \n");
        const o = if (o0.len > 300) o0[0..300] else o0;
        const builtin = std.mem.eql(u8, r.name, "ssh") or std.mem.eql(u8, r.name, "units");
        if (builtin) return std.fmt.allocPrint(a, "{s}: {s}", .{ r.name, o }) catch r.name;
        if (r.exit < 0) return std.fmt.allocPrint(a, "{s}: {s}", .{ r.name, o }) catch r.name;
        if (o.len == 0) return std.fmt.allocPrint(a, "{s} (exit {d})", .{ r.name, r.exit }) catch r.name;
        return std.fmt.allocPrint(a, "{s} (exit {d}): {s}", .{ r.name, r.exit, o }) catch r.name;
    };
    return null;
}

test firstFailure {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("false (exit 1)", firstFailure(a, &.{.{ .name = "false", .ok = false, .exit = 1 }}).?);
    try t.expectEqualStrings("x (exit 3): down", firstFailure(a, &.{.{ .name = "x", .ok = false, .exit = 3, .output = "down\n" }}).?);
    try t.expectEqualStrings("ssh: sshd -T fails", firstFailure(a, &.{ .{ .name = "units", .ok = true }, .{ .name = "ssh", .ok = false, .exit = 1, .output = "sshd -T fails" } }).?);
    try t.expect(firstFailure(a, &.{.{ .name = "units", .ok = true }}) == null);
}

test parseListen {
    const t = std.testing;
    const a = parseListen("0.0.0.0:22").?;
    try t.expectEqualStrings("0.0.0.0", a.addr);
    try t.expectEqual(@as(u16, 22), a.port);
    try t.expect(!a.v6);
    const b = parseListen("[::]:2222").?;
    try t.expectEqualStrings("::", b.addr);
    try t.expect(b.v6);
    const c = parseListen("22").?;
    try t.expectEqualStrings("", c.addr);
    try t.expect(parseListen("x:y") == null);
}

test parseSshdT {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ls = try parseSshdT(a, "port 22\naddressfamily any\nlistenaddress [::]:22\nlistenaddress 0.0.0.0:22\n");
    try t.expectEqual(@as(usize, 2), ls.len);
    try t.expectEqualStrings("22", try portSet(a, ls));
    const ps = try parseSshdT(a, "port 2222\nport 22\n");
    try t.expectEqualStrings("22,2222", try portSet(a, ps));
    const sl = try parseSocketListen(a, "[::]:22 (Stream)\n0.0.0.0:2222 (Stream)\n/run/x (Datagram)\n");
    try t.expectEqual(@as(usize, 2), sl.len);
    try t.expectEqualStrings("22,2222", try portSet(a, sl));
}

fn sock4(ip: [4]u8, port: u16) sockdiag.Sock {
    var s = std.mem.zeroes(sockdiag.Sock);
    s.family = sockdiag.AF_INET;
    s.sport = port;
    @memcpy(s.src[0..4], &ip);
    return s;
}

fn sock6any(port: u16) sockdiag.Sock {
    var s = std.mem.zeroes(sockdiag.Sock);
    s.family = sockdiag.AF_INET6;
    s.sport = port;
    s.v6only = false;
    return s;
}

test covers {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const any4 = sock4(.{ 0, 0, 0, 0 }, 22);
    const lo = sock4(.{ 10, 251, 1, 2 }, 22);
    try t.expect(covers(parseListen("0.0.0.0:22").?, any4));
    try t.expect(covers(parseListen("0.0.0.0:22").?, sock6any(22)));
    try t.expect(covers(parseListen("[::]:22").?, sock6any(22)));
    try t.expect(!covers(parseListen("[::]:22").?, any4));
    try t.expect(covers(parseListen("10.251.1.2:22").?, lo));
    try t.expect(covers(parseListen("10.251.1.2:22").?, any4));
    try t.expect(!covers(parseListen("10.251.1.3:22").?, lo));
    try t.expect(!covers(parseListen("0.0.0.0:2222").?, any4));
    try t.expect(covers(parseListen("22").?, any4));
    try t.expect(covers(parseListen("22").?, sock6any(22)));
    // sshd's own [::] listener (IPV6_V6ONLY) does not take IPv4.
    var only6 = sock6any(22);
    only6.v6only = true;
    try t.expect(!covers(parseListen("0.0.0.0:22").?, only6));
    try t.expect(!covers(parseListen("10.251.1.2:22").?, only6));
    try t.expect(covers(parseListen("[::]:22").?, only6));
    try t.expect(!covers(parseListen("[::]:22").?, any4));
    const m = try missing(a, &.{ parseListen("0.0.0.0:22").?, parseListen("0.0.0.0:2222").? }, &.{any4});
    try t.expectEqual(@as(usize, 1), m.len);
    try t.expectEqual(@as(u16, 2222), m[0].port);
}

test portNotice {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(portNotice(a, "22", "22") == null);
    try t.expect(portNotice(a, "", "22") == null);
    try t.expectEqualStrings("ssh now listens on 2222 (was 22): confirm from a new login on 2222", portNotice(a, "22", "2222").?);
}

test Counters {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Counters = .{};
    const bad = [_]Result{ .{ .name = "units", .ok = false }, .{ .name = "x", .ok = true } };
    const good = [_]Result{ .{ .name = "units", .ok = true }, .{ .name = "x", .ok = true } };
    try t.expect((try c.update(a, &bad, 3)) == null);
    try t.expect((try c.update(a, &bad, 3)) == null);
    try t.expect((try c.update(a, &good, 3)) == null);
    try t.expectEqual(@as(u32, 0), c.count("units"));
    try t.expect((try c.update(a, &bad, 3)) == null);
    try t.expect((try c.update(a, &bad, 3)) == null);
    try t.expectEqualStrings("units", (try c.update(a, &bad, 3)).?);
}

test parseBuiltins {
    const t = std.testing;
    try t.expect(!parseBuiltins("none").?.ssh);
    try t.expect(parseBuiltins("ssh").?.ssh);
    try t.expect(!parseBuiltins("ssh").?.units);
    try t.expect(parseBuiltins("ssh,units").?.units);
    try t.expect(parseBuiltins("http") == null);
}

test {
    std.testing.refAllDecls(@This());
}
