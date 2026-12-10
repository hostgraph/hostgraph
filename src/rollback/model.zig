//! Rollback model: a forward replay of a transaction's event log by object
//! identity (docs/phases/phase-2.md, step 2). Pure: it reads the bytes of
//! meta.json and events.jsonl and does no I/O.
//!
//! An object is what an event acted on, not a path. The replay keeps
//! name -> object for every path the log mentions and moves every name
//! beneath a renamed directory with it, so a change recorded under a new
//! directory name still belongs to the object that was there before the
//! session. Each object is either
//!   - pre-session: it existed when the session started; its original
//!     state is its first `before` (under whatever name it had then), or
//!   - session-created: a create event made it; its identity comes from the
//!     `identity` event (exactly one per create, docs/events.md).
//! The end state of each object is its `final` event.
//!
//! plan.zig walks the same events backwards to build the rollback steps.

const std = @import("std");
const J = @import("../view/jsonread.zig");
const pathclass = @import("../pathclass.zig");
pub const Value = J.Value;

/// meta.json `rollback_data` this code writes; it reads 1 and 2.
/// 2 adds directory times (`parent_before`) and `clock.coarse_res_ns`.
pub const ROLLBACK_DATA = 2;

pub const Op = enum {
    exec,
    create,
    write,
    truncate,
    unlink,
    rename,
    mkdir,
    rmdir,
    chmod,
    chown,
    link,
    symlink,
    setxattr,
    setattr,
    utimes,
    denied,
    uncaptured,
    checkpoint,
    step,
    step_end,
    identity,
    held,
    final,
    rb_done,
    rb_skipped,
    unknown,
};

pub const Ev = struct {
    seq: u64,
    step: u32,
    op: Op,
    /// For `uncaptured`: the op it stands for (`for`), else `op`.
    eff: Op,
    path: ?[]const u8,
    to: ?[]const u8,
    raw: Value,
    /// Object at `path` before the event (set by the replay), and the
    /// object it replaced at `to` (renames over an existing name).
    obj: ?u32 = null,
    to_obj: ?u32 = null,

    pub fn before(e: *const Ev) ?Value {
        const b = e.raw.get("before") orelse return null;
        return if (b == .object) b else null;
    }
    pub fn toBefore(e: *const Ev) ?Value {
        const b = e.raw.get("to_before") orelse return null;
        return if (b == .object) b else null;
    }
    pub fn str(e: *const Ev, k: []const u8) ?[]const u8 {
        return Value.str(e.raw.get(k));
    }
};

pub const Origin = enum { pre, created };

pub const Obj = struct {
    origin: Origin,
    /// Recorded identity as a key ("dev ino stamp"), null if never known.
    id: ?[]const u8 = null,
    /// "dev" part of the identity (for the filesystem map).
    dev: ?[]const u8 = null,
    kind: []const u8 = "file",
    /// Pre-session: its `before` (null: not recorded, e.g. a name we only
    /// learned from a later event) and the path it had then.
    original: ?Value = null,
    original_path: []const u8 = "",
    /// Seq of its first event (first touch or create) and that event's step.
    first_seq: u64 = 0,
    first_step: u32 = 0,
    /// Content or metadata changed by the session (pre-session objects).
    touched: bool = false,
    /// Why its original content was not saved (an `uncaptured` event).
    uncaptured: ?[]const u8 = null,
    /// Its `final` state and the path it was found at; `final_seen` tells
    /// "no final event" (crashed session, or not touched) from "absent".
    final: ?Value = null,
    final_path: ?[]const u8 = null,
    final_seen: bool = false,
    /// Created objects: `identity` said it was never seen (`id: null`).
    identity_null: ?[]const u8 = null,
    /// Directories: times before the session first changed their entries
    /// (the first `parent_before` / `to_parent_before`), and that event.
    times: ?Value = null,
    times_seq: u64 = 0,
    times_step: u32 = 0,
    /// Known only as a parent so far: a later event with a `before` gives
    /// it its original state.
    parent_only: bool = false,

    /// The times to put back: whichever was recorded first, the
    /// directory's own `before` or its `parent_before`.
    pub fn origTimes(o: *const Obj) ?Value {
        if (o.times) |t| {
            if (o.original == null or o.times_seq < o.first_seq) return t;
        }
        return o.original;
    }
};

/// Something the planner must report: steps that changed state rollback
/// does not cover, or inconsistencies in the log.
pub const Note = struct {
    kind: enum { not_covered, anomaly },
    seq: u64,
    step: u32,
    path: ?[]const u8,
    text: []const u8,
};

pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    meta: Value,
    events: []Ev = &.{},
    objs: std.ArrayList(Obj) = .empty,
    /// Names at the end of the replay: path -> object.
    names: std.StringHashMapUnmanaged(u32) = .empty,
    notes: std.ArrayList(Note) = .empty,
    /// Lines that could not be parsed; a final line without newline.
    bad_lines: usize = 0,
    partial_tail: bool = false,
    /// The session ended cleanly: there are `final` events.
    has_final: bool = false,
    /// Seq and timestamp of the last event before the `final` events (any
    /// op: exec and step markers count).
    last_seq: u64 = 0,
    last_ts: []const u8 = "",
    /// Typed line or command per session step (labels for the plan text).
    step_labels: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    state_dir: []const u8 = "",
    /// meta.json `rollback_data` (1: no directory times).
    data_version: u32 = ROLLBACK_DATA,

    pub fn alloc(m: *Model) std.mem.Allocator {
        return m.arena.allocator();
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.arena.child_allocator;
        m.arena.deinit();
        gpa.destroy(m);
    }

    pub fn obj(m: *const Model, i: u32) *Obj {
        return &m.objs.items[i];
    }

    /// Class of a path for rollback (`src/pathclass.zig`).
    pub fn class(m: *const Model, path: []const u8) pathclass.Class {
        _ = m;
        return pathclass.classify(path);
    }

    /// Whether rollback restores objects whose (original) name is `path`.
    pub fn restorable(m: *const Model, path: []const u8) bool {
        if (m.underStateDir(path)) return false;
        return pathclass.policy(m.class(path)).restore != .never;
    }

    pub fn underStateDir(m: *const Model, path: []const u8) bool {
        const sd = m.state_dir;
        if (sd.len == 0) return false;
        return std.mem.eql(u8, path, sd) or (std.mem.startsWith(u8, path, sd) and path.len > sd.len and path[sd.len] == '/');
    }

    /// The filesystem map entry of a device, or why it cannot be trusted.
    pub fn deviceProblem(m: *const Model, dev: []const u8) ?[]const u8 {
        const fs = m.meta.get("filesystems") orelse return "no filesystem map in meta.json";
        const e = fs.get(dev) orelse return "device not in the filesystem map";
        if (std.mem.eql(u8, Value.str(e.get("fstype")) orelse "", "btrfs")) {
            const sv = e.get("subvol_id") orelse return "btrfs subvolume not identified";
            if (sv != .number) return "btrfs subvolume not identified";
        }
        return null;
    }

    pub fn stepLabel(m: *const Model, step: u32) []const u8 {
        return m.step_labels.get(step) orelse "";
    }
};

/// Where the session left object `o`: its `final` path, else (a crashed
/// session) its name at the end of the replay.
pub fn endPath(m: *const Model, o: u32) ?[]const u8 {
    const ob = m.obj(o);
    if (ob.final_path) |p| return p;
    var it = m.names.iterator();
    while (it.next()) |kv| if (kv.value_ptr.* == o) return kv.key_ptr.*;
    return null;
}

pub const LoadError = error{ OutOfMemory, NoRollbackData, UnknownRollbackData, BadMeta };

/// Load and replay. The model keeps its own copies of both inputs.
pub fn load(gpa: std.mem.Allocator, meta_in: []const u8, events_in: []const u8) LoadError!*Model {
    const m = try gpa.create(Model);
    m.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .meta = .null };
    errdefer m.deinit();
    const a = m.alloc();
    const meta_src = try a.dupe(u8, meta_in);
    m.meta = J.parse(a, meta_src) catch return error.BadMeta;
    if (m.meta != .object) return error.BadMeta;
    const rd = Value.int(m.meta.get("rollback_data")) orelse return error.NoRollbackData;
    if (rd < 1 or rd > ROLLBACK_DATA) return error.UnknownRollbackData;
    m.data_version = @intCast(rd);
    if (m.meta.get("supervisor")) |s| m.state_dir = Value.str(s.get("state_dir_canonical")) orelse "";

    const src = try a.dupe(u8, events_in);
    var evs: std.ArrayList(Ev) = .empty;
    var start: usize = 0;
    while (start < src.len) {
        const nl = std.mem.findScalar(u8, src[start..], '\n') orelse {
            m.partial_tail = true;
            break;
        };
        const line = src[start .. start + nl];
        start += nl + 1;
        if (line.len == 0) continue;
        const v = J.parse(a, line) catch {
            m.bad_lines += 1;
            continue;
        };
        const ev = toEv(v) orelse {
            m.bad_lines += 1;
            continue;
        };
        try evs.append(a, ev);
    }
    m.events = evs.items;
    try replay(m);
    return m;
}

fn toEv(v: Value) ?Ev {
    if (v != .object) return null;
    const op = std.meta.stringToEnum(Op, Value.str(v.get("op")) orelse return null) orelse .unknown;
    var eff = op;
    if (op == .uncaptured or op == .denied) {
        eff = std.meta.stringToEnum(Op, Value.str(v.get("for")) orelse "") orelse .unknown;
    }
    return .{
        .seq = @intCast(Value.int(v.get("seq")) orelse return null),
        .step = @intCast(@max(0, Value.int(v.get("step")) orelse 0)),
        .op = op,
        .eff = eff,
        .path = Value.str(v.get("path")),
        .to = Value.str(v.get("to")),
        .raw = v,
    };
}

/// "dev ino stamp" of an `id` object (stamp: btime, "g<gen>", or "-").
pub fn idKey(a: std.mem.Allocator, id: ?Value) !?[]const u8 {
    const v = id orelse return null;
    if (v != .object) return null;
    const dev = Value.str(v.get("dev")) orelse return null;
    const ino = Value.int(v.get("ino")) orelse return null;
    if (Value.str(v.get("btime"))) |b| return try std.fmt.allocPrint(a, "{s} {d} {s}", .{ dev, ino, b });
    if (Value.int(v.get("gen"))) |g| return try std.fmt.allocPrint(a, "{s} {d} g{d}", .{ dev, ino, g });
    return try std.fmt.allocPrint(a, "{s} {d} -", .{ dev, ino });
}

/// Commands whose effects (modules, mounts, traffic control) rollback does
/// not cover (docs/notes.md → Kernel state outside phase 2).
const not_covered_cmds = [_][]const u8{ "modprobe", "insmod", "rmmod", "mount", "umount", "tc" };

const Replay = struct {
    m: *Model,
    a: std.mem.Allocator,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    /// Created objects by the seq of their create event (for `identity`).
    by_create: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn newObj(r: *Replay, o: Obj) !u32 {
        const i: u32 = @intCast(r.m.objs.items.len);
        try r.m.objs.append(r.a, o);
        if (o.id) |k| try r.by_id.put(r.a, k, i);
        return i;
    }

    fn setId(r: *Replay, i: u32, key: []const u8, dev: ?[]const u8) !void {
        const o = r.m.obj(i);
        if (o.id == null) {
            o.id = key;
            o.dev = dev;
            try r.by_id.put(r.a, key, i);
        }
    }

    fn note(r: *Replay, kind: @FieldType(Note, "kind"), e: *const Ev, path: ?[]const u8, text: []const u8) !void {
        try r.m.notes.append(r.a, .{ .kind = kind, .seq = e.seq, .step = e.step, .path = path, .text = text });
    }

    /// The object at `path` when event `e` acted on it. Prefers the replay's
    /// name map; an identity that disagrees is an anomaly (something outside
    /// the session replaced the object between two events), and then the
    /// event's own identity wins.
    fn objAt(r: *Replay, e: *const Ev, path: []const u8, before: ?Value, id_field: []const u8) !u32 {
        const key = try idKey(r.a, e.raw.get(id_field));
        const dev = if (e.raw.get(id_field)) |v| Value.str(v.get("dev")) else null;
        if (r.m.names.get(path)) |i| {
            const o = r.m.obj(i);
            if (o.parent_only and (key == null or o.id == null or std.mem.eql(u8, o.id.?, key.?))) r.adopt(i, e, path, before);
            if (key) |k| {
                if (o.id) |have| {
                    if (!std.mem.eql(u8, have, k)) {
                        try r.note(.anomaly, e, path, "the object at this path changed between two events (outside the session?)");
                        if (r.by_id.get(k)) |j| return j;
                        const j = try r.newObj(.{ .origin = .pre, .id = k, .dev = dev, .original = before, .original_path = path, .first_seq = e.seq, .first_step = e.step, .kind = kindOf(before, e.raw.get(id_field)) });
                        try r.m.names.put(r.a, path, j);
                        return j;
                    }
                } else try r.setId(i, k, dev);
            }
            return i;
        }
        if (key) |k| if (r.by_id.get(k)) |i| {
            if (r.m.obj(i).parent_only) r.adopt(i, e, path, before);
            try r.m.names.put(r.a, path, i);
            return i;
        };
        // First sight of a pre-session object.
        const i = try r.newObj(.{
            .origin = .pre,
            .id = key,
            .dev = dev,
            .original = before,
            .original_path = path,
            .first_seq = e.seq,
            .first_step = e.step,
            .kind = kindOf(before, e.raw.get(id_field)),
        });
        try r.m.names.put(r.a, path, i);
        return i;
    }

    /// A directory first seen as a parent is now touched itself: this
    /// event's `before` is its original.
    fn adopt(r: *Replay, i: u32, e: *const Ev, path: []const u8, before: ?Value) void {
        const o = r.m.obj(i);
        o.parent_only = false;
        o.original = before;
        o.original_path = path;
        o.first_seq = e.seq;
        o.first_step = e.step;
    }

    /// `parent_before` (or `to_parent_before`) of event `e`: the times of
    /// directory `dir` before the session changed its entries.
    fn parentTimes(r: *Replay, e: *const Ev, dir: []const u8, pb: Value) !void {
        if (pb != .object) return;
        const idv = pb.get("id");
        const key = try idKey(r.a, idv);
        const dev = if (idv) |v| Value.str(v.get("dev")) else null;
        var found: ?u32 = null;
        if (key) |k| found = r.by_id.get(k);
        if (found == null) if (r.m.names.get(dir)) |j| {
            const have = r.m.obj(j).id;
            if (have == null or key == null or std.mem.eql(u8, have.?, key.?)) found = j;
        };
        const i = found orelse blk: {
            const j = try r.newObj(.{ .origin = .pre, .id = key, .dev = dev, .original_path = dir, .first_seq = e.seq, .first_step = e.step, .kind = "dir", .parent_only = true });
            try r.m.names.put(r.a, dir, j);
            break :blk j;
        };
        if (key) |k| try r.setId(i, k, dev);
        const o = r.m.obj(i);
        if (o.origin != .pre or o.times != null) return;
        o.times = pb;
        o.times_seq = e.seq;
        o.times_step = e.step;
    }

    /// Move every name at or beneath `from` to the same place beneath `to`.
    fn moveTree(r: *Replay, from: []const u8, to: []const u8) !void {
        var moved: std.ArrayList(struct { old: []const u8, new: []const u8, obj: u32 }) = .empty;
        var it = r.m.names.iterator();
        while (it.next()) |kv| {
            const p = kv.key_ptr.*;
            if (std.mem.eql(u8, p, from)) {
                try moved.append(r.a, .{ .old = p, .new = to, .obj = kv.value_ptr.* });
            } else if (isBeneath(p, from)) {
                try moved.append(r.a, .{ .old = p, .new = try std.mem.concat(r.a, u8, &.{ to, p[from.len..] }), .obj = kv.value_ptr.* });
            }
        }
        for (moved.items) |mv| _ = r.m.names.remove(mv.old);
        for (moved.items) |mv| try r.m.names.put(r.a, mv.new, mv.obj);
    }

    /// Remove every name beneath `dir` (an rmdir'd directory is empty; a
    /// leftover name means the log missed something).
    fn dropTree(r: *Replay, dir: []const u8) !void {
        var gone: std.ArrayList([]const u8) = .empty;
        var it = r.m.names.keyIterator();
        while (it.next()) |k| if (isBeneath(k.*, dir)) try gone.append(r.a, k.*);
        for (gone.items) |k| _ = r.m.names.remove(k);
    }

    fn event(r: *Replay, e: *Ev) !void {
        const m = r.m;
        // Every event before the `final` ones shows the supervisor alive
        // then: a crashed session is judged from the last of them.
        if (e.op != .final and !m.has_final) {
            m.last_seq = e.seq;
            m.last_ts = e.str("ts") orelse "";
        }
        switch (e.op) {
            .checkpoint, .step_end, .held, .denied, .unknown, .rb_done, .rb_skipped => return,
            .step => {
                if (e.str("line")) |l| try m.step_labels.put(r.a, e.step, l);
                return;
            },
            .exec => {
                const argv = try Value.strings(e.raw.get("argv"), r.a);
                if (!m.step_labels.contains(e.step) and argv.len > 0)
                    try m.step_labels.put(r.a, e.step, try std.mem.join(r.a, " ", argv));
                if (argv.len > 0) {
                    const base = std.fs.path.basename(argv[0]);
                    for (not_covered_cmds) |c| if (std.mem.eql(u8, base, c)) {
                        try r.note(.not_covered, e, null, try std.fmt.allocPrint(r.a, "ran {s}: kernel modules, mounts and traffic control are not rolled back", .{base}));
                    };
                }
                return;
            },
            .identity => {
                const of: u64 = @intCast(Value.int(e.raw.get("of")) orelse return);
                const i = r.by_create.get(of) orelse {
                    try r.note(.anomaly, e, e.path, "identity event for an unknown create");
                    return;
                };
                if (try idKey(r.a, e.raw.get("id"))) |k| {
                    const dev = if (e.raw.get("id")) |v| Value.str(v.get("dev")) else null;
                    try r.setId(i, k, dev);
                } else {
                    m.obj(i).identity_null = e.str("reason") orelse "identity unknown";
                }
                return;
            },
            .final => {
                m.has_final = true;
                const p = e.path orelse return;
                const st = e.raw.get("state") orelse Value.null;
                const key = try idKey(r.a, e.raw.get("id"));
                // The object the replay has at p, or the one with this id.
                var i: ?u32 = m.names.get(p);
                if (key) |k| {
                    if (r.by_id.get(k)) |j| i = j;
                    if (i) |x| if (m.obj(x).id == null) try r.setId(x, k, if (e.raw.get("id")) |v| Value.str(v.get("dev")) else null);
                }
                if (i) |x| {
                    const o = m.obj(x);
                    if (st != .null) {
                        o.final = st;
                        o.final_path = p;
                    }
                    o.final_seen = true;
                }
                return;
            },
            else => {},
        }
        if (e.op == .uncaptured) {
            if (e.str("ioctl")) |name| {
                try r.note(.not_covered, e, e.path, try std.fmt.allocPrint(r.a, "{s} on {s}: not rolled back", .{ name, e.str("fstype") orelse "?" }));
                return;
            }
        }
        const path = e.path orelse return;
        // Directory times, as they were before this event changed entries.
        if (e.raw.get("parent_before")) |pb| try r.parentTimes(e, std.fs.path.dirname(path) orelse "/", pb);
        if (e.to) |to| if (e.raw.get("to_parent_before")) |pb| try r.parentTimes(e, std.fs.path.dirname(to) orelse "/", pb);
        switch (e.eff) {
            .create, .mkdir, .symlink => try r.created(e, path),
            .link => {
                if (e.raw.get("id") == null) return r.created(e, path); // O_TMPFILE
                const src = e.str("target") orelse path;
                const i = try r.objAt(e, src, null, "id");
                e.obj = i;
                try m.names.put(r.a, path, i);
            },
            .write, .truncate, .chmod, .chown, .setxattr, .setattr, .utimes => {
                const i = try r.objAt(e, path, e.before(), "id");
                e.obj = i;
                const o = m.obj(i);
                if (e.eff == .utimes and std.mem.eql(u8, o.kind, "dir")) {
                    // Only a directory's times changed: a `times` step puts
                    // them back (from its earliest record), not a restore.
                    if (o.origin == .pre and o.times == null) if (e.before()) |b| {
                        o.times = b;
                        o.times_seq = e.seq;
                        o.times_step = e.step;
                    };
                    r.markUncaptured(e, i);
                    return;
                }
                if (o.origin == .pre) o.touched = true;
                r.markUncaptured(e, i);
            },
            .unlink, .rmdir => {
                const i = try r.objAt(e, path, e.before(), "id");
                e.obj = i;
                r.markUncaptured(e, i);
                _ = m.names.remove(path);
                if (e.eff == .rmdir) try r.dropTree(path);
            },
            .rename => {
                // One side of a rename whose state could not be saved: its
                // own event before the rename (which points at it with
                // `prior` / `to_prior`).
                const to = e.to orelse {
                    if (e.op == .uncaptured) {
                        const i = try r.objAt(e, path, e.before(), "id");
                        e.obj = i;
                        r.markUncaptured(e, i);
                    }
                    return;
                };
                const i = try r.objAt(e, path, e.before(), "id");
                e.obj = i;
                const exchange = Value.boolean(e.raw.get("exchange"));
                var replaced: ?u32 = null;
                if (m.names.get(to) != null or e.toBefore() != null or e.raw.get("to_id") != null) {
                    replaced = try r.objAt(e, to, e.toBefore(), "to_id");
                }
                e.to_obj = replaced;
                if (exchange) {
                    // Swap the two trees through a temporary name.
                    const tmp = try std.fmt.allocPrint(r.a, "\x00xchg{d}", .{e.seq});
                    try r.moveTree(path, tmp);
                    try r.moveTree(to, path);
                    try r.moveTree(tmp, to);
                } else {
                    if (replaced != null) {
                        _ = m.names.remove(to);
                        try r.dropTree(to);
                    }
                    try r.moveTree(path, to);
                }
            },
            else => {},
        }
    }

    fn markUncaptured(r: *Replay, e: *const Ev, i: u32) void {
        const o = r.m.obj(i);
        if (e.op == .uncaptured and o.origin == .pre and o.uncaptured == null)
            o.uncaptured = e.str("reason") orelse "original not saved";
    }

    fn created(r: *Replay, e: *Ev, path: []const u8) !void {
        const kind: []const u8 = switch (e.eff) {
            .mkdir => "dir",
            .symlink => "symlink",
            else => if (e.str("node")) |n| n else "file",
        };
        const i = try r.newObj(.{ .origin = .created, .first_seq = e.seq, .first_step = e.step, .kind = kind, .original_path = path });
        e.obj = i;
        try r.by_create.put(r.a, e.seq, i);
        try r.m.names.put(r.a, path, i);
    }
};

fn kindOf(before: ?Value, id: ?Value) []const u8 {
    if (before) |b| if (Value.str(b.get("kind"))) |k| return k;
    if (id) |v| if (Value.str(v.get("kind"))) |k| return k;
    return "file";
}

pub fn isBeneath(p: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return p.len > 1 and p[0] == '/';
    return p.len > dir.len and std.mem.startsWith(u8, p, dir) and p[dir.len] == '/';
}

fn replay(m: *Model) !void {
    var r = Replay{ .m = m, .a = m.alloc() };
    for (m.events) |*e| try r.event(e);
}

// ------------------------------------------------------------------ tests

/// Builder for test logs: one JSON line per call, common fields filled in.
pub const TestLog = struct {
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    seq: u64 = 0,

    pub fn ev(t: *TestLog, step: u32, rest: []const u8) !void {
        try t.buf.print(t.a, "{{\"v\":1,\"seq\":{d},\"ts\":\"2026-12-10T09:15:{d:0>2}.000Z\",\"step\":{d},\"pid\":100,\"ppid\":1,\"chain\":[],{s}}}\n", .{ t.seq, t.seq % 60, step, rest });
        t.seq += 1;
    }

    /// `"id":{...}` for a test object number n (btime stamp).
    pub fn id(t: *TestLog, n: u32, kind: []const u8) ![]const u8 {
        return std.fmt.allocPrint(t.a, "{{\"dev\":\"253:1\",\"ino\":{d},\"btime\":\"1000.{d:0>9}\",\"kind\":\"{s}\"}}", .{ 1000 + n, n, kind });
    }

    pub fn before(t: *TestLog, n: u32, kind: []const u8, sha: []const u8) ![]const u8 {
        return std.fmt.allocPrint(t.a, "{{\"kind\":\"{s}\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":3,\"nlink\":1,\"ino\":{d},\"sha256\":\"{s}\",\"mtime\":\"5.000000000\",\"xattrs\":{{}}}}", .{ kind, 1000 + n, sha });
    }
};

pub const test_meta =
    \\{"v":1,"txid":"20261210T091502.114Z-a1b2c3","mode":"transact","rollback_data":2,"kind":"shell","status":"finished",
    \\"filesystems":{"253:1":{"mount_point":"/","fstype":"ext4","source":"/dev/vda1","uuid":"u-1"}},
    \\"supervisor":{"state_dir":"/var/lib/hostgraph","state_dir_canonical":"/var/lib/hostgraph"}}
;

test "refuses logs without rollback_data" {
    const t = std.testing;
    try t.expectError(error.NoRollbackData, load(t.allocator, "{\"v\":1}", ""));
    try t.expectError(error.UnknownRollbackData, load(t.allocator, "{\"v\":1,\"rollback_data\":9}", ""));
    try t.expectError(error.BadMeta, load(t.allocator, "nope", ""));
}

test "replay follows objects through directory renames" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    // mv /e/d /e/d2 (pre-session dir), then write /e/d2/f (pre-session
    // file first seen under its new name).
    try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"rename\",\"path\":\"/e/d\",\"to\":\"/e/d2\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(1, "dir"), try l.before(1, "dir", "") }));
    try l.ev(2, try std.fmt.allocPrint(l.a, "\"op\":\"write\",\"path\":\"/e/d2/f\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "aa") }));
    try l.ev(0, try std.fmt.allocPrint(l.a, "\"op\":\"final\",\"path\":\"/e/d2\",\"id\":{s},\"state\":{{\"kind\":\"dir\"}},\"before\":null,\"after\":null", .{try l.id(1, "dir")}));
    try l.ev(0, try std.fmt.allocPrint(l.a, "\"op\":\"final\",\"path\":\"/e/d2/f\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"bb\"}},\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    const m = try load(t.allocator, test_meta, l.buf.items);
    defer m.deinit();
    try t.expectEqual(@as(usize, 2), m.objs.items.len);
    const f = m.obj(m.names.get("/e/d2/f").?);
    try t.expect(f.origin == .pre and f.touched);
    try t.expectEqualStrings("bb", Value.str(f.final.?.get("sha256")).?);
    try t.expect(m.has_final and m.notes.items.len == 0);
}

test "created objects get their identity; ioctls and modprobe are noted" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/n\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"identity\",\"path\":\"/e/n\",\"id\":{s},\"of\":0,\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/x\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(1, "\"op\":\"identity\",\"path\":\"/e/x\",\"id\":null,\"reason\":\"absent\",\"of\":2,\"before\":null,\"after\":null");
    try l.ev(2, "\"op\":\"exec\",\"path\":\"/usr/sbin/modprobe\",\"argv\":[\"modprobe\",\"dummy\"],\"before\":null,\"after\":null");
    try l.ev(2, "\"op\":\"uncaptured\",\"path\":\"/mnt\",\"ioctl\":\"BTRFS_IOC_SNAP_DESTROY_V2\",\"fstype\":\"btrfs\",\"reason\":\"r\",\"before\":null,\"after\":null");
    const m = try load(t.allocator, test_meta, l.buf.items);
    defer m.deinit();
    const n = m.obj(m.names.get("/e/n").?);
    try t.expect(n.origin == .created and n.id != null);
    try t.expectEqualStrings("absent", m.obj(m.names.get("/e/x").?).identity_null.?);
    try t.expectEqual(@as(usize, 2), m.notes.items.len);
    try t.expect(m.notes.items[0].kind == .not_covered and m.notes.items[1].kind == .not_covered);
    try t.expect(!m.has_final);
    try t.expect(m.deviceProblem("253:1") == null and m.deviceProblem("0:61") != null);
}
