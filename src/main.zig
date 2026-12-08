//! hostgraph CLI. Phase 0: `trace` and `probe` only.

const std = @import("std");
const sys = @import("linux/sys.zig");
const session = @import("supervisor/session.zig");
const probe = @import("probe.zig");
const json = @import("events/json.zig");

const usage =
    \\usage:
    \\  hostgraph trace [--state-dir DIR] [--max-copy-size BYTES[K|M|G]]
    \\                  [--fsync group|all] [--fsync-interval MS] [--landlock]
    \\                  -- COMMAND [ARGS...]
    \\  hostgraph probe [--json]
    \\  hostgraph version
    \\
;

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    sys.exit(2);
}

fn parseSize(s: []const u8) ?u64 {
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

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    const gpa = std.heap.smp_allocator;

    if (args.len < 2) {
        _ = sys.write(2, usage) catch {};
        return 2;
    }
    const cmd = std.mem.span(args[1]);
    if (std.mem.eql(u8, cmd, "version")) {
        _ = sys.write(1, session.VERSION ++ "\n") catch {};
        return 0;
    }
    if (std.mem.eql(u8, cmd, "probe")) {
        var p = probe.Probe{};
        probe.run(&p);
        if (args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "--json")) {
            var buf: std.ArrayList(u8) = .empty;
            var w = json.W{ .buf = &buf, .gpa = gpa };
            probe.writeJson(&p, &w) catch return 1;
            buf.append(gpa, '\n') catch return 1;
            _ = sys.write(1, buf.items) catch {};
        } else probe.printHuman(&p);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "trace")) {
        var state_dir: []const u8 = "/var/lib/hostgraph";
        var max_copy: u64 = 256 * 1024 * 1024;
        var fsync_policy: @import("capture/capture.zig").FsyncPolicy = .group;
        var fsync_interval: u32 = 50;
        var use_landlock = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const a = std.mem.span(args[i]);
            if (std.mem.eql(u8, a, "--")) {
                i += 1;
                break;
            } else if (std.mem.eql(u8, a, "--state-dir")) {
                i += 1;
                if (i >= args.len) die("--state-dir needs a value", .{});
                state_dir = std.mem.span(args[i]);
            } else if (std.mem.eql(u8, a, "--max-copy-size")) {
                i += 1;
                if (i >= args.len) die("--max-copy-size needs a value", .{});
                max_copy = parseSize(std.mem.span(args[i])) orelse die("bad --max-copy-size", .{});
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
            } else die("unknown option {s}\n{s}", .{ a, usage });
        }
        if (i >= args.len) die("trace: missing command after --", .{});
        if (state_dir.len == 0 or state_dir[0] != '/') die("--state-dir must be an absolute path", .{});
        while (state_dir.len > 1 and state_dir[state_dir.len - 1] == '/') state_dir = state_dir[0 .. state_dir.len - 1];
        return session.trace(gpa, .{
            .state_dir = state_dir,
            .max_copy_size = max_copy,
            .fsync_policy = fsync_policy,
            .fsync_interval_ms = fsync_interval,
            .landlock = use_landlock,
            .argv = args[i..],
            .envp = envp,
        });
    }
    _ = sys.write(2, usage) catch {};
    return 2;
}

test parseSize {
    try std.testing.expectEqual(@as(?u64, 1024), parseSize("1K"));
    try std.testing.expectEqual(@as(?u64, 256 * 1024 * 1024), parseSize("256M"));
    try std.testing.expectEqual(@as(?u64, 5), parseSize("5"));
    try std.testing.expectEqual(@as(?u64, null), parseSize("x"));
}
