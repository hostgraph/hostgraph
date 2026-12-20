//! Session end, after the transaction is `finished`: the packages it
//! changed and the .debs rollback may need, for meta.json `packages`.
//! Also used by `show` and rollback for transactions without it (crashed
//! sessions, recorded before this existed): there without fetching.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");
const model = @import("../rollback/model.zig");
const view = @import("../cmd/view.zig");
const dpkg = @import("dpkg.zig");
const txpkg = @import("txpkg.zig");
const debs = @import("debs.zig");
const member = @import("member.zig");

const BlobCtx = struct {
    a: std.mem.Allocator,
    txdir: []const u8,

    fn get(ctx: *anyopaque, sha: []const u8) ?[]const u8 {
        const c: *BlobCtx = @ptrCast(@alignCast(ctx));
        if (sha.len < 3) return null;
        for (sha) |ch| if (!std.ascii.isHex(ch)) return null;
        const p = std.fmt.allocPrint(c.a, "{s}/undo/{s}/{s}", .{ c.txdir, sha[0..2], sha }) catch return null;
        return view.readAll(c.a, p, 1 << 30) catch null;
    }
};

/// The package analysis of the transaction in `txdir` (null: the session
/// did not touch the package database). Allocated in `a`.
pub fn analyze(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8) !?txpkg.Result {
    const ctx = try a.create(BlobCtx);
    ctx.* = .{ .a = a, .txdir = txdir };
    return txpkg.analyze(a, m, .{ .ctx = ctx, .getFn = BlobCtx.get }, .{
        .aliases = try member.liveAliases(a),
        .diversions = view.readAll(a, "/var/lib/dpkg/diversions", 64 << 20) catch null,
    });
}

/// meta.json `packages` for the finished transaction `id`, with the .debs
/// kept; null when it changed no package state (or on error, said).
pub fn packagesJson(gpa: std.mem.Allocator, state_dir: []const u8, id: []const u8, ko: debs.KeepOpts) ?[]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    return build(gpa, a, state_dir, id, ko) catch |e| {
        sys.stderrPrint("hostgraph: package changes not recorded in meta.json ({s}); show and rollback compute them\n", .{@errorName(e)});
        return null;
    };
}

fn build(gpa: std.mem.Allocator, a: std.mem.Allocator, state_dir: []const u8, id: []const u8, ko: debs.KeepOpts) !?[]u8 {
    const txdir = try std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id });
    const meta_bytes = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}), 64 << 20);
    const ev_bytes = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}), 16 << 30);
    const m = try model.load(gpa, meta_bytes, ev_bytes);
    defer m.deinit();
    const r = try analyze(a, m, txdir) orelse return null;
    const changes = r.changes orelse return null;
    if (changes.len == 0 and r.need.len == 0) return null;
    const kept = try debs.keep(a, txdir, r.need, ko);
    var buf: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &buf, .gpa = a };
    try w.beginObject();
    try txpkg.writeChanges(&w, changes);
    try debs.writeKept(&w, kept);
    try w.endObject();
    return try gpa.dupe(u8, buf.items);
}
