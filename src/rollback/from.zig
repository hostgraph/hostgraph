//! Where a rollback R of the session (to checkpoint N) left every object the
//! session's log knows (docs/rollback.md -> Chains): R's plan, checked against the
//! host, says which of its steps are done, and these are applied to the names there
//! were before R. The result is the text of `from.jsonl`, which a rollback writes into
//! its transaction before its marker, and model.loadRange reads:
//!
//!   {"v":2,"from":[N,...],"of":RID}   the checkpoints (seq) earlier rollbacks went
//!                                     back to, R's first
//!   {"obj":KEY,"now":ID,"names":[..],"back":B,"times":B}   an object of the log: the
//!                                     file it is now, its names now, and whether its
//!                                     content, a directory's times, are those at N
//!                                     ("stray":true: see exec.Run.strays)
//!   {"op":"final","rb":RID,...}       an object as a rollback left it
//!
//! It is a state: what cannot be said as one of an object does not belong here.

const std = @import("std");
const model = @import("model.zig");
const exec = @import("exec.zig");
const json = @import("../events/json.zig");
const J = @import("../view/jsonread.zig");
const Value = J.Value;
const Error = exec.Error;

pub const NAME = "from.jsonl";

pub const Result = struct {
    text: []const u8,
    /// Steps of R that are not done.
    undone: usize,
};

/// `finals`: the state R left, by path (R's log; for a rollback finished by
/// rollback.sh, exec.Run.endState).
pub fn reduce(a: std.mem.Allocator, r: *exec.Run, n: u64, rid: []const u8, finals: []const u8) Error!Result {
    const m = r.m;
    const objs = m.objs.items;
    var by_key = std.StringHashMap(u32).init(a);
    for (objs, 0..) |*o, i| try by_key.put(try o.key(a), @intCast(i));
    var x = Reducer{ .a = a, .r = r, .names = try m.state.clone(a) };
    var undone: usize = 0;
    // Per object: a step for its content; one that is not done, or the plan left it;
    // its directory times are not back; R made the file it is now.
    const content = try flags(a, objs.len);
    const open = try flags(a, objs.len);
    const times_open = try flags(a, objs.len);
    const made = try flags(a, objs.len);
    const linked = try flags(a, objs.len);
    steps: for (r.p.steps, 0..) |s, i| {
        const done = x.isDone(i);
        if (!done) undone += 1;
        if (done) try x.apply(s);
        switch (s.kind) {
            .restore, .recreate, .replace, .keep, .flag, .unflag => {
                if (!done) open[s.obj] = true;
                // A link says nothing of what is in the file: no content put back, and the
                // `final` at its name is not R's work. Else an edit that R left alone is
                // taken for R's own content by the next rollback, and overwritten.
                if (s.link != null) {
                    linked[s.obj] = linked[s.obj] or done;
                    continue :steps;
                }
                content[s.obj] = true;
                if (done and s.kind != .flag and s.kind != .unflag) made[s.obj] = true;
            },
            .times => if (!done) {
                times_open[s.obj] = true;
            },
            else => {},
        }
    }
    var left = std.StringHashMap(void).init(a);
    for (r.p.left) |l| {
        try left.put(l.path, {});
        if (l.obj orelse if (m.state.get(l.path)) |k| by_key.get(k) else null) |o| open[o] = true;
    }
    for (objs, open) |o, *y| y.* = y.* or left.contains(o.original_path);

    var out: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &out, .gpa = a };
    try w.beginObject();
    try w.fieldInt("v", 2);
    try w.key("from");
    try w.beginArray();
    try w.int(n);
    if (m.from) |f| for (f.cps) |c| if (c != n) try w.int(c);
    try w.endArray();
    try w.fieldStr("of", rid);
    try w.endObject();
    try out.append(a, '\n');

    // As R left them, never as they are there now: that can be somebody's change since.
    const now = try a.alloc(?[]const u8, objs.len);
    for (now, objs) |*k, o| k.* = o.id;
    const said = try flags(a, objs.len);
    var outside = std.StringHashMap(void).init(a);
    var it = std.mem.splitScalar(u8, finals, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"op\":\"final\"") == null) continue;
        const v = J.parse(a, line) catch continue;
        const st = v.get("state") orelse continue;
        const p = Value.str(v.get("path")) orelse continue;
        const key = x.names.get(p) orelse continue;
        const id = (model.idKey(a, v.get("id")) catch null) orelse continue;
        const o = by_key.get(key) orelse {
            // Not in R's range: a directory it only put a file back in. That changed its
            // times, which the next rollback would take for somebody's change.
            try outside.put(key, {});
            try finalLine(a, &out, rid, p, id, st);
            continue;
        };
        const dir = std.mem.eql(u8, objs[o].kind, "dir");
        // No link could be made: the file is a copy of the original.
        if (linked[o] and !made[o] and (objs[o].id == null or !std.mem.eql(u8, id, objs[o].id.?))) {
            made[o] = true;
            content[o] = true;
        }
        if (made[o] or dir) now[o] = id;
        if (if (dir) times_open[o] else !made[o] or open[o]) continue;
        said[o] = true;
        try finalLine(a, &out, rid, p, id, st);
    }
    var of = std.StringHashMap(std.ArrayList([]const u8)).init(a);
    var ni = x.names.iterator();
    while (ni.next()) |kv| {
        const g = try of.getOrPut(kv.value_ptr.*);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, kv.key_ptr.*);
    }
    const stray = try flags(a, objs.len);
    for (try r.strays()) |s| stray[s.obj] = true;
    for (objs, now, 0..) |*o, id, i| {
        const names = of.get(try o.key(a)) orelse std.ArrayList([]const u8).empty;
        // What rollbacks before R left stays true where R did nothing.
        if (!said[i] and names.items.len > 0) if (o.final_of) |rb| if (o.final) |st| if (id) |k| try finalLine(a, &out, rb, names.items[0], k, st);
        _ = of.remove(try o.key(a));
        try recLine(a, &out, try o.key(a), id, names.items, !open[i] and (content[i] or !o.touched), !times_open[i], stray[i]);
    }
    // Objects that only events before N touched, of any earlier state.
    var oi = of.iterator();
    while (oi.next()) |kv| {
        const rec: ?model.From.Rec = if (m.from) |*f| f.recs.get(kv.key_ptr.*) else null;
        const id = (if (rec) |c| c.now else null) orelse kv.key_ptr.*;
        if (!outside.contains(kv.key_ptr.*)) if (m.from) |*f| if (f.finals.get(id)) |v|
            try finalLine(a, &out, Value.str(v.get("rb")) orelse "?", kv.value_ptr.items[0], id, v.get("state") orelse .null);
        try recLine(a, &out, kv.key_ptr.*, if (rec) |c| c.now else null, kv.value_ptr.items, if (rec) |c| c.back else false, if (rec) |c| c.times else false, if (rec) |c| c.stray else false);
    }
    return .{ .text = out.items, .undone = undone };
}

fn flags(a: std.mem.Allocator, n: usize) ![]bool {
    const f = try a.alloc(bool, n);
    @memset(f, false);
    return f;
}

const Reducer = struct {
    a: std.mem.Allocator,
    r: *exec.Run,
    /// Name -> object (Obj.key), as the steps so far left them.
    names: std.StringHashMapUnmanaged([]const u8),

    fn isDone(x: *Reducer, i: usize) bool {
        const s = x.r.p.steps[i];
        const st = x.r.status[i];
        if (st.tag != .done or s.refused != null) return false;
        return switch (s.kind) {
            .keep => false,
            // Done with a reason: the session's object is gone.
            .remove, .unlink => true,
            // With a reason (the content is there, somebody wrote it): not
            // what R left, unless its log says that it did it.
            else => st.why.len == 0 or i < x.r.finished.len and x.r.finished[i],
        };
    }

    fn apply(x: *Reducer, s: @import("plan.zig").Step) !void {
        const m = x.r.m;
        switch (s.kind) {
            .recreate, .replace => try x.names.put(x.a, s.path, try m.obj(s.obj).key(x.a)),
            .move => if (std.mem.eql(u8, m.obj(s.obj).kind, "dir")) try x.move(s.from.?, s.path) else {
                // One name: no look at all the others.
                if (x.names.fetchRemove(s.from.?)) |kv| try x.names.put(x.a, s.path, kv.value);
            },
            .exchange => {
                try x.move(s.path, "\x00");
                try x.move(s.from.?, s.path);
                try x.move("\x00", s.from.?);
            },
            .remove, .unlink => _ = x.names.remove(s.path),
            else => {},
        }
    }

    fn move(x: *Reducer, from: []const u8, to: []const u8) !void {
        var l: std.ArrayList([2][]const u8) = .empty;
        var it = x.names.iterator();
        while (it.next()) |kv| if (std.mem.eql(u8, kv.key_ptr.*, from) or model.isBeneath(kv.key_ptr.*, from)) try l.append(x.a, .{ kv.key_ptr.*, kv.value_ptr.* });
        for (l.items) |p| _ = x.names.remove(p[0]);
        for (l.items) |p| try x.names.put(x.a, try std.mem.concat(x.a, u8, &.{ to, p[0][from.len..] }), p[1]);
    }
};

fn recLine(a: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, now: ?[]const u8, names: [][]const u8, back: bool, times: bool, stray: bool) !void {
    std.mem.sort([]const u8, names, {}, model.byName);
    var w = json.W{ .buf = out, .gpa = a };
    try w.beginObject();
    try w.fieldStr("obj", key);
    if (now) |k| if (!std.mem.eql(u8, k, key)) try w.fieldStr("now", k);
    try w.key("names");
    try w.beginArray();
    for (names) |p| try w.str(p);
    try w.endArray();
    try w.fieldBool("back", back);
    try w.fieldBool("times", times);
    if (stray) try w.fieldBool("stray", true);
    try w.endObject();
    try out.append(a, '\n');
}

fn finalLine(a: std.mem.Allocator, out: *std.ArrayList(u8), rid: []const u8, path: []const u8, id: []const u8, state: Value) !void {
    var w = json.W{ .buf = out, .gpa = a };
    try w.beginObject();
    try w.fieldStr("op", "final");
    try w.fieldStr("rb", rid);
    try w.fieldStr("path", path);
    try w.key("id");
    try writeId(&w, id);
    try w.key("state");
    try w.value(state);
    try w.endObject();
    try out.append(a, '\n');
}

/// An identity key ("dev ino stamp", model.idKey) as an event's `id`.
fn writeId(w: *json.W, k: []const u8) !void {
    var it = std.mem.splitScalar(u8, k, ' ');
    const dev = it.next() orelse "";
    const ino = it.next() orelse "0";
    const st = it.next() orelse "-";
    try w.beginObject();
    try w.fieldStr("dev", dev);
    try w.key("ino");
    try w.rawValue(ino);
    if (st.len > 1 and st[0] == 'g') {
        try w.key("gen");
        try w.rawValue(st[1..]);
    } else if (!std.mem.eql(u8, st, "-")) try w.fieldStr("btime", st);
    try w.endObject();
}

const planmod = @import("plan.zig");

/// A session's log, and rollbacks of it one after another, on paper.
const Chain = struct {
    log: model.TestLog,
    r: exec.Run = undefined,
    rolled: u32 = 0,
    /// The record the last one left.
    text: ?[]const u8 = null,

    /// An event on object `n` at `path` (`more`: further fields).
    fn ev(c: *Chain, step: u32, op: []const u8, path: []const u8, n: u32, kind: []const u8, sha: []const u8, more: []const u8) !void {
        const a = c.log.a;
        try c.log.ev(step, try std.fmt.allocPrint(a, "\"op\":\"{s}\",\"path\":\"{s}\",\"id\":{s},\"before\":{{\"kind\":\"{s}\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":3,\"nlink\":2,\"ino\":{d},\"sha256\":\"{s}\",\"mtime\":\"5.000000000\",\"xattrs\":{{}}}},\"after\":null{s}", .{ op, path, try c.log.id(n, kind), kind, 1000 + n, sha, more }));
    }

    fn checkpoint(c: *Chain, n: u32) !void {
        try c.log.ev(0, try std.fmt.allocPrint(c.log.a, "\"op\":\"checkpoint\",\"n\":{d},\"label\":\"c{d}\"", .{ n, n }));
    }

    fn final(c: *Chain, path: []const u8, n: u32, kind: []const u8, sha: []const u8) ![]const u8 {
        return std.fmt.allocPrint(c.log.a, "\"op\":\"final\",\"path\":\"{s}\",\"id\":{s},\"state\":{{\"kind\":\"{s}\",\"sha256\":\"{s}\",\"mtime\":\"9.000000000\"}},\"before\":null,\"after\":null", .{ path, try c.log.id(n, kind), kind, sha });
    }

    fn load(c: *Chain, n: u64) !*model.Model {
        return model.loadRange(c.log.a, model.test_meta, c.log.buf.items, .{ .after = if (n > 0) n else null, .from = c.text });
    }

    /// The next rollback, to `n`: every step is done but those at `open`. Its `finals`.
    fn roll(c: *Chain, n: u64, open: []const []const u8, finals: []const []const u8) !void {
        const a = c.log.a;
        const m = try c.load(n);
        c.r = try exec.Run.init(a, m, try planmod.plan(m, .{}), "/nonexistent", .stop, 1 << 20);
        for (c.r.p.steps, c.r.status) |s, *st| {
            st.* = .{ .tag = .done };
            for (open) |p| if (std.mem.eql(u8, s.path, p)) {
                st.* = .{ .tag = .conflict };
            };
        }
        c.rolled += 1;
        var l: std.ArrayList(u8) = .empty;
        for (finals) |f| try l.print(a, "{{{s}}}\n", .{f});
        c.text = (try reduce(a, &c.r, n, try std.fmt.allocPrint(a, "rb{d}", .{c.rolled}), l.items)).text;
    }

    fn says(c: *Chain, what: []const u8) bool {
        return std.mem.indexOf(u8, c.text.?, what) != null;
    }

    /// The steps of a plan, less the directory times.
    fn steps(c: *Chain, m: *model.Model) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for ((try planmod.plan(m, .{})).steps) |s| if (s.kind != .times) {
            try out.print(c.log.a, "{s} {s}", .{ @tagName(s.kind), s.path });
            if (s.link orelse s.from) |p| try out.print(c.log.a, " <- {s}", .{p});
            try out.appendSlice(c.log.a, "; ");
        };
        return out.items;
    }
};

/// The content that the file at `path` is expected to have.
fn expected(m: *model.Model, path: []const u8) []const u8 {
    return Value.str((m.obj(m.names.get(path).?).final orelse return "none").get("sha256")) orelse "none";
}

test "a link is no content put back: somebody's change stays somebody's" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = Chain{ .log = .{ .a = arena.allocator() } };
    // /e/o and /e/p are one file: a checkpoint, then rm /e/o; a write to /e/p.
    try c.log.ev(1, "\"op\":\"exec\",\"argv\":[\"sh\"]");
    try c.checkpoint(1);
    try c.ev(2, "unlink", "/e/o", 1, "file", "aa", "");
    try c.ev(2, "write", "/e/p", 1, "file", "aa", "");
    try c.log.ev(0, try c.final("/e/p", 1, "file", "s1"));
    try t.expectEqualStrings("recreate /e/o <- /e/p; restore /e/p; ", try c.steps(try c.load(1)));
    // Somebody wrote to it: the content step is left out, the link is made.
    try c.roll(1, &.{"/e/p"}, &.{try c.final("/e/o", 1, "file", "edit")});
    try t.expect(c.says("\"names\":[\"/e/o\",\"/e/p\"],\"back\":false") and !c.says("\"edit\""));
    // Both names are there, and the content is judged by what the session left.
    const m = try c.load(0);
    try t.expectEqualStrings("s1", expected(m, "/e/o"));
    try t.expectEqualStrings("restore /e/o; ", try c.steps(m));
    // All of it done: nothing is left to do.
    c.text = null;
    try c.roll(1, &.{}, &.{try c.final("/e/p", 1, "file", "aa")});
    try t.expect(c.says("\"back\":true"));
    try t.expectEqualStrings("", try c.steps(try c.load(0)));
}

test "a rollback that only links: what is in the file is not its work" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = Chain{ .log = .{ .a = arena.allocator() } };
    // A write to /e/p, a checkpoint, rm /e/o: the same file.
    try c.ev(1, "write", "/e/p", 1, "file", "aa", "");
    try c.checkpoint(1);
    try c.ev(2, "unlink", "/e/o", 1, "file", "s1", "");
    try c.log.ev(0, try c.final("/e/p", 1, "file", "s1"));
    try t.expectEqualStrings("recreate /e/o <- /e/p; ", try c.steps(try c.load(1)));
    // Somebody wrote to it before: the file is found with that at the new name.
    try c.roll(1, &.{}, &.{try c.final("/e/o", 1, "file", "edit")});
    try t.expect(!c.says("\"edit\""));
    const m = try c.load(0);
    try t.expectEqualStrings("s1", expected(m, "/e/p"));
    try t.expectEqualStrings("restore /e/p; ", try c.steps(m));
}

test "a link that could not be made: the copy is the file from now on" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = Chain{ .log = .{ .a = arena.allocator() } };
    try c.ev(1, "chmod", "/e/p", 1, "file", "aa", "");
    try c.checkpoint(1);
    try c.ev(2, "unlink", "/e/o", 1, "file", "aa", "");
    try c.log.ev(0, try c.final("/e/p", 1, "file", "aa"));
    try c.roll(1, &.{}, &.{try c.final("/e/o", 9, "file", "aa")});
    try t.expect(c.says("\"now\":\"253:1 1009 1000.000000009\"") and c.says("\"op\":\"final\",\"rb\":\"rb1\",\"path\":\"/e/o\""));
    const m = try c.load(0);
    const o = m.obj(m.names.get("/e/o").?);
    try t.expectEqualStrings("253:1 1009 1000.000000009", o.id.?);
    try t.expectEqualStrings("253:1 1001 1000.000000001", o.log_id.?);
}

test "names are where the earlier rollback left them, none of an event is lost" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Chain{ .log = .{ .a = a } };
    // 0: write /e/g; 1: a checkpoint; 2: mv /e/d /e/d2; then /e/d2/n and /e/d2/m are made.
    try c.ev(1, "write", "/e/g", 1, "file", "g0", "");
    try c.checkpoint(1);
    try c.ev(3, "rename", "/e/d", 2, "dir", "", ",\"to\":\"/e/d2\",\"to_before\":null");
    for ([_][]const u8{ "/e/d2/n", "/e/d2/m" }, [_]u32{ 3, 4 }) |p, n| {
        try c.log.ev(3, try std.fmt.allocPrint(a, "\"op\":\"create\",\"path\":\"{s}\",\"before\":null,\"after\":null", .{p}));
        try c.log.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"{s}\",\"of\":{d},\"id\":{s},\"before\":null,\"after\":null", .{ p, c.log.seq - 1, try c.log.id(n, "file") }));
    }
    try c.log.ev(0, try c.final("/e/d2", 2, "dir", ""));
    try c.log.ev(0, try c.final("/e/d2/n", 3, "file", "n1"));
    // n was left out: it is at /e/d/n now; m is gone.
    try c.roll(1, &.{"/e/d/n"}, &.{});
    const m = try c.load(0);
    try t.expect(m.names.get("/e/d2") == null and m.names.get("/e/d2/n") == null and m.names.get("/e/d/m") == null);
    try t.expectEqualStrings("n1", expected(m, "/e/d/n"));
    try t.expectEqualStrings("remove /e/d/n; restore /e/g; ", try c.steps(m));
    // The directory too: where the session left it is where it is now (its times are
    // judged there).
    try t.expectEqualStrings("/e/d", m.obj(m.names.get("/e/d").?).final_path.?);
    // Nothing done: as the session left it.
    c.text = null;
    try c.roll(1, &.{ "/e/d/n", "/e/d/m", "/e/d" }, &.{});
    const m2 = try c.load(0);
    try t.expect(m2.names.get("/e/d2/n") != null and m2.names.get("/e/d2/m") != null and m2.names.get("/e/d") == null);
    try t.expectEqualStrings("/e/d2", m2.obj(m2.names.get("/e/d2").?).final_path.?);
}

test "a directory outside the range keeps its state through every later rollback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Chain{ .log = .{ .a = a } };
    // 0: rm /e/d/x; 1: a checkpoint; 2: write /e/y; 3: another; 4: write /e/d/f, whose
    // rollback renames a file into /e/d.
    try c.ev(1, "unlink", "/e/d/x", 1, "file", "aa", try std.fmt.allocPrint(a, ",\"parent_before\":{{\"id\":{s},\"atime\":\"4.000000000\",\"mtime\":\"4.000000000\"}}", .{try c.log.id(5, "dir")}));
    try c.checkpoint(1);
    try c.ev(2, "write", "/e/y", 2, "file", "yy", "");
    try c.checkpoint(2);
    try c.ev(3, "write", "/e/d/f", 3, "file", "ff", "");
    try c.roll(3, &.{}, &.{ try c.final("/e/d/f", 3, "file", "ff"), try c.final("/e/d", 5, "dir", "") });
    const line = "\"op\":\"final\",\"rb\":\"rb1\",\"path\":\"/e/d\"";
    try t.expect(c.says(line));
    // A rollback that does nothing in it: the line of the first one is passed on.
    try c.roll(1, &.{}, &.{try c.final("/e/y", 2, "file", "yy")});
    try t.expect(c.says(line) and c.says("\"rb\":\"rb2\",\"path\":\"/e/y\""));
    const m = try c.load(0);
    const d = m.obj(m.names.get("/e/d").?);
    try t.expectEqualStrings("rb1", d.final_of.?);
    try t.expectEqualStrings("9.000000000", Value.str(d.final.?.get("mtime")).?);
    try t.expectEqualStrings("4.000000000", Value.str(d.origTimes().?.get("mtime")).?);
    // One that puts a file back in it again: its own line.
    c.text = null;
    try c.roll(3, &.{}, &.{try c.final("/e/d", 5, "dir", "")});
    try c.roll(1, &.{}, &.{try c.final("/e/d", 5, "dir", "")});
    try t.expect(!c.says("\"rb3\"") and c.says("\"rb\":\"rb4\",\"path\":\"/e/d\""));
}

test "a name that the log never mentions may hold the change: until somebody looks" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = Chain{ .log = .{ .a = arena.allocator() } };
    try c.ev(1, "chmod", "/e/o", 1, "file", "aa", "");
    try c.checkpoint(1);
    try c.ev(2, "unlink", "/e/o", 1, "file", "aa", "");
    c.text =
        \\{"v":2,"from":[1],"of":"rb0"}
        \\{"obj":"253:1 1001 1000.000000001","now":"253:1 1009 1000.000000009","names":["/e/o"],"back":true,"times":true,"stray":true}
        \\
    ;
    // Nothing to do for the file, and it is said and passed on all the same.
    try c.roll(1, &.{}, &.{});
    try t.expectEqual(@as(usize, 0), c.r.p.steps.len);
    try t.expectEqualStrings("/e/o", (try c.r.strays())[0].path);
    try t.expect(c.says("\"stray\":true"));
}

test "a record of another version, and a damaged one" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = Chain{ .log = .{ .a = arena.allocator() } };
    try c.ev(1, "chmod", "/e/o", 1, "file", "aa", "");
    for ([_][]const u8{ "{\"v\":1,\"from\":[1],\"of\":\"rb0\"}\n", "{\"v\":3,\"from\":[1],\"of\":\"rb0\"}\n" }) |x| {
        c.text = x;
        try t.expectError(error.OtherFrom, c.load(0));
    }
    for ([_][]const u8{ "", "{\"v\":2,\"from\":[1],", "{\"v\":2,\"from\":1}\n", "{\"v\":2,\"from\":[1]}\n{\"obj\":\"k\"}\n", "{\"v\":2,\"from\":[1]}\n{\"obj\":\"k\",\"names\":1}\n" }) |x| {
        c.text = x;
        try t.expectError(error.BadFrom, c.load(0));
    }
}
