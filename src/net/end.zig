//! Session end (phase 2 step 13): one `netstate` event per network object
//! that differs between `net/before.txt` and `net/after.txt`, attributed
//! from the session's own events (src/net/attr.zig). Written before the
//! `final` events, group-committed: the snapshots hold the state, these
//! events only say what changed and who changed it, and `show` and
//! rollback compute the same from the snapshots and the log.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const capture = @import("../capture/capture.zig");
const event = @import("../events/event.zig");
const snapshot = @import("snapshot.zig");
const diff = @import("diff.zig");
const attr = @import("attr.zig");
const model = @import("../rollback/model.zig");
const Value = @import("../view/jsonread.zig").Value;

pub const Summary = struct {
    changes: usize = 0,
    session: usize = 0,
};

/// The snapshots of a transaction's range as objects, and who changed
/// what: one place for session end, rollback and rollback.sh. The end is
/// what the session left (docs/rollback.md -> The session's end, row 11):
/// as at L, except what a process it left running changed after L.
pub const Ends = struct {
    /// The parts usable in all of them: the start, and the snapshot the
    /// end is from: at L if there is one.
    s: snapshot.Snap,
    e: snapshot.Snap,
    so: diff.Objects,
    eo: diff.Objects,
    /// With L, and something changed after it by what was left running:
    /// the end snapshot, for those objects.
    late: ?struct { e: snapshot.Snap, o: diff.Objects } = null,
    log: attr.Log,
    dropped: std.ArrayList([]const u8),
    /// Keys what the session left running may have changed after L, with
    /// no snapshot at its end.
    unknown: []const []const u8 = &.{},
    /// No end snapshot. With one that stands in for it, the end is that,
    /// except what is as at L (`known`).
    open: bool = false,
    known: ?diff.Objects = null,

    /// The snapshot that holds object `key` (a table: everything in it) as
    /// the end has it. A table that no snapshot holds so: the one at L,
    /// which then differs from the live state (a conflict).
    pub fn text(x: *const Ends, key: []const u8, whole_table: bool) *const snapshot.Snap {
        const l = if (x.late) |*l| l else return &x.e;
        if (!whole_table) {
            const p = if (x.eo.get(key)) |o| o.text else return if (l.o.get(key) == null) &l.e else &x.e;
            const q = if (l.o.get(key)) |o| o.text else return &x.e;
            return if (std.mem.eql(u8, p, q)) &l.e else &x.e;
        }
        const t = diff.tableOf(key) orelse key;
        return if (sub(&x.eo, &l.o, key, t) and sub(&l.o, &x.eo, key, t)) &l.e else &x.e;
    }

    /// Every object of `p` in the table of `key` is in `q`, the same.
    fn sub(p: *const diff.Objects, q: *const diff.Objects, key: []const u8, t: []const u8) bool {
        const legacy = std.mem.startsWith(u8, key, "legacy ");
        for (p.list.items) |o| {
            if (std.mem.startsWith(u8, o.key, "legacy ") != legacy) continue;
            if (!std.mem.eql(u8, diff.tableOf(o.key) orelse continue, t)) continue;
            const y = q.get(o.key) orelse return false;
            if (!std.mem.eql(u8, y.text, o.text)) return false;
        }
        return true;
    }
};

pub const Loaded = union(enum) {
    /// No start snapshot (or not readable): nothing to say.
    none,
    /// The session may have changed the network and left no end snapshot.
    no_end,
    ends: Ends,
};

const Late = struct {
    a: std.mem.Allocator,
    log: *const attr.Log,
    pub fn late(l: Late, x: diff.Obj) bool {
        const at = attr.attribute(l.a, l.log, x.source, x.key) catch return true;
        return at.by != .external;
    }
};

/// Is this process in the network namespace the session ran in? null: the
/// record does not say (v0.1.0-alpha.1).
pub fn sameNetns(meta: ?Value) ?bool {
    const n = (meta orelse return null).get("net") orelse return null;
    const c = Value.int(n.get("netns_cookie")) orelse return null;
    return c == sys.netnsCookie();
}

/// `stand_in`: the live state, for a session without an end snapshot
/// (`no_end`, `Ends.open`).
pub fn load(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, events: []const u8, stand_in: ?snapshot.Snap) !Loaded {
    const s_name = if (m.range.after) |x| cpName(a, m, x) orelse return .none else "before.txt";
    const s = try snapshot.parse(a, readTx(a, txdir, s_name) orelse return .none) orelse return .none;
    var log = try attr.fromEvents(a, events);
    const e_name: ?[]const u8 = if (m.range.until) |u| cpName(a, m, u) else "after.txt";
    const saved: ?snapshot.Snap = if (e_name) |n| (if (readTx(a, txdir, n)) |t| try snapshot.parse(a, t) else null) else null;
    // A finished session of v0.1.0-alpha.1: as that version judged it.
    if (saved != null and s.gen() == null) log.first = attr.Log.all;
    const after = saved orelse stand_in;
    const at_l: ?snapshot.Snap = switch (m.base()) {
        .end => null,
        .start => s,
        .left => if (readTx(a, txdir, "left.txt")) |t| try snapshot.parse(a, t) else null,
    };
    const e = at_l orelse after orelse return if (activity(&log)) .no_end else .none;
    var dropped: std.ArrayList([]const u8) = .empty;
    const c = try snapshot.common(a, &s, &e, &dropped);
    var r = Ends{ .s = c.s, .e = c.e, .so = try diff.objects(a, &c.s), .eo = try diff.objects(a, &c.e), .log = log, .dropped = dropped, .open = saved == null };
    r.log.missing = log.missingIn(s.gen(), e.gen());
    if (at_l == null) return .{ .ends = r };
    var tail = try attr.fromEvents(a, try m.leftLines(a, events));
    tail.first = log.first;
    tail.missing = tail.missingIn(e.gen(), if (after) |x| x.gen() else null);
    // A commit after L by a socket opened before it.
    if (after != null and tail.missing != 0) tail.nf_socket_steps = log.nf_socket_steps;
    if (!activity(&tail)) {
        // L is the end, once `after` says that no commit is missing.
        r.open = after == null;
        return .{ .ends = r };
    }
    var unknown: std.ArrayList([]const u8) = .empty;
    if (after) |x| {
        const c2 = try snapshot.common(a, &c.e, &x, &r.dropped);
        const c3 = try snapshot.common(a, &c.s, &c2.e, &dropped);
        const lo = try diff.objects(a, &c2.s);
        r.log.missing = log.missingIn(s.gen(), x.gen());
        r.known = lo;
        r.s = c3.s;
        r.so = try diff.objects(a, &c3.s);
        r.e = c2.s;
        r.late = .{ .e = c2.e, .o = try diff.objects(a, &c2.e) };
        r.eo = try diff.leftOf(a, &lo, &r.late.?.o, Late{ .a = a, .log = &tail }, &unknown);
    } else {
        r.eo = try diff.leftOf(a, &r.eo, null, Late{ .a = a, .log = &tail }, &unknown);
        r.unknown = unknown.items;
    }
    return .{ .ends = r };
}

/// After rollbacks to checkpoints: the objects at each, in the parts of
/// `s` (what is live as at one of them, that rollback put back).
pub fn atCheckpoints(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8) ![]diff.Objects {
    var out: std.ArrayList(diff.Objects) = .empty;
    if (m.from) |f| for (f.cps) |c| {
        const sn = try snapshot.parse(a, readTx(a, txdir, cpName(a, m, c) orelse continue) orelse continue) orelse continue;
        try out.append(a, try diff.objects(a, &sn));
    };
    return out.items;
}

pub fn readTx(a: std.mem.Allocator, txdir: []const u8, name: []const u8) ?[]const u8 {
    const p = std.fmt.allocPrint(a, "{s}/net/{s}", .{ txdir, name }) catch return null;
    return @import("../cmd/view.zig").readAll(a, p, snapshot.max_out * 2) catch null;
}

fn cpName(a: std.mem.Allocator, m: *const model.Model, seq: u64) ?[]const u8 {
    for (m.checkpoints.items) |c| if (c.seq == seq) return std.fmt.allocPrint(a, "cp-{d}.txt", .{c.n}) catch null;
    return null;
}

/// Whether a session's log shows anything that may change the network:
/// an nf_tables commit, a legacy replace, a network tool run, a `net`
/// event (a crashed session's changes are unknown only then).
pub fn activity(log: *const attr.Log) bool {
    if (log.commits.items.len > 0 or log.legacy.items.len > 0 or log.nf_socket_steps.items.len > 0) return true;
    for (log.candidates) |c| if (c.items.len > 0) return true;
    return false;
}

/// Write the `netstate` events of the session in transaction directory
/// `txdir` (its log flushed first, so the commit events are in it).
pub fn write(gpa: std.mem.Allocator, txdir: []const u8, h: *capture.Handler) Summary {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const meta = @import("../cmd/view.zig").readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return .{}, 64 << 20) catch return .{};
    const events = @import("../cmd/view.zig").mapLog(a, std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch return .{}) catch return .{};
    const m = model.load(gpa, meta, events) catch return .{};
    defer m.deinit();
    const x = switch (load(a, m, txdir, events, null) catch return .{}) {
        .ends => |x| x,
        else => return .{},
    };
    const changes = diff.diff(a, &x.so, &x.eo) catch return .{};
    var sum = Summary{ .changes = changes.len };
    for (changes) |ch| {
        const at = attr.attribute(a, &x.log, ch.source, ch.key) catch continue;
        var ev = event.Event{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = if (at.steps.len == 1) at.steps[0] else 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .netstate,
            .path = null,
            .object = ch.key,
            .source = @tagName(ch.source),
            .change = @tagName(ch.what),
            .by = @tagName(at.by),
            .steps = if (at.steps.len > 0) at.steps else null,
            .outside = if (at.outside.len > 0) at.outside else null,
        };
        if (at.by != .external) sum.session += 1;
        ev.ppid = null;
        _ = h.emit(ev, false) catch {};
    }
    return sum;
}
