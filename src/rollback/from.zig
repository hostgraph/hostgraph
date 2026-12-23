//! What an earlier rollback R of the session (to checkpoint N) left in
//! effect (docs/rollback.md -> Chains): R's plan, checked against the
//! host, says which of its steps are done. The session's events after N
//! whose step is done are gone; the others stay, their paths as R's done
//! moves made them. The result is the text of `from.jsonl`, which a
//! rollback writes into its transaction before its marker, and
//! model.loadRange reads:
//!
//!   {"v":1,"from":[N,...],"of":RID}      the checkpoints (seq) earlier
//!                                        rollbacks went back to, R's first
//!   {"moved":[[NAME,NOW],...]}           names at the session's end
//!   {"times":{...},"path":P,"seq":,"step":}  a directory whose times R
//!                                        did not put back: those before
//!   {"keep":SEQ,...}                     an event in effect, with the
//!                                        fields that differ; "part":
//!                                        "replaced" (a rename's move is
//!                                        undone, what it replaced is not
//!                                        back), "mover" (it replaced an
//!                                        object of the session, gone)
//!   {"copy":P,"of":ID,"id":ID,"seq":,"step":}  a name of a file with
//!                                        several, made anew by R: a file
//!                                        of its own (id) now
//!   {"op":"final","rb":RID,...}          an object as R left it

const std = @import("std");
const model = @import("model.zig");
const planmod = @import("plan.zig");
const exec = @import("exec.zig");
const event = @import("../events/event.zig");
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

/// `finals`: the state a directory was left in by R, by path (R's log, or
/// the host now for a rollback finished by rollback.sh).
pub fn reduce(a: std.mem.Allocator, r: *exec.Run, n: u64, rid: []const u8, finals: []const u8) Error!Result {
    var x = Reducer{ .a = a, .r = r, .m = r.m, .n = n };
    try x.steps();
    return x.write(rid, finals);
}

const Key = struct { seq: u64, obj: u32 };

const Reducer = struct {
    a: std.mem.Allocator,
    r: *exec.Run,
    m: *model.Model,
    n: u64,
    /// Steps that undo one event for one object, by both: done?
    by: std.AutoHashMapUnmanaged(Key, bool) = .empty,
    /// Per object: it has a step that restores its content, a step that
    /// removes it; one of them is not done; the plan left it.
    content: []bool = &.{},
    content_open: []bool = &.{},
    gone: []bool = &.{},
    gone_open: []bool = &.{},
    left: []bool = &.{},
    named: []bool = &.{},
    before_said: []bool = &.{},
    left_path: std.StringHashMapUnmanaged(void) = .empty,
    /// Name after the session's events so far -> name now, by subtree.
    tr: std.StringHashMapUnmanaged([]const u8) = .empty,
    undone: usize = 0,
    main: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    fn isDone(x: *Reducer, i: usize) bool {
        const s = x.r.p.steps[i];
        const st = x.r.status[i];
        if (st.tag != .done or s.refused != null) return false;
        return switch (s.kind) {
            .keep => false,
            // Done with a reason: the session's object is gone.
            .remove, .unlink => true,
            // With a reason (the content is there, somebody wrote it): not
            // what R left.
            else => st.why.len == 0,
        };
    }

    fn flags(x: *Reducer) ![]bool {
        const f = try x.a.alloc(bool, x.m.objs.items.len);
        @memset(f, false);
        return f;
    }

    fn put(x: *Reducer, seq: u64, o: u32, done: bool) !void {
        const g = try x.by.getOrPut(x.a, .{ .seq = seq, .obj = o });
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* and done else done;
    }

    fn steps(x: *Reducer) !void {
        inline for (.{ "content", "content_open", "gone", "gone_open", "left", "named", "before_said" }) |f| @field(x, f) = try x.flags();
        for (x.r.p.steps, 0..) |s, i| {
            const done = x.isDone(i);
            if (!done) x.undone += 1;
            switch (s.kind) {
                .restore, .recreate, .replace => {
                    x.content[s.obj] = true;
                    if (!done) x.content_open[s.obj] = true;
                    if (s.kind != .restore) try x.put(s.of, s.obj, done);
                },
                .keep => {
                    x.content[s.obj] = true;
                    x.content_open[s.obj] = true;
                },
                .flag, .unflag => if (!done) {
                    x.content_open[s.obj] = true;
                },
                .move => try x.put(s.of, s.obj, done),
                .exchange => try x.put(s.of, s.obj, done),
                .remove => {
                    x.gone[s.obj] = true;
                    if (!done) x.gone_open[s.obj] = true;
                },
                .unlink => if (x.m.obj(s.obj).origin == .created) {
                    x.gone[s.obj] = true;
                    if (!done) x.gone_open[s.obj] = true;
                } else try x.put(s.of, s.obj, done),
                .times => {},
            }
            if (s.displaces) |d| {
                x.gone[d] = true;
                if (!done) x.gone_open[d] = true;
            }
        }
        for (x.r.p.left) |l| {
            try x.left_path.put(x.a, l.path, {});
            if (l.obj) |o| x.left[o] = true;
        }
        var it = x.m.names.iterator();
        while (it.next()) |kv| {
            x.named[kv.value_ptr.*] = true;
            if (x.left_path.contains(kv.key_ptr.*)) x.left[kv.value_ptr.*] = true;
        }
        for (x.m.objs.items, 0..) |o, i| if (x.left_path.contains(o.original_path)) {
            x.left[i] = true;
        };
    }

    /// A created object is still there (or was left): its events stay.
    fn stays(x: *Reducer, o: u32) bool {
        if (x.left[o] or x.gone_open[o]) return true;
        return x.named[o] and !x.gone[o];
    }

    /// The content and metadata of pre-session object `o` are not back.
    fn changed(x: *Reducer, o: u32) bool {
        return x.left[o] or x.content_open[o] or !x.content[o];
    }

    /// What event `seq` did to pre-session object `o` is not undone.
    fn open(x: *Reducer, seq: u64, o: u32) bool {
        return !(x.by.get(.{ .seq = seq, .obj = o }) orelse false);
    }

    const Part = enum { none, all, mover, replaced };

    fn keep(x: *Reducer, e: *const model.Ev) Part {
        const o = e.obj orelse return .none;
        const pre = x.m.obj(o).origin == .pre;
        const all: Part = .all;
        if (e.op == .uncaptured or e.op == .held) return if (if (pre) x.changed(o) else x.stays(o)) all else .none;
        switch (e.eff) {
            .create, .mkdir, .symlink => return if (x.stays(o)) all else .none,
            .link => return if (if (pre) x.open(e.seq, o) else x.stays(o)) all else .none,
            .unlink, .rmdir => return if (if (pre) x.open(e.seq, o) else x.stays(o)) all else .none,
            .utimes, .write, .truncate, .chmod, .chown, .setxattr, .setattr => {
                if (!pre) return if (x.stays(o)) all else .none;
                // A directory's times alone: `times` lines.
                if (e.eff == .utimes and std.mem.eql(u8, x.m.obj(o).kind, "dir")) return .none;
                return if (x.changed(o)) all else .none;
            },
            .rename => {
                if (Value.boolean(e.raw.get("exchange"))) return if (x.open(e.seq, o)) all else .none;
                const done = x.by.get(.{ .seq = e.seq, .obj = o }) orelse false;
                const mover = !done and (pre or x.stays(o));
                const t = e.to_obj orelse return if (mover) all else .none;
                // It replaced an object the session made: gone either way.
                if (x.m.obj(t).origin == .created) return if (mover) .mover else .none;
                const over = x.open(e.seq, t);
                if (mover and over) return all;
                return if (over) .replaced else .none;
            },
            else => return .none,
        }
    }

    // --- names ---

    fn now(x: *Reducer, p: []const u8) ![]const u8 {
        var d = p;
        while (true) {
            if (x.tr.get(d)) |t| return std.mem.concat(x.a, u8, &.{ t, p[d.len..] });
            d = std.fs.path.dirname(d) orelse return p;
        }
    }

    /// Where a new name `p` goes: its directory's place now.
    fn place(x: *Reducer, p: []const u8) ![]const u8 {
        const d = std.fs.path.dirname(p) orelse return p;
        const t = try x.now(d);
        if (t.ptr == d.ptr or std.mem.eql(u8, t, d)) return p;
        return std.fs.path.join(x.a, &.{ t, std.fs.path.basename(p) });
    }

    fn clear(x: *Reducer, p: []const u8) !void {
        if (x.tr.count() == 0) return;
        var l: std.ArrayList([]const u8) = .empty;
        var it = x.tr.keyIterator();
        while (it.next()) |k| if (std.mem.eql(u8, k.*, p) or model.isBeneath(k.*, p)) try l.append(x.a, k.*);
        for (l.items) |k| _ = x.tr.remove(k);
    }

    const Pair = struct { k: []const u8, v: []const u8 };

    /// Take the entries at and beneath `from` out, as seen from `to`.
    fn take(x: *Reducer, from: []const u8, to: []const u8) ![]Pair {
        var l: std.ArrayList(Pair) = .empty;
        var it = x.tr.iterator();
        while (it.next()) |kv| if (model.isBeneath(kv.key_ptr.*, from))
            try l.append(x.a, .{ .k = try std.mem.concat(x.a, u8, &.{ to, kv.key_ptr.*[from.len..] }), .v = kv.value_ptr.* });
        try x.clear(from);
        return l.items;
    }

    fn set(x: *Reducer, k: []const u8, v: []const u8) !void {
        if (std.mem.eql(u8, try x.now(k), v)) return;
        try x.tr.put(x.a, k, v);
    }

    /// The session renamed `from` to `to`; `real`: so it is now, too (the
    /// event stays), else the tree is still (again) at its old place.
    fn renamed(x: *Reducer, from: []const u8, to: []const u8, real: bool) !void {
        const old = try x.now(from);
        const inner = try x.take(from, to);
        try x.clear(to);
        const new = if (real) try x.place(to) else old;
        try x.set(to, new);
        for (inner) |p| {
            const v = if (real and model.isBeneath(p.v, old)) try std.mem.concat(x.a, u8, &.{ new, p.v[old.len..] }) else p.v;
            try x.set(p.k, v);
        }
    }

    fn follow(x: *Reducer, e: *const model.Ev, part: Part) !void {
        const p = e.path orelse return;
        if (e.op == .uncaptured or e.op == .held) return;
        switch (e.eff) {
            .create, .mkdir, .symlink, .unlink, .rmdir => try x.clear(p),
            .link => try x.clear(p),
            .rename => {
                const to = e.to orelse return;
                const real = part == .all or part == .mover;
                if (!Value.boolean(e.raw.get("exchange"))) return x.renamed(p, to, real);
                const np = try x.now(p);
                const nt = try x.now(to);
                const ip = try x.take(p, to);
                const it = try x.take(to, p);
                // Swapped now too: each name keeps its place (`take` has
                // removed it).
                try x.set(p, if (real) np else nt);
                try x.set(to, if (real) nt else np);
                for ([_][]Pair{ ip, it }, [_][]const u8{ np, nt }, [_][]const u8{ nt, np }) |l, o, w| for (l) |q|
                    try x.set(q.k, if (real and model.isBeneath(q.v, o)) try std.mem.concat(x.a, u8, &.{ w, q.v[o.len..] }) else q.v);
            },
            else => {},
        }
    }

    // --- text ---

    fn write(x: *Reducer, rid: []const u8, finals: []const u8) Error!Result {
        const a = x.a;
        const m = x.m;
        var out: std.ArrayList(u8) = .empty;
        var body: std.ArrayList(u8) = .empty;
        var w = json.W{ .buf = &out, .gpa = a };
        try w.beginObject();
        try w.fieldInt("v", 1);
        try w.key("from");
        try w.beginArray();
        try w.int(x.n);
        if (m.from) |f| for (f.cps) |c| if (c != x.n) try w.int(c);
        if (m.from == null) if (m.range.until) |u| if (u != x.n) try w.int(u);
        try w.endArray();
        try w.fieldStr("of", rid);
        try w.endObject();
        try out.append(a, '\n');

        for (m.events) |*e| {
            if ((x.n != 0 and e.seq <= x.n) or !model.onObject(e.eff) or e.obj == null) continue;
            const part = x.keep(e);
            if (part != .none) try x.keepLine(&body, e, part);
            try x.follow(e, part);
        }
        if (m.from) |f| for (f.moved) |g| try movedLine(a, &out, g);
        var mv: std.ArrayList([2][]const u8) = .empty;
        var it = x.tr.iterator();
        while (it.next()) |kv| try mv.append(a, .{ kv.key_ptr.*, kv.value_ptr.* });
        std.mem.sort([2][]const u8, mv.items, {}, struct {
            fn lt(_: void, p: [2][]const u8, q: [2][]const u8) bool {
                return std.mem.order(u8, p[0], q[0]) == .lt;
            }
        }.lt);
        if (mv.items.len > 0) try movedLine(a, &out, mv.items);
        for (x.r.p.steps, 0..) |s, i| {
            if (s.kind != .times or x.isDone(i)) continue;
            const t = m.obj(s.obj).origTimes() orelse continue;
            var tw = json.W{ .buf = &out, .gpa = a };
            try tw.beginObject();
            try tw.key("times");
            try tw.beginObject();
            if (m.obj(s.obj).id) |k| {
                try tw.key("id");
                try writeId(&tw, k);
            }
            inline for (.{ "atime", "mtime" }) |k| if (Value.str(t.get(k))) |v| try tw.fieldStr(k, v);
            try tw.endObject();
            try tw.fieldStr("path", s.path);
            try tw.fieldInt("seq", s.of);
            try tw.fieldInt("step", s.step);
            try tw.endObject();
            try out.append(a, '\n');
        }
        try out.appendSlice(a, body.items);
        try x.finalLines(&out, rid, finals);
        return .{ .text = out.items, .undone = x.undone };
    }

    fn movedLine(a: std.mem.Allocator, out: *std.ArrayList(u8), g: []const [2][]const u8) !void {
        var w = json.W{ .buf = out, .gpa = a };
        try w.beginObject();
        try w.key("moved");
        try w.beginArray();
        for (g) |p| {
            try w.beginArray();
            try w.str(p[0]);
            try w.str(p[1]);
            try w.endArray();
        }
        try w.endArray();
        try w.endObject();
        try out.append(a, '\n');
    }

    fn keepLine(x: *Reducer, body: *std.ArrayList(u8), e: *const model.Ev, part: Part) !void {
        const a = x.a;
        var w = json.W{ .buf = body, .gpa = a };
        try w.beginObject();
        try w.fieldInt("keep", e.seq);
        // What an earlier rollback left of it stays so.
        const was: Value = if (x.m.from) |*f| f.keep.get(e.seq) orelse .null else .null;
        const had = Value.str(was.get("part")) orelse "";
        if (std.mem.eql(u8, had, "replaced")) { // it is a removal now
            try w.fieldStr("part", had);
            if (e.path) |p| try w.fieldStr("to", try x.now(p));
            if (e.before()) |b| {
                try w.key("to_before");
                try writeValue(&w, b);
            }
            try w.endObject();
            return body.append(a, '\n');
        }
        if (part == .mover or part == .replaced) try w.fieldStr("part", @tagName(part)) else if (had.len > 0) try w.fieldStr("part", had);
        const made = switch (e.eff) {
            .create, .mkdir, .symlink, .link => e.op != .uncaptured,
            else => false,
        };
        if (e.path) |p| try w.fieldStr("path", if (made) try x.place(p) else try x.now(p));
        if (e.to) |p| try w.fieldStr("to", if (part == .replaced) try x.now(p) else try x.place(p));
        if (e.eff == .link) if (e.str("target")) |p| try w.fieldStr("target", try x.now(p));
        // The original goes with the first event that stays.
        if (part != .replaced) try x.original(&w, "before", e.obj, e.before(), was.has("before"));
        if (part != .mover) try x.original(&w, "to_before", e.to_obj, e.toBefore(), was.has("to_before"));
        try w.endObject();
        try body.append(a, '\n');
    }

    fn original(x: *Reducer, w: *json.W, name: []const u8, obj: ?u32, own: ?Value, given: bool) !void {
        const o = obj orelse return;
        const ob = x.m.obj(o);
        if (ob.origin != .pre or ob.parent_only) return;
        if (own) |b| {
            x.before_said[o] = true;
            if (!given) return; // the session's log has it
            try w.key(name);
            return writeValue(w, b);
        }
        if (x.before_said[o]) return;
        x.before_said[o] = true;
        const b = ob.original orelse return;
        try w.key(name);
        try writeValue(w, b);
    }

    /// The objects R's steps put back, as they are now (their steps are
    /// done), and the directories whose times it answers for.
    fn finalLines(x: *Reducer, out: *std.ArrayList(u8), rid: []const u8, finals: []const u8) Error!void {
        const a = x.a;
        const r = x.r;
        // What rollbacks before R left stays true where R had no step.
        if (x.m.from) |f| {
            var it = std.mem.splitScalar(u8, f.text, '\n');
            while (it.next()) |line| {
                if (std.mem.indexOf(u8, line, "\"op\":\"final\"") == null) continue;
                const v = J.parse(a, line) catch continue;
                const p = Value.str(v.get("path")) orelse continue;
                try x.finalLine(out, Value.str(v.get("rb")) orelse rid, try x.endName(p), v.get("id"), v.get("state") orelse .null);
            }
        }
        var not_back: std.StringHashMapUnmanaged(void) = .empty;
        for (r.p.steps, 0..) |s, i| if (s.kind == .times and !x.isDone(i)) try not_back.put(a, s.path, {});
        var it = std.mem.splitScalar(u8, finals, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"op\":\"final\"") == null) continue;
            const v = J.parse(a, line) catch continue;
            const st = v.get("state") orelse continue;
            if (!std.mem.eql(u8, Value.str(st.get("kind")) orelse "", "dir")) continue;
            const p = Value.str(v.get("path")) orelse continue;
            if (!not_back.contains(p)) try x.finalLine(out, rid, p, v.get("id"), st);
        }
        for (r.p.steps, 0..) |s, i| {
            switch (s.kind) {
                .restore, .recreate, .replace => {},
                else => continue,
            }
            if (!x.isDone(i)) continue;
            // A name of a file with several is done on its own: it may be a
            // file of its own now.
            const ob = x.m.obj(s.obj);
            const many = s.kind != .restore and ob.id != null and std.mem.eql(u8, ob.kind, "file") and (if (ob.original) |b| Value.int(b.get("nlink")) orelse 1 else 1) > 1;
            if (x.content_open[s.obj] and !many) continue;
            // Not looked at: no line, as below: it is judged by what the
            // session left, which it is not (a conflict).
            const p = r.nowAt(i, s.path) catch |e| if (e == error.Unreadable) continue else return e;
            var id: ?event.Id = null;
            const st = r.host.finalState(p, &id) catch continue orelse continue;
            if (std.mem.eql(u8, x.m.obj(s.obj).kind, "dir")) continue; // above
            const e = event.Event{ .seq = 0, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 0, .chain = &.{}, .op = .final, .path = p, .state = st, .id = id };
            var b: std.ArrayList(u8) = .empty;
            try event.encode(&b, a, e);
            const v = J.parse(a, b.items) catch continue;
            const key = (model.idKey(a, v.get("id")) catch null) orelse "";
            if (many) if (!std.mem.eql(u8, key, try x.mainId(s.obj, key))) {
                var w = json.W{ .buf = out, .gpa = a };
                try w.beginObject();
                try w.fieldStr("copy", p);
                try w.key("of");
                try writeId(&w, ob.id.?);
                try w.key("id");
                try writeValue(&w, v.get("id") orelse .null);
                try w.fieldInt("seq", s.of);
                try w.fieldInt("step", s.step);
                // The file itself is still changed, at another name.
                if (x.content_open[s.obj]) try w.fieldBool("open", true);
                try w.endObject();
                try out.append(a, '\n');
            };
            try x.finalLine(out, rid, p, v.get("id"), v.get("state") orelse .null);
        }
    }

    /// Which inode is file `o` itself, of a file with several names: the
    /// one it was, if a name of it is left that R did not make; else the
    /// first R made (`first`), its other names linked to it.
    fn mainId(x: *Reducer, o: u32, first: []const u8) ![]const u8 {
        const g = try x.main.getOrPut(x.a, o);
        if (g.found_existing) return g.value_ptr.*;
        const ob = x.m.obj(o);
        var made: i64 = 0;
        for (x.r.p.steps) |s| if (s.obj == o and (s.kind == .recreate or s.kind == .replace)) {
            made += 1;
        };
        const nlink = if (ob.original) |b| Value.int(b.get("nlink")) orelse 1 else 1;
        g.value_ptr.* = if (x.named[o] or made < nlink) ob.id.? else first;
        return g.value_ptr.*;
    }

    /// A name before R's done moves (of the namespace R started from): now.
    fn endName(x: *Reducer, p: []const u8) ![]const u8 {
        return x.now(p);
    }

    fn finalLine(x: *Reducer, out: *std.ArrayList(u8), rid: []const u8, path: []const u8, id: ?Value, state: Value) !void {
        var w = json.W{ .buf = out, .gpa = x.a };
        try w.beginObject();
        try w.fieldStr("op", "final");
        try w.fieldStr("rb", rid);
        try w.fieldStr("path", path);
        try w.key("id");
        try writeValue(&w, id orelse .null);
        try w.key("state");
        try writeValue(&w, state);
        try w.endObject();
        try out.append(x.a, '\n');
    }
};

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

fn writeValue(w: *json.W, v: Value) !void {
    switch (v) {
        .null => try w.null_(),
        .bool => |b| try w.boolean(b),
        .number => |n| try w.rawValue(n),
        .string => |s| try w.str(s),
        .array => |xs| {
            try w.beginArray();
            for (xs) |x| try writeValue(w, x);
            try w.endArray();
        },
        .object => |fs| {
            try w.beginObject();
            for (fs) |f| {
                try w.key(f.key);
                try writeValue(w, f.value);
            }
            try w.endObject();
        },
        // Its own text: valid JSON as it is.
        .lazy => |t| try w.rawValue(t),
    }
}

// ------------------------------------------------------------------ tests

const TestHost = struct {
    log: model.TestLog,
    m: *model.Model = undefined,
    r: exec.Run = undefined,

    /// The plan of a rollback to `n` with every step done but those whose
    /// path is in `open`; what it left in effect, and the model of a full
    /// rollback after it.
    fn after(h: *TestHost, n: u64, open: []const []const u8) !*model.Model {
        const a = h.log.a;
        h.m = try model.loadRange(a, model.test_meta, h.log.buf.items, .{ .after = n });
        const p = try planmod.plan(h.m, .{});
        h.r = try exec.Run.init(a, h.m, p, "/nonexistent", .stop, 1 << 20);
        for (p.steps, h.r.status) |s, *st| {
            st.* = .{ .tag = .done };
            for (open) |o| if (std.mem.eql(u8, s.path, o)) {
                st.* = .{ .tag = .conflict };
            };
        }
        const res = try reduce(a, &h.r, n, "rb1", "");
        return model.loadRange(a, model.test_meta, h.log.buf.items, .{ .from = res.text });
    }
};

test "reduce: a file left out beneath a directory that went back" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = TestHost{ .log = .{ .a = a } };
    const l = &h.log;
    // 0: write /e/g; 1: a checkpoint; 2: mv /e/d /e/d2; 3, 4: create
    // /e/d2/n; 5, 6: create /e/d2/m; then the end.
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/g\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "g0") }));
    try l.ev(2, "\"op\":\"checkpoint\",\"n\":1,\"label\":\"one\"");
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/d\",\"to\":\"/e/d2\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(2, "dir"), try l.before(2, "dir", "") }));
    for ([_]struct { []const u8, u64, u32 }{ .{ "/e/d2/n", 3, 3 }, .{ "/e/d2/m", 5, 4 } }) |x| {
        try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"create\",\"path\":\"{s}\",\"before\":null,\"after\":null", .{x[0]}));
        try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"{s}\",\"of\":{d},\"id\":{s},\"before\":null,\"after\":null", .{ x[0], x[1], try l.id(x[2], "file") }));
    }
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/d2/n\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"n1\"}},\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    // n was left out: it is at /e/d/n now; m is gone.
    const m = try h.after(1, &.{"/e/d2/n"});
    try t.expect(m.names.get("/e/d2") == null and m.names.get("/e/d2/n") == null and m.names.get("/e/d/m") == null);
    const n = m.obj(m.names.get("/e/d/n").?);
    try t.expect(n.origin == .created);
    try t.expectEqualStrings("n1", Value.str(n.final.?.get("sha256")).?);
    const p = try planmod.plan(m, .{});
    var kinds: std.ArrayList(u8) = .empty;
    for (p.steps) |s| if (s.kind != .times) try kinds.print(a, "{s} {s}; ", .{ @tagName(s.kind), s.path });
    try t.expectEqualStrings("remove /e/d/n; restore /e/g; ", kinds.items);
    // Everything done: only what came before the checkpoint.
    const m2 = try h.after(1, &.{});
    try t.expect(m2.names.get("/e/d/n") == null and m2.names.get("/e/g") != null);
    try t.expectEqual(@as(usize, 0), m2.notes.items.len);
    // Nothing done: as the session left it.
    const m3 = try h.after(1, &.{ "/e/d2/n", "/e/d2/m", "/e/d" });
    try t.expect(m3.names.get("/e/d2/n") != null and m3.names.get("/e/d2/m") != null and m3.names.get("/e/d") == null);
}

test "reduce: a rename over a file; its original goes with what stays" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = TestHost{ .log = .{ .a = a } };
    const l = &h.log;
    // 0: exec; 1: a checkpoint; 2: mv /e/a /e/b over a file; 3: a write
    // to /e/b (its original is in event 2).
    try l.ev(1, "\"op\":\"exec\",\"argv\":[\"sh\"]");
    try l.ev(1, "\"op\":\"checkpoint\",\"n\":1,\"label\":\"one\"");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/a\",\"to\":\"/e/b\",\"id\":{s},\"to_id\":{s},\"to_before\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.id(2, "file"), try l.before(2, "file", "b0"), try l.before(1, "file", "a0") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/b\",\"id\":{s},\"prior\":2,\"before\":null,\"after\":null", .{try l.id(1, "file")}));
    // Moved back; neither a's content nor b came back. The steps are
    // named by path: `restore /e/a`, `move /e/a`, `recreate /e/b`.
    _ = try h.after(1, &.{});
    for (h.r.p.steps, h.r.status) |s, *st| st.* = .{ .tag = if (s.kind == .move) .done else .conflict };
    const res = try reduce(a, &h.r, 1, "rb1", "");
    try t.expectEqual(@as(usize, 2), res.undone);
    const m = try model.loadRange(a, model.test_meta, l.buf.items, .{ .from = res.text });
    const o = m.obj(m.names.get("/e/a").?);
    try t.expectEqualStrings("a0", Value.str(o.original.?.get("sha256")).?);
    try t.expect(m.names.get("/e/b") == null);
    const p = try planmod.plan(m, .{});
    var kinds: std.ArrayList(u8) = .empty;
    for (p.steps) |s| try kinds.print(a, "{s} {s}; ", .{ @tagName(s.kind), s.path });
    try t.expectEqualStrings("recreate /e/b; restore /e/a; ", kinds.items);
}

test "follow: an exchange that stays keeps where its names are" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var x: Reducer = undefined;
    x.a = a;
    x.tr = .empty;
    const ev = struct {
        fn f(g: std.mem.Allocator, extra: []const u8, p: []const u8, to: []const u8) !model.Ev {
            const raw = try J.parse(g, try std.fmt.allocPrint(g, "{{\"seq\":1{s}}}", .{extra}));
            return .{ .seq = 1, .step = 0, .op = .rename, .eff = .rename, .path = p, .to = to, .raw = raw };
        }
    }.f;
    // mv /e/a /e/p, undone; then /e/p and /e/q exchanged, not undone.
    try x.follow(&try ev(a, "", "/e/a", "/e/p"), .none);
    try t.expectEqualStrings("/e/a", try x.now("/e/p"));
    try x.follow(&try ev(a, ",\"exchange\":true", "/e/p", "/e/q"), .all);
    try t.expectEqualStrings("/e/a", try x.now("/e/p"));
    try t.expectEqualStrings("/e/q", try x.now("/e/q"));
    try t.expectEqualStrings("/e/a/f", try x.now("/e/p/f"));
    // Undone too: each name is where the other was.
    try x.follow(&try ev(a, ",\"exchange\":true", "/e/p", "/e/q"), .none);
    try t.expectEqualStrings("/e/q", try x.now("/e/p"));
    try t.expectEqualStrings("/e/a", try x.now("/e/q"));
}
