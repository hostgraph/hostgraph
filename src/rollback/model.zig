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
//! A range (`--to`, docs/phases/phase-2.md step 7) replays only the events
//! after a checkpoint: what existed then counts as pre-existing, and its
//! state at the checkpoint (the first `before` after it, or a `held`
//! event) as its original. An earlier rollback of the transaction that
//! went back to a checkpoint ends the range there, and its `final` events
//! replace the session's as the state to expect.
//!
//! plan.zig walks the same events backwards to build the rollback steps.

const std = @import("std");
const J = @import("../view/jsonread.zig");
const BigArena = @import("../bigarena.zig").BigArena;
const pathclass = @import("../pathclass.zig");
const pathutil = @import("../capture/pathutil.zig");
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
    sysctl,
    external,
    left,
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
    /// A rename that failed (`failedMoves`): it moved nothing.
    failed: bool = false,
    /// Not in the log: a `copy` line (From), replayed if it applies.
    copy: bool = false,

    pub fn before(e: *const Ev) ?Value {
        const b = e.raw.get("before") orelse return null;
        return if (b.isObject()) b else null;
    }
    pub fn toBefore(e: *const Ev) ?Value {
        const b = e.raw.get("to_before") orelse return null;
        return if (b.isObject()) b else null;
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
    /// Its content too, as far as the log knows (a `write` or `truncate`).
    written: bool = false,
    /// Names the session added to it (`link`) while its original was not
    /// yet recorded, less those it removed again in that time: counted in
    /// the original's `nlink`, not names it had before the session
    /// (dpkg's `.dpkg-tmp` backup, made before the rename that saves it).
    added_links: u32 = 0,
    /// Why its original content was not saved (an `uncaptured` event).
    uncaptured: ?[]const u8 = null,
    /// Its `final` state and the path it was found at; `final_seen` tells
    /// "no final event" (crashed session, or not touched) from "absent".
    final: ?Value = null,
    final_path: ?[]const u8 = null,
    final_seen: bool = false,
    /// Its path could not be looked at when the session ended (why): what
    /// the session left is not known (`final` is null).
    final_unread: ?[]const u8 = null,
    /// The `final` event found another object at the name (somebody
    /// replaced it, with no event of the session): theirs.
    final_other: bool = false,
    /// `final` is not the session's: the state an earlier rollback of it
    /// (its txid) left (Range.later).
    final_of: ?[]const u8 = null,
    /// What the session left running may have changed it after L (Left):
    /// held open for writing then, or the log has an event of such a
    /// process on it since. Meaningful in a model of the whole log only.
    reach: bool = false,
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
    /// Its original was saved from a `held` event: copied while a process
    /// held it open for writing, so it can contain part of a write.
    held: bool = false,
    /// Application data (invariant 6): its name in an application's directory
    /// (`Replay.mark`). `wrote`: a file from elsewhere that the session wrote to
    /// there: it goes back to its place as it is.
    data: ?[]const u8 = null,
    wrote: bool = false,
    /// `--to`: the session created it before the range.
    made: bool = false,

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
    /// outside: a change outside the session in the risk zone that
    /// rollback leaves (unattributed, or with no copy of its original);
    /// unit_link: one of a unit link, the unit part's to report.
    kind: enum { not_covered, anomaly, outside, unit_link },
    seq: u64,
    step: u32,
    path: ?[]const u8,
    text: []const u8,
};

pub const Checkpoint = struct {
    n: u32,
    label: []const u8,
    seq: u64,
    step: u32,
};

/// Op `left` (L, docs/rollback.md -> The session's end): the session's
/// command had ended, with all its processes but these.
pub const Left = struct {
    seq: u64,
    rt_ns: i64,
    bt_ns: i64,
    boot: []const u8,
    pids: []const i64,
    /// "major:minor ino", held open for writing.
    held: []const []const u8,
    unstable: bool,
    /// When the supervisor began its snapshots of units, kernel parameters
    /// and network, right before L; 0: it took none.
    snap_ns: i64,
    /// Processes that were there then and had ended at the walk.
    snap_pids: []const i64 = &.{},

    /// An event is logged before its syscall runs: one by a process still
    /// there at L, logged this long before it, may have run after the walk
    /// for what they hold open. What it protects: the object of such a call
    /// is reachable, so what the session wrote there last goes back. Without
    /// it that would count as somebody else's change. What it costs: an edit
    /// that somebody makes after L to a file that such a process changed less
    /// than this before L is overwritten, as with everything the process can
    /// still reach. The number is a choice; it only moves that border
    /// (docs/notes.md -> Known gaps).
    const IN_FLIGHT_NS = 100 * std.time.ns_per_ms;

    fn of(a: std.mem.Allocator, e: *const Ev) !?Left {
        var pids: std.ArrayList(i64) = .empty;
        if (e.raw.get("procs")) |ps| if (ps.isArray()) for (try ps.items(a)) |p| try pids.append(a, Value.int(p.get("pid")) orelse continue);
        var snap_pids: std.ArrayList(i64) = .empty;
        if (e.raw.get("snap_pids")) |ps| if (ps.isArray()) for (try ps.items(a)) |p| try snap_pids.append(a, Value.int(p) orelse continue);
        var held: std.ArrayList([]const u8) = .empty;
        if (e.raw.get("held")) |hs| if (hs.isArray()) for (try hs.items(a)) |h| try held.append(a, Value.str(h) orelse continue);
        return .{
            .seq = e.seq,
            .rt_ns = Value.int(e.raw.get("rt_ns")) orelse return null,
            .bt_ns = Value.int(e.raw.get("bt_ns")) orelse return null,
            .boot = e.str("boot") orelse return null,
            .pids = pids.items,
            .held = held.items,
            .unstable = Value.boolean(e.raw.get("unstable")),
            .snap_ns = Value.int(e.raw.get("snap_ns")) orelse 0,
            .snap_pids = snap_pids.items,
        };
    }

    /// As `since`, for what the snapshots hold: its syscall may have run
    /// after they began.
    fn sinceSnap(l: *const Left, raw: Value) bool {
        if (l.snap_ns == 0) return l.after(raw, l.rt_ns);
        const from_ns = @min(l.snap_ns, l.rt_ns);
        if (l.after(raw, from_ns)) return true;
        // By one that ended before the walk: whoever logs an event while
        // the snapshots are taken is what the command left running, the
        // command itself is gone.
        const ns = (@import("../view/model.zig").parseTsMs(Value.str(raw.get("ts")) orelse return true) orelse return true) * std.time.ns_per_ms;
        if (ns >= from_ns) return true;
        const pid = Value.int(raw.get("pid")) orelse return false;
        return ns >= from_ns - IN_FLIGHT_NS and std.mem.indexOfScalar(i64, l.snap_pids, pid) != null;
    }

    /// `e` is by a process it left, and its syscall may have run after L.
    fn since(l: *const Left, e: *const Ev) bool {
        switch (e.op) {
            .held, .identity, .final, .left => return false,
            else => {},
        }
        // A change the supervisor found (risk zone, directories the
        // session made): the session's only when attributed to it.
        if (e.raw.get("found") != null) return e.seq > l.seq and Value.boolean(e.raw.get("attributed"));
        return l.after(e.raw, l.rt_ns);
    }

    fn after(l: *const Left, raw: Value, from_ns: i64) bool {
        if ((Value.int(raw.get("seq")) orelse return false) > l.seq) return true;
        const pid = Value.int(raw.get("pid")) orelse return false;
        for (l.pids) |p| {
            if (p == pid) break;
        } else return false;
        const ms = @import("../view/model.zig").parseTsMs(Value.str(raw.get("ts")) orelse return true) orelse return true;
        return ms * std.time.ns_per_ms >= from_ns - IN_FLIGHT_NS;
    }
};

/// Which events a model replays (step 7).
/// A kernel parameter the range wrote (op `sysctl`, step 12).
pub const Sysctl = struct {
    /// /proc/sys/... and the dotted key.
    path: []const u8,
    key: []const u8,
    /// The value before the range (its first event); null when that
    /// event is `uncaptured` (`why`).
    before: ?[]const u8 = null,
    why: ?[]const u8 = null,
    /// The value at the range's end: the first `value_before` after
    /// `until`, an earlier rollback's `final`, or the session's `final`;
    /// null: unknown (a crashed session).
    end: ?[]const u8 = null,
    end_known: bool = false,
    /// `end` is what an earlier rollback of the session left.
    end_of_rb: bool = false,
    /// What the session's command left running wrote it after L.
    reach: bool = false,
    /// Its value at each of `From.cps` (null: not written after it).
    at: []?[]const u8 = &.{},
    of: u64,
    step: u32,
};

pub const Range = struct {
    /// Only events after this seq: a checkpoint's (`--to`).
    after: ?u64 = null,
    /// ...and not after this one: the checkpoint an earlier rollback of
    /// the transaction went back to (it undid every later event).
    until: ?u64 = null,
    /// Event logs of earlier rollbacks of the transaction, oldest first:
    /// their `final` events are the state they left, expected instead of
    /// the session's.
    later: []const []const u8 = &.{},
    /// Their txids, in the same order.
    later_ids: []const []const u8 = &.{},
    /// Instead of `until` and `later`: what is still in effect of the
    /// events after the checkpoint an earlier rollback went back to (the
    /// text of a rollback's `from.jsonl`, from.zig).
    from: ?[]const u8 = null,

    pub fn has(r: Range, seq: u64) bool {
        if (r.after) |x| if (seq <= x) return false;
        if (r.until) |x| if (seq > x) return false;
        return true;
    }
};

/// `from.jsonl` parsed (docs/rollback.md -> Chains; written by from.zig).
pub const From = struct {
    /// The checkpoints (seq) earlier rollbacks went back to, the newest
    /// rollback's first. Object events after cps[0] count only if kept.
    cps: []const u64,
    /// Those kept, by seq: the line, with the fields it replaces.
    keep: std.AutoHashMapUnmanaged(u64, Value) = .empty,
    /// Names at the session's end -> where they are now, applied in order.
    moved: []const []const [2][]const u8 = &.{},
    /// Times of directories whose `times` step was not done.
    times: []const Value = &.{},
    /// Names of files with several names that an earlier rollback made
    /// anew: a file of their own now.
    copies: []const Value = &.{},
    /// The text (its `final` lines are read as a rollback's log).
    text: []const u8,

    pub fn parse(a: std.mem.Allocator, text: []const u8) !From {
        var f = From{ .cps = &.{}, .text = text };
        var moved: std.ArrayList([]const [2][]const u8) = .empty;
        var times: std.ArrayList(Value) = .empty;
        var copies: std.ArrayList(Value) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const v = J.parse(a, line) catch return error.BadFrom;
            if (v.get("from")) |x| {
                if (Value.int(v.get("v")) != 1 or !x.isArray()) return error.BadFrom;
                const cps = try a.alloc(u64, x.array.len);
                for (x.array, cps) |y, *c| c.* = @intCast(@max(0, Value.int(y) orelse return error.BadFrom));
                f.cps = cps;
            } else if (Value.int(v.get("keep"))) |seq| {
                try f.keep.put(a, @intCast(@max(0, seq)), v);
            } else if (v.get("moved")) |x| {
                if (!x.isArray()) return error.BadFrom;
                const g = try a.alloc([2][]const u8, x.array.len);
                for (x.array, g) |y, *z| {
                    if (!y.isArray() or y.array.len != 2) return error.BadFrom;
                    for (y.array, z) |q, *w| w.* = Value.str(q) orelse return error.BadFrom;
                }
                try moved.append(a, g);
            } else if (v.get("times") != null) {
                try times.append(a, v);
            } else if (v.get("copy") != null) try copies.append(a, v);
        }
        if (f.cps.len == 0) return error.BadFrom;
        f.moved = moved.items;
        f.times = times.items;
        f.copies = copies.items;
        return f;
    }

    /// Whether event `seq` is one the newest rollback went back over (all
    /// of them, for a full one).
    pub fn after(f: *const From, seq: u64) bool {
        return f.cps[0] == 0 or seq > f.cps[0];
    }

    /// Where the session's end name `p` is now.
    pub fn nowName(f: *const From, a: std.mem.Allocator, p: []const u8) ![]const u8 {
        var cur = p;
        for (f.moved) |g| {
            var best: ?[2][]const u8 = null;
            for (g) |mv| if (std.mem.eql(u8, cur, mv[0]) or isBeneath(cur, mv[0])) {
                if (best == null or mv[0].len > best.?[0].len) best = mv;
            };
            if (best) |b| cur = try std.mem.concat(a, u8, &.{ b[1], cur[b[0].len..] });
        }
        return cur;
    }
};

/// Ops that act on an object of the filesystem.
pub fn onObject(op: Op) bool {
    return switch (op) {
        .create, .mkdir, .symlink, .link, .write, .truncate, .chmod, .chown, .setxattr, .setattr, .utimes, .unlink, .rmdir, .rename => true,
        else => false,
    };
}

/// `v` with the fields of `with` instead of its own, less those in `drop`.
fn withFields(a: std.mem.Allocator, v: Value, with: []const J.Field, drop: []const []const u8) !Value {
    var out: std.ArrayList(J.Field) = .empty;
    var it = J.Fields.of(v);
    next: while (it.next()) |f| {
        for (with) |w| if (std.mem.eql(u8, w.key, f.key)) continue :next;
        for (drop) |d| if (std.mem.eql(u8, d, f.key)) continue :next;
        try out.append(a, f);
    }
    try out.appendSlice(a, with);
    return .{ .object = out.items };
}

/// Event `v` as the earlier rollbacks left it in effect (`line`: its
/// `keep` line).
fn keptEvent(a: std.mem.Allocator, v: Value, line: Value) !Value {
    var with: std.ArrayList(J.Field) = .empty;
    const part = Value.str(line.get("part")) orelse "";
    if (std.mem.eql(u8, part, "replaced")) {
        // The move was undone, what it replaced was not put back: a removal.
        const tb = line.get("to_before") orelse v.get("to_before") orelse Value.null;
        const dir = std.mem.eql(u8, Value.str(tb.get("kind")) orelse "", "dir");
        try with.append(a, .{ .key = "op", .value = .{ .string = if (dir) "rmdir" else "unlink" } });
        try with.append(a, .{ .key = "path", .value = line.get("to") orelse v.get("to") orelse .null });
        try with.append(a, .{ .key = "before", .value = tb });
        try with.append(a, .{ .key = "id", .value = v.get("to_id") orelse .null });
        return withFields(a, v, with.items, &.{ "to", "to_before", "to_id", "to_prior", "parent_before", "to_parent_before" });
    }
    for ([_][]const u8{ "path", "to", "target", "before", "to_before" }) |k| if (line.get(k)) |x| try with.append(a, .{ .key = k, .value = x });
    return withFields(a, v, with.items, if (std.mem.eql(u8, part, "mover")) &.{ "to_before", "to_id" } else &.{});
}

pub const Move = struct { from: []const u8, to: []const u8, exchange: bool, seq: u64, obj: u32 = 0 };

/// The name `p` had before rename `mv` (null: the same).
fn beforeMove(a: std.mem.Allocator, mv: Move, p: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, p, mv.to) or isBeneath(p, mv.to)) return try std.mem.concat(a, u8, &.{ mv.from, p[mv.to.len..] });
    if (mv.exchange and (std.mem.eql(u8, p, mv.from) or isBeneath(p, mv.from))) return try std.mem.concat(a, u8, &.{ mv.to, p[mv.from.len..] });
    return null;
}

/// The renames by destination (and an exchange's source too): per path the
/// indexes in `moves` (ascending) of the renames to it.
pub const MoveIndex = struct {
    at: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,

    pub fn add(x: *MoveIndex, a: std.mem.Allocator, moves: []const Move, i: usize) !void {
        try x.put(a, moves[i].to, i);
        if (moves[i].exchange) try x.put(a, moves[i].from, i);
    }

    fn put(x: *MoveIndex, a: std.mem.Allocator, p: []const u8, i: usize) !void {
        const g = try x.at.getOrPut(a, p);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, i);
    }

    /// The largest index below `lim` of a rename to `p` or to one of its
    /// ancestors.
    fn latest(x: *const MoveIndex, p: []const u8, lim: usize) ?usize {
        var best: ?usize = null;
        var d: ?[]const u8 = p;
        while (d) |q| : (d = parentOf(q)) {
            const l = x.at.get(q) orelse continue;
            // Ascending: the last entry below lim.
            var lo: usize = 0;
            var hi: usize = l.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (l.items[mid] < lim) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) {
                const j = l.items[lo - 1];
                if (best == null or j > best.?) best = j;
            }
        }
        return best;
    }

    /// The name `path` had before the renames with a seq below `seq` (all of
    /// them for maxInt) and not below `from`: what a pre-session object first
    /// seen there was called before the session moved it (a file edited after
    /// `mv /etc/app /var/cache/app` is an /etc file). Without renames the
    /// rollback does not undo: of objects that `stay` (empty: none).
    pub fn unmoved(x: *const MoveIndex, a: std.mem.Allocator, moves: []const Move, path: []const u8, seq: u64, stay: []const bool, from: u64) ![]const u8 {
        // Renames with a seq below `seq` (moves are in seq order).
        var lo: usize = 0;
        var hi: usize = moves.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (moves[mid].seq < seq) lo = mid + 1 else hi = mid;
        }
        var lim = lo;
        var p = path;
        while (x.latest(p, lim)) |j| {
            const mv = moves[j];
            if (mv.seq < from) break;
            lim = j;
            if (stay.len > 0 and stay[mv.obj]) continue;
            p = try beforeMove(a, mv, p) orelse p;
        }
        return p;
    }
};

test MoveIndex {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const moves = [_]Move{
        .{ .from = "/etc/app", .to = "/var/cache/app", .exchange = false, .seq = 3 },
        .{ .from = "/x/f.tmp", .to = "/x/f", .exchange = false, .seq = 5 },
        .{ .from = "/p", .to = "/q", .exchange = true, .seq = 7 },
        .{ .from = "/var/cache", .to = "/srv/c", .exchange = false, .seq = 9 },
    };
    var x: MoveIndex = .{};
    for (0..moves.len) |i| try x.add(a, &moves, i);
    const cases = [_]struct { []const u8, u64 }{
        .{ "/srv/c/app/conf", std.math.maxInt(u64) }, .{ "/srv/c/app/conf", 9 }, .{ "/var/cache/app/x", 4 },
        .{ "/x/f", 6 },                               .{ "/x/f", 5 },              .{ "/q/a", 8 },
        .{ "/p/a", 8 },                               .{ "/other", 10 },           .{ "/var/cache/app", std.math.maxInt(u64) },
    };
    // The same as a scan of every rename.
    const scan = struct {
        fn f(al: std.mem.Allocator, all: []const Move, path: []const u8, seq: u64) ![]const u8 {
            var p = path;
            var i = all.len;
            while (i > 0) {
                i -= 1;
                if (all[i].seq < seq) p = try beforeMove(al, all[i], p) orelse p;
            }
            return p;
        }
    }.f;
    for (cases) |c| try std.testing.expectEqualStrings(try scan(a, &moves, c[0], c[1]), try x.unmoved(a, &moves, c[0], c[1], &.{}, 0));
    // Not the renames before seq 9.
    try std.testing.expectEqualStrings("/var/cache/app/conf", try x.unmoved(a, &moves, "/srv/c/app/conf", 10, &.{}, 9));
    // Object 1 stays at /srv/c: what is beneath has no earlier name.
    try std.testing.expectEqualStrings("/srv/c/app/conf", try x.unmoved(a, &.{ moves[0], moves[1], moves[2], .{ .from = "/var/cache", .to = "/srv/c", .exchange = false, .seq = 9, .obj = 1 } }, "/srv/c/app/conf", 10, &.{ false, true }, 0));
}

pub const Model = struct {
    arena: BigArena,
    meta: Value,
    events: []Ev = &.{},
    objs: std.ArrayList(Obj) = .empty,
    /// Names at the end of the replay: path -> object.
    names: std.StringHashMapUnmanaged(u32) = .empty,
    notes: std.ArrayList(Note) = .empty,
    /// Paths of new entries made outside the session that it leaves
    /// (`external`, `created`, not attributed): a directory that holds one
    /// is kept, and says so.
    outside_new: std.StringHashMapUnmanaged(void) = .empty,
    /// Each path, identity, kind and reason once (`once`).
    strings: std.StringHashMapUnmanaged(void) = .empty,
    /// The session's renames, in log order.
    moves: std.ArrayList(Move) = .empty,
    /// `moves` by destination.
    move_index: MoveIndex = .{},
    /// Lines that could not be parsed; a final line without newline.
    bad_lines: usize = 0,
    partial_tail: bool = false,
    /// The session ended cleanly: there are `final` events.
    has_final: bool = false,
    /// What the session's command left running (its first op `left`).
    left: ?Left = null,
    /// Set by the rollback when the session's end E is proven without
    /// `final` events (sessend.zig, cases 2 and 3): its time and what set
    /// it, for the report.
    end_note: ?[]const u8 = null,
    /// Who took the end snapshots of a session whose supervisor died (a
    /// `try`'s watcher, `end_snapshots`), for the report.
    snap_note: ?[]const u8 = null,
    /// Without `final` events: what this
    /// rollback judges by, and when (rollback.zig EndJudge.note).
    endstate_note: ?[]const u8 = null,
    /// Seq and timestamp of the last event before the `final` events (any
    /// op: exec and step markers count).
    last_seq: u64 = 0,
    last_ts: []const u8 = "",
    /// Typed line or command per session step (labels for the plan text).
    step_labels: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    state_dir: []const u8 = "",
    /// meta.json `rollback_data` (1: no directory times).
    data_version: u32 = ROLLBACK_DATA,
    /// Every checkpoint of the session, in order.
    checkpoints: std.ArrayList(Checkpoint) = .empty,
    range: Range = .{},
    /// What earlier rollbacks left in effect (`range.from`).
    from: ?From = null,
    /// `--to`: files held open at a checkpoint that were open for writing
    /// since before the session (an inherited fd): not the session's to
    /// restore, as in a full rollback.
    inherited_held: std.ArrayList([]const u8) = .empty,
    /// argv of every `systemctl` the range ran (daemon clients: the units
    /// they name are the session's to act on, D6).
    systemctl: std.ArrayList([]const []const u8) = .empty,
    /// Session steps that ran a daemon client (systemctl, service,
    /// invoke-rc.d, deb-systemd-invoke), ascending: what PID 1 changed in
    /// kernel parameters for them is the session's (D6).
    daemon_steps: std.ArrayList(u32) = .empty,
    /// Kernel parameters the range wrote, in the order first written.
    sysctls: std.ArrayList(Sysctl) = .empty,
    /// Those of `systemctl` that what the session's command left running
    /// ran after L; whether it started or reloaded a service then.
    systemctl_left: std.ArrayList([]const []const u8) = .empty,
    daemon_left: bool = false,

    /// What the range's end is for units, kernel parameters and network
    /// objects that nothing left running changed after L (docs/rollback.md
    /// -> The session's end, rows 10 to 12).
    pub const Base = enum {
        /// No L in the range: the range's end, for everything.
        end,
        /// The snapshots at L.
        left,
        /// The range began after L: as at its start.
        start,
    };

    pub fn base(m: *const Model) Base {
        const l = m.left orelse return .end;
        if (l.snap_ns == 0) return .end;
        if (m.range.until) |u| if (u < l.seq) return .end;
        if (m.range.after) |x| if (x > l.seq) return .start;
        return .left;
    }

    /// The programs and network events of the range's log by what the
    /// session's command left running, after L (and what others committed
    /// then): attr.zig's input.
    pub fn leftLines(m: *const Model, a: std.mem.Allocator, events: []const u8) ![]const u8 {
        const l = &(m.left orelse return "");
        var o: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, events, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"op\":\"exec\"") == null and std.mem.indexOf(u8, line, "\"op\":\"net\"") == null) continue;
            const v = J.parse(a, line) catch continue;
            if (!m.range.has(@intCast(@max(0, Value.int(v.get("seq")) orelse continue)))) continue;
            if (!l.sinceSnap(v)) continue;
            try o.appendSlice(a, line);
            try o.append(a, '\n');
        }
        return o.items;
    }

    pub fn sysctlAt(m: *Model, path: []const u8) ?*Sysctl {
        for (m.sysctls.items) |*x| if (std.mem.eql(u8, x.path, path)) return x;
        return null;
    }

    pub fn alloc(m: *Model) std.mem.Allocator {
        return m.arena.allocator();
    }

    pub fn deinit(m: *Model) void {
        const gpa = m.arena.arena.child_allocator;
        m.arena.deinit();
        gpa.destroy(m);
    }

    /// `s` in the model's own memory, one copy of each: what the steps read
    /// again and again must not lie all over a log many times as large
    /// (under a memory limit each look would read the disk).
    fn once(m: *Model, s: []const u8) ![]const u8 {
        const g = try m.strings.getOrPut(m.alloc(), s);
        if (!g.found_existing) {
            g.key_ptr.* = &.{}; // while the copy can fail
            g.key_ptr.* = try m.alloc().dupe(u8, s);
        }
        return g.key_ptr.*;
    }

    /// The same for a state an object keeps (its original, its end).
    fn own(m: *Model, v: ?Value) !?Value {
        const x = v orelse return null;
        return if (x == .lazy) .{ .lazy = try m.alloc().dupe(u8, x.lazy) } else x;
    }

    /// idKey, one copy of each.
    fn key(m: *Model, id: ?Value) !?[]const u8 {
        var b: [512]u8 = undefined;
        var f = std.heap.FixedBufferAllocator.init(&b);
        const k = idKey(f.allocator(), id) catch return idKey(m.alloc(), id);
        return try m.once(k orelse return null);
    }

    fn devOf(m: *Model, id: ?Value) !?[]const u8 {
        const v = id orelse return null;
        return try m.once(Value.str(v.get("dev")) orelse return null);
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

    /// Beneath the session's state dir or Hostgraph's own fixed directory
    /// (`/var/lib/hostgraph`, spike 1d): never rolled back (invariant 10).
    pub fn underStateDir(m: *const Model, path: []const u8) bool {
        return pathutil.isOwn(path, m.state_dir);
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

/// Per object its name at the end of the replay, or its `final` path
/// (endPath for all of them, without a scan per object).
pub fn endPaths(a: std.mem.Allocator, m: *const Model) ![]?[]const u8 {
    const out = try a.alloc(?[]const u8, m.objs.items.len);
    @memset(out, null);
    var it = m.names.iterator();
    while (it.next()) |kv| {
        // Several names (hard links): the first by order, whatever the map's.
        const x = &out[kv.value_ptr.*];
        if (x.* == null or std.mem.order(u8, kv.key_ptr.*, x.*.?) == .lt) x.* = kv.key_ptr.*;
    }
    for (m.objs.items, out) |o, *p| if (o.final_path) |f| {
        p.* = f;
    };
    return out;
}

/// The name `path` had before the last rename that moved it (null: none
/// did): where an object is when that rename was logged and never ran (the
/// machine or the supervisor died before the syscall, or it failed).
pub fn beforeLastMove(a: std.mem.Allocator, m: *const Model, path: []const u8) !?[]const u8 {
    const j = m.move_index.latest(path, m.moves.items.len) orelse return null;
    return beforeMove(a, m.moves.items[j], path);
}

pub const LoadError = error{ BadFrom, OutOfMemory, NoRollbackData, UnknownRollbackData, BadMeta };

/// Load and replay. The model reads the events where they are: they must
/// outlive it (meta.json is copied).
pub fn load(gpa: std.mem.Allocator, meta_in: []const u8, events_in: []const u8) LoadError!*Model {
    return loadRange(gpa, meta_in, events_in, .{});
}

/// Load and replay the events of `range` (the logs in `range.later` are
/// read, not copied: they must outlive the call only).
pub fn loadRange(gpa: std.mem.Allocator, meta_in: []const u8, events_in: []const u8, range: Range) LoadError!*Model {
    const m = try gpa.create(Model);
    m.* = .{ .arena = BigArena.init(gpa), .meta = .null, .range = .{ .after = range.after, .until = range.until } };
    errdefer m.deinit();
    const a = m.alloc();
    const meta_src = try a.dupe(u8, meta_in);
    m.meta = J.parse(a, meta_src) catch return error.BadMeta;
    if (!m.meta.isObject()) return error.BadMeta;
    const rd = Value.int(m.meta.get("rollback_data")) orelse return error.NoRollbackData;
    if (rd < 1 or rd > ROLLBACK_DATA) return error.UnknownRollbackData;
    m.data_version = @intCast(rd);
    if (m.meta.get("supervisor")) |s| m.state_dir = Value.str(s.get("state_dir_canonical")) orelse "";

    if (range.from) |t| m.from = try From.parse(a, try a.dupe(u8, t));
    var copies_in = m.from == null;
    const src = events_in;
    var evs: std.ArrayList(Ev) = .empty;
    try evs.ensureTotalCapacityPrecise(a, std.mem.count(u8, src, "\n") + (if (m.from) |f| 2 * f.copies.len else 0));
    var start: usize = 0;
    while (start < src.len) {
        const nl = std.mem.findScalar(u8, src[start..], '\n') orelse {
            m.partial_tail = true;
            break;
        };
        const line = src[start .. start + nl];
        start += nl + 1;
        if (line.len == 0) continue;
        const v = J.parseLazy(a, line) catch {
            m.bad_lines += 1;
            continue;
        };
        var ev = toEv(v) orelse {
            m.bad_lines += 1;
            continue;
        };
        if (m.from) |*f| if (f.after(ev.seq)) {
            if (ev.op == .final) {
                if (ev.path) |p| ev.path = try f.nowName(a, p);
            } else if (onObject(ev.eff)) if (f.keep.get(ev.seq)) |l| {
                ev = toEv(try keptEvent(a, v, l)) orelse ev;
            };
        };
        if (!copies_in and m.from.?.after(ev.seq)) {
            copies_in = true;
            try addCopies(a, &m.from.?, &evs);
        }
        if (ev.path) |p| ev.path = try m.once(p);
        if (ev.to) |p| ev.to = try m.once(p);
        try evs.append(a, ev);
    }
    if (!copies_in) try addCopies(a, &m.from.?, &evs);
    m.events = evs.items;
    try failedMoves(m);
    try replay(m, range);
    if (range.after != null or range.until != null or range.from != null) {
        // The whole log says what is application data, not what is left of it.
        const w = try loadRange(gpa, meta_in, events_in, .{});
        defer w.deinit();
        var by: std.StringHashMapUnmanaged(*const Obj) = .empty;
        for (w.objs.items) |*o| if (o.id) |k| try by.put(w.alloc(), k, o);
        for (m.objs.items) |*o| if (by.get(o.id orelse continue)) |x| {
            o.made = x.origin == .created;
            o.data = try m.once(x.data orelse continue);
            o.wrote = x.wrote;
        };
    }
    // A session that touched no path has no final events: it ended
    // cleanly when meta.json has its end.
    if (!m.has_final and m.objs.items.len == 0 and Value.str(m.meta.get("end")) != null) m.has_final = true;
    return m;
}

/// Marks the renames that failed (`mv` to another filesystem tries one first;
/// what it then makes there is a new file): the log's next word on where the
/// object is, taken back through the later renames that did move something,
/// still is the old name.
fn failedMoves(m: *Model) !void {
    const a = m.alloc();
    var moves: std.ArrayList(Move) = .empty;
    var index: MoveIndex = .{};
    // Per object renamed: where the log has it next, and in which event.
    var next: std.StringHashMapUnmanaged(struct { path: []const u8 = "", at: u64 = 0 }) = .empty;
    for (m.events, 0..) |e, i| if (e.op == .rename and e.path != null and e.to != null) {
        try moves.append(a, .{ .from = e.path.?, .to = e.to.?, .exchange = Value.boolean(e.raw.get("exchange")), .seq = i, .obj = @intCast(moves.items.len) });
        try index.add(a, moves.items, moves.items.len - 1);
        try next.put(a, try m.key(e.raw.get("id")) orelse "", .{});
    };
    const failed = try a.alloc(bool, moves.items.len);
    var i = m.events.len;
    var n = moves.items.len;
    while (n > 0) {
        i -= 1;
        const e = &m.events[i];
        const undone = if (m.from) |*f| f.after(e.seq) and onObject(e.eff) and !f.keep.contains(e.seq) else false;
        if (moves.items[n - 1].seq == i) {
            n -= 1;
            const w = next.get(try m.key(e.raw.get("id")) orelse "").?;
            e.failed = undone or std.mem.eql(u8, e.path.?, try index.unmoved(a, moves.items, w.path, w.at, failed, i + 1));
            failed[n] = e.failed;
        }
        // (`identity` has the name at the create, and can come after a rename.)
        if (undone or e.op == .identity) continue;
        const pb, const tb = .{ e.raw.get("parent_before") orelse .null, e.raw.get("to_parent_before") orelse .null };
        for ([_]?Value{ e.raw.get("id"), e.raw.get("to_id"), pb.get("id"), tb.get("id") }, [_]?[]const u8{ if (e.eff == .link) e.str("target") else e.path, e.to, std.fs.path.dirname(e.path orelse ""), std.fs.path.dirname(e.to orelse "") }) |id, path|
            if (next.getPtr(try m.key(id) orelse continue)) |w| {
                if (path) |p| w.* = .{ .path = p, .at = i };
            };
    }
}

/// A name an earlier rollback made anew, as two events: the session's
/// file loses it, a new file takes it (`Replay.copied` decides whether).
fn addCopies(a: std.mem.Allocator, f: *const From, evs: *std.ArrayList(Ev)) !void {
    for (f.copies) |c| {
        const seq: u64 = @intCast(@max(0, Value.int(c.get("seq")) orelse 0));
        const step: u32 = @intCast(@max(0, Value.int(c.get("step")) orelse 0));
        const p = Value.str(c.get("copy")) orelse continue;
        const of = try a.dupe(J.Field, &.{ .{ .key = "id", .value = c.get("of") orelse .null }, .{ .key = "copy_id", .value = c.get("id") orelse .null }, .{ .key = "open", .value = c.get("open") orelse .null } });
        try evs.append(a, .{ .seq = seq, .step = step, .op = .unlink, .eff = .unlink, .path = p, .to = null, .raw = .{ .object = of }, .copy = true });
        try evs.append(a, .{ .seq = seq, .step = step, .op = .create, .eff = .create, .path = p, .to = null, .raw = .{ .object = of }, .copy = true });
    }
}

/// The checkpoints of a log, without a replay.
pub fn checkpoints(a: std.mem.Allocator, events_in: []const u8) ![]Checkpoint {
    var out: std.ArrayList(Checkpoint) = .empty;
    var it = std.mem.splitScalar(u8, events_in, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"op\":\"checkpoint\"") == null) continue;
        const v = J.parse(a, line) catch continue;
        const e = toEv(v) orelse continue;
        if (e.op != .checkpoint) continue;
        if (checkpointOf(&e)) |c| try out.append(a, c);
    }
    return out.items;
}

fn checkpointOf(e: *const Ev) ?Checkpoint {
    const n = Value.int(e.raw.get("n")) orelse return null;
    if (n < 1) return null;
    return .{ .n = @intCast(n), .label = e.str("label") orelse "", .seq = e.seq, .step = e.step };
}

fn toEv(v: Value) ?Ev {
    if (!v.isObject()) return null;
    const op = std.meta.stringToEnum(Op, Value.str(v.get("op")) orelse return null) orelse .unknown;
    var eff = op;
    if (op == .uncaptured or op == .denied) {
        eff = std.meta.stringToEnum(Op, Value.str(v.get("for")) orelse "") orelse .unknown;
    }
    // A change outside the session (risk zone): replayed as its op only
    // when a daemon client of the session made it; else reported.
    if (op == .external and Value.boolean(v.get("attributed")))
        eff = std.meta.stringToEnum(Op, Value.str(v.get("for")) orelse "") orelse .unknown;
    if (op == .uncaptured and v.get("found") != null) eff = .external;
    // A file held open for writing at a checkpoint: its state then.
    if (eff == .held) eff = .write;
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
    if (!v.isObject()) return null;
    const dev = Value.str(v.get("dev")) orelse return null;
    const ino = Value.int(v.get("ino")) orelse return null;
    if (Value.str(v.get("btime"))) |b| return try std.fmt.allocPrint(a, "{s} {d} {s}", .{ dev, ino, b });
    if (Value.int(v.get("gen"))) |g| return try std.fmt.allocPrint(a, "{s} {d} g{d}", .{ dev, ino, g });
    return try std.fmt.allocPrint(a, "{s} {d} -", .{ dev, ino });
}

/// Commands whose effects (modules, mounts, traffic control) rollback does
/// not cover (docs/notes.md → Kernel state outside phase 2).
const not_covered_cmds = [_][]const u8{ "modprobe", "insmod", "rmmod", "mount", "umount", "tc" };

/// `docker run`, `create`, `compose up` (podman the same): what makes
/// containers, outside the session. Null: another command, or not this host's.
fn makesContainer(argv: []const []const u8) ?[]const u8 {
    for (argv[1..], 2..) |x, i| switch (std.meta.stringToEnum(enum { run, create, container, compose }, x) orelse if (std.mem.startsWith(u8, x, "-")) .container else return null) {
        .run, .create => return x,
        .container => {},
        .compose => return for (argv[i..]) |y| (if (std.mem.eql(u8, y, "up")) break "compose up") else null,
    };
    return null;
}

const Replay = struct {
    m: *Model,
    a: std.mem.Allocator,
    /// meta.json still says `running`: the supervisor died (or was
    /// killed by an unattended rollback's bound) before its end was
    /// recorded; `final` events it wrote are a part, ignored: the session
    /// is judged as a crashed one, by identities.
    skip_finals: bool = false,
    /// Identities of files open for writing since before the session.
    inherited: std.StringHashMapUnmanaged(void) = .empty,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    /// Names beneath each directory path (putName, removeName).
    kids: std.StringHashMapUnmanaged(u32) = .empty,
    /// Names counted in an object's `added_links`, by path.
    added_names: std.StringHashMapUnmanaged(u32) = .empty,
    /// The names `link` events made, as they were before the session's renames.
    linked: std.StringHashMapUnmanaged(u32) = .empty,
    /// `copied`: the last answer.
    copy_out: bool = false,
    /// Objects whose `final` was found by identity (`from` only).
    final_id: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Created objects by the seq of their create event (for `identity`).
    by_create: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// `external` events reported, not replayed: their `identity` events
    /// (the risk-zone rescan logs one per created entry) are theirs.
    outside: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// The name `path` had before the renames replayed so far: a
    /// pre-session object first seen at `path` was there (path classes and
    /// the original name judge it by that).
    fn unmoved(r: *Replay, path: []const u8) ![]const u8 {
        return r.m.move_index.unmoved(r.a, r.m.moves.items, path, std.math.maxInt(u64), &.{}, 0);
    }

    fn newObj(r: *Replay, o: Obj) !u32 {
        const i: u32 = @intCast(r.m.objs.items.len);
        try r.m.objs.append(r.a, o);
        if (o.id) |k| try r.by_id.put(r.a, k, i);
        if (o.origin == .pre and pathclass.classify(o.original_path) == .app_data) r.m.obj(i).data = o.original_path;
        return i;
    }

    /// Object `i` has or had the name `path`: application data from now on, if
    /// that is in an application's directory or beneath a directory that is
    /// application data, wherever that one is now. Made by the session, or
    /// written there (`wrote`) into a file from a place that does not say what
    /// it is.
    fn mark(r: *Replay, i: u32, path: []const u8, wrote: bool) !void {
        const o = r.m.obj(i);
        if (o.data != null or o.origin == .pre and (!wrote or pathclass.isKnown(o.original_path))) return;
        if (pathclass.classify(path) == .app_data) o.data = path;
        var d = parentOf(path);
        while (d) |p| : (d = if (o.data == null) parentOf(p) else null) if (r.m.names.get(p)) |x| if (r.m.obj(x).data) |q| {
            o.data = o.data orelse try std.mem.concat(r.a, u8, &.{ q, path[p.len..] });
        };
        o.wrote = o.origin == .pre and o.data != null;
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
        const key = try r.m.key(e.raw.get(id_field));
        const dev = try r.m.devOf(e.raw.get(id_field));
        if (r.m.names.get(path)) |i| {
            const o = r.m.obj(i);
            if (o.parent_only and (key == null or o.id == null or std.mem.eql(u8, o.id.?, key.?))) try r.adopt(i, e, path, before);
            if (key) |k| {
                if (o.id) |have| {
                    if (!std.mem.eql(u8, have, k)) {
                        try r.note(.anomaly, e, path, "the object at this path changed between two events (outside the session?)");
                        if (r.by_id.get(k)) |j| return j;
                        const j = try r.newObj(.{ .origin = .pre, .id = k, .dev = dev, .original = try r.m.own(before), .original_path = try r.unmoved(path), .first_seq = e.seq, .first_step = e.step, .kind = try r.m.once(kindOf(before, e.raw.get(id_field))) });
                        try r.putName(path, j);
                        return j;
                    }
                } else try r.setId(i, k, dev);
            }
            try r.fill(i, before);
            return i;
        }
        if (key) |k| if (r.by_id.get(k)) |i| {
            if (r.m.obj(i).parent_only) try r.adopt(i, e, path, before);
            try r.fill(i, before);
            try r.putName(path, i);
            return i;
        };
        // First sight of a pre-session object.
        const i = try r.newObj(.{
            .origin = .pre,
            .id = key,
            .dev = dev,
            .original = try r.m.own(before),
            .original_path = try r.unmoved(path),
            .first_seq = e.seq,
            .first_step = e.step,
            .kind = try r.m.once(kindOf(before, e.raw.get(id_field))),
        });
        try r.putName(path, i);
        return i;
    }

    /// A pre-session object first seen where no original could be recorded
    /// (the source of a `link`: capture saves it at its first change) takes the
    /// first `before` a later event records for it, if nothing changed it
    /// in between (dpkg: `link status status-old`, then a rename over
    /// `status` saves the original as `to_before`).
    fn fill(r: *Replay, i: u32, before: ?Value) !void {
        const o = r.m.obj(i);
        const b = before orelse return;
        if (o.origin != .pre or o.original != null or o.touched or o.uncaptured != null or o.parent_only) return;
        // Not a directory: changes to its entries change its times without
        // touching it, so a later `before` is not what it was.
        if (std.mem.eql(u8, o.kind, "dir") or std.mem.eql(u8, Value.str(b.get("kind")) orelse "", "dir")) return;
        o.original = try r.m.own(b);
    }

    /// A directory first seen as a parent is now touched itself: this
    /// event's `before` is its original.
    fn adopt(r: *Replay, i: u32, e: *const Ev, path: []const u8, before: ?Value) !void {
        const o = r.m.obj(i);
        o.parent_only = false;
        o.original = try r.m.own(before);
        o.original_path = try r.unmoved(path);
        o.first_seq = e.seq;
        o.first_step = e.step;
    }

    /// `parent_before` (or `to_parent_before`) of event `e`: the times of
    /// directory `dir` before the session changed its entries.
    fn parentTimes(r: *Replay, e: *const Ev, dir: []const u8, pb: Value) !void {
        if (!pb.isObject()) return;
        const idv = pb.get("id");
        const key = try r.m.key(idv);
        const dev = try r.m.devOf(idv);
        var found: ?u32 = null;
        if (key) |k| found = r.by_id.get(k);
        if (found == null) if (r.m.names.get(dir)) |j| {
            const have = r.m.obj(j).id;
            if (have == null or key == null or std.mem.eql(u8, have.?, key.?)) found = j;
        };
        const i = found orelse blk: {
            const j = try r.newObj(.{ .origin = .pre, .id = key, .dev = dev, .original_path = try r.unmoved(dir), .first_seq = e.seq, .first_step = e.step, .kind = "dir", .parent_only = true });
            try r.putName(dir, j);
            break :blk j;
        };
        if (key) |k| try r.setId(i, k, dev);
        const o = r.m.obj(i);
        if (o.origin != .pre or o.times != null) return;
        o.times = try r.m.own(pb);
        o.times_seq = e.seq;
        o.times_step = e.step;
    }

    /// Move every name at or beneath `from` to the same place beneath `to`.
    fn moveTree(r: *Replay, from: []const u8, to: []const u8) !void {
        // Nothing beneath `from` (a file, the usual rename): one name.
        if ((r.kids.get(from) orelse 0) == 0) {
            if (r.m.names.get(from)) |o| {
                r.removeName(from);
                try r.putName(to, o);
            }
            return;
        }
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
        for (moved.items) |mv| r.removeName(mv.old);
        for (moved.items) |mv| try r.putName(mv.new, mv.obj);
    }

    /// Remove every name beneath `dir` (an rmdir'd directory is empty; a
    /// leftover name means the log missed something).
    fn dropTree(r: *Replay, dir: []const u8) !void {
        if ((r.kids.get(dir) orelse 0) == 0) return;
        var gone: std.ArrayList([]const u8) = .empty;
        var it = r.m.names.keyIterator();
        while (it.next()) |k| if (isBeneath(k.*, dir)) try gone.append(r.a, k.*);
        for (gone.items) |k| r.removeName(k);
    }

    /// The names map with its index: `kids` counts the names strictly
    /// beneath each directory path, so a rename or rmdir of a path with
    /// nothing beneath it needs no scan of every name.
    fn putName(r: *Replay, path: []const u8, o: u32) !void {
        const g = try r.m.names.getOrPut(r.a, path);
        g.value_ptr.* = o;
        if (g.found_existing) return;
        var d = path;
        while (parentOf(d)) |up| : (d = up) {
            const k = try r.kids.getOrPut(r.a, up);
            if (!k.found_existing) k.value_ptr.* = 0;
            k.value_ptr.* += 1;
        }
    }

    fn removeName(r: *Replay, path: []const u8) void {
        if (!r.m.names.remove(path)) return;
        var d = path;
        while (parentOf(d)) |up| : (d = up) {
            if (r.kids.getPtr(up)) |k| k.* -|= 1;
        }
    }

    /// Whether `e` is in the range, and still in effect.
    fn inRange(r: *Replay, e: *const Ev) bool {
        if (!r.m.range.has(e.seq)) return false;
        const f = if (r.m.from) |*x| x else return true;
        if (e.copy) return r.copied(e);
        return !f.after(e.seq) or !onObject(e.eff) or f.keep.contains(e.seq);
    }

    /// Whether the name a `copy` line gives is one the range knows its file
    /// by another name for (else the name itself is that file, as the
    /// rollback's `final` says).
    fn copied(r: *Replay, e: *const Ev) bool {
        const p = e.path.?;
        if (e.op == .create) return r.copy_out;
        r.copy_out = false;
        const k = (idKey(r.a, e.raw.get("id")) catch null) orelse return false;
        const o = r.by_id.get(k) orelse return false;
        const c = (idKey(r.a, e.raw.get("copy_id")) catch null) orelse return false;
        if (std.mem.eql(u8, c, k)) return false;
        const other = Value.boolean(e.raw.get("open")) or blk: {
            var it = r.m.names.iterator();
            while (it.next()) |kv| if (kv.value_ptr.* == o and !std.mem.eql(u8, kv.key_ptr.*, p)) break :blk true;
            break :blk false;
        };
        // The only name the range knows: this file is the object from now on.
        if (!other) {
            if (r.by_id.get(k) == o) _ = r.by_id.remove(k);
            r.m.obj(o).id = c;
            r.by_id.put(r.a, c, o) catch {};
            return false;
        }
        r.copy_out = true;
        return true;
    }

    /// The directories whose times an earlier rollback did not put back:
    /// their times before the events it undid.
    fn fromTimes(r: *Replay) !void {
        const f = if (r.m.from) |*x| x else return;
        for (f.times) |v| {
            const e = Ev{ .seq = @intCast(@max(0, Value.int(v.get("seq")) orelse 0)), .step = @intCast(@max(0, Value.int(v.get("step")) orelse 0)), .op = .utimes, .eff = .utimes, .path = null, .to = null, .raw = v };
            try r.parentTimes(&e, Value.str(v.get("path")) orelse continue, v.get("times").?);
        }
    }

    fn event(r: *Replay, e: *Ev) !void {
        const m = r.m;
        if (e.op == .final and r.skip_finals) return;
        // Every event before the `final` ones shows the supervisor alive
        // then: a crashed session is judged from the last of them.
        if (e.op != .final and !m.has_final) {
            m.last_seq = e.seq;
            m.last_ts = e.str("ts") orelse "";
        }
        if (e.op == .checkpoint) if (checkpointOf(e)) |c| try m.checkpoints.append(r.a, c);
        // Identities at session start may lack the birth time the held
        // event's has: match the path too.
        if (e.op == .uncaptured and std.mem.startsWith(u8, e.str("reason") orelse "", "inherited writable fd")) {
            if (try m.key(e.raw.get("id"))) |k| try r.inherited.put(r.a, k, {});
            if (e.path) |p| try r.inherited.put(r.a, p, {});
        }
        const in = r.inRange(e);
        if (e.eff == .sysctl or (e.op == .final and e.raw.get("key") != null)) return r.sysctlEvent(e, in);
        // Events outside the range: labels only (and `final`, `identity`
        // below, which belong to objects of any range).
        if (!in and e.op != .final and e.op != .identity and e.op != .step and e.op != .exec) return;
        // A file held open for writing at a checkpoint (its state then,
        // or why it could not be saved): `--to` takes it as the original
        // when it is the object's first event in the range; a full
        // rollback has the original from before the checkpoint.
        const from_held = e.op == .held or (e.op == .uncaptured and std.mem.eql(u8, e.str("for") orelse "", "held"));
        if (from_held and m.range.after == null) return;
        if (from_held and in) {
            const k = try idKey(r.a, e.raw.get("id"));
            if ((k != null and r.inherited.contains(k.?)) or (e.path != null and r.inherited.contains(e.path.?))) {
                if (e.path) |p| try m.inherited_held.append(r.a, p);
                return;
            }
        }
        switch (e.op) {
            .checkpoint, .step_end, .denied, .unknown, .rb_done, .rb_skipped, .left => return,
            .step => {
                if (e.str("line")) |l| try m.step_labels.put(r.a, e.step, l);
                return;
            },
            .exec => {
                const argv = try Value.strings(e.raw.get("argv"), r.a);
                if (!m.step_labels.contains(e.step) and argv.len > 0)
                    try m.step_labels.put(r.a, e.step, try std.mem.join(r.a, " ", argv));
                if (in and argv.len > 0) {
                    const base = std.fs.path.basename(argv[0]);
                    const late = if (m.left) |*l| l.sinceSnap(e.raw) else false;
                    if (std.mem.eql(u8, base, "systemctl")) {
                        try m.systemctl.append(r.a, argv);
                        if (late) try m.systemctl_left.append(r.a, argv);
                    }
                    if (startsCode(argv)) {
                        if (late) m.daemon_left = true;
                        if (m.daemon_steps.items.len == 0 or m.daemon_steps.items[m.daemon_steps.items.len - 1] < e.step)
                            try m.daemon_steps.append(r.a, e.step);
                    }
                    for (not_covered_cmds) |c| if (std.mem.eql(u8, base, c)) {
                        try r.note(.not_covered, e, null, try std.fmt.allocPrint(r.a, "ran {s}: kernel modules, mounts and traffic control are not rolled back", .{base}));
                    };
                    if (std.mem.eql(u8, base, "docker") or std.mem.eql(u8, base, "podman")) if (makesContainer(argv)) |c| try r.note(.not_covered, e, null, try std.fmt.allocPrint(r.a, "ran {s} {s}: containers are not rolled back", .{ base, c }));
                }
                return;
            },
            .identity => {
                const of: u64 = @intCast(Value.int(e.raw.get("of")) orelse return);
                const i = r.by_create.get(of) orelse {
                    // A create outside the range: not this model's object.
                    if (r.outside.contains(of)) return;
                    if (m.range.has(of) and (m.from == null or !m.from.?.after(of) or m.from.?.keep.contains(of))) try r.note(.anomaly, e, e.path, "identity event for an unknown create");
                    return;
                };
                if (try m.key(e.raw.get("id"))) |k| {
                    const dev = try m.devOf(e.raw.get("id"));
                    try r.setId(i, k, dev);
                } else {
                    m.obj(i).identity_null = try m.once(e.str("reason") orelse "identity unknown");
                }
                return;
            },
            .final => {
                m.has_final = true;
                const p = e.path orelse return;
                const st = e.raw.get("state") orelse Value.null;
                const key = try m.key(e.raw.get("id"));
                // Nothing there, or another object: that `link` failed.
                if (r.linked.get(try r.unmoved(p))) |x| if (m.names.get(p) == x and e.str("reason") == null)
                    if (if (key) |k| m.obj(x).id != null and !std.mem.eql(u8, k, m.obj(x).id.?) else st == .null) r.removeName(p);
                // The object the replay has at p, or the one with this id.
                var i: ?u32 = m.names.get(p);
                if (key) |k| {
                    if (r.by_id.get(k)) |j| i = j;
                    // Not when the session said it could not prove which
                    // object its create made (`identity` with null): what is
                    // there at the end may be anybody's.
                    if (i) |x| if (m.obj(x).id == null and m.obj(x).identity_null == null) try r.setId(x, k, try m.devOf(e.raw.get("id")));
                }
                if (i) |x| {
                    const o = m.obj(x);
                    // Two names of the session's end may be one now (from):
                    // the state of the object itself counts.
                    if (m.from != null) {
                        if (key != null and o.id != null and std.mem.eql(u8, key.?, o.id.?)) {
                            try r.final_id.put(r.a, x, {});
                        } else if (r.final_id.contains(x)) return;
                    }
                    if (st != .null) {
                        o.final = try m.own(st);
                        o.final_path = p;
                        o.final_unread = null;
                    } else if (e.str("reason")) |why| {
                        if (o.final == null) o.final_unread = try m.once(why);
                    }
                    if (key) |k| if (o.id) |id| {
                        o.final_other = !std.mem.eql(u8, k, id);
                    };
                    o.final_seen = true;
                }
                return;
            },
            else => {},
        }
        if (e.eff == .external) {
            const what = e.str("change") orelse "changed";
            const why = e.str("reason") orelse "not attributed to the session";
            if (std.mem.eql(u8, what, "created")) if (e.path) |p| try r.m.outside_new.put(r.a, p, {});
            try r.outside.put(r.a, e.seq, {});
            const in_dir = if (e.str("under")) |u| try std.fmt.allocPrint(r.a, " in {s}, a directory the session made", .{u}) else "";
            // What a rescan could not look at: nobody's change.
            if (std.mem.eql(u8, what, "not compared")) return r.note(.outside, e, e.path, try std.fmt.allocPrint(r.a, "not compared at the {s}: {s}", .{ e.str("found") orelse "?", why }));
            try r.note(if (@import("../units/systemd.zig").isUnitLink(e.path, e.raw.get("id"))) .unit_link else .outside, e, e.path, try std.fmt.allocPrint(r.a, "{s} outside the session{s} (found at {s}): {s}", .{ what, in_dir, e.str("found") orelse "?", why }));
            return;
        }
        if (e.op == .uncaptured) {
            if (e.str("ioctl")) |name| {
                try r.note(.not_covered, e, e.path, try std.fmt.allocPrint(r.a, "{s} on {s}: not rolled back", .{ name, e.str("fstype") orelse "?" }));
                return;
            }
            // Nothing is known of the object (the supervisor could not look
            // at it): no state to replay, and what is at the path later may
            // be something else. Said, never judged.
            if (e.eff != .unknown and e.eff != .sysctl and e.before() == null and e.raw.get("id") == null) {
                try r.note(.not_covered, e, e.path, try std.fmt.allocPrint(r.a, "{s}: {s}", .{ e.str("for") orelse "?", e.str("reason") orelse "not captured" }));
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
                try r.putName(path, i);
                try r.linked.put(r.a, try r.unmoved(path), i);
                const o = m.obj(i);
                if (o.origin == .pre and o.original == null) {
                    o.added_links += 1;
                    try r.added_names.put(r.a, path, i);
                }
            },
            .write, .truncate, .chmod, .chown, .setxattr, .setattr, .utimes => {
                const i = try r.objAt(e, path, e.before(), "id");
                e.obj = i;
                const o = m.obj(i);
                if (e.eff == .utimes and std.mem.eql(u8, o.kind, "dir")) {
                    // Only a directory's times changed: a `times` step puts
                    // them back (from its earliest record), not a restore.
                    if (o.origin == .pre and o.times == null) if (e.before()) |b| {
                        o.times = try m.own(b);
                        o.times_seq = e.seq;
                        o.times_step = e.step;
                    };
                    r.markUncaptured(e, i);
                    return;
                }
                if (o.origin == .pre) o.touched = true;
                if (e.eff == .write or e.eff == .truncate) o.written = true;
                if (from_held) {
                    if (o.first_seq != e.seq) return; // saved earlier in the range
                    o.held = true;
                }
                r.markUncaptured(e, i);
            },
            .unlink, .rmdir => {
                const i = try r.objAt(e, path, e.before(), "id");
                e.obj = i;
                if (r.added_names.fetchRemove(path)) |kv| {
                    // Removed before the original was recorded: not in its nlink.
                    const o = m.obj(kv.value);
                    if (kv.value == i and o.original == null and o.added_links > 0) o.added_links -= 1;
                }
                r.markUncaptured(e, i);
                r.removeName(path);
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
                const exchange = Value.boolean(e.raw.get("exchange"));
                var replaced: ?u32 = null;
                if (m.names.get(to) != null or e.toBefore() != null or e.raw.get("to_id") != null) {
                    replaced = try r.objAt(e, to, e.toBefore(), "to_id");
                }
                e.obj = if (e.failed) null else i;
                if (e.failed) return;
                e.to_obj = replaced;
                try m.moves.append(r.a, .{ .from = path, .to = to, .exchange = exchange, .seq = e.seq, .obj = i });
                try m.move_index.add(r.a, m.moves.items, m.moves.items.len - 1);
                if (exchange) {
                    // Swap the two trees through a temporary name.
                    const tmp = try std.fmt.allocPrint(r.a, "\x00xchg{d}", .{e.seq});
                    try r.moveTree(path, tmp);
                    try r.moveTree(to, path);
                    try r.moveTree(tmp, to);
                } else {
                    if (replaced != null) {
                        r.removeName(to);
                        try r.dropTree(to);
                    }
                    try r.moveTree(path, to);
                }
            },
            else => {},
        }
    }

    /// The `final` events of an earlier rollback of the transaction: the
    /// state it left replaces the session's. Objects are matched by
    /// identity, else by their name at the end of the range; a different
    /// identity there is a copy the rollback put back in the object's
    /// place, expected from now on.
    fn laterFinals(r: *Replay, log: []const u8, rid_in: []const u8) !void {
        const m = r.m;
        // Kernel parameters the earlier rollback wrote: the value it left.
        var sit = std.mem.splitScalar(u8, log, '\n');
        while (sit.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"op\":\"final\"") == null or std.mem.indexOf(u8, line, "\"key\":") == null) continue;
            const v = J.parse(r.a, line) catch continue;
            const x = m.sysctlAt(Value.str(v.get("path")) orelse continue) orelse continue;
            x.end = Value.str(v.get("value"));
            x.end_known = true;
            x.end_of_rb = true;
        }
        var covered: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var gone: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, log, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"op\":\"final\"") == null) continue;
            const v = J.parse(r.a, line) catch continue;
            if (!std.mem.eql(u8, Value.str(v.get("op")) orelse "", "final")) continue;
            const p = Value.str(v.get("path")) orelse continue;
            const rid = Value.str(v.get("rb")) orelse rid_in;
            const st = v.get("state") orelse Value.null;
            if (st == .null) {
                try gone.append(r.a, p);
                continue;
            }
            const key = try idKey(r.a, v.get("id"));
            const dev = if (v.get("id")) |x| Value.str(x.get("dev")) else null;
            var i: ?u32 = null;
            if (key) |k| i = r.by_id.get(k);
            if (i == null) {
                i = m.names.get(p) orelse continue;
                if (key) |k| {
                    const o = m.obj(i.?);
                    o.id = k;
                    o.dev = dev;
                    try r.by_id.put(r.a, k, i.?);
                }
            }
            const o = m.obj(i.?);
            o.final = st;
            o.final_unread = null;
            o.final_other = false;
            o.final_path = p;
            o.final_seen = true;
            o.final_of = rid;
            try covered.put(r.a, i.?, {});
        }
        for (gone.items) |p| {
            const i = m.names.get(p) orelse continue;
            if (covered.contains(i)) continue;
            const o = m.obj(i);
            o.final = null;
            o.final_unread = null;
            o.final_path = null;
            o.final_seen = true;
            o.final_of = rid_in;
        }
    }

    /// Event `e`, by a process the session left running, was replayed: its
    /// objects, and the directories whose entries it changed (Obj.reach).
    fn reached(r: *Replay, e: *const Ev) void {
        for ([_]?u32{ e.obj, e.to_obj }) |x| if (x) |o| {
            r.m.obj(o).reach = true;
        };
        switch (e.eff) {
            .create, .mkdir, .symlink, .link, .unlink, .rmdir, .rename => {},
            else => return,
        }
        for ([_]?[]const u8{ e.path, e.to }) |x| if (x) |p| {
            const d = std.fs.path.dirname(p) orelse continue;
            if (r.m.names.get(d)) |o| r.m.obj(o).reach = true;
        };
    }

    /// A `sysctl` event (or one `uncaptured` for it), or the `final` of a
    /// /proc/sys path.
    fn sysctlEvent(r: *Replay, e: *const Ev, in: bool) !void {
        const m = r.m;
        const path = e.path orelse return;
        if (e.op == .final) {
            m.has_final = true;
            if (m.sysctlAt(path)) |x| if (!x.end_known) {
                x.end = e.str("value");
                x.end_known = true;
            };
            return;
        }
        if (in) {
            const reach = if (m.left) |*l| l.sinceSnap(e.raw) else false;
            if (m.sysctlAt(path)) |x| {
                x.reach = x.reach or reach;
                r.valueAt(x, e);
                return;
            }
            try m.sysctls.append(r.a, .{
                .reach = reach,
                .path = path,
                .key = e.str("key") orelse path,
                .before = if (e.op == .uncaptured) null else e.str("value_before"),
                .why = if (e.op == .uncaptured) (e.str("reason") orelse "not captured") else null,
                .of = e.seq,
                .step = e.step,
                .at = if (m.from) |*f| blk: {
                    const at = try r.a.alloc(?[]const u8, f.cps.len);
                    @memset(at, null);
                    break :blk at;
                } else &.{},
            });
            r.valueAt(&m.sysctls.items[m.sysctls.items.len - 1], e);
            if (e.op == .uncaptured) try r.note(.not_covered, e, path, try std.fmt.allocPrint(r.a, "sysctl {s}: {s}", .{ e.str("key") orelse path, e.str("reason") orelse "not captured" }));
            return;
        }
        // After the range (it ends at a checkpoint an earlier rollback went
        // back to): the first value recorded then is the one at its end.
        if (m.range.until) |u| if (e.seq > u) if (m.sysctlAt(path)) |x| if (!x.end_known) {
            if (e.str("value_before")) |v| {
                x.end = v;
                x.end_known = true;
            }
        };
    }

    /// The first value recorded after a checkpoint is the one it had there.
    fn valueAt(r: *Replay, x: *Sysctl, e: *const Ev) void {
        const v = e.str("value_before") orelse return;
        if (r.m.from) |*f| for (f.cps, x.at) |c, *y| if (e.seq > c and y.* == null) {
            y.* = v;
        };
    }

    fn markUncaptured(r: *Replay, e: *const Ev, i: u32) void {
        const o = r.m.obj(i);
        // Saved before (its original), only a later state was not.
        if (o.first_seq != e.seq) if (o.original) |b| if (Value.str(b.get("sha256")) != null) return;
        if (e.op == .uncaptured and o.origin == .pre and o.uncaptured == null)
            o.uncaptured = r.m.once(e.str("reason") orelse "original not saved") catch "original not saved";
    }

    fn created(r: *Replay, e: *Ev, path: []const u8) !void {
        const kind: []const u8 = switch (e.eff) {
            .mkdir => "dir",
            .symlink => "symlink",
            else => if (e.str("node")) |n| try r.m.once(n) else "file",
        };
        const i = try r.newObj(.{ .origin = .created, .first_seq = e.seq, .first_step = e.step, .kind = kind, .original_path = path });
        e.obj = i;
        if (e.copy) {
            const id = e.raw.get("copy_id").?;
            if (try idKey(r.a, id)) |k| try r.setId(i, k, Value.str(id.get("dev")));
            return r.putName(path, i);
        }
        try r.by_create.put(r.a, e.seq, i);
        try r.putName(path, i);
    }
};

fn kindOf(before: ?Value, id: ?Value) []const u8 {
    if (before) |b| if (Value.str(b.get("kind"))) |k| return k;
    if (id) |v| if (Value.str(v.get("kind"))) |k| return k;
    return "file";
}

/// The parent of a path as isBeneath sees it ("/" for "/a"; the
/// exchange's temp name "\x00xchgN" for "\x00xchgN/a"), null for "/" and
/// a name without a slash.
fn parentOf(p: []const u8) ?[]const u8 {
    if (p.len <= 1) return null;
    const i = std.mem.findScalarLast(u8, p, '/') orelse return null;
    if (i == 0) return if (p[0] == '/') "/" else null;
    return p[0..i];
}

test parentOf {
    try std.testing.expectEqualStrings("/a", parentOf("/a/b").?);
    try std.testing.expectEqualStrings("/", parentOf("/a").?);
    try std.testing.expect(parentOf("/") == null);
    try std.testing.expectEqualStrings("\x00xchg5", parentOf("\x00xchg5/x").?);
    try std.testing.expect(parentOf("\x00xchg5") == null);
}

pub fn isBeneath(p: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return p.len > 1 and p[0] == '/';
    return p.len > dir.len and std.mem.startsWith(u8, p, dir) and p[dir.len] == '/';
}

fn replay(m: *Model, range: Range) !void {
    var r = Replay{ .m = m, .a = m.alloc(), .skip_finals = @import("../tx/tx.zig").Tx.openStatus(Value.str(m.meta.get("status")) orelse "") };
    for (m.events) |*e| if (e.op == .left) {
        m.left = try Left.of(r.a, e);
        break;
    };
    var times_in = m.from == null;
    for (m.events) |*e| {
        if (!times_in and m.from.?.after(e.seq)) {
            times_in = true;
            try r.fromTimes();
        }
        try r.event(e);
        if (e.obj) |o| for ([_]?[]const u8{ e.path, e.to }) |p| try r.mark(o, p orelse continue, e.eff == .write or e.eff == .truncate);
        if (m.left) |*l| if (l.since(e)) r.reached(e);
    }
    if (m.left) |*l| for (m.objs.items) |*o| {
        if (l.unstable) o.reach = true;
        const k = o.id orelse continue;
        for (l.held) |h| if (k.len > h.len and std.mem.startsWith(u8, k, h) and k[h.len] == ' ') {
            o.reach = true;
            break;
        };
    };
    var names = m.names.iterator();
    while (names.next()) |kv| try r.mark(kv.value_ptr.*, kv.key_ptr.*, false);
    if (!times_in) try r.fromTimes();
    if (m.from) |*f| try r.laterFinals(f.text, "?");
    for (range.later, 0..) |log, i| try r.laterFinals(log, if (i < range.later_ids.len) try r.a.dupe(u8, range.later_ids[i]) else "?");
    // A crashed session has no `final`: its end values stay unknown.
}

/// Programs that ask a daemon (PID 1, through D-Bus) to act for them.
pub const daemon_clients = [_][]const u8{ "systemctl", "service", "invoke-rc.d", "deb-systemd-invoke" };

/// Verbs of a daemon client that start or reload code outside the
/// session (which may set kernel parameters, e.g. systemd-sysctl).
const start_verbs = [_][]const u8{ "start", "restart", "reload", "try-restart", "reload-or-restart", "try-reload-or-restart", "force-reload", "condrestart", "isolate" };

fn isStartVerb(x: []const u8) bool {
    for (start_verbs) |v| if (std.mem.eql(u8, x, v)) return true;
    return false;
}

/// An exec of a daemon client that starts or reloads something: a
/// systemctl start-like verb (or enable/reenable with --now), or
/// service/invoke-rc.d/deb-systemd-invoke with such an action. Read-only
/// calls (`systemctl status`, `is-active`, `show`) are not.
pub fn startsCode(argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    const base = std.fs.path.basename(argv[0]);
    if (std.mem.eql(u8, base, "systemctl")) {
        var now = false;
        for (argv[1..]) |x| if (std.mem.eql(u8, x, "--now")) {
            now = true;
        };
        for (argv[1..]) |x| {
            if (x.len > 0 and x[0] == '-') continue;
            if (isStartVerb(x)) return true;
            return now and (std.mem.eql(u8, x, "enable") or std.mem.eql(u8, x, "reenable") or std.mem.eql(u8, x, "unmask"));
        }
        return false;
    }
    for (daemon_clients[1..]) |dc| if (std.mem.eql(u8, base, dc)) {
        for (argv[1..]) |x| if (isStartVerb(x)) return true;
        return false;
    };
    return false;
}

test "startsCode" {
    const t = std.testing;
    try t.expect(startsCode(&.{ "/usr/bin/systemctl", "restart", "systemd-sysctl" }));
    try t.expect(startsCode(&.{ "systemctl", "--no-block", "start", "x" }));
    try t.expect(startsCode(&.{ "systemctl", "enable", "--now", "x" }));
    try t.expect(!startsCode(&.{ "systemctl", "enable", "x" }));
    try t.expect(!startsCode(&.{ "systemctl", "status", "x" }));
    try t.expect(!startsCode(&.{ "systemctl", "is-active", "--quiet", "x" }));
    try t.expect(!startsCode(&.{ "systemctl", "show", "-p", "MainPID", "x" }));
    try t.expect(startsCode(&.{ "service", "nginx", "reload" }));
    try t.expect(!startsCode(&.{ "service", "nginx", "status" }));
    try t.expect(startsCode(&.{ "invoke-rc.d", "--quiet", "procps", "restart" }));
    try t.expect(startsCode(&.{ "deb-systemd-invoke", "start", "x.service" }));
    try t.expect(!startsCode(&.{ "deb-systemd-invoke", "stop", "x.service" }));
    try t.expect(!startsCode(&.{"systemctl"}));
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

test "failedMoves: a rename is judged by the log's next word on its object" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const H = struct {
        fn mv(l: *TestLog, from: []const u8, to: []const u8, n: u32, kind: []const u8) !void {
            try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"{s}\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ from, to, try l.id(n, kind), try l.before(n, kind, "aa") }));
        }
        fn word(l: *TestLog, op: []const u8, key: []const u8, path: []const u8, n: u32, kind: []const u8) !void {
            try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"{s}\",{s}\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ op, key, path, try l.id(n, kind), try l.before(n, kind, "aa") }));
        }
        // Per rename of the log: failed?
        fn expect(l: *TestLog, want: []const bool) !void {
            const m = try load(std.testing.allocator, test_meta, l.buf.items);
            defer m.deinit();
            var i: usize = 0;
            for (m.events) |e| if (e.op == .rename) {
                errdefer std.debug.print("rename {d}: {s} -> {s}\n", .{ i, e.path.?, e.to.? });
                try std.testing.expectEqual(want[i], e.failed);
                i += 1;
            };
            try std.testing.expectEqual(want.len, i);
        }
    };
    const P = "\"path\":";
    { // Nothing more is known of it (the machine died): not failed.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/a", "/m/a", 1, "file");
        try H.expect(&l, &.{false});
    }
    { // `mv` to another filesystem: the rename, a copy, the original deleted.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/a", "/m/a", 1, "file");
        try l.ev(1, "\"op\":\"create\",\"path\":\"/m/a\",\"flags\":577,\"before\":null,\"after\":null");
        try H.word(&l, "unlink", P, "/s/a", 1, "file");
        try H.expect(&l, &.{true});
        const m = try load(t.allocator, test_meta, l.buf.items);
        defer m.deinit();
        try t.expectEqual(@as(usize, 0), m.moves.items.len);
        try t.expect(m.obj(m.names.get("/m/a").?).origin == .created);
    }
    { // A failed one, tried again: the second word is the first one's.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/a", "/m/a", 1, "file");
        try H.mv(&l, "/s/a", "/m/a", 1, "file");
        try H.word(&l, "write", P, "/m/a", 1, "file");
        try H.expect(&l, &.{ true, false });
    }
    { // mv app/data new/data; mv app app.old; mv new app: at its old name
        // again, by the later renames of directories.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/app/data", "/s/new/data", 1, "dir");
        try H.mv(&l, "/s/app", "/s/app.old", 2, "dir");
        try H.mv(&l, "/s/new", "/s/app", 3, "dir");
        try H.word(&l, "final", P, "/s/app/data", 1, "dir");
        try H.word(&l, "final", P, "/s/app.old", 2, "dir");
        try H.word(&l, "final", P, "/s/app", 3, "dir");
        try H.expect(&l, &.{ false, false, false });
    }
    { // ...and where the last of them failed too, the first one did.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/app/data", "/s/new/data", 1, "dir");
        try H.mv(&l, "/s/new", "/s/app", 3, "dir");
        try H.word(&l, "final", P, "/s/app/data", 1, "dir");
        try H.word(&l, "final", P, "/s/new", 3, "dir");
        try H.expect(&l, &.{ true, true });
    }
    { // A link names it at `target`; an entry change its directory.
        var l = TestLog{ .a = a };
        try H.mv(&l, "/s/a", "/m/a", 1, "file");
        try H.mv(&l, "/s/d", "/m/d", 2, "dir");
        try H.word(&l, "link", "\"path\":\"/m/l\",\"target\":", "/s/a", 1, "file");
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"create\",\"path\":\"/s/d/x\",\"flags\":577,\"parent_before\":{{\"id\":{s}}},\"before\":null,\"after\":null", .{try l.id(2, "dir")}));
        try H.expect(&l, &.{ true, true });
    }
    { // `identity` has the name at the create, whenever it comes.
        var l = TestLog{ .a = a };
        try l.ev(1, "\"op\":\"create\",\"path\":\"/s/a.new\",\"flags\":577,\"before\":null,\"after\":null");
        try H.mv(&l, "/s/a.new", "/s/a", 1, "file");
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/s/a.new\",\"id\":{s},\"of\":0,\"before\":null,\"after\":null", .{try l.id(1, "file")}));
        try H.expect(&l, &.{false});
    }
}

test "makesContainer" {
    const t = std.testing;
    try t.expectEqualStrings("run", makesContainer(&.{ "docker", "run", "-d", "nginx" }).?);
    try t.expectEqualStrings("run", makesContainer(&.{ "podman", "--log-level=debug", "container", "run", "x" }).?);
    try t.expectEqualStrings("compose up", makesContainer(&.{ "docker", "compose", "-f", "a.yml", "-p", "x", "up", "-d" }).?);
    try t.expectEqualStrings("create", makesContainer(&.{ "docker", "create", "x" }).?);
    for ([_][]const []const u8{ &.{"docker"}, &.{ "docker", "ps" }, &.{ "docker", "exec", "web", "run" }, &.{ "docker", "compose", "down" }, &.{ "docker", "rm", "create" }, &.{ "docker", "--context", "far", "run", "x" } }) |v|
        try t.expect(makesContainer(v) == null);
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

/// A session with a checkpoint: /e/a written before and after it, /e/n
/// created before and written after, /e/h held open across it, /e/old
/// removed after it, /e/m created after it.
pub fn checkpointLog(l: *TestLog) !void {
    const a = l.a;
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/a\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "a0") }));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/n\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/n\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(1, "\"op\":\"checkpoint\",\"n\":1,\"label\":\"port changed\",\"path\":null,\"before\":null,\"after\":null"); // seq 3
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"held\",\"path\":\"/e/h\",\"fd\":3,\"flags\":1025,\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "h1") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/a\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "a1") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/n\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "n1") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/old\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(4, "file"), try l.before(4, "file", "o0") }));
    try l.ev(3, "\"op\":\"create\",\"path\":\"/e/m\",\"flags\":577,\"before\":null,\"after\":null"); // seq 8
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/m\",\"id\":{s},\"of\":8,\"before\":null,\"after\":null", .{try l.id(5, "file")}));
    try l.ev(3, "\"op\":\"checkpoint\",\"n\":2,\"label\":\"later\",\"path\":null,\"before\":null,\"after\":null"); // seq 10
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/a\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"a2\"}},\"before\":null,\"after\":null", .{try l.id(1, "file")}));
}

test "a range starts at a checkpoint: state then is the original" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    try checkpointLog(&l);
    const cps = try checkpoints(arena.allocator(), l.buf.items);
    try t.expectEqual(@as(usize, 2), cps.len);
    try t.expectEqualStrings("port changed", cps[0].label);
    try t.expectEqual(@as(u64, 3), cps[0].seq);

    // Full: /e/n is the session's, /e/h is not known (held is ignored).
    const full = try load(t.allocator, test_meta, l.buf.items);
    defer full.deinit();
    try t.expect(full.obj(full.names.get("/e/n").?).origin == .created);
    try t.expect(full.names.get("/e/h") == null);
    try t.expectEqualStrings("a0", Value.str(full.obj(full.names.get("/e/a").?).original.?.get("sha256")).?);
    try t.expectEqual(@as(usize, 2), full.checkpoints.items.len);

    // --to 1: everything first seen after seq 3 existed at the checkpoint.
    const to = try loadRange(t.allocator, test_meta, l.buf.items, .{ .after = 3 });
    defer to.deinit();
    const a = to.obj(to.names.get("/e/a").?);
    try t.expect(a.origin == .pre and a.touched and !a.held);
    try t.expectEqualStrings("a1", Value.str(a.original.?.get("sha256")).?);
    try t.expectEqualStrings("a2", Value.str(a.final.?.get("sha256")).?);
    const n = to.obj(to.names.get("/e/n").?);
    try t.expect(n.origin == .pre and n.id != null);
    try t.expectEqualStrings("n1", Value.str(n.original.?.get("sha256")).?);
    const h = to.obj(to.names.get("/e/h").?);
    try t.expect(h.origin == .pre and h.touched and h.held);
    try t.expectEqualStrings("h1", Value.str(h.original.?.get("sha256")).?);
    try t.expect(to.names.get("/e/old") == null);
    try t.expect(to.obj(to.names.get("/e/m").?).origin == .created);
    try t.expectEqual(@as(usize, 0), to.notes.items.len);
    try t.expect(to.has_final);
}

test "what the session left running can reach" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    const a = l.a;
    for ([_]struct { []const u8, u32 }{ .{ "/e/a", 1 }, .{ "/e/b", 2 }, .{ "/e/c", 3 }, .{ "/e/d/f", 4 } }) |x|
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ x[0], try l.id(x[1], "file"), try l.before(x[1], "file", "a0") }));
    // L long after them; pid 100 (every event's) is still there.
    try l.ev(0, "\"op\":\"left\",\"path\":null,\"rt_ns\":4000000000000000000,\"bt_ns\":5,\"boot\":\"b\",\"procs\":[{\"pid\":100,\"comm\":\"x\"}],\"held\":[\"253:1 1002\"],\"before\":null,\"after\":null");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/c\",\"id\":{s},\"prior\":2,\"after\":null", .{try l.id(3, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/d/g\",\"id\":{s},\"parent_before\":{{\"id\":{s}}},\"before\":{s},\"after\":null", .{ try l.id(6, "file"), try l.id(5, "dir"), try l.before(6, "file", "g0") }));
    const m = try load(t.allocator, test_meta, l.buf.items);
    defer m.deinit();
    try t.expectEqual(@as(u64, 4), m.left.?.seq);
    try t.expect(!m.obj(m.names.get("/e/a").?).reach); // an event before L is not enough
    try t.expect(m.obj(m.names.get("/e/b").?).reach); // held
    try t.expect(m.obj(m.names.get("/e/c").?).reach); // an event since
    try t.expect(!m.obj(m.names.get("/e/d/f").?).reach);
    try t.expect(m.obj(m.names.get("/e/d").?).reach); // its entries changed
    // Found by the supervisor at the end: only an attributed one counts.
    for ([_]bool{ false, true }) |at| {
        const n = l.buf.items.len;
        defer l.buf.shrinkRetainingCapacity(n);
        try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"external\",\"path\":\"/x/n\",\"change\":\"modified\",\"for\":\"write\",\"found\":\"end\",\"attributed\":{},\"id\":{s},\"before\":{s},\"after\":null", .{ at, try l.id(8, "file"), try l.before(8, "file", "x0") }));
        const mx = try load(t.allocator, test_meta, l.buf.items);
        defer mx.deinit();
        if (mx.names.get("/x/n")) |o| try t.expectEqual(at, mx.obj(o).reach) else try t.expect(!at);
    }
    // The same process's event right before L may have run after it.
    const near = try std.mem.replaceOwned(u8, a, l.buf.items, "4000000000000000000", try std.fmt.allocPrint(a, "{d}", .{(try tsNsOf("2026-12-10T09:15:00.050Z"))}));
    const m2 = try load(t.allocator, test_meta, near);
    defer m2.deinit();
    try t.expect(m2.obj(m2.names.get("/e/a").?).reach);
    // For the snapshots: a process that was there when they began and had
    // ended at the walk (`snap_pids`), and any while they were taken.
    const ts = try tsNsOf("2026-12-10T09:15:00.050Z");
    for ([_]struct { []const u8, i64, bool }{ .{ "", ts, false }, .{ ",\"snap_pids\":[100]", ts, true }, .{ "", ts - 60 * std.time.ns_per_ms, true } }) |x| {
        const raw = try J.parse(a, try std.fmt.allocPrint(a, "{{\"seq\":9,\"op\":\"left\",\"rt_ns\":{d},\"bt_ns\":5,\"boot\":\"b\",\"procs\":[{{\"pid\":7,\"comm\":\"x\"}}],\"held\":[],\"snap_ns\":{d}{s}}}", .{ ts + 900 * std.time.ns_per_ms, x[1], x[0] }));
        const lf = (try Left.of(a, &.{ .seq = 9, .step = 0, .op = .left, .eff = .left, .path = null, .to = null, .raw = raw })).?;
        const e = try J.parse(a, "{\"seq\":3,\"pid\":100,\"ts\":\"2026-12-10T09:15:00.000Z\"}");
        try t.expectEqual(x[2], lf.sinceSnap(e));
    }
}

fn tsNsOf(s: []const u8) !i64 {
    return (@import("../view/model.zig").parseTsMs(s) orelse return error.Bad) * std.time.ns_per_ms;
}

test "after a rollback to a checkpoint: the range ends there, its finals are expected" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    try checkpointLog(&l);
    // The rollback to checkpoint 1 left /e/a as a1, put a copy (id 9) of
    // /e/n back, removed /e/m, recreated /e/old.
    var rb = TestLog{ .a = arena.allocator() };
    try rb.ev(0, try std.fmt.allocPrint(rb.a, "\"op\":\"final\",\"path\":\"/e/a\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"a1\"}},\"before\":null,\"after\":null", .{try rb.id(1, "file")}));
    try rb.ev(0, "\"op\":\"final\",\"path\":\"/e/m\",\"id\":null,\"state\":null,\"before\":null,\"after\":null");
    try rb.ev(0, try std.fmt.allocPrint(rb.a, "\"op\":\"final\",\"path\":\"/e/n\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"n1\"}},\"before\":null,\"after\":null", .{try rb.id(9, "file")}));
    try rb.ev(0, try std.fmt.allocPrint(rb.a, "\"op\":\"final\",\"path\":\"/e/old\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"o0\"}},\"before\":null,\"after\":null", .{try rb.id(10, "file")}));
    const m = try loadRange(t.allocator, test_meta, l.buf.items, .{ .until = 3, .later = &.{rb.buf.items} });
    defer m.deinit();
    const a = m.obj(m.names.get("/e/a").?);
    try t.expectEqualStrings("a0", Value.str(a.original.?.get("sha256")).?);
    try t.expectEqualStrings("a1", Value.str(a.final.?.get("sha256")).?);
    const n = m.obj(m.names.get("/e/n").?);
    try t.expect(n.origin == .created);
    try t.expectEqualStrings("253:1 1009 1000.000000009", n.id.?);
    try t.expectEqualStrings("n1", Value.str(n.final.?.get("sha256")).?);
    // Neither /e/m nor /e/old existed at the checkpoint for this range's
    // events: not objects of this model.
    try t.expect(m.names.get("/e/m") == null and m.names.get("/e/old") == null);
    try t.expectEqual(@as(usize, 2), m.objs.items.len);
    try t.expectEqual(@as(usize, 0), m.notes.items.len);
}
