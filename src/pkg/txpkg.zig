//! The packages a transaction changed (pure: reads the replayed model and
//! blobs through a reader). The dpkg state before is the saved original of
//! /var/lib/dpkg/status; after, its `final` state, whose content session
//! end saves in undo/ under the hash `final` records. Also which changed
//! packages own a path whose original could not be saved (`uncaptured`):
//! only those need a .deb to be put back (their saved `info/<pkg>.list`
//! originals say which paths they owned).
const std = @import("std");
const dpkg = @import("dpkg.zig");
const model = @import("../rollback/model.zig");
const Value = @import("../view/jsonread.zig").Value;
const member = @import("member.zig");

pub const status_path = "/var/lib/dpkg/status";
const info_dir = "/var/lib/dpkg/info/";

/// A path of a changed package whose original was not saved.
pub const NeedPath = struct {
    /// As capture names it (live), and as the package's list does.
    path: []const u8,
    line: []const u8,
    why: []const u8,
};

/// A changed package that owned a path rollback cannot put back as a file.
pub const Need = struct {
    pkg: dpkg.Pkg,
    /// The first such path, and why its original was not saved.
    path: []const u8,
    why: []const u8,
    /// Every such path (conffiles left out: never taken from the .deb).
    paths: []const NeedPath = &.{},
};

/// The mapping's inputs from the live system (`member.Map`): the
/// merged-/usr aliases, and `/var/lib/dpkg/diversions` as it is now (used
/// when the session did not change it; else its saved original).
pub const Live = struct {
    aliases: []const [2][]const u8 = &.{},
    diversions: ?[]const u8 = null,
};

pub const Result = struct {
    /// The status file before the session (null: its original was not
    /// saved, e.g. uncaptured).
    before: ?[]dpkg.Pkg,
    /// The changes; null when the end state is not known (a crashed
    /// session, or recorded before session end saved it).
    changes: ?[]dpkg.Change,
    need: []Need,
};

/// Reads a blob of the transaction's undo store by its sha256 (hex).
pub const Blobs = struct {
    ctx: *anyopaque,
    getFn: *const fn (ctx: *anyopaque, sha: []const u8) ?[]const u8,

    pub fn get(b: Blobs, sha: []const u8) ?[]const u8 {
        return b.getFn(b.ctx, sha);
    }
};

fn shaOf(v: ?Value) ?[]const u8 {
    const s = v orelse return null;
    if (!s.isObject()) return null;
    return Value.str(s.get("sha256"));
}

/// The pre-session object first named `path`, with a saved original.
fn originalAt(m: *const model.Model, path: []const u8) ?*model.Obj {
    for (m.objs.items) |*o| {
        if (o.origin != .pre or !std.mem.eql(u8, o.original_path, path)) continue;
        return o;
    }
    return null;
}

/// null: the session did not touch the package database's status file.
pub fn analyze(a: std.mem.Allocator, m: *const model.Model, blobs: Blobs, lv: Live) error{OutOfMemory}!?Result {
    const orig = originalAt(m, status_path) orelse return null;
    var r: Result = .{ .before = null, .changes = null, .need = &.{} };
    const before_text = if (shaOf(orig.original)) |sha| blobs.get(sha) else null;
    if (before_text) |t| r.before = try dpkg.parse(a, t);
    var end_text: ?[]const u8 = null;
    for (m.objs.items) |*o| {
        const fp = o.final_path orelse continue;
        if (!std.mem.eql(u8, fp, status_path)) continue;
        if (shaOf(o.final)) |sha| end_text = blobs.get(sha);
    }
    const before = r.before orelse return r;
    const after = try dpkg.parse(a, end_text orelse return r);
    const changes = try dpkg.diff(a, before, after);
    r.changes = changes;

    const mp = member.Map{ .aliases = lv.aliases, .diversions = try member.parseDiversions(a, diversionsBefore(m, blobs) orelse lv.diversions orelse "") };
    var need: std.ArrayList(Need) = .empty;
    // Every name of an object whose original was not saved: its first
    // name, and the others the log names it by (a hard link's; dpkg's
    // `.dpkg-tmp` is in no list).
    const Named = struct { why: []const u8, path: []const u8 };
    var named: std.ArrayList(Named) = .empty;
    for (m.objs.items) |*o| if (o.origin == .pre) if (o.uncaptured) |why| try named.append(a, .{ .why = why, .path = o.original_path });
    if (named.items.len == 0) return r;
    for (m.events) |*e| {
        for ([_]?u32{ e.obj, e.to_obj }, [_]?[]const u8{ e.path, e.to }) |oo, pp| {
            const o = m.obj(oo orelse continue);
            if (o.origin != .pre) continue;
            try named.append(a, .{ .why = o.uncaptured orelse continue, .path = pp orelse continue });
        }
    }
    var one = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer one.deinit();
    for (changes) |c| {
        _ = one.reset(.retain_capacity);
        const from = c.from orelse continue;
        if (!from.hasFiles()) continue;
        switch (c.kind) {
            .upgraded, .downgraded, .removed, .purged, .state => {},
            .installed => continue,
        }
        const list = try ownedPaths(one.allocator(), m, blobs, from, mp) orelse continue;
        var paths: std.ArrayList(NeedPath) = .empty;
        var first: ?NeedPath = null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (named.items) |x| {
            const line = list.get(x.path) orelse continue;
            if ((try seen.getOrPut(one.allocator(), x.path)).found_existing) continue;
            const np = NeedPath{ .path = x.path, .line = try a.dupe(u8, line), .why = x.why };
            if (first == null) first = np;
            if (!from.isConffile(line)) try paths.append(a, np);
        }
        const f = first orelse continue;
        try need.append(a, .{ .pkg = from, .path = f.path, .why = f.why, .paths = paths.items });
    }
    r.need = try need.toOwnedSlice(a);
    return r;
}

/// `/var/lib/dpkg/diversions` before the session: its saved original
/// (null: the session did not change it, or it was not saved).
fn diversionsBefore(m: *const model.Model, blobs: Blobs) ?[]const u8 {
    const o = originalAt(m, "/var/lib/dpkg/diversions") orelse return null;
    return blobs.get(shaOf(o.original) orelse return null);
}

/// The paths package `p` owned before the session, live path -> list
/// line: its saved `info/<name>.list` (or `<name>:<arch>.list`,
/// multi-arch: same) through the mapping (merged-/usr aliases,
/// diversions).
fn ownedPaths(a: std.mem.Allocator, m: *const model.Model, blobs: Blobs, p: dpkg.Pkg, mp: member.Map) error{OutOfMemory}!?std.StringHashMapUnmanaged([]const u8) {
    const names = [_][]const u8{
        try std.fmt.allocPrint(a, "{s}{s}.list", .{ info_dir, p.name }),
        try std.fmt.allocPrint(a, "{s}{s}:{s}.list", .{ info_dir, p.name, p.arch }),
    };
    for (names) |n| {
        const o = originalAt(m, n) orelse continue;
        const text = blobs.get(shaOf(o.original) orelse continue) orelse continue;
        return try mp.owned(a, text, p.name);
    }
    return null;
}

/// The packages a step changed: those whose `info/<name>.list` (or
/// `.md5sums`, `<name>:<arch>.*`) an event of the step created, renamed
/// into place or removed. dpkg writes them when it unpacks or removes a
/// package; a step that only configures packages changes none.
pub fn stepPackages(a: std.mem.Allocator, paths: []const []const u8, changes: []const dpkg.Change) error{OutOfMemory}![]const dpkg.Change {
    var out: std.ArrayList(dpkg.Change) = .empty;
    for (changes) |c| {
        for (paths) |p| {
            if (!std.mem.startsWith(u8, p, info_dir)) continue;
            const base = p[info_dir.len..];
            const stem = if (std.mem.endsWith(u8, base, ".list")) base[0 .. base.len - 5] else if (std.mem.endsWith(u8, base, ".md5sums")) base[0 .. base.len - 8] else continue;
            const name = if (std.mem.indexOfScalar(u8, stem, ':')) |i| stem[0..i] else stem;
            if (std.mem.eql(u8, name, c.name)) {
                try out.append(a, c);
                break;
            }
        }
    }
    return out.toOwnedSlice(a);
}

/// "1 upgraded (hostgraph-testpkg 1.0 -> 2.0), 10 installed (apache2
/// 2.4.58-1, apache2-bin 2.4.58-1, apache2-data 2.4.58-1, +7)": at most
/// `max` packages named per kind.
pub fn summary(a: std.mem.Allocator, changes: []const dpkg.Change, max: usize) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    inline for (.{ .installed, .upgraded, .downgraded, .removed, .purged, .state }) |k| {
        var n: usize = 0;
        for (changes) |c| if (c.kind == k) {
            n += 1;
        };
        if (n > 0) {
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            try out.print(a, "{d} {s} (", .{ n, @as(dpkg.Kind, k).name() });
            var shown: usize = 0;
            for (changes) |c| {
                if (c.kind != k) continue;
                if (shown == max) {
                    try out.print(a, ", +{d}", .{n - max});
                    break;
                }
                if (shown > 0) try out.appendSlice(a, ", ");
                shown += 1;
                const from = if (c.from) |p| p.version else "";
                const to = if (c.to) |p| p.version else "";
                switch (c.kind) {
                    .upgraded, .downgraded => try out.print(a, "{s} {s} -> {s}", .{ c.name, from, to }),
                    .installed => try out.print(a, "{s} {s}", .{ c.name, to }),
                    .state => try out.print(a, "{s} {s}: {s} -> {s}", .{ c.name, if (c.to) |p| p.version else from, if (c.from) |p| p.state else "-", if (c.to) |p| p.state else "-" }),
                    else => try out.print(a, "{s} {s}", .{ c.name, from }),
                }
            }
            try out.append(a, ')');
        }
    }
    return out.items;
}

/// meta.json `packages`: the changes, and the .debs session end kept for
/// the packages that need one (`debs`, filled by the caller).
pub fn writeChanges(w: anytype, changes: []const dpkg.Change) !void {
    try w.key("changes");
    try w.beginArray();
    for (changes) |c| {
        try w.beginObject();
        try w.fieldStr("kind", c.kind.name());
        try w.fieldStr("name", c.name);
        try w.fieldStr("arch", c.arch);
        if (c.from) |p| {
            try w.fieldStr("from", p.version);
            try w.fieldStr("from_state", p.state);
        } else try w.fieldNull("from");
        if (c.to) |p| {
            try w.fieldStr("to", p.version);
            try w.fieldStr("to_state", p.state);
        } else try w.fieldNull("to");
        try w.endObject();
    }
    try w.endArray();
}

/// meta.json `packages.changes` back (show). Entries it cannot read are
/// left out.
pub fn readChanges(a: std.mem.Allocator, pk: Value) error{OutOfMemory}![]const dpkg.Change {
    var out: std.ArrayList(dpkg.Change) = .empty;
    const arr = pk.get("changes") orelse return &.{};
    if (!arr.isArray()) return &.{};
    for (arr.array) |c| {
        const kind = std.meta.stringToEnum(dpkg.Kind, Value.str(c.get("kind")) orelse continue) orelse continue;
        const name = Value.str(c.get("name")) orelse continue;
        const arch = Value.str(c.get("arch")) orelse "";
        const from: ?dpkg.Pkg = if (Value.str(c.get("from"))) |v| .{ .name = name, .arch = arch, .version = v, .state = Value.str(c.get("from_state")) orelse "" } else null;
        const to: ?dpkg.Pkg = if (Value.str(c.get("to"))) |v| .{ .name = name, .arch = arch, .version = v, .state = Value.str(c.get("to_state")) orelse "" } else null;
        try out.append(a, .{ .kind = kind, .name = name, .arch = arch, .from = from, .to = to });
    }
    return out.items;
}

test "step packages from info file paths" {
    const t = std.testing;
    const ch = [_]dpkg.Change{
        .{ .kind = .installed, .name = "apache2", .arch = "amd64", .from = null, .to = null },
        .{ .kind = .installed, .name = "libapr1t64", .arch = "amd64", .from = null, .to = null },
        .{ .kind = .upgraded, .name = "apache2-bin", .arch = "amd64", .from = null, .to = null },
    };
    const paths = [_][]const u8{ "/var/lib/dpkg/info/apache2.list-new", "/var/lib/dpkg/info/apache2.list", "/var/lib/dpkg/info/libapr1t64:amd64.md5sums", "/var/lib/dpkg/status" };
    const got = try stepPackages(t.allocator, &paths, &ch);
    defer t.allocator.free(got);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("apache2", got[0].name);
    try t.expectEqualStrings("libapr1t64", got[1].name);
}

test "analyze: changes from the saved status files, a .deb for an uncaptured file" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = model.TestLog{ .a = a };
    const st = "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":9,\"nlink\":1,\"ino\":1002,\"sha256\":\"s1\",\"mtime\":\"9.000000000\",\"xattrs_sha256\":\"x\"}";
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/var/lib/dpkg/status\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "s0") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/var/lib/dpkg/info/p.list\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "l0") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"write\",\"path\":\"/usr/share/p/big\",\"reason\":\"size 9 exceeds --max-copy-size 1\",\"id\":{s},\"before\":{{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":9,\"nlink\":1,\"ino\":1004}},\"after\":null", .{try l.id(4, "file")}));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/var/lib/dpkg/status\",\"id\":{s},\"state\":{s},\"before\":null,\"after\":null", .{ try l.id(2, "file"), st }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const Map = struct {
        fn get(_: *anyopaque, sha: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, sha, "s0")) return "Package: p\nStatus: install ok installed\nArchitecture: all\nVersion: 1.0\n\nPackage: q\nStatus: install ok installed\nArchitecture: amd64\nVersion: 3\n";
            if (std.mem.eql(u8, sha, "s1")) return "Package: p\nStatus: install ok installed\nArchitecture: all\nVersion: 2.0\n\nPackage: q\nStatus: install ok installed\nArchitecture: amd64\nVersion: 3\n";
            if (std.mem.eql(u8, sha, "l0")) return "/.\n/usr/share/p\n/usr/share/p/big\n";
            return null;
        }
    };
    var dummy: u8 = 0;
    const r = (try analyze(a, m, .{ .ctx = &dummy, .getFn = Map.get }, .{})).?;
    try t.expectEqual(@as(usize, 2), r.before.?.len);
    try t.expectEqual(@as(usize, 1), r.changes.?.len);
    try t.expectEqual(dpkg.Kind.upgraded, r.changes.?[0].kind);
    try t.expectEqual(@as(usize, 1), r.need.len);
    try t.expectEqualStrings("1.0", r.need[0].pkg.version);
    try t.expectEqualStrings("/usr/share/p/big", r.need[0].path);
    try t.expectEqualStrings("1 upgraded (p 1.0 -> 2.0)", try summary(a, r.changes.?, 3));
}
