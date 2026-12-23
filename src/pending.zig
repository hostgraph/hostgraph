//! The pending markers (`/var/lib/hostgraph/pending/<rollback txid>`,
//! docs/rollback.md): read with three answers. A marker that is there but
//! cannot be read is looked for by its name, the rollback's txid, in the
//! default state dir, whose meta.json says the same.

const std = @import("std");
const sys = @import("linux/sys.zig");
const own = @import("own.zig");
const jsonread = @import("view/jsonread.zig");
const Value = jsonread.Value;

pub const DIR = "/var/lib/hostgraph/pending";

pub const Marker = struct {
    rolls_back: []const u8,
    state_dir: []const u8,
    conflicts: []const u8 = "",
    rollback_sh: []const u8 = "",
};

pub fn field(b: []const u8, k: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, b, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, k) and l.len > k.len and l[k.len] == '=') return l[k.len + 1 ..];
    return null;
}

/// The rollbacks with a marker, oldest first (no directory: none).
pub fn names(a: std.mem.Allocator) own.Answer([]const []const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    const fd = sys.open(DIR, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch
        return if (sys.last_errno == sys.ENOENT) .{ .there = out.items } else .{ .err = own.errnoText(a) };
    defer sys.close(fd);
    var buf: [4096]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = fd };
    while (it.next() catch return .{ .err = own.errnoText(a) }) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        out.append(a, a.dupe(u8, e.name) catch return .{ .err = "out of memory" }) catch return .{ .err = "out of memory" };
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return .{ .there = out.items };
}

pub fn read(a: std.mem.Allocator, name: []const u8) own.Answer(Marker) {
    const p = std.fmt.allocPrint(a, DIR ++ "/{s}", .{name}) catch return .{ .err = "out of memory" };
    const why = switch (own.read(a, p, 1 << 16)) {
        .absent => return .absent,
        .there => |b| blk: {
            const tx = field(b, "rolls_back") orelse break :blk "damaged";
            const sd = field(b, "state_dir") orelse break :blk "damaged";
            return .{ .there = .{ .rolls_back = tx, .state_dir = sd, .conflicts = field(b, "conflicts") orelse "", .rollback_sh = field(b, "rollback_sh") orelse "" } };
        },
        .err => |e| e,
    };
    // Its name is the rollback's txid.
    const dir = std.fmt.allocPrint(a, own.DEFAULT_STATE_DIR ++ "/tx/{s}", .{name}) catch return .{ .err = why };
    const mb = own.read(a, std.fmt.allocPrint(a, "{s}/meta.json", .{dir}) catch return .{ .err = why }, 64 << 20).orNull() orelse return .{ .err = why };
    const m = jsonread.parse(a, mb) catch return .{ .err = why };
    if (!m.isObject()) return .{ .err = why };
    return .{ .there = .{
        .rolls_back = Value.str(m.get("rolls_back")) orelse return .{ .err = why },
        .state_dir = own.DEFAULT_STATE_DIR,
        .conflicts = Value.str(m.get("conflicts")) orelse "",
        .rollback_sh = std.fmt.allocPrint(a, "{s}/rollback.sh", .{dir}) catch "",
    } };
}

/// The pending rollback of transaction `tx`, if any.
pub fn of(a: std.mem.Allocator, tx: []const u8) own.Answer([]const u8) {
    const all = switch (names(a)) {
        .there => |x| x,
        .absent => return .absent,
        .err => |e| return .{ .err = e },
    };
    var bad: ?[]const u8 = null;
    for (all) |n| switch (read(a, n)) {
        .there => |m| if (std.mem.eql(u8, m.rolls_back, tx)) return .{ .there = n },
        .absent => {},
        .err => |e| bad = e,
    };
    return if (bad) |e| .{ .err = e } else .absent;
}

test field {
    const t = std.testing;
    try t.expectEqualStrings("x", field("v=1\nrolls_back=x\n", "rolls_back").?);
    try t.expect(field("v=1\nrolls_backs=x\n", "rolls_back") == null);
}
