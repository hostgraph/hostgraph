//! `hostgraph trace -- CMD` and `hostgraph begin`: option parsing, the
//! nesting refusal, and $SHELL resolution. The supervisor itself is
//! supervisor/session.zig.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const session = @import("../supervisor/session.zig");
const control = @import("../supervisor/control.zig");
const shellrc = @import("../supervisor/shellrc.zig");
const FsyncPolicy = @import("../capture/capture.zig").FsyncPolicy;
const arm = @import("../try/arm.zig");
const arming = @import("../try/arming.zig");
const login = @import("../try/login.zig");
const checks = @import("../try/checks.zig");

pub const usage_trace =
    \\  hostgraph trace [OPTIONS] -- COMMAND [ARGS...]
    \\  hostgraph begin [OPTIONS]      supervised interactive $SHELL
    \\      OPTIONS: --state-dir DIR, --max-copy-size BYTES[K|M|G],
    \\               --fsync group|all, --fsync-interval MS, --landlock,
    \\               --risk-zone DIR (repeatable; default /etc; none: no pre-copy)
    \\  hostgraph try --confirm DUR [OPTIONS] [--idle DUR] [--max-duration DUR]
    \\                [--no-keepalive] [--check CMD]... [--checks ssh,units|none]
    \\                [--check-failures N] [-- COMMAND [ARGS...]]
    \\                                 as trace (a shell, as begin, without COMMAND),
    \\                                 rolled back unless confirmed within DUR (90s,
    \\                                 5m, 1h) of the end or of a lost connection,
    \\                                 or when a health check fails N times (3)
    \\
;

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    sys.exit(2);
}

pub fn parseSize(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var mult: u64 = 1;
    var digits = s;
    switch (s[s.len - 1]) {
        'K', 'k' => mult = 1024,
        'M', 'm' => mult = 1024 * 1024,
        'G', 'g' => mult = 1024 * 1024 * 1024,
        else => {},
    }
    if (mult != 1) digits = s[0 .. s.len - 1];
    const v = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.mul(u64, v, mult) catch null;
}

/// Refuse to start a session inside a session (detected by cgroup, so
/// `env -i` does not hide it). Exits 2.
fn refuseNested() void {
    var b: [512]u8 = undefined;
    const tx = control.sessionOf(0, &b) orelse return;
    sys.stderrPrint("hostgraph: already inside session {s}; nested sessions are not supported.\n" ++
        "hostgraph: 'hostgraph checkpoint LABEL' marks a point; 'exit' ends the session.\n", .{control.shortId(tx)});
    sys.exit(2);
}

/// Canonical path of an existing file (symlinks resolved), NUL-terminated.
fn canonical(gpa: std.mem.Allocator, path: [:0]const u8) ?[:0]u8 {
    const fd = sys.open(path, sys.O_PATH | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var pb: [48]u8 = undefined;
    var out: [4096]u8 = undefined;
    const l = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), &out) catch return null;
    return gpa.dupeSentinel(u8, l, 0) catch null;
}

pub fn selfExe(gpa: std.mem.Allocator) []const u8 {
    var out: [4096]u8 = undefined;
    const l = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &out) catch return "";
    return gpa.dupe(u8, l) catch "";
}

fn shellFromEnv(gpa: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8) session.Shell {
    var i: usize = 0;
    var want: [:0]const u8 = "/bin/sh";
    while (envp[i]) |e| : (i += 1) {
        const v = std.mem.span(e);
        if (std.mem.startsWith(u8, v, "SHELL=") and v.len > 6) want = v[6.. :0];
    }
    const path = canonical(gpa, want) orelse canonical(gpa, "/bin/sh") orelse die("cannot find a shell ($SHELL={s})", .{want});
    return .{ .path = path, .kind = shellrc.kindOf(path) };
}

/// `hostgraph try`: the try options, the refusals (D12), then a trace or
/// a shell session armed before its command starts (session.zig, arming).
pub fn mainTry(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    refuseNested();
    var rest: std.ArrayList([*:0]const u8) = .empty;
    var o: arming.Opts = .{ .confirm_ms = 0, .shell = true };
    var idle_given = false;
    var builtins: ?checks.Builtins = null;
    var cmds: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--")) {
            o.shell = false;
            rest.appendSlice(gpa, args[i..]) catch die("out of memory", .{});
            break;
        } else if (std.mem.eql(u8, a, "--confirm") or std.mem.eql(u8, a, "--idle") or std.mem.eql(u8, a, "--max-duration")) {
            i += 1;
            if (i >= args.len) die("{s} needs a duration (90s, 5m, 1h)", .{a});
            const v = std.mem.span(args[i]);
            const ms = arm.parseDur(v) orelse die("{s} {s}: not a duration (90s, 5m, 1h, 1h30m)", .{ a, v });
            if (std.mem.eql(u8, a, "--confirm")) {
                if (ms < 30_000 or ms > 24 * 3_600_000) die("--confirm must be between 30s and 24h", .{});
                o.confirm_ms = ms;
            } else if (std.mem.eql(u8, a, "--idle")) {
                if (ms < 60_000) die("--idle must be at least 1m", .{});
                o.idle_ms = ms;
                idle_given = true;
            } else {
                if (ms < 60_000) die("--max-duration must be at least 1m", .{});
                o.max_ms = ms;
            }
        } else if (std.mem.eql(u8, a, "--no-keepalive")) {
            o.keepalive = false;
        } else if (std.mem.eql(u8, a, "--test-watcher-slow")) {
            @import("../testhooks.zig").check(a);
            o.test_watcher_slow = true;
        } else if (std.mem.eql(u8, a, "--test-refuse-getfd")) {
            @import("../testhooks.zig").check(a);
            o.test_refuse_getfd = true;
        } else if (std.mem.eql(u8, a, "--test-no-watcher")) {
            @import("../testhooks.zig").check(a);
            o.test_no_watcher = true;
        } else if (std.mem.eql(u8, a, "--test-crash-at")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            const v = if (i < args.len) std.mem.span(args[i]) else "";
            if (std.mem.eql(u8, v, "watcher-after-decision")) {
                o.test_crash_after_decision = true;
            } else if (std.mem.eql(u8, v, "after-marker")) {
                o.test_crash_after_marker = true;
            } else die("--test-crash-at: watcher-after-decision or after-marker", .{});
        } else if (std.mem.eql(u8, a, "--test-crash-mode")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            const v = if (i < args.len) std.mem.span(args[i]) else "";
            if (std.mem.eql(u8, v, "sysrq")) o.test_crash_sysrq = true else if (!std.mem.eql(u8, v, "kill")) die("--test-crash-mode: kill or sysrq", .{});
        } else if (std.mem.eql(u8, a, "--test-rollback-crash-at")) {
            // The watcher's rollback crashes (sysrq) at this failpoint.
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-rollback-crash-at POINT[:N]", .{});
            o.test_rollback_crash = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--test-rollback-crash-wait")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-rollback-crash-wait FILE", .{});
            o.test_rollback_wait = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--test-max-ms")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-max-ms needs a number", .{});
            o.max_ms = std.fmt.parseInt(u64, std.mem.span(args[i]), 10) catch die("--test-max-ms: not a number", .{});
        } else if (std.mem.eql(u8, a, "--test-confirm-ms")) {
            // A deadline under 30 s, for the race between confirm and it.
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-confirm-ms needs a number", .{});
            o.confirm_ms = std.fmt.parseInt(u64, std.mem.span(args[i]), 10) catch die("--test-confirm-ms: not a number", .{});
        } else if (std.mem.eql(u8, a, "--check")) {
            i += 1;
            if (i >= args.len) die("--check needs a command (run with sh -c)", .{});
            const v = std.mem.span(args[i]);
            if (v.len == 0 or std.mem.findScalar(u8, v, '\n') != null) die("--check: one line of shell, not empty", .{});
            cmds.append(gpa, v) catch die("out of memory", .{});
        } else if (std.mem.eql(u8, a, "--checks")) {
            i += 1;
            if (i >= args.len) die("--checks needs a list: ssh, units, ssh,units or none", .{});
            builtins = checks.parseBuiltins(std.mem.span(args[i])) orelse die("--checks {s}: the built-ins are ssh and units (or none)", .{std.mem.span(args[i])});
        } else if (std.mem.eql(u8, a, "--check-failures")) {
            i += 1;
            if (i >= args.len) die("--check-failures needs a number", .{});
            o.checks.failures = std.fmt.parseInt(u32, std.mem.span(args[i]), 10) catch die("--check-failures: a number from 1", .{});
            if (o.checks.failures < 1) die("--check-failures: a number from 1", .{});
        } else if (std.mem.eql(u8, a, "--test-ssh-units")) {
            // A test sshd stands for the host's in the ssh check.
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-ssh-units SOCKET,SERVICE", .{});
            o.checks.ssh_units = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--test-sshd-config")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-sshd-config PATH", .{});
            o.checks.sshd_config = std.mem.span(args[i]);
        } else {
            rest.append(gpa, args[i]) catch die("out of memory", .{});
        }
    }
    if (o.confirm_ms == 0) die("try needs --confirm DUR (90s, 5m, 1h)\nusage:\n{s}", .{usage_trace});
    // systemd runs the watcher and the backstop.
    var cb: [64]u8 = undefined;
    const comm = std.mem.trimEnd(u8, sys.readFile("/proc/1/comm", &cb) catch "", "\n");
    if (!std.mem.eql(u8, comm, "systemd")) die("try needs systemd as PID 1 (PID 1 is {s}): its watcher is a systemd unit", .{comm});
    // One try at a time: expiries never chain into each other's conflicts.
    const armed = arm.list(gpa, arm.ARMED_DIR) catch die("try: cannot read {s} (errno {d}): whether another try waits is not known", .{ arm.ARMED_DIR, sys.last_errno });
    if (armed.len > 0) die("try {s} is waiting for confirmation: confirm it (hostgraph confirm {s}) or let it roll back first", .{ control.shortId(armed[0]), control.shortId(armed[0]) });
    if (o.shell) {
        if (!idle_given) o.idle_ms = 30 * 60_000;
        // A shell without the typed-line hooks (not bash) or without a
        // terminal has no idle limit: refused without a maximum duration.
        const sh = shellFromEnv(gpa, envp);
        if (o.max_ms == 0) {
            if (sh.kind != .bash) die("try: {s} has no typed-line hooks (bash has): give --max-duration DUR", .{sh.path});
            if (!sys.isatty(0)) die("try: no terminal: give --max-duration DUR", .{});
        }
    } else if (o.max_ms == 0) o.max_ms = 3_600_000;
    // R5: a rollback at boot reboots when it changed files in a boot, only
    // when no disk waits for a typed passphrase. Said once, here.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        if (@import("rollback.zig").passphraseWhy(arena.allocator())) |why|
            sys.stderrPrint("hostgraph: try: a rollback at boot will not reboot by itself here ({s}): it would wait for a person\n", .{why});
    }
    // Health checks (D16): which, then each once before the session; one
    // that already fails can judge nothing and refuses the start.
    o.checks.cmds = cmds.items;
    if (builtins) |b| {
        o.checks.ssh = b.ssh;
        o.checks.units = b.units;
    } else {
        o.checks.units = @import("../units/systemd.zig").booted();
        o.checks.ssh = checks.sshUnitPresent(gpa, o.checks);
    }
    if (o.checks.any()) {
        const rs = checks.runAll(gpa, o.checks, .before, "", "");
        const names = o.checks.names(gpa) catch die("out of memory", .{});
        const list = std.mem.join(gpa, ", ", names) catch die("out of memory", .{});
        if (checks.firstFailure(gpa, rs)) |why| die("try: a check fails before the session ({s}); nothing was run", .{why});
        for (rs) |r| if (std.mem.eql(u8, r.name, "ssh")) {
            o.check_ports = r.ports;
        };
        o.check_before = rs;
        sys.stderrPrint("hostgraph: checks before the session: {s}: passed.\n", .{list});
    }
    const l = arming.findLogin(gpa);
    o.login = l.login;
    o.login_peer = l.peer;
    o.tty = l.tty;
    return mainKind(gpa, if (o.shell) .shell else .trace, rest.items, envp, o);
}

pub fn main(gpa: std.mem.Allocator, kind: session.Kind, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    refuseNested();
    return mainKind(gpa, kind, args, envp, null);
}

fn mainKind(gpa: std.mem.Allocator, kind: session.Kind, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8, try_opts: ?arming.Opts) u8 {
    var state_dir: []const u8 = "/var/lib/hostgraph";
    var max_copy: u64 = 256 * 1024 * 1024;
    var fsync_policy: FsyncPolicy = .group;
    var fsync_interval: u32 = 50;
    var use_landlock = false;
    var test_apt_config: ?[]const u8 = null;
    var test_hang_end: session.HangEnd = .none;
    var zones: std.ArrayList([]const u8) = .empty;
    var zones_given = false;
    var cmd_start: ?usize = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--")) {
            cmd_start = i + 1;
            break;
        } else if (std.mem.eql(u8, a, "--state-dir")) {
            i += 1;
            if (i >= args.len) die("--state-dir needs a value", .{});
            state_dir = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--max-copy-size")) {
            i += 1;
            if (i >= args.len) die("--max-copy-size needs a value", .{});
            max_copy = parseSize(std.mem.span(args[i])) orelse die("bad --max-copy-size", .{});
        } else if (std.mem.eql(u8, a, "--test-hang-end")) {
            // Session end hangs (a deadline rollback's bound, docs/try.md).
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-hang-end needs before-snapshots, before-finals or after-finals", .{});
            test_hang_end = std.meta.stringToEnum(session.HangEnd, std.mem.span(args[i])) orelse die("--test-hang-end: before-snapshots, before-finals or after-finals", .{});
        } else if (std.mem.eql(u8, a, "--test-apt-config")) {
            @import("../testhooks.zig").check(a);
            i += 1;
            if (i >= args.len) die("--test-apt-config needs a file", .{});
            test_apt_config = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--risk-zone")) {
            i += 1;
            if (i >= args.len) die("--risk-zone needs a directory (or none)", .{});
            const z = std.mem.span(args[i]);
            zones_given = true;
            if (std.mem.eql(u8, z, "none")) {
                zones.clearRetainingCapacity();
            } else {
                const c = canonDir(gpa, z) orelse die("--risk-zone {s}: not an existing directory given by an absolute path", .{z});
                for (zones.items) |o| {
                    if (std.mem.eql(u8, o, c) or isUnder(c, o) or isUnder(o, c)) die("--risk-zone {s} overlaps {s}", .{ c, o });
                }
                zones.append(gpa, c) catch die("out of memory", .{});
            }
        } else if (std.mem.eql(u8, a, "--landlock")) {
            use_landlock = true;
        } else if (std.mem.eql(u8, a, "--fsync")) {
            i += 1;
            if (i >= args.len) die("--fsync needs a value", .{});
            const v = std.mem.span(args[i]);
            fsync_policy = if (std.mem.eql(u8, v, "all")) .all else if (std.mem.eql(u8, v, "group")) .group else die("--fsync must be group or all", .{});
        } else if (std.mem.eql(u8, a, "--fsync-interval")) {
            i += 1;
            if (i >= args.len) die("--fsync-interval needs a value", .{});
            fsync_interval = std.fmt.parseInt(u32, std.mem.span(args[i]), 10) catch die("bad --fsync-interval (milliseconds)", .{});
            if (fsync_interval > 60_000) die("--fsync-interval must be at most 60000 ms", .{});
        } else die("unknown option {s}\nusage:\n{s}", .{ a, usage_trace });
    }
    var argv: []const [*:0]const u8 = &.{};
    var shell: ?session.Shell = null;
    switch (kind) {
        .trace => {
            const s = cmd_start orelse die("trace: missing command after --", .{});
            if (s >= args.len) die("trace: missing command after --", .{});
            argv = args[s..];
        },
        .shell => {
            if (cmd_start != null) die("begin takes no command; it runs $SHELL (use 'hostgraph trace -- CMD' for one command)", .{});
            shell = shellFromEnv(gpa, envp);
        },
    }
    if (state_dir.len == 0 or state_dir[0] != '/') die("--state-dir must be an absolute path", .{});
    while (state_dir.len > 1 and state_dir[state_dir.len - 1] == '/') state_dir = state_dir[0 .. state_dir.len - 1];
    return session.run(gpa, .{
        .kind = kind,
        .shell = shell,
        .self_exe = selfExe(gpa),
        .state_dir = state_dir,
        .max_copy_size = max_copy,
        .fsync_policy = fsync_policy,
        .fsync_interval_ms = fsync_interval,
        .landlock = use_landlock,
        .argv = argv,
        .envp = envp,
        .risk_zones = if (zones_given) zones.items else &.{"/etc"},
        .try_ = try_opts,
        .test_apt_config = test_apt_config,
        .test_hang_end = test_hang_end,
    });
}

/// The directory `p` (absolute) as the kernel names it (no symlinks).
fn canonDir(gpa: std.mem.Allocator, p: []const u8) ?[]const u8 {
    if (p.len == 0 or p[0] != '/') return null;
    const pz = gpa.dupeSentinel(u8, p, 0) catch return null;
    const fd = sys.open(pz, sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var pb: [48]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const r = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), &buf) catch return null;
    return gpa.dupe(u8, r) catch null;
}

fn isUnder(p: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return p.len > 1;
    return p.len > dir.len and std.mem.startsWith(u8, p, dir) and p[dir.len] == '/';
}

/// A txid as tx.zig makes them: digits, `T`, `Z`, `.` and `-`.
fn validTxid(s: []const u8) bool {
    if (s.len < 10 or s.len > 64) return false;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f', 'T', 'Z', '.', '-' => {},
        else => return false,
    };
    return true;
}

test validTxid {
    try std.testing.expect(validTxid("20261213T084100.580Z-885a70"));
    try std.testing.expect(!validTxid("../x"));
    try std.testing.expect(!validTxid("2026/x"));
}

test parseSize {
    try std.testing.expectEqual(@as(?u64, 1024), parseSize("1K"));
    try std.testing.expectEqual(@as(?u64, 256 * 1024 * 1024), parseSize("256M"));
    try std.testing.expectEqual(@as(?u64, 5), parseSize("5"));
    try std.testing.expectEqual(@as(?u64, null), parseSize("x"));
}
