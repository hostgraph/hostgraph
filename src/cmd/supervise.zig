//! `hostgraph trace -- CMD` and `hostgraph begin`: option parsing, the
//! nesting refusal, and $SHELL resolution. The supervisor itself is
//! supervisor/session.zig.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const session = @import("../supervisor/session.zig");
const control = @import("../supervisor/control.zig");
const shellrc = @import("../supervisor/shellrc.zig");
const FsyncPolicy = @import("../capture/capture.zig").FsyncPolicy;

pub const usage_trace =
    \\  hostgraph trace [OPTIONS] -- COMMAND [ARGS...]
    \\  hostgraph begin [OPTIONS]      supervised interactive $SHELL
    \\      OPTIONS: --state-dir DIR, --max-copy-size BYTES[K|M|G],
    \\               --fsync group|all, --fsync-interval MS, --landlock,
    \\               --risk-zone DIR (repeatable; default /etc; none: no pre-copy)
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

pub fn main(gpa: std.mem.Allocator, kind: session.Kind, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    refuseNested();
    var state_dir: []const u8 = "/var/lib/hostgraph";
    var max_copy: u64 = 256 * 1024 * 1024;
    var fsync_policy: FsyncPolicy = .group;
    var fsync_interval: u32 = 50;
    var use_landlock = false;
    var part_of: ?[]const u8 = null;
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
        } else if (std.mem.eql(u8, a, "--part-of") and kind == .trace) {
            // Internal: the supervised reinstall of a rollback (the
            // rollback's txid). Not in the usage text.
            i += 1;
            if (i >= args.len) die("--part-of needs a transaction id", .{});
            const r = std.mem.span(args[i]);
            if (!validTxid(r)) die("bad --part-of {s}", .{r});
            part_of = r;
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
        .part_of = part_of,
        .risk_zones = if (zones_given) zones.items else &.{"/etc"},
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
