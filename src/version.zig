//! The release version, set at build time (`zig build -Dversion=X`; default
//! in build.zig). `version` is the bare string meta.json and rollback.sh
//! record; `line` is what `hostgraph --version` prints.

const builtin = @import("builtin");
const options = @import("build_options");

pub const version: []const u8 = options.version;

pub const line = "hostgraph " ++ version ++ " (" ++ @tagName(builtin.cpu.arch) ++ "-" ++
    @tagName(builtin.os.tag) ++ ", zig " ++ builtin.zig_version_string ++ ")";

const std = @import("std");

/// What follows the version in `line`, for `fromBinary`.
const line_tail = " (" ++ @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ ", zig ";

fn versionChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-';
}

/// The version of a hostgraph binary, read from its bytes without running
/// it: the `--version` line is one string in the binary ("hostgraph X
/// (x86_64-linux, zig ..."). Null if none is found.
pub fn fromBinary(bytes: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, bytes, from, line_tail)) |i| : (from = i + 1) {
        var j = i;
        while (j > 0 and versionChar(bytes[j - 1])) j -= 1;
        if (j == i or j < "hostgraph ".len) continue;
        if (!std.mem.eql(u8, bytes[j - "hostgraph ".len .. j], "hostgraph ")) continue;
        return bytes[j..i];
    }
    return null;
}

/// Semantic-version precedence (semver.org 2.0, item 11): x.y.z
/// numerically, a pre-release below the release, pre-release identifiers
/// numeric below alphanumeric; build metadata ignored. Null if either is
/// not x.y.z[-pre][+build].
pub fn order(x: []const u8, y: []const u8) ?std.math.Order {
    const px = parse(x) orelse return null;
    const py = parse(y) orelse return null;
    for (px.core, py.core) |cx, cy| if (cx != cy) return std.math.order(cx, cy);
    if (px.pre.len == 0 or py.pre.len == 0) return std.math.order(@intFromBool(py.pre.len == 0), @intFromBool(px.pre.len == 0)).invert();
    var ix = std.mem.splitScalar(u8, px.pre, '.');
    var iy = std.mem.splitScalar(u8, py.pre, '.');
    while (true) {
        const ax = ix.next() orelse return if (iy.next() == null) .eq else .lt;
        const ay = iy.next() orelse return .gt;
        const nx = numeric(ax);
        const ny = numeric(ay);
        if (nx != null and ny != null) {
            if (nx.? != ny.?) return std.math.order(nx.?, ny.?);
        } else if (nx != null) {
            return .lt;
        } else if (ny != null) {
            return .gt;
        } else {
            const o = std.mem.order(u8, ax, ay);
            if (o != .eq) return o;
        }
    }
}

fn numeric(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, s, 10) catch null;
}

const Parsed = struct { core: [3]u64, pre: []const u8 };

fn parse(v: []const u8) ?Parsed {
    const nb = if (std.mem.findScalar(u8, v, '+')) |i| v[0..i] else v;
    const dash = std.mem.findScalar(u8, nb, '-');
    const core_s = if (dash) |i| nb[0..i] else nb;
    const pre = if (dash) |i| nb[i + 1 ..] else "";
    if (dash != null and pre.len == 0) return null;
    var core: [3]u64 = undefined;
    var it = std.mem.splitScalar(u8, core_s, '.');
    for (&core) |*c| c.* = numeric(it.next() orelse return null) orelse return null;
    if (it.next() != null) return null;
    return .{ .core = core, .pre = pre };
}

test fromBinary {
    const t = std.testing;
    try t.expectEqualStrings("0.2.0-dev", fromBinary("\x00\x01hostgraph 0.2.0-dev" ++ line_tail ++ "0.17.1)\n\x00").?);
    try t.expectEqualStrings(version, fromBinary("junk" ++ line ++ "junk").?);
    try t.expect(fromBinary("no line here") == null);
    try t.expect(fromBinary("xhostgraph" ++ line_tail) == null);
    try t.expectEqualStrings("1.0.0", fromBinary("hostgraph" ++ line_tail ++ "hostgraph 1.0.0" ++ line_tail).?);
}

test order {
    const t = std.testing;
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha.1", "0.1.0").?);
    try t.expectEqual(std.math.Order.gt, order("0.2.0", "0.1.9").?);
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha.1", "0.1.0-alpha.2").?);
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha.1", "0.1.0-alpha.1-dev").?);
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha", "0.1.0-alpha.1").?);
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha.9", "0.1.0-alpha.10").?);
    try t.expectEqual(std.math.Order.lt, order("0.1.0-alpha.1", "0.1.0-beta").?);
    try t.expectEqual(std.math.Order.eq, order("1.2.3+a", "1.2.3+b").?);
    try t.expectEqual(std.math.Order.gt, order("0.2.0-dev", "0.1.0").?);
    try t.expect(order("1.2", "1.2.3") == null);
    try t.expect(order("1.2.3-", "1.2.3") == null);
    try t.expect(order("x", "1.2.3") == null);
}

test "version line" {
    try std.testing.expect(version.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, line, "hostgraph " ++ version ++ " ("));
    try std.testing.expect(std.mem.endsWith(u8, line, ", zig " ++ builtin.zig_version_string ++ ")"));
}
