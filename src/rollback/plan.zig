//! Rollback plan: the events of a transaction walked backwards, as
//! conditional steps (docs/phases/phase-2.md, step 2). Pure.
//!
//! Each step names the objects it expects (model.zig object numbers) and
//! what it does; executing it (step 3) checks, against the live host:
//!
//! | step         | precondition                         | done when              |
//! |--------------|--------------------------------------|------------------------|
//! | restore P O  | P holds O, O equals its final state  | P equals O's original  |
//! | recreate P O | P absent                             | P equals O's original  |
//! | replace P O X| P holds X (session object)           | P equals O's original  |
//! | move B->A O  | B holds O, A absent (or holds X)     | A holds O, B absent    |
//! | exchange A B | A, B hold the expected objects       | swapped back           |
//! | remove P X   | P holds X, X equals its final state  | P absent               |
//! | unlink P O   | P holds O (a name the session added) | P absent               |
//! | times P O    | P holds O, unchanged since session end | O's mtime is original |
//! | unflag P O f | P holds O                            | O lacks flags f        |
//! | flag P O f   | P holds O (put back or restored)     | O has its original flags |
//!
//! Immutable and append-only (`i`, `a`) block every change to an object
//! and to the entries of a directory, so they are plan steps of their own:
//! `unflag` before the first step that changes an object (or a directory's
//! entries) the session left with them, `flag` at the very end for every
//! original that had them. Other steps never set `i` or `a`.
//!
//! "Holds O" is by identity: O's recorded (dev, ino, btime|gen), or the
//! object this rollback put there in its place. A step whose done-check
//! already holds is skipped as done (a resumed or repeated rollback, a
//! logged syscall that then failed); a step where neither holds is a
//! conflict.
//!
//! Rules (phase-2.md): session-created objects get no structural inverses,
//! they are removed (or kept, by class) where they are at the end. A
//! session-created directory is moved back along its renames only where
//! it must be (`Builder.stay`): when a pre-session object needs a name it
//! had, or it held one, or when in doubt (no identity, no `final`, an
//! exchange, a rename over another object). Content and metadata are
//! restored after all structural steps, directories deepest first. Removing a session file at P followed by putting the original
//! back at P is one atomic `replace` (or a move over it). When the original
//! at P cannot be put back, the session's object there stays. Never-restored
//! classes (log, runtime, shell history, cache, app-data) and the state dir
//! are left as they are, judged by an object's original name.

const std = @import("std");
const model = @import("model.zig");
const pathclass = @import("../pathclass.zig");
const json = @import("../events/json.zig");
const tz = @import("../view/tz.zig");
const vmodel = @import("../view/model.zig");
const Value = model.Value;
const Model = model.Model;

pub const Kind = enum {
    restore,
    recreate,
    replace,
    move,
    exchange,
    remove,
    unlink,
    /// Put back the atime and mtime of directory `obj` at `path`, whose
    /// entries the session changed (rollback_data 2), if it is unchanged
    /// since the session ended.
    times,
    /// Clear `flags` (i, a) of `obj` at `path`.
    unflag,
    /// Set `obj`'s original flags at `path` (its start path), `flags` the
    /// i/a bits among them.
    flag,
    /// While planning: the pre-session object at `path` cannot be put
    /// back, so the session's object that took its place stays (cancels
    /// the `remove` before it). In a finished plan only with `refused`:
    /// `--to` cannot put back a state the checkpoint did not save.
    keep,

    pub fn word(k: Kind) []const u8 {
        return switch (k) {
            .restore => "restore",
            .recreate => "recreate",
            .replace => "replace",
            .move => "move back",
            .exchange => "swap back",
            .remove => "remove",
            .unlink => "unlink",
            .times => "times",
            .unflag => "clear",
            .flag => "set",
            .keep => "keep",
        };
    }
};

pub const Step = struct {
    /// Is one of its two paths of class `c`?
    pub fn touches(s: Step, c: pathclass.Class) bool {
        return pathclass.classify(s.path) == c or (if (s.from) |f| pathclass.classify(f) == c else false);
    }

    kind: Kind,
    /// Where the step acts: the path restored, recreated, replaced or
    /// removed; a move's destination; one side of an exchange.
    path: []const u8,
    /// A move's source; the other side of an exchange.
    from: ?[]const u8 = null,
    /// The object restored, recreated, moved or removed.
    obj: u32,
    /// replace / move: the session object at `path` that goes away.
    displaces: ?u32 = null,
    /// The step takes a name of application data (`displaces`; unlink: `obj`), its
    /// last by the log. The host's link count is asked, too: only the plan knows the
    /// names its own steps take (the dry run), only the host those an earlier rollback took.
    data: enum { no, name, last } = .no,
    /// exchange: the object at `from` now.
    other: ?u32 = null,
    /// The event it inverts (restore: the object's first touch) and that
    /// event's session step.
    of: u64,
    step: u32,
    /// Planned but not to be run: the object cannot be identified safely.
    refused: ?[]const u8 = null,
    /// unflag, flag: the i/a bits (FS_IMMUTABLE_FL | FS_APPEND_FL).
    flags: u32 = 0,
    /// Content and metadata phase (restores, their unflags, flags): after
    /// every structural step.
    late: bool = false,
    /// The original was saved from a `held` event (`--to`): copied while a
    /// process held the file open for writing, it can contain part of a
    /// write.
    held: bool = false,
    /// move: the object's first move back, and no step restores its
    /// content: it goes back by identity with whatever changed after the
    /// session, which the rollback reports ("moved back with changes made
    /// after the session"), comparing it with its `final`.
    moved_only: bool = false,
    /// restore, recreate, replace: the original's bytes come from a member
    /// of the package's kept .deb (D24; index into `Plan.ext`), not from
    /// the undo store. Such a step comes after every other content step,
    /// before the directory times.
    ext: ?u32 = null,
};

/// The moves of a plan by the name they move: where a name of an earlier
/// step goes when later ones are done.
pub const Moves = struct {
    by: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,

    pub fn init(a: std.mem.Allocator, steps: []const Step) !Moves {
        var m = Moves{};
        for (steps, 0..) |s, j| if (s.kind == .move or s.kind == .exchange) {
            try m.put(a, s.from.?, @intCast(j));
            if (s.kind == .exchange) try m.put(a, s.path, @intCast(j));
        };
        return m;
    }

    fn put(m: *Moves, a: std.mem.Allocator, k: []const u8, j: u32) !void {
        const g = try m.by.getOrPut(a, k);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, j);
    }

    /// The first step after `at` that moves `p` or a directory above it.
    pub fn next(m: *const Moves, p: []const u8, at: usize) ?u32 {
        if (m.by.count() == 0) return null;
        var best: ?u32 = null;
        var d: ?[]const u8 = p;
        while (d) |q| : (d = std.fs.path.dirname(q)) {
            const l = m.by.get(q) orelse continue;
            for (l.items) |j| if (j > at) {
                if (best == null or j < best.?) best = j;
                break;
            };
        }
        return best;
    }

    /// `p` after move step `s`.
    pub fn after(a: std.mem.Allocator, s: Step, p: []const u8) ![]const u8 {
        const f = s.from.?;
        if (std.mem.eql(u8, p, f) or model.isBeneath(p, f)) return std.mem.concat(a, u8, &.{ s.path, p[f.len..] });
        return std.mem.concat(a, u8, &.{ f, p[s.path.len..] });
    }
};

/// A package file whose original was not saved, as session end recorded
/// the member of the kept .deb it can be taken from (`meta.json`
/// `packages.debs[].members[]`, D24).
pub const Ext = struct {
    path: []const u8,
    pkg: []const u8,
    version: []const u8,
    /// The .deb, relative to the transaction directory, and its sha256.
    deb: []const u8,
    deb_sha256: []const u8,
    member: []const u8,
    /// The member whose bytes it has (a hard link's target).
    data: []const u8,
    sha256: []const u8,
    size: u64,
    /// "SEC.NSEC", as event times.
    mtime: []const u8,
};

pub const FL_IMMUTABLE: u32 = 0x10;
pub const FL_APPEND: u32 = 0x20;
pub const FL_IA: u32 = FL_IMMUTABLE | FL_APPEND;

/// A path rollback leaves as it is, with the reason.
pub const Left = struct {
    path: []const u8,
    step: u32,
    why: Why,
    detail: []const u8 = "",
    /// uncaptured, no_original: the object.
    obj: ?u32 = null,

    pub const Why = enum {
        /// Its class is never restored (log, cache, ...); detail = class.
        class,
        /// Beneath the state dir.
        state_dir,
        /// Original content was not saved; detail = reason.
        uncaptured,
        /// No original state in the log (first seen after a change).
        no_original,
        /// Created in the session, identity never learned (no `identity`
        /// and no `final` id): removing by name alone could remove
        /// something else; detail = reason.
        unidentified,
        /// `--to`: held open for writing at the checkpoint through an fd
        /// the session inherited (open before it), like a redirected
        /// output file: a full rollback does not restore it either.
        inherited,
        /// Its original was not saved, and its size or mtime differ from
        /// the kept .deb's member (D24): it was not the package's version.
        not_package,
    };
};

pub const Plan = struct {
    steps: []Step,
    left: []Left,
    /// Per object: its path when the session started (where rollback puts
    /// it back), null for objects the session created or that rollback
    /// does not put back. For verify.
    start: []const ?[]const u8 = &.{},
    /// Members of kept .debs (`Options.ext`); `Step.ext` indexes it.
    ext: []const Ext = &.{},
    /// A change of the session stays, its original not saved (exit 4).
    stays: bool = false,

    pub fn touches(p: Plan, c: pathclass.Class) bool {
        for (p.steps) |s| if (s.touches(c)) return true;
        return false;
    }

    /// The objects a step compares with what the session left (vsFinal):
    /// what a restore overwrites, what a replace or move displaces, a file
    /// a remove takes away.
    pub fn compared(p: Plan, a: std.mem.Allocator, m: *const Model) ![]bool {
        const out = try a.alloc(bool, m.objs.items.len);
        @memset(out, false);
        for (p.steps) |s| switch (s.kind) {
            .restore => out[s.obj] = true,
            .replace, .move => if (s.displaces) |x| {
                out[x] = true;
            },
            .remove => if (!std.mem.eql(u8, m.obj(s.obj).kind, "dir")) {
                out[s.obj] = true;
            },
            else => {},
        };
        return out;
    }
};

pub const Options = struct {
    /// Package files whose originals were not saved, and the members of
    /// the kept .debs that hold them (D24).
    ext: []const Ext = &.{},
};

pub const Error = error{OutOfMemory};

const Builder = struct {
    m: *const Model,
    a: std.mem.Allocator,
    /// The reverse replay's view: path -> object, and per object one of
    /// its names (`where`: its original name when it has that one, else the
    /// one it got last) and how many it has (hard links the log names).
    cur: std.StringHashMapUnmanaged(u32) = .empty,
    /// Directory -> how many names of `cur` are beneath it (moveTree: most
    /// renames move one name, and need no look at all the others).
    kids: std.StringHashMapUnmanaged(i32) = .empty,
    where: []?[]const u8,
    nnames: []u32,
    recreated: []bool,
    /// Paths where a step puts an original anew (recreate, replace): the
    /// object's other names, if any, still need their own restore.
    fresh: std.StringHashMapUnmanaged(u32) = .empty,
    steps: std.ArrayList(Step) = .empty,
    left: std.ArrayList(Left) = .empty,
    left_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Per object: a session-created directory that may stay at its name
    /// at the session's end instead of being moved back along its renames
    /// (`eligible`, minus those an earlier pass found must move back).
    stay: []const bool,
    /// Directories whose renames this pass skipped. `vname`: the name each
    /// had at the point of the reverse replay (the replay's `cur` no
    /// longer holds it), until the replay passes its create; `ppos`: where
    /// it is in the plan, its name at the session's end (whether a step
    /// removes it or not: a skipped remove leaves it there). Ancestors'
    /// moves back update both.
    pinned: std.ArrayList(u32) = .empty,
    vname: []?[]const u8,
    ppos: []?[]const u8,
    /// Pinned directories a step of an earlier event needs moved back
    /// (a pre-session object at or beneath a name they had then): the plan
    /// is built again with them moved back.
    unpin: std.ArrayList(u32) = .empty,
    /// Per object: the member of a kept .deb its bytes can come from
    /// (D24: pre-session, not saved, size and mtime the member's); and
    /// those whose size or mtime differ from the member's.
    ext_of: []?u32 = &.{},
    not_pkg: []bool = &.{},
    exts: []const Ext = &.{},
    /// Paths where the replay left a session object because the original
    /// there could not be put back (it stays): the object.
    kept_at: std.StringHashMapUnmanaged(u32) = .empty,
    /// Objects that were not saved: their names (`noteExt`; from a kept .deb
    /// each of a hard link's names gets its own step), and the member
    /// recorded for a path.
    ext_names: std.AutoHashMapUnmanaged(u32, std.ArrayList(Noted)) = .empty,
    ext_by_path: std.StringHashMapUnmanaged(u32) = .empty,

    fn set(b: *Builder, p: []const u8, o: u32) !void {
        const g = try b.cur.getOrPut(b.a, p);
        if (g.found_existing) {
            const old = g.value_ptr.*;
            if (old != o) {
                g.value_ptr.* = o;
                b.nnames[old] -= 1;
                b.nnames[o] += 1;
                b.lost(old, p);
            }
        } else {
            g.value_ptr.* = o;
            b.nnames[o] += 1;
            try b.countKid(p, 1);
        }
        // An object keeps its original name as `where` while it has it.
        if (b.where[o]) |w| if (!std.mem.eql(u8, w, p) and std.mem.eql(u8, w, b.m.obj(o).original_path) and b.cur.get(w) == o) return;
        b.where[o] = p;
    }

    fn clear(b: *Builder, p: []const u8) void {
        if (b.cur.fetchRemove(p)) |kv| {
            b.nnames[kv.value] -= 1;
            b.lost(kv.value, p);
            b.countKid(p, -1) catch {};
        }
    }

    fn countKid(b: *Builder, p: []const u8, d: i32) !void {
        var x = p;
        while (std.fs.path.dirname(x)) |up| : (x = up) {
            const k = try b.kids.getOrPut(b.a, up);
            if (!k.found_existing) k.value_ptr.* = 0;
            k.value_ptr.* += d;
        }
    }

    /// Object o no longer has name p: if that was its `where`, another of
    /// its names (its original one, else the first in byte order) or null.
    fn lost(b: *Builder, o: u32, p: []const u8) void {
        const w = b.where[o] orelse return;
        if (!std.mem.eql(u8, w, p)) return;
        b.where[o] = b.anyName(o, null);
    }

    fn anyName(b: *Builder, o: u32, skip: ?*const std.StringHashMapUnmanaged(u32)) ?[]const u8 {
        if (b.nnames[o] == 0) return null;
        const orig = b.m.obj(o).original_path;
        var best: ?[]const u8 = null;
        var it = b.cur.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != o) continue;
            const k = kv.key_ptr.*;
            if (skip) |sk| if (sk.get(k) == o) continue;
            if (std.mem.eql(u8, k, orig)) return k;
            if (best == null or std.mem.order(u8, k, best.?) == .lt) best = k;
        }
        return best;
    }

    fn moveTree(b: *Builder, from: []const u8, to: []const u8) !void {
        const Mv = struct { old: []const u8, new: []const u8, obj: u32 };
        var moved: std.ArrayList(Mv) = .empty;
        const alone = (b.kids.get(from) orelse 0) <= 0;
        if (alone) if (b.cur.getEntry(from)) |kv| try moved.append(b.a, .{ .old = kv.key_ptr.*, .new = to, .obj = kv.value_ptr.* });
        var it = b.cur.iterator();
        while (if (alone) null else it.next()) |kv| {
            const p = kv.key_ptr.*;
            if (std.mem.eql(u8, p, from)) {
                try moved.append(b.a, .{ .old = p, .new = to, .obj = kv.value_ptr.* });
            } else if (model.isBeneath(p, from)) {
                try moved.append(b.a, .{ .old = p, .new = try std.mem.concat(b.a, u8, &.{ to, p[from.len..] }), .obj = kv.value_ptr.* });
            }
        }
        var fr: std.ArrayList(Mv) = .empty;
        for (moved.items) |mv| if (b.fresh.fetchRemove(mv.old)) |kv| try fr.append(b.a, .{ .old = mv.old, .new = mv.new, .obj = kv.value });
        for (moved.items) |mv| b.clear(mv.old);
        for (moved.items) |mv| try b.set(mv.new, mv.obj);
        for (fr.items) |f| try b.fresh.put(b.a, f.new, f.obj);
        for (b.pinned.items) |o| inline for (.{ "vname", "ppos" }) |f| {
            if (@field(b, f)[o]) |v| {
                if (std.mem.eql(u8, v, from)) {
                    @field(b, f)[o] = to;
                } else if (model.isBeneath(v, from)) @field(b, f)[o] = try std.mem.concat(b.a, u8, &.{ to, v[from.len..] });
            }
        };
    }

    /// A step that puts a pre-session object at `p`, needs `p` free, or
    /// takes an object from `p`: if `p` is, holds or lies beneath a pinned
    /// directory (a name it had then, or where it is), that directory must
    /// be moved back after all (`unpin`). Except where `p` is the source of
    /// a move, or beneath one (`carried`): the directory moves along.
    fn needName(b: *Builder, p: []const u8, carried: []const []const u8) !void {
        for (b.pinned.items) |o| inline for (.{ "vname", "ppos" }) |f| {
            if (@field(b, f)[o]) |v| if (related(p, v) and !carriedBy(v, carried)) {
                if (std.mem.indexOfScalar(u32, b.unpin.items, o) == null) try b.unpin.append(b.a, o);
            };
        };
    }

    fn carriedBy(v: []const u8, carried: []const []const u8) bool {
        for (carried) |c| if (std.mem.eql(u8, v, c) or model.isBeneath(v, c)) return true;
        return false;
    }

    fn leave(b: *Builder, path: []const u8, step: u32, why: Left.Why, detail: []const u8) !void {
        return b.leaveObj(path, step, why, detail, null);
    }

    fn leaveObj(b: *Builder, path: []const u8, step: u32, why: Left.Why, detail: []const u8, o: ?u32) !void {
        const g = try b.left_seen.getOrPut(b.a, path);
        if (g.found_existing) return;
        try b.left.append(b.a, .{ .path = path, .step = step, .why = why, .detail = detail, .obj = o });
    }

    /// Whether rollback may act on pre-session object `o`, judged by its
    /// original name; records why not. `content`: also write its original there.
    fn mayRestore(b: *Builder, o: u32, step: u32, content: bool) !bool {
        const ob = b.m.obj(o);
        const p = ob.original_path;
        if (b.m.underStateDir(p)) {
            try b.leave(p, step, .state_dir, "");
            return false;
        }
        const q = if (ob.wrote and !content) null else appData(b.m, o, p);
        const c = pathclass.classify(q orelse p);
        if (pathclass.policy(c).restore == .never) {
            try b.leave(q orelse p, step, .class, c.name());
            return false;
        }
        return true;
    }

    /// Whether `o`'s original can be written back (content saved);
    /// `create`: also whether it can be created anew (recreate, replace).
    fn haveOriginal(b: *Builder, o: u32, step: u32, create: bool) !bool {
        const ob = b.m.obj(o);
        if (ob.original == null) {
            try b.leaveObj(ob.original_path, step, .no_original, "", o);
            return false;
        }
        if (create) {
            const k = ob.kind;
            const ok = std.mem.eql(u8, k, "file") or std.mem.eql(u8, k, "dir") or std.mem.eql(u8, k, "symlink") or std.mem.eql(u8, k, "fifo");
            if (!ok) {
                try b.leave(ob.original_path, step, .uncaptured, try std.fmt.allocPrint(b.a, "a {s} cannot be recreated", .{k}));
                return false;
            }
        }
        if (ob.uncaptured) |r| {
            // From the package archive: one step after the others (extSteps).
            if (b.ext_of.len > 0 and b.ext_of[o] != null) return false;
            if (b.not_pkg.len > 0 and b.not_pkg[o]) {
                try b.leaveObj(ob.original_path, step, .not_package, r, o);
                return false;
            }
            try b.leaveObj(ob.original_path, step, .uncaptured, r, o);
            return false;
        }
        if (std.mem.eql(u8, ob.kind, "file") and Value.str(ob.original.?.get("sha256")) == null) {
            try b.leaveObj(ob.original_path, step, .uncaptured, "content not saved", o);
            return false;
        }
        return true;
    }

    fn mayRemove(b: *Builder, p: []const u8) bool {
        if (b.m.underStateDir(p)) return false;
        return pathclass.policy(pathclass.classify(p)).restore != .never;
    }

    /// A name the session created at `p` by event `seq`: removable if `p`
    /// is, or if the name it has before the session's earlier renames is
    /// (`mv /etc/app /var/cache/app; echo > /var/cache/app/new`: rollback
    /// moves app back to /etc, so new is an /etc file). A directory that
    /// stays (dpkg's /var/lib/postgresql.dpkg-new, renamed) has none.
    fn mayRemoveCreated(b: *Builder, p: []const u8, seq: u64) !bool {
        if (b.mayRemove(p)) return true;
        if (b.m.underStateDir(p)) return false;
        return b.mayRemove(try b.m.move_index.unmoved(b.a, b.m.moves.items, p, seq, b.stay, 0));
    }

    fn add(b: *Builder, s_in: Step) !void {
        var s = s_in;
        switch (s.kind) {
            .restore, .recreate, .replace => s.held = b.m.obj(s.obj).held,
            else => {},
        }
        if (s.displaces) |x| {
            s.data = if (appData(b.m, x, s.path) == null) .no else if (b.nnames[x] > 1) .name else .last;
            // Not even --force: a directory has entries.
            if (std.mem.eql(u8, b.m.obj(x).kind, "dir")) s.refused = if (s.data != .no) data_why else "a directory that the session moved here is at this path";
        }
        try b.steps.append(b.a, s);
    }

    fn event(b: *Builder, e: *const model.Ev) !void {
        const m = b.m;
        const o = e.obj orelse return;
        const ob = m.obj(o);
        const path = e.path orelse return;
        switch (e.eff) {
            .create, .mkdir, .symlink => try b.undoCreate(e, o),
            .link => {
                if (e.raw.get("id") == null) return b.undoCreate(e, o); // O_TMPFILE
                // A name the session added to an existing object (dpkg's
                // `.dpkg-tmp` backup): not one of its names before the
                // session, no step from the package archive for it.
                _ = try b.noted(o, path, e.seq, true);
                try b.needName(path, &.{}); // first: `path` may lie in a directory renamed since
                // A second name for a file that was not saved, whose first one
                // (the target) then went: a rename, and undone like one.
                const here = ob.origin == .pre and ob.uncaptured != null and b.cur.get(path) == o;
                if (here) if (e.str("target")) |old| if (try b.mayRestore(o, e.step, false) and try b.noted(o, old, e.seq, true)) {
                    try b.needName(old, &.{path});
                    const x = try b.displaceable(old, o) orelse if (b.kept_at.fetchRemove(old)) |kv| kv.value else null;
                    try b.add(.{ .kind = .move, .path = old, .from = path, .obj = o, .displaces = x, .of = e.seq, .step = e.step });
                    if (x != null) b.clear(old);
                    return b.moveTree(path, old);
                };
                const q = appData(m, o, path);
                if (q != null and b.cur.get(path) == o and b.nnames[o] == 1) return b.leave(q.?, e.step, .class, "app-data");
                if (!try b.mayRemoveCreated(path, e.seq)) return b.leave(path, e.step, .class, pathclass.classify(path).name());
                if (here and b.nnames[o] == 1 and !try b.haveOriginal(o, e.step, true)) return; // its last name
                if (b.cur.get(path) != null) {
                    try b.add(.{ .kind = .unlink, .path = path, .obj = o, .data = if (q != null) .name else .no, .of = e.seq, .step = e.step });
                    b.clear(path);
                }
            },
            .unlink, .rmdir => {
                if (ob.origin == .created) return;
                if (!try b.mayRestore(o, e.step, false) or !try b.haveOriginal(o, e.step, true)) {
                    try b.noteExt(o, path, e.seq);
                    return b.add(.{ .kind = .keep, .path = path, .obj = o, .of = e.seq, .step = e.step });
                }
                // Only a step that puts the original back needs the name.
                try b.needName(path, &.{});
                if (try b.displaceable(path, o)) |x| {
                    try b.add(.{ .kind = .replace, .path = path, .obj = o, .displaces = x, .of = e.seq, .step = e.step });
                    b.clear(path);
                } else try b.add(.{ .kind = .recreate, .path = path, .obj = o, .of = e.seq, .step = e.step });
                try b.set(path, o);
                b.recreated[o] = true;
                try b.fresh.put(b.a, path, o);
            },
            .rename => {
                const to = e.to orelse return;
                if (Value.boolean(e.raw.get("exchange"))) {
                    try b.needName(path, &.{});
                    try b.needName(to, &.{});
                    try b.add(.{ .kind = .exchange, .path = path, .from = to, .obj = o, .other = e.to_obj, .of = e.seq, .step = e.step });
                    const tmp = try std.fmt.allocPrint(b.a, "\x00xchg{d}", .{e.seq});
                    try b.moveTree(to, tmp);
                    try b.moveTree(path, to);
                    try b.moveTree(tmp, path);
                    return;
                }
                // A directory the session created stays where the session
                // left it: its entries (and its removal or its being kept)
                // follow it there (`where`). The name it had before this
                // rename is kept for the steps of earlier events.
                if (ob.origin == .created and b.stay[o] and b.where[o] != null) {
                    if (b.ppos[o] == null) {
                        try b.pinned.append(b.a, o);
                        b.ppos[o] = b.where[o];
                    }
                    b.vname[o] = path;
                    return;
                }
                // Its removal at `to` could not be undone: nothing to move.
                const lost_there = b.cur.get(to) != o and try b.noted(o, path, e.seq, false);
                const back = if (ob.origin == .created)
                    std.mem.eql(u8, ob.kind, "dir") and appData(m, o, b.where[o] orelse to) == null
                else
                    !lost_there and try b.mayRestore(o, e.step, false);
                if (back) {
                    const src = if (b.cur.get(to) == o) to else (b.where[o] orelse to);
                    // Out of a pinned directory (it held this object), or
                    // into one: it must be moved back too.
                    try b.needName(src, &.{src});
                    try b.needName(to, &.{to});
                    try b.needName(path, &.{ src, to });
                    const x = try b.displaceable(path, o);
                    try b.add(.{ .kind = .move, .path = path, .from = src, .obj = o, .displaces = x, .of = e.seq, .step = e.step });
                    if (x != null) b.clear(path);
                    try b.moveTree(src, path);
                }
                const r = e.to_obj orelse return;
                const rb = m.obj(r);
                if (rb.origin == .created) return; // the session destroyed its own object
                if (!try b.mayRestore(r, e.step, false) or !try b.haveOriginal(r, e.step, true)) {
                    try b.noteExt(r, to, e.seq);
                    // The session's object stays where the original was.
                    if (!back and b.cur.get(to) == o) {
                        b.clear(to);
                        try b.kept_at.put(b.a, to, o);
                    }
                    return;
                }
                try b.needName(to, &.{});
                if (!back and b.cur.get(to) == o) {
                    try b.add(.{ .kind = .replace, .path = to, .obj = r, .displaces = o, .of = e.seq, .step = e.step });
                    b.clear(to);
                } else if (try b.displaceable(to, r)) |x| {
                    try b.add(.{ .kind = .replace, .path = to, .obj = r, .displaces = x, .of = e.seq, .step = e.step });
                    b.clear(to);
                } else {
                    try b.add(.{ .kind = .recreate, .path = to, .obj = r, .of = e.seq, .step = e.step });
                }
                try b.set(to, r);
                b.recreated[r] = true;
                try b.fresh.put(b.a, to, r);
            },
            else => {},
        }
    }

    /// The session-created file at `p` that a step putting pre-session
    /// object `o` back at `p` goes over: a file (not a directory: it may
    /// hold pre-session objects) the session left there that rollback
    /// removes anyway (debconf's `x-new -> x` after `x -> x-old`: the new
    /// `x` would otherwise be removed only at its create, after the step
    /// that needs its name). Null when `p` is free or holds anything else.
    fn displaceable(b: *Builder, p: []const u8, o: u32) !?u32 {
        const x = b.cur.get(p) orelse return null;
        if (x == o) return null;
        const xo = b.m.obj(x);
        if (xo.id == null or (xo.origin != .created or std.mem.eql(u8, xo.kind, "dir")) and appData(b.m, x, p) == null) return null;
        if (!b.mayRemove(p)) return null;
        return x;
    }

    fn undoCreate(b: *Builder, e: *const model.Ev, o: u32) !void {
        // Before its create it had no name; where it ends (`ppos`) still
        // counts for earlier events.
        b.vname[o] = null;
        const p = b.where[o] orelse return; // replaced or removed in the session
        if (!try b.mayRemoveCreated(p, e.seq)) {
            if (b.m.underStateDir(p)) return b.leave(p, e.step, .state_dir, "");
            return b.leave(p, e.step, .class, pathclass.classify(p).name());
        }
        if (appData(b.m, o, p)) |q| return b.leave(q, e.step, .class, "app-data");
        const ob = b.m.obj(o);
        if (ob.id == null) return b.leave(p, e.step, .unidentified, ob.identity_null orelse "no identity event");
        try b.add(.{ .kind = .remove, .path = p, .obj = o, .of = e.seq, .step = e.step });
        b.clear(p);
    }

    /// Content and metadata of pre-session objects still in place.
    fn restores(b: *Builder) !void {
        const m = b.m;
        var files: std.ArrayList(Step) = .empty;
        var dirs: std.ArrayList(Step) = .empty;
        for (m.objs.items, 0..) |ob, i| {
            const o: u32 = @intCast(i);
            if (ob.origin != .pre or !ob.touched) continue;
            // Put back anew at one name: its other names (hard links the
            // log names) still hold the session's object.
            const p = (if (b.recreated[o]) b.anyName(o, &b.fresh) else b.where[o]) orelse continue;
            if (!try b.mayRestore(o, ob.first_step, true)) continue;
            if (!try b.haveOriginal(o, ob.first_step, false)) {
                try b.noteExt(o, p, 0);
                continue;
            }
            const s = Step{ .kind = .restore, .path = p, .obj = o, .of = ob.first_seq, .step = ob.first_step, .late = true, .held = ob.held };
            if (std.mem.eql(u8, ob.kind, "dir")) try dirs.append(b.a, s) else try files.append(b.a, s);
        }
        std.mem.sort(Step, files.items, {}, byPath);
        std.mem.sort(Step, dirs.items, {}, deepestFirst);
        try b.steps.appendSlice(b.a, files.items);
        try b.steps.appendSlice(b.a, dirs.items);
    }

    /// Directories whose entries the session changed get their times back
    /// after every other change to their entries (restores included),
    /// deepest first. Recreated directories get theirs in the run's
    /// directory pass instead (they did not exist at session end).
    fn times(b: *Builder) !void {
        const m = b.m;
        var dirs: std.ArrayList(Step) = .empty;
        for (m.objs.items, 0..) |ob, i| {
            const o: u32 = @intCast(i);
            if (ob.origin != .pre or ob.times == null or b.recreated[o]) continue;
            if (!std.mem.eql(u8, ob.kind, "dir")) continue;
            const p = b.where[o] orelse continue;
            if (!b.mayRemove(p)) continue; // logs, caches, the state dir: left alone, silently
            try dirs.append(b.a, .{ .kind = .times, .path = p, .obj = o, .of = ob.times_seq, .step = ob.times_step, .late = true });
        }
        std.mem.sort(Step, dirs.items, {}, deepestFirst);
        try b.steps.appendSlice(b.a, dirs.items);
    }

    /// `remove P X` followed by `recreate P O` or `move S -> P` (nothing in
    /// between touching P, its parents or anything beneath it) becomes one
    /// atomic step: P is never missing.
    fn merge(b: *Builder) !void {
        // For each `remove`, the first later step that touches its path
        // (touches: the path, an ancestor or a descendant, as `path` or
        // `from`), through an index of the steps' paths instead of a scan
        // of every later step; steps merged away are marked, then dropped.
        const steps = b.steps.items;
        var gone = try b.a.alloc(bool, steps.len);
        @memset(gone, false);
        var at: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        var sorted: std.ArrayList(struct { p: []const u8, i: usize }) = .empty;
        for (steps, 0..) |st, i| {
            if (st.kind == .keep and b.cur.get(try b.m.move_index.unmoved(b.a, b.m.moves.items, st.path, st.of, &.{}, 0)) == st.obj) continue; // it is back
            const ps = [2]?[]const u8{ st.path, st.from };
            for (ps) |pp| if (pp) |q| {
                const g = try at.getOrPut(b.a, q);
                if (!g.found_existing) g.value_ptr.* = .empty;
                try g.value_ptr.append(b.a, i);
                try sorted.append(b.a, .{ .p = q, .i = i });
            };
        }
        std.mem.sort(@TypeOf(sorted.items[0]), sorted.items, {}, struct {
            fn lt(_: void, x: @TypeOf(sorted.items[0]), y: @TypeOf(sorted.items[0])) bool {
                return std.mem.order(u8, x.p, y.p) == .lt;
            }
        }.lt);
        for (steps, 0..) |*s, i| {
            if (s.kind != .remove or gone[i]) continue;
            var hit: ?usize = null;
            // The path itself and its ancestors.
            var d: ?[]const u8 = s.path;
            while (d) |q| : (d = model.parentOf(q)) {
                const l = at.get(q) orelse continue;
                for (l.items) |j| if (j > i and !gone[j]) {
                    if (hit == null or j < hit.?) hit = j;
                    break;
                };
            }
            // Descendants: the sorted paths beneath it.
            const pre = if (std.mem.eql(u8, s.path, "/")) "/" else try std.mem.concat(b.a, u8, &.{ s.path, "/" });
            var lo: usize = 0;
            var hi: usize = sorted.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (std.mem.order(u8, sorted.items[mid].p, pre) == .lt) lo = mid + 1 else hi = mid;
            }
            while (lo < sorted.items.len and std.mem.startsWith(u8, sorted.items[lo].p, pre)) : (lo += 1) {
                const j = sorted.items[lo].i;
                if (j > i and !gone[j] and (hit == null or j < hit.?)) hit = j;
            }
            if (hit) |h| {
                const t = &steps[h];
                if (t.kind == .keep and std.mem.eql(u8, t.path, s.path)) {
                    // The session's object stays where the original was.
                    try b.kept_at.put(b.a, s.path, s.obj);
                    gone[h] = true;
                    gone[i] = true;
                    continue;
                }
                const dir = std.mem.eql(u8, b.m.obj(s.obj).kind, "dir");
                if (!dir and std.mem.eql(u8, t.path, s.path) and t.displaces == null and (t.kind == .recreate or t.kind == .move)) {
                    if (t.kind == .recreate) t.kind = .replace;
                    t.displaces = s.obj;
                    gone[i] = true;
                    continue;
                }
            }
        }
        var n: usize = 0;
        for (steps, 0..) |st, i| {
            if (gone[i] or st.kind == .keep) continue;
            steps[n] = st;
            n += 1;
        }
        b.steps.shrinkRetainingCapacity(n);
    }

    /// A name, as it was at `seq`.
    const Noted = struct { path: []const u8, seq: u64 };

    /// A name the replay found an object that was not saved at, or could not
    /// put back.
    fn noteExt(b: *Builder, o: u32, path: []const u8, seq: u64) !void {
        if (try b.noted(o, path, seq, false)) return;
        const gop = try b.ext_names.getOrPut(b.a, o);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(b.a, .{ .path = path, .seq = seq });
    }

    /// Whether o's name `path` before event `seq` was noted at a later one.
    /// The replay runs backwards: one that a `link` in the session made is
    /// not the object's before it (`drop`).
    fn noted(b: *Builder, o: u32, path: []const u8, seq: u64, drop: bool) !bool {
        const l = b.ext_names.getPtr(o) orelse return false;
        for (l.items, 0..) |x, k| if (std.mem.eql(u8, path, try b.m.move_index.unmoved(b.a, b.m.moves.items, x.path, x.seq, &.{}, seq))) {
            if (drop) _ = l.orderedRemove(k);
            return true;
        };
        return false;
    }

    /// Package files put back from a kept .deb (D24): one step per name
    /// the object had (a hard link's names are copies afterwards), after
    /// every other content step and before the directory times. What the
    /// replay left at a name decides the step: the session's object that
    /// took its place (replace), nothing (recreate), or the original
    /// itself with no other name, changed in place (restore, through a
    /// temp name all the same). Anything else there, other names, or a
    /// name with no member recorded: not put back (left, reported).
    fn extSteps(b: *Builder) !void {
        var more: std.ArrayList(Step) = .empty;
        for (b.ext_of, 0..) |eo, i| {
            if (eo == null) continue;
            const o: u32 = @intCast(i);
            const ob = b.m.obj(o);
            if (!try b.mayRestore(o, ob.first_step, b.nnames[o] > 0)) continue; // (there: it would be written over)
            const r = ob.uncaptured orelse "";
            const seen: []const Noted = if (b.ext_names.get(o)) |l| l.items else &.{};
            const names: []const Noted = if (seen.len > 0) seen else &.{.{ .path = ob.original_path, .seq = 0 }};
            var placed = false;
            for (names) |name| {
                const p = name.path;
                const idx = b.ext_by_path.get(p) orelse {
                    try b.leaveObj(p, ob.first_step, .uncaptured, try std.fmt.allocPrint(b.a, "{s}; not put back from the package archive: no member of the kept .deb for this name", .{r}), o);
                    continue;
                };
                var st = Step{ .kind = .recreate, .path = p, .obj = o, .of = ob.first_seq, .step = ob.first_step, .late = true, .ext = idx };
                if (b.kept_at.get(p)) |x| {
                    st.kind = .replace;
                    st.displaces = x;
                    if (appData(b.m, x, p) != null) st.data = .last;
                } else if (b.cur.get(p)) |x| {
                    if (x != o or b.nnames[o] != 1 or names.len != 1) {
                        try b.leaveObj(p, ob.first_step, .uncaptured, try std.fmt.allocPrint(b.a, "{s}; not put back from the package archive: {s}", .{ r, if (x != o) "another object is at its path" else "it has other names" }), o);
                        continue;
                    }
                    st.kind = .restore;
                }
                if (!placed) b.where[o] = p;
                placed = true;
                try more.append(b.a, st);
            }
        }
        if (more.items.len == 0) return;
        std.mem.sort(Step, more.items, {}, byPath);
        var at: usize = b.steps.items.len;
        for (b.steps.items, 0..) |s, k| if (s.kind == .times) {
            at = k;
            break;
        };
        try b.steps.insertSlice(b.a, at, more.items);
    }

    /// i/a flags of each object as the session left it: its `final`
    /// state, else its last `setattr` (a crashed session), else its
    /// original's (0 for objects the session created).
    fn endFlags(b: *Builder) ![]u32 {
        const m = b.m;
        const f = try b.a.alloc(u32, m.objs.items.len);
        for (m.objs.items, f) |ob, *x| {
            x.* = if (ob.original) |orig| @intCast(Value.int(orig.get("flags")) orelse 0) else 0;
        }
        for (m.events) |*e| {
            if (e.eff != .setattr) continue;
            const o = e.obj orelse continue;
            if (Value.int(e.raw.get("flags_new"))) |n| f[o] = @intCast(n);
        }
        for (m.objs.items, f) |ob, *x| {
            if (ob.final) |fin| if (Value.int(fin.get("flags"))) |n| {
                x.* = @intCast(n);
            };
        }
        for (f) |*x| x.* &= FL_IA;
        return f;
    }

    /// Insert `unflag` steps before the first step that changes an object
    /// (or the entries of a directory) left immutable or append-only, and
    /// append `flag` steps for originals that had i/a.
    fn flagSteps(b: *Builder) !void {
        const m = b.m;
        const ends = try b.endFlags();
        const cleared = try b.a.alloc(bool, ends.len);
        @memset(cleared, false);
        var out: std.ArrayList(Step) = .empty;
        const Need = struct { o: u32, path: []const u8 };
        for (b.steps.items) |s| {
            var need: [6]?Need = @splat(null);
            switch (s.kind) {
                .restore => need[0] = .{ .o = s.obj, .path = s.path },
                .replace => need[0] = .{ .o = s.displaces.?, .path = s.path },
                .move => {
                    need[0] = .{ .o = s.obj, .path = s.from.? };
                    if (s.displaces) |x| need[1] = .{ .o = x, .path = s.path };
                },
                .exchange => {
                    need[0] = .{ .o = s.obj, .path = s.from.? };
                    if (s.other) |x| need[1] = .{ .o = x, .path = s.path };
                },
                .remove, .unlink, .times => need[0] = .{ .o = s.obj, .path = s.path },
                else => {},
            }
            // Directories whose entries change (a restored file's, through its
            // temp name): named as the session left them (a parent moved
            // during the rollback is not followed).
            const structural = switch (s.kind) {
                .recreate, .replace, .move, .exchange, .remove, .unlink => true,
                .restore => !std.mem.eql(u8, m.obj(s.obj).kind, "dir"),
                else => false,
            };
            if (structural) {
                var k: usize = 2;
                for ([_]?[]const u8{ s.path, s.from }) |pp| {
                    const p = pp orelse continue;
                    const d = std.fs.path.dirname(p) orelse continue;
                    if ((if (s.late) b.cur else m.names).get(d)) |o| if (std.mem.eql(u8, m.obj(o).kind, "dir")) {
                        need[k] = .{ .o = o, .path = d };
                        k += 1;
                    };
                }
            }
            for (need) |nn| {
                const n = nn orelse continue;
                if (ends[n.o] == 0 or cleared[n.o]) continue;
                cleared[n.o] = true;
                try out.append(b.a, .{ .kind = .unflag, .path = n.path, .obj = n.o, .flags = ends[n.o], .of = s.of, .step = s.step, .late = s.late, .refused = s.refused });
            }
            try out.append(b.a, s);
        }
        // Originals with i/a, where the rollback leaves them: files first,
        // then directories deepest first (an immutable directory takes no
        // entries).
        var files: std.ArrayList(Step) = .empty;
        var dirs: std.ArrayList(Step) = .empty;
        const seen = try b.a.alloc(bool, ends.len);
        @memset(seen, false);
        for (out.items) |s| {
            inline for (.{ "obj", "displaces", "other" }) |f| {
                const x: ?u32 = @field(s, f);
                if (x) |o| if (!seen[o]) {
                    seen[o] = true;
                    const ob = m.obj(o);
                    // A directory known only as a parent was not touched
                    // itself: its flags at the end are its original ones.
                    if (ob.origin == .pre and (ob.original != null or ob.parent_only)) {
                        const fl: u32 = if (ob.original) |orig| @as(u32, @intCast(Value.int(orig.get("flags")) orelse 0)) & FL_IA else ends[o];
                        const p = b.where[o];
                        const back = p != null and std.mem.eql(u8, p.?, ob.original_path);
                        if (fl != 0 and back) {
                            const st = Step{ .kind = .flag, .path = p.?, .obj = o, .flags = fl, .of = ob.first_seq, .step = ob.first_step, .late = true };
                            if (std.mem.eql(u8, ob.kind, "dir")) try dirs.append(b.a, st) else try files.append(b.a, st);
                        }
                    }
                };
            }
        }
        std.mem.sort(Step, files.items, {}, byPath);
        std.mem.sort(Step, dirs.items, {}, deepestFirst);
        try out.appendSlice(b.a, files.items);
        try out.appendSlice(b.a, dirs.items);
        b.steps = out;
    }

    fn refuseUnidentified(b: *Builder) void {
        for (b.steps.items) |*s| {
            inline for (.{ "obj", "displaces", "other" }) |f| {
                const x: ?u32 = @field(s, f);
                if (x) |o| if (b.m.obj(o).dev) |dev| if (b.m.deviceProblem(dev)) |why| {
                    s.refused = why;
                };
            }
        }
    }
};

fn related(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or model.isBeneath(a, b) or model.isBeneath(b, a);
}

fn byPath(_: void, x: Step, y: Step) bool {
    return std.mem.order(u8, x.path, y.path) == .lt;
}

fn deepestFirst(_: void, x: Step, y: Step) bool {
    const dx = std.mem.count(u8, x.path, "/");
    const dy = std.mem.count(u8, y.path, "/");
    if (dx != dy) return dx > dy;
    return std.mem.order(u8, x.path, y.path) == .lt;
}

/// The plan lives in the model's arena (freed by `Model.deinit`).
pub fn plan(m: *Model, opts: Options) Error!Plan {
    const stay = try eligible(m);
    // Each pass that finds a directory it must move back after all builds
    // the plan again without letting it stay (at most once per directory).
    while (true) {
        const r = try pass(m, stay, opts);
        if (r.unpin.len == 0) return r.plan;
        for (r.unpin) |o| stay[o] = false;
    }
}

/// Session-created directories that may stay at their name at the
/// session's end (docs/rollback.md -> The plan): not when in doubt
/// (identity never learned, no `final` events, part of an exchange), nor
/// one renamed over another object (that object is put back at the name).
/// At a name that is never restored it stays in any case (invariant 6).
fn eligible(m: *Model) ![]bool {
    const n = m.objs.items.len;
    const out = try m.alloc().alloc(bool, n);
    for (m.objs.items, 0..) |ob, i| out[i] = ob.origin == .created and std.mem.eql(u8, ob.kind, "dir") and ob.id != null and m.has_final;
    var it = m.names.iterator();
    while (it.next()) |x| if (pathclass.policy(pathclass.classify(x.key_ptr.*)).restore == .never) {
        const ob = m.obj(x.value_ptr.*);
        if (ob.origin == .created and std.mem.eql(u8, ob.kind, "dir")) out[x.value_ptr.*] = true;
    };
    for (m.events) |e| {
        if (e.eff != .rename) continue;
        if (Value.boolean(e.raw.get("exchange"))) {
            if (e.obj) |o| out[o] = false;
            if (e.to_obj) |o| out[o] = false;
        } else if (e.to_obj != null) {
            if (e.obj) |o| out[o] = false;
        }
    }
    return out;
}

const Pass = struct { plan: Plan, unpin: []const u32 };

fn pass(m: *Model, stay: []const bool, opts: Options) Error!Pass {
    const al = m.alloc();
    const n = m.objs.items.len;
    var b = Builder{
        .m = m,
        .a = al,
        .where = try al.alloc(?[]const u8, n),
        .nnames = try al.alloc(u32, n),
        .recreated = try al.alloc(bool, n),
        .stay = stay,
        .vname = try al.alloc(?[]const u8, n),
        .ppos = try al.alloc(?[]const u8, n),
    };
    @memset(b.where, null);
    @memset(b.nnames, 0);
    @memset(b.recreated, false);
    @memset(b.vname, null);
    @memset(b.ppos, null);
    // Package files from kept .debs (D24): a full rollback only (`--to`
    // goes back to a checkpoint, not to the package's version before the
    // session).
    if (opts.ext.len > 0 and m.range.after == null) {
        b.exts = opts.ext;
        b.ext_of = try al.alloc(?u32, n);
        b.not_pkg = try al.alloc(bool, n);
        @memset(b.ext_of, null);
        @memset(b.not_pkg, false);
        var by: std.StringHashMapUnmanaged(u32) = .empty;
        for (opts.ext, 0..) |x, k| try by.put(al, x.path, @intCast(k));
        b.ext_by_path = by;
        for (m.objs.items, 0..) |ob, k| {
            if (ob.origin != .pre or ob.uncaptured == null or !std.mem.eql(u8, ob.kind, "file")) continue;
            const orig = ob.original orelse continue;
            const idx = by.get(ob.original_path) orelse continue;
            const x = opts.ext[idx];
            const size_ok = if (Value.int(orig.get("size"))) |sz| sz == x.size else false;
            const mtime_ok = if (Value.str(orig.get("mtime"))) |mt| std.mem.eql(u8, mt, x.mtime) else false;
            if (size_ok and mtime_ok) b.ext_of[k] = idx else b.not_pkg[k] = true;
        }
    }
    // In byte order, so an object with several names starts with the same
    // `where` on every run (its original name wins anyway).
    var names: std.ArrayList([]const u8) = .empty;
    var it = m.names.keyIterator();
    while (it.next()) |k| try names.append(al, k.*);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt;
        }
    }.lt);
    for (names.items) |k| try b.set(k, m.names.get(k).?);
    var i = m.events.len;
    while (i > 0) {
        i -= 1;
        try b.event(&m.events[i]);
    }
    try b.restores();
    try b.times();
    try b.merge();
    try b.extSteps();
    try b.flagSteps();
    b.refuseUnidentified();
    for (m.inherited_held.items) |path| try b.leave(path, 0, .inherited, "");
    // `--to`: a state the checkpoint did not save is never guessed from an
    // earlier one; such a path is a conflict --force does not override.
    if (m.range.after != null) for (b.left.items) |l| {
        if (l.why != .uncaptured and l.why != .no_original) continue;
        const why = if (l.why == .no_original) "its state at the checkpoint was not recorded" else try std.fmt.allocPrint(al, "its state at the checkpoint was not saved: {s}", .{l.detail});
        try b.steps.append(al, .{ .kind = .keep, .path = l.path, .obj = l.obj.?, .of = m.obj(l.obj.?).first_seq, .step = l.step, .late = true, .refused = why });
    };
    // The first move back of each object no step restores.
    const content = try al.alloc(bool, n);
    @memset(content, false);
    for (b.steps.items) |s| switch (s.kind) {
        .restore, .replace, .recreate => content[s.obj] = true,
        else => {},
    };
    for (b.steps.items) |*s| {
        if (s.kind != .move or content[s.obj]) continue;
        content[s.obj] = true;
        s.moved_only = m.obj(s.obj).final != null;
    }
    // A plan can take several passes: the tables of one are gone after it.
    defer {
        b.cur.deinit(al);
        b.kids.deinit(al);
        b.fresh.deinit(al);
        names.deinit(al);
        al.free(b.nnames);
        al.free(content);
    }
    // Start paths of the pre-session objects some step puts back.
    const start = try al.alloc(?[]const u8, n);
    @memset(start, null);
    for (b.steps.items) |s| {
        if (s.kind == .times) continue; // verified on their own
        inline for (.{ "obj", "other" }) |f| {
            const x: ?u32 = @field(s, f);
            if (x) |o| if (m.obj(o).origin == .pre) {
                start[o] = b.where[o];
            };
        }
    }
    const stays = gone: for (b.left.items) |*l| {
        if (l.why != .uncaptured or model.isBeneath(l.path, "/proc") or model.isBeneath(l.path, "/sys")) continue;
        const o = l.obj orelse break true;
        if (b.where[o] != null and std.mem.startsWith(u8, l.detail, "inherited writable fd")) continue;
        if (b.ext_names.get(o)) |lost_names| for (lost_names.items) |x| {
            const p = try b.m.move_index.unmoved(b.a, b.m.moves.items, x.path, x.seq, &.{}, 0);
            if (b.cur.get(p) == o) continue;
            l.path = p; // this one is not back
            break :gone true;
        };
        const was = m.obj(o).original orelse break true;
        if (b.where[o] != null and m.obj(o).final == null and m.has_final and !m.obj(o).touched) continue; // (a name the log does not have)
        const now = (if (b.where[o] == null) null else m.obj(o).final) orelse break true; // gone, or not known
        for ([_][]const u8{ "mode", "uid", "gid" }) |f| if ((Value.int(was.get(f)) orelse -1) != (Value.int(now.get(f)) orelse -1)) break :gone true;
        if (!sameData(was, now)) break true;
    } else false;
    return .{ .plan = .{ .steps = b.steps.items, .left = b.left.items, .start = start, .ext = b.exts, .stays = stays }, .unpin = b.unpin.items };
}

// ------------------------------------------------------------------ text

/// What became of a step (checked against the host, or run).
pub const Status = struct {
    tag: Tag = .todo,
    /// conflict, skipped, failed: why.
    why: []const u8 = "",
    /// From a conflict that `--force` does not override.
    unforceable: bool = false,
    /// Runs with `--force` once the conflict it names is forced.
    follows: bool = false,
    /// Judged before the stop, on an object a process the session left
    /// running changed or holds open for writing (any verdict; for a
    /// conflict, one it may have caused): judged again from the finished
    /// log after the stop.
    provisional: bool = false,
    /// failed: at its sync, so not tried again in this run. What can be
    /// read back is no proof that it is on disk (invariant 1).
    unsynced: bool = false,
    /// failed: not tried, it waits for a related step that failed.
    waits: bool = false,
    /// Reported with any tag (e.g. a move back that carries changes made
    /// after the session).
    note: []const u8 = "",

    pub const Tag = enum { todo, done, conflict, ran, skipped, failed, forced };

    fn word(s: Status) []const u8 {
        return switch (s.tag) {
            .todo => "",
            .done => "already done",
            .conflict => "CONFLICT",
            .ran => "done",
            .skipped => "SKIPPED",
            .failed => "FAILED",
            .forced => "forced",
        };
    }
};

/// The plan as `rollback --dry-run` prints it: steps in execution order,
/// grouped by the session step that caused them; then what is left as it
/// is, and what rollback does not cover. `status` (one per step) adds what
/// the check against the host found or what running the step did.
pub fn render(gpa: std.mem.Allocator, m: *const Model, p: Plan, status: ?[]const Status) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const txid = Value.str(m.meta.get("txid")) orelse "?";
    try out.print(gpa, "rollback plan for {s}: {d} action{s}\n", .{ txid, p.steps.len, if (p.steps.len == 1) "" else "s" });
    try body(&out, gpa, m, p, status, &tz.Zone.utc);
    return out.toOwnedSlice(gpa);
}

/// The full plan without a header: every step, grouped by session step.
pub fn body(out: *std.ArrayList(u8), gpa: std.mem.Allocator, m: *const Model, p: Plan, status: ?[]const Status, zone: *const tz.Zone) !void {
    var last_step: ?u32 = null;
    var in_restores = false;
    for (p.steps, 0..) |s, idx| {
        if (s.late and !in_restores) {
            in_restores = true;
            try out.appendSlice(gpa, "then content and metadata:\n");
        }
        if (!in_restores and last_step != s.step) {
            last_step = s.step;
            const label = m.stepLabel(s.step);
            if (label.len > 0) {
                try out.print(gpa, "step {d}  ", .{s.step});
                try oneLine(out, gpa, label, 100);
                try out.append(gpa, '\n');
            } else try out.print(gpa, "step {d}\n", .{s.step});
        }
        try out.appendSlice(gpa, "  ");
        try stepLine(out, gpa, s);
        if (s.ext) |x| try out.print(gpa, "  (from the package archive: {s} {s})", .{ p.ext[x].pkg, p.ext[x].version });
        if (status) |st| try statusTag(out, gpa, st[idx]);
        try out.append(gpa, '\n');
    }
    try tail(out, gpa, m, p, false, zone);
    try fromArchive(out, gpa, p, status);
}

/// Package files a rollback put back from the kept .debs (D24): not an
/// exception, listed apart: the original's content was not recorded, the
/// file is the package's version with the original's metadata.
pub fn fromArchive(out: *std.ArrayList(u8), gpa: std.mem.Allocator, p: Plan, status: ?[]const Status) !void {
    // Put back (ran, forced), then still to do (a dry run, the early part).
    for ([_]bool{ true, false }) |done| {
        var header = true;
        for (p.steps, 0..) |s, i| {
            const x = s.ext orelse continue;
            const tag: Status.Tag = if (status) |st| st[i].tag else .todo;
            const is_done = tag == .ran or tag == .forced;
            if (is_done != done or (!done and tag != .todo)) continue;
            if (header) try out.appendSlice(gpa, if (done) "restored from the package archive (the original's content was not recorded; size and mtime matched the package's):\n" else "to be restored from the package archive (the original's content was not recorded; size and mtime match the package's):\n");
            header = false;
            try out.print(gpa, "  {s}  ({s} {s})\n", .{ s.path, p.ext[x].pkg, p.ext[x].version });
        }
    }
}

/// A step that puts a file back anew or restores it (a name it holds).
pub fn putsName(k: Kind) bool {
    return k == .recreate or k == .replace or k == .restore;
}

/// The names of files that had several before the session, indexed once
/// per plan (the binary's linkSource, siblingSource, linkNotes;
/// rollback.sh's JSB, JLS, JLF, JLG, OPN): one pass over the steps.
pub const LinkIndex = struct {
    /// Path -> the objects the plan unlinks it for: names the session
    /// added (dpkg's `.dpkg-tmp` backups), never a pre-session name.
    added: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// Object -> the steps that put one of its pre-session names back
    /// (recreate, replace, restore; the first step per path), in plan order.
    names: std.AutoHashMapUnmanaged(u32, std.ArrayList(usize)) = .empty,
    /// Object -> its names before the session (preNlink), for objects
    /// in `names`.
    pre: std.AutoHashMapUnmanaged(u32, u64) = .empty,

    pub fn build(a: std.mem.Allocator, m: *const model.Model, p: Plan) !LinkIndex {
        var li: LinkIndex = .{};
        for (p.steps) |st| if (st.kind == .unlink) {
            const g = try li.added.getOrPut(a, st.path);
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(a, st.obj);
        };
        for (p.steps, 0..) |st, k| {
            if (!putsName(st.kind) or li.isAdded(st.obj, st.path)) continue;
            const g = try li.names.getOrPut(a, st.obj);
            if (!g.found_existing) g.value_ptr.* = .empty;
            for (g.value_ptr.items) |j| {
                if (std.mem.eql(u8, p.steps[j].path, st.path)) break;
            } else try g.value_ptr.append(a, k);
        }
        var it = li.names.iterator();
        while (it.next()) |e| {
            const ob = m.objs.items[e.key_ptr.*];
            var n: u64 = 1;
            if (ob.original) |orig| if (orig.isObject()) {
                const nl: u64 = @intCast(@max(1, Value.int(orig.get("pre_nlink")) orelse Value.int(orig.get("nlink")) orelse 1));
                n = if (nl > ob.added_links) nl - ob.added_links else 1;
            };
            try li.pre.put(a, e.key_ptr.*, @max(n, e.value_ptr.items.len));
        }
        return li;
    }

    /// `path` is a name the session added to object o (the plan unlinks it).
    pub fn isAdded(li: *const LinkIndex, o: u32, path: []const u8) bool {
        const l = li.added.get(path) orelse return false;
        for (l.items) |x| if (x == o) return true;
        return false;
    }

    /// How many names object o had before the session: `nlink` when its
    /// original was recorded (`pre_nlink` for a file from a kept .deb),
    /// less the names the session had added to it by then (`added_links`:
    /// dpkg's `.dpkg-tmp` backup, made before the rename that records the
    /// original), never fewer than the pre-session names the plan puts back.
    pub fn preNlink(li: *const LinkIndex, o: u32) u64 {
        return li.pre.get(o) orelse 1;
    }

    /// Step i's object is a file with several names before the session,
    /// no immutable or append-only flag (`link` refuses those), and step
    /// i puts one of them back anew: the other steps putting its names
    /// back (in plan order), else none.
    pub fn others(li: *const LinkIndex, m: *const model.Model, p: Plan, i: usize) []const usize {
        const s = p.steps[i];
        if (!putsName(s.kind)) return &.{};
        const ob = m.objs.items[s.obj];
        if (!std.mem.eql(u8, ob.kind, "file")) return &.{};
        const orig = ob.original orelse return &.{};
        if (!orig.isObject()) return &.{};
        if (@as(u32, @intCast(Value.int(orig.get("flags")) orelse 0)) & FL_IA != 0) return &.{};
        if (li.preNlink(s.obj) < 2) return &.{};
        const l = li.names.get(s.obj) orelse return &.{};
        for (l.items) |j| if (j == i) return l.items;
        return &.{};
    }

    /// The first step that puts back a name of step i's object, when the
    /// object has several (`others`).
    pub fn first(li: *const LinkIndex, m: *const model.Model, p: Plan, i: usize) ?usize {
        const l = li.others(m, p, i);
        return if (l.len > 0) l[0] else null;
    }
};

/// Files that had several names before the session whose names are not
/// one inode now as before (`exec.Run.linkNotes`): not an exception, the
/// content and metadata are back; listed apart.
pub fn linkNotes(out: *std.ArrayList(u8), gpa: std.mem.Allocator, notes: anytype) !void {
    if (notes.len == 0) return;
    try out.appendSlice(gpa, "names of one file before the session, not all one file now (content and metadata are back):\n");
    for (notes) |n| {
        try out.appendSlice(gpa, "  ");
        for (n.names, 0..) |x, k| try out.print(gpa, "{s}{s}", .{ if (k > 0) ", " else "", x });
        try out.print(gpa, ": {d} names before the session, {d} now", .{ n.nlink_before, n.nlink_now });
        if (n.separate.len > 0) {
            try out.appendSlice(gpa, "; separate copies (a hard link could not be made): ");
            for (n.separate, 0..) |x, k| try out.print(gpa, "{s}{s}", .{ if (k > 0) ", " else "", x });
        }
        const known = n.names.len + n.separate.len;
        if (n.nlink_before > n.nlink_now and n.nlink_before > known)
            try out.print(gpa, "; {d} name{s} the log never mentions: not linked, not proven", .{ n.nlink_before - known, if (n.nlink_before - known == 1) "" else "s" });
        try out.append(gpa, '\n');
    }
}

/// The default report: only steps that conflict, were forced, skipped or
/// failed, steps with a note (a move back carrying changes made after the
/// session), and directories whose times are kept, then what the rollback leaves although the user may expect it
/// back (originals not saved, unidentified objects) and what it does not
/// cover. Paths left by design (logs, caches, ...) only in `body`.
pub fn problems(out: *std.ArrayList(u8), gpa: std.mem.Allocator, m: *const Model, p: Plan, status: []const Status, zone: *const tz.Zone) !void {
    for (p.steps, status) |s, x| {
        if (x.note.len == 0) switch (x.tag) {
            .conflict, .forced, .skipped, .failed => {},
            // Directory times not put back (changed after the session).
            .done => if (s.kind != .times or x.why.len == 0) continue,
            else => continue,
        };
        try out.appendSlice(gpa, "  ");
        try stepLine(out, gpa, s);
        try statusTag(out, gpa, x);
        try out.append(gpa, '\n');
    }
    try tail(out, gpa, m, p, true, zone);
    try fromArchive(out, gpa, p, status);
}

/// An event timestamp (ISO, UTC) as local time with seconds.
pub fn localTs(buf: []u8, zone: *const tz.Zone, ts: []const u8) []const u8 {
    const ms = vmodel.parseTsMs(ts) orelse return ts;
    return tz.format(buf, zone, @divFloor(ms, 1000), true);
}

/// "i", "a" or "ia" for flag bits.
pub fn flagLetters(f: u32) []const u8 {
    if (f & FL_IA == FL_IA) return "ia";
    if (f & FL_IMMUTABLE != 0) return "i";
    return "a";
}

/// One step, without indentation or status: "replace   /etc/x  (...)".
pub fn stepLine(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: Step) !void {
    switch (s.kind) {
        .unflag, .flag => {
            const w = try std.fmt.allocPrint(gpa, "{s} +{s}", .{ s.kind.word(), flagLetters(s.flags) });
            defer gpa.free(w);
            try out.print(gpa, "{s: <9} ", .{w});
        },
        else => try out.print(gpa, "{s: <9} ", .{s.kind.word()}),
    }
    switch (s.kind) {
        .move => try out.print(gpa, "{s} -> {s}", .{ s.from.?, s.path }),
        .exchange => try out.print(gpa, "{s} <-> {s}", .{ s.path, s.from.? }),
        else => try out.appendSlice(gpa, s.path),
    }
    switch (s.kind) {
        .replace => try out.appendSlice(gpa, "  (original back, the session's file goes)"),
        .recreate => try out.appendSlice(gpa, "  (removed in the session)"),
        .remove => try out.appendSlice(gpa, "  (new in the session)"),
        .unlink => try out.appendSlice(gpa, "  (link added in the session)"),
        .restore => try out.print(gpa, "  (changed in step {d})", .{s.step}),
        .move => if (s.displaces != null) try out.appendSlice(gpa, "  (over the session's file)"),
        .unflag => try out.appendSlice(gpa, "  (so it can be changed)"),
        .flag => try out.appendSlice(gpa, "  (as before the session)"),
        .times => try out.print(gpa, "  (changed in step {d})", .{s.step}),
        .exchange, .keep => {},
    }
    if (s.held) try out.appendSlice(gpa, "  (saved while held open for writing: may contain part of a write)");
    if (s.refused) |r| try out.print(gpa, "  REFUSED: {s}", .{r});
}

/// "  [CONFLICT: why]" and the like; nothing for a step still to do.
pub fn statusTag(out: *std.ArrayList(u8), gpa: std.mem.Allocator, x: Status) !void {
    if (x.tag != .todo) {
        try out.print(gpa, "  [{s}", .{x.word()});
        if (x.unforceable and !x.follows and (x.tag == .conflict or x.tag == .skipped)) try out.appendSlice(gpa, ", cannot be forced");
        if (x.why.len > 0) try out.print(gpa, ": {s}", .{x.why});
        try out.append(gpa, ']');
    }
    if (x.note.len > 0) try out.print(gpa, "  ({s})", .{x.note});
    if (x.provisional) try out.appendSlice(gpa, "  (" ++ provisional_text ++ ")");
}

pub const provisional_text = "provisional: a process the session left running changed it or holds it open for writing; judged again after it is stopped";

pub const data_why = "application data that the session moved here is at this path";

/// If object `o` at `path` is application data (invariant 6), its name in the
/// application's directory: where the path does not say what it is, the
/// object's own property does (`Obj.data`).
fn appData(m: *const Model, o: u32, path: []const u8) ?[]const u8 {
    if (pathclass.isKnown(path)) return if (pathclass.classify(path) == .app_data) path else null;
    return m.obj(o).data;
}

/// Per step: whether it removes what may be the last copy of application
/// data (invariant 6), or puts other content over it: a file with the name
/// of a file of it the session deleted; a directory (removed) with the name
/// of a deleted one only as part of such a copy, with one of those files
/// beneath a directory above it (not `/`). The name: the step's, or the one
/// the session left the file under; not where that path, or the one the file
/// had before the session, says what it is (`pathclass.isKnown`). Every step of such a file is one, its move
/// back too: else the copy would lose its name. And what the session made in a
/// directory of its own that directly holds one, or data that no step takes.
/// And (invariant 3) what may be the only copy of a file over 1 MiB (of small ones
/// many have the same size) that was not saved and is gone or rewritten: a file of its
/// size, or with its name and an ending that packs or puts aside, or, the size unknown,
/// with its name. Per such step: why it does not run.
pub fn lastCopies(a: std.mem.Allocator, m: *const Model, steps: []const Step) ![]const ?[]const u8 {
    const why = try a.alloc(?[]const u8, steps.len);
    @memset(why, null);
    const out = try a.alloc(bool, steps.len);
    @memset(out, false);
    var deleted = [2]std.StringHashMapUnmanaged(void){ .empty, .empty }; // files, directories
    const ends = try model.endPaths(a, m);
    for (m.objs.items, ends, 0..) |o, end, i| if (end == null and appData(m, @intCast(i), o.original_path) != null)
        try deleted[@intFromBool(std.mem.eql(u8, o.kind, "dir"))].put(a, std.fs.path.basename(o.original_path), {});
    var around: std.StringHashMapUnmanaged(void) = .empty;
    var held: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var going: std.StringHashMapUnmanaged(void) = .empty;
    for (steps) |s| if (s.kind == .unlink) try going.put(a, s.path, {});
    // Beside application data the plan leaves, too.
    var homes: std.StringHashMapUnmanaged(void) = .empty;
    var it = m.names.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        const o = m.obj(kv.value_ptr.*);
        if (pathclass.isKnown(p) or o.data == null or o.wrote) continue;
        var up = model.parentOf(p);
        if (!std.mem.eql(u8, o.kind, "dir") and !going.contains(p)) try homes.put(a, up.?, {});
        if (deleted[1].count() > 0) while (up) |d| : (up = model.parentOf(d)) if (d.len > 1) try around.put(a, d, {});
    }
    for (deleted, 0..) |names, dirs| for (steps, out) |s, *x| {
        const at = s.displaces orelse s.obj;
        const there = m.obj(at);
        // A file from before the session that it did not write to holds no copy.
        if (there.origin == .pre and !there.written) continue;
        switch (s.kind) {
            .remove, .unlink => {},
            .restore, .replace, .move => if (dirs == 1 or (s.kind == .move and s.displaces == null) or sameContent(m.obj(s.obj).original, there.final)) continue,
            else => continue,
        }
        if (@intFromBool(std.mem.eql(u8, there.kind, "dir")) != dirs or m.range.after == null and there.origin == .pre and pathclass.isKnown(there.original_path)) continue;
        for ([_]?[]const u8{ s.path, ends[at] }) |name| {
            const p = name orelse continue;
            if (!names.contains(std.fs.path.basename(p)) or pathclass.isKnown(p)) continue;
            var up = model.parentOf(p);
            while (up) |d| : (up = model.parentOf(d)) if (d.len > 1) {
                if (dirs == 0) try around.put(a, d, {}) else x.* = x.* or around.contains(d);
            };
            if (dirs == 0) try held.put(a, at, {});
            if (dirs == 0) try homes.put(a, model.parentOf(p).?, {});
        }
    };
    for (steps, out) |s, *x| {
        x.* = x.* or held.contains(s.displaces orelse s.obj) or held.contains(s.obj) or held.contains(s.other orelse s.obj);
        var up = if (homes.count() > 0 and m.obj(s.displaces orelse s.obj).origin == .created and !pathclass.isKnown(s.path)) model.parentOf(s.path) else null;
        while (up) |d| : (up = model.parentOf(d)) x.* = x.* or homes.contains(d) and if (m.names.get(d)) |h| m.obj(h).made or m.obj(h).origin == .created else false;
    }
    for (out, why) |x, *w| if (x) {
        w.* = "the session deleted application data that has no copy: this may be the only one, or a part of it";
    };
    for (m.objs.items, ends, 0..) |o, end, i| {
        const was = o.original orelse continue;
        const size = Value.int(was.get("size")) orelse 0;
        if (o.origin != .pre or o.uncaptured == null or !std.mem.eql(u8, o.kind, "file") or size <= 1 << 20) continue;
        if (end != null and if (o.final) |now| sameData(was, now) else !o.touched) continue;
        // Content that comes back from a kept .deb is not lost.
        if (for (steps) |s| {
            if (s.ext != null and s.obj == i) break true;
        } else false) continue;
        const name = std.fs.path.basename(o.original_path);
        for (steps, why) |s, *w| {
            const f = m.obj(s.displaces orelse s.obj);
            if (w.* != null or s.kind != .remove and s.displaces == null and (s.kind != .restore or !f.written or sameContent(f.original, f.final)) or (s.displaces orelse s.obj) == i or !std.mem.eql(u8, f.kind, "file")) continue;
            const base = std.fs.path.basename(s.path);
            const ending = if (std.mem.startsWith(u8, base, name)) base[name.len..] else "-";
            var may = if (f.final) |x| Value.int(x.get("size")) == size else s.kind == .remove and ending.len == 0;
            for ([_][]const u8{ ".gz", ".bz2", ".xz", ".zst", ".lz4", ".zip", ".old", ".bak", ".orig", "~" }) |e| may = may or std.mem.eql(u8, ending, e);
            if (may) w.* = try std.fmt.allocPrint(a, "this may be the only copy of {s}, a file that could not be saved; --skip-conflicts keeps it", .{o.original_path});
        }
    }
    return why;
}

/// Size and mtime are the same: the content counts as unchanged.
fn sameData(x: Value, y: Value) bool {
    return (Value.int(x.get("size")) orelse -1) == (Value.int(y.get("size")) orelse -1) and std.mem.eql(u8, Value.str(x.get("mtime")) orelse "", Value.str(y.get("mtime")) orelse "");
}

/// A file's bytes, or where a link points.
fn sameContent(x: ?Value, y: ?Value) bool {
    for ([_][]const u8{ "sha256", "link" }) |k| if (Value.str((x orelse return false).get(k))) |v|
        return std.mem.eql(u8, v, Value.str((y orelse return false).get(k)) orelse return false);
    return false;
}

/// How many paths in the app-data directory `dir` are left as they are.
fn leftBeneath(p: Plan, dir: []const u8) usize {
    var n: usize = 0;
    for (p.left) |l| n += @intFromBool(l.why == .class and (model.isBeneath(l.path, dir) or std.mem.eql(u8, l.path, dir)));
    return n;
}

/// `app_data`: [{dir, paths}].
pub fn writeAppData(w: *json.W, p: Plan) !void {
    try w.key("app_data");
    try w.beginArray();
    for (pathclass.app_data_dirs) |d| if (leftBeneath(p, d) > 0) {
        try w.beginObject();
        try w.fieldStr("dir", d);
        try w.fieldInt("paths", leftBeneath(p, d));
        try w.endObject();
    };
    try w.endArray();
}

/// What is left as it is, not covered, log anomalies, crashed session.
/// `brief`: only left paths a user may expect back.
pub fn tail(out: *std.ArrayList(u8), gpa: std.mem.Allocator, m: *const Model, p: Plan, brief: bool, zone: *const tz.Zone) !void {
    var header = true;
    for (p.left) |l| {
        if (brief and (l.why == .class or l.why == .state_dir)) continue;
        // `--to` refuses these as steps.
        if (m.range.after != null and (l.why == .uncaptured or l.why == .no_original)) continue;
        if (header) try out.appendSlice(gpa, "left as they are:\n");
        header = false;
        {
            switch (l.why) {
                .class => try out.print(gpa, "  {s}  ({s}, never restored)\n", .{ l.path, l.detail }),
                .state_dir => try out.print(gpa, "  {s}  (Hostgraph's state dir)\n", .{l.path}),
                .uncaptured => try out.print(gpa, "  {s}  (original not saved: {s})\n", .{ l.path, l.detail }),
                .no_original => try out.print(gpa, "  {s}  (original state not recorded)\n", .{l.path}),
                .unidentified => try out.print(gpa, "  {s}  (created in the session, identity unknown: {s})\n", .{ l.path, l.detail }),
                .inherited => try out.print(gpa, "  {s}  (open for writing since before the session, never restored)\n", .{l.path}),
                .not_package => try out.print(gpa, "  {s}  (the original was not the package's version; not restored: {s}, and its size or mtime differ from the kept .deb's)\n", .{ l.path, l.detail }),
            }
        }
    }
    for (pathclass.app_data_dirs) |d| if (leftBeneath(p, d) > 0) {
        if (header) try out.appendSlice(gpa, "left as they are:\n");
        header = false;
        try out.print(gpa, "  {s}  (app-data, never restored: {d} path{s} made, changed or deleted in the session)\n", .{ d, leftBeneath(p, d), if (leftBeneath(p, d) == 1) "" else "s" });
    };
    var covered = true;
    for (m.notes.items) |n| if (n.kind == .not_covered) {
        if (covered) try out.appendSlice(gpa, "not covered:\n");
        covered = false;
        try out.print(gpa, "  step {d}  {s}", .{ n.step, n.text });
        if (n.path) |x| try out.print(gpa, " ({s})", .{x});
        try out.append(gpa, '\n');
    };
    var outside = true;
    for (m.notes.items) |n| if (n.kind == .outside) {
        if (outside) try out.appendSlice(gpa, "changed outside the session, left as it is:\n");
        outside = false;
        try out.print(gpa, "  {s}  ({s})\n", .{ n.path orelse "-", n.text });
    };
    var anomalies = true;
    for (m.notes.items) |n| if (n.kind == .anomaly) {
        if (anomalies) try out.appendSlice(gpa, "log anomalies:\n");
        anomalies = false;
        try out.print(gpa, "  seq {d}  {s}: {s}\n", .{ n.seq, n.path orelse "-", n.text });
    };
    if (m.data_version < 2) try out.appendSlice(gpa, "recorded without directory times (rollback_data 1): directories whose entries changed keep the time of the rollback\n");
    var tb: [64]u8 = undefined;
    if (!m.has_final) if (m.end_note) |n| {
        try out.print(gpa, "the session did not end cleanly (no final events): its end is {s}; changes after it are conflicts\n", .{n});
    } else try out.print(gpa, "the session did not end cleanly (no final events): changes from seq {d} ({s}) on are conflicts (ctime, judged once before the first change)\n", .{ m.last_seq, localTs(&tb, zone, m.last_ts) });
    if (m.snap_note) |n| try out.print(gpa, "{s}\n", .{n});
    if (!m.has_final) if (m.endstate_note) |n| try out.print(gpa, "{s}\n", .{n});
}

/// What every rollback leaves different from before the session, printed
/// by `rollback --dry-run` (docs/rollback.md -> Limits). Per-path limits
/// (left as they are, not covered, held files, kept directory times) are
/// in the plan itself.
pub const limits_text =
    \\limits: what a step puts back is a new inode (inode number and ctime change; a
    \\  hard link whose other name is elsewhere or changed too comes back as a copy);
    \\  directory times only for directories unchanged since the session; running
    \\  processes keep the old files open; writes through fds open since before the
    \\  session, or through mmap after close, were not recorded (docs/rollback.md)
    \\
;

/// `s` on one line: line breaks as "; ", other control characters as
/// "?", cut at `max` bytes with "...".
fn oneLine(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8, max: usize) !void {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (n >= max) return out.appendSlice(gpa, "...");
        const c = s[i];
        if (c == '\n') {
            if (i + 1 < s.len) try out.appendSlice(gpa, "; ");
            n += 2;
        } else if (c < 0x20 or c == 0x7f) {
            try out.append(gpa, '?');
            n += 1;
        } else {
            try out.append(gpa, c);
            n += 1;
        }
    }
}

// ------------------------------------------------------------------ tests

const TestLog = model.TestLog;

fn goalLog(a: std.mem.Allocator) ![]const u8 {
    // The 2a Goal session in /e:
    //   step 1  sed -i s/80/8080/ site.conf
    //   step 3  mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
    //   step 4  setfacl -m u:nobody:r key.pem; chattr +i site.conf; rm legacy.conf
    var l = TestLog{ .a = a };
    try l.ev(1, "\"op\":\"step\",\"path\":null,\"line\":\"sed -i s/80/8080/ site.conf\",\"before\":null,\"after\":null");
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/sedX1\",\"flags\":194,\"before\":null,\"after\":null"); // 1
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/sedX1\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(10, "file")}));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/sedX1\",\"to\":\"/e/site.conf\",\"id\":{s},\"prior\":1,\"to_before\":{s},\"to_id\":{s},\"before\":null,\"after\":null", .{ try l.id(10, "file"), try l.before(1, "file", "s0"), try l.id(1, "file") }));
    try l.ev(2, "\"op\":\"checkpoint\",\"path\":null,\"n\":1,\"label\":\"port changed\",\"before\":null,\"after\":null");
    try l.ev(3, "\"op\":\"step\",\"path\":null,\"line\":\"mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/\",\"before\":null,\"after\":null");
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/conf.d\",\"to\":\"/e/conf.d.old\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(2, "dir"), try l.before(2, "dir", "") }));
    try l.ev(3, "\"op\":\"mkdir\",\"path\":\"/e/conf.d\",\"before\":null,\"after\":null"); // 7
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/conf.d\",\"id\":{s},\"of\":7,\"before\":null,\"after\":null", .{try l.id(11, "dir")}));
    try l.ev(3, "\"op\":\"create\",\"path\":\"/e/conf.d/a.conf\",\"flags\":193,\"before\":null,\"after\":null"); // 9
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/conf.d/a.conf\",\"id\":{s},\"of\":9,\"before\":null,\"after\":null", .{try l.id(12, "file")}));
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"chmod\",\"path\":\"/e/conf.d/a.conf\",\"id\":{s},\"new_mode\":420,\"prior\":9,\"before\":null,\"after\":null", .{try l.id(12, "file")}));
    try l.ev(4, "\"op\":\"step\",\"path\":null,\"line\":\"setfacl -m u:nobody:r key.pem; chattr +i site.conf; rm legacy.conf\",\"before\":null,\"after\":null");
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"setxattr\",\"path\":\"/e/key.pem\",\"id\":{s},\"xattr\":\"system.posix_acl_access\",\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "k0") }));
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"setattr\",\"path\":\"/e/site.conf\",\"id\":{s},\"flags_before\":0,\"flags_new\":16,\"prior\":1,\"before\":null,\"after\":null", .{try l.id(10, "file")}));
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/legacy.conf\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(4, "file"), try l.before(4, "file", "l0") }));
    // Logs and caches: changed and created, never restored.
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/var/log/demo.log\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(5, "file"), try l.before(5, "file", "g0") }));
    try l.ev(4, "\"op\":\"create\",\"path\":\"/var/cache/demo/new.bin\",\"flags\":577,\"before\":null,\"after\":null"); // 17
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/var/cache/demo/new.bin\",\"id\":{s},\"of\":17,\"before\":null,\"after\":null", .{try l.id(13, "file")}));
    const finals = [_]struct { p: []const u8, n: u32, k: []const u8 }{
        .{ .p = "/e/conf.d", .n = 11, .k = "dir" },
        .{ .p = "/e/conf.d.old", .n = 2, .k = "dir" },
        .{ .p = "/e/conf.d/a.conf", .n = 12, .k = "file" },
        .{ .p = "/e/key.pem", .n = 3, .k = "file" },
        .{ .p = "/e/site.conf", .n = 10, .k = "file" },
        .{ .p = "/var/log/demo.log", .n = 5, .k = "file" },
        .{ .p = "/var/cache/demo/new.bin", .n = 13, .k = "file" },
    };
    for (finals) |f| try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"{s}\",\"id\":{s},\"state\":{{\"kind\":\"{s}\"}},\"before\":null,\"after\":null", .{ f.p, try l.id(f.n, f.k), f.k }));
    for ([_][]const u8{ "/e/legacy.conf", "/e/sedX1" }) |p| try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"{s}\",\"state\":null,\"before\":null,\"after\":null", .{p}));
    return l.buf.items;
}

test "plan: the Goal session" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const m = try model.load(t.allocator, model.test_meta, try goalLog(arena.allocator()));
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\rollback plan for 20261210T091502.114Z-a1b2c3: 7 actions
        \\step 4  setfacl -m u:nobody:r key.pem; chattr +i site.conf; rm legacy.conf
        \\  recreate  /e/legacy.conf  (removed in the session)
        \\step 3  mv conf.d conf.d.old && mkdir conf.d && cp -p conf.d.old/a.conf conf.d/
        \\  remove    /e/conf.d/a.conf  (new in the session)
        \\  remove    /e/conf.d  (new in the session)
        \\  move back /e/conf.d.old -> /e/conf.d
        \\step 1  sed -i s/80/8080/ site.conf
        \\  clear +i  /e/site.conf  (so it can be changed)
        \\  replace   /e/site.conf  (original back, the session's file goes)
        \\then content and metadata:
        \\  restore   /e/key.pem  (changed in step 4)
        \\left as they are:
        \\  /var/cache/demo/new.bin  (cache, never restored)
        \\  /var/log/demo.log  (log, never restored)
        \\
    , txt);
    // The replace puts site.conf's original (object 0 in first-seen order
    // is the sed temp file) back over the session's file.
    const r = p.steps[5];
    try t.expect(p.steps[4].kind == .unflag and p.steps[4].obj == r.displaces.? and p.steps[4].flags == FL_IMMUTABLE);
    try t.expect(r.kind == .replace and m.obj(r.obj).origin == .pre and m.obj(r.displaces.?).origin == .created);
}

test "plan: unlink then create at the same path is one replace" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/f\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "f0") }));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/f\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/f\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    // A created file moved around: removed where it ends up, no moves.
    try l.ev(2, "\"op\":\"create\",\"path\":\"/e/t\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/t\",\"id\":{s},\"of\":3,\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/t\",\"to\":\"/e/u\",\"id\":{s},\"prior\":3,\"to_before\":null,\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    try t.expectEqual(@as(usize, 2), p.steps.len);
    try t.expect(p.steps[0].kind == .remove and std.mem.eql(u8, p.steps[0].path, "/e/u"));
    try t.expect(p.steps[1].kind == .replace and std.mem.eql(u8, p.steps[1].path, "/e/f") and p.steps[1].displaces != null);
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expect(std.mem.find(u8, txt, "did not end cleanly") != null);
}

test "plan: an object with two names in the log is restored under both" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f and f2 are one inode: `echo b >> f`, then `sed -i ... f2` (a new
    // file renamed over f2). f2 gets the original back anew; f, still
    // the original inode with the session's write, gets its own restore.
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/f\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "f0") }));
    try l.ev(2, "\"op\":\"create\",\"path\":\"/e/sedX\",\"flags\":194,\"before\":null,\"after\":null");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/sedX\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/sedX\",\"to\":\"/e/f2\",\"id\":{s},\"prior\":1,\"to_id\":{s},\"to_prior\":0,\"before\":null,\"after\":null", .{ try l.id(2, "file"), try l.id(1, "file") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqual(@as(usize, 2), p.steps.len);
    try t.expect(p.steps[0].kind == .replace and std.mem.eql(u8, p.steps[0].path, "/e/f2"));
    try t.expect(p.steps[1].kind == .restore and std.mem.eql(u8, p.steps[1].path, "/e/f"));
    try t.expectEqual(p.steps[0].obj, p.steps[1].obj);
    // Verified at its original name.
    try t.expectEqualStrings("/e/f", p.start[p.steps[1].obj].?);
}

test "plan: a file first touched after its directory moved into a cache tree is an /e file" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `mv /e/app /var/cache/app; echo y >> /var/cache/app/x`: x is judged
    // by its name before the move (system), not by where it was first seen.
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/app\",\"to\":\"/var/cache/app\",\"id\":{s},\"before\":{s},\"to_before\":null,\"after\":null", .{ try l.id(1, "dir"), try l.before(1, "dir", "") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/var/cache/app/x\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "x0") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    try t.expectEqual(@as(usize, 2), p.steps.len);
    try t.expect(p.steps[0].kind == .move and std.mem.eql(u8, p.steps[0].path, "/e/app"));
    try t.expect(p.steps[1].kind == .restore and std.mem.eql(u8, p.steps[1].path, "/e/app/x"));
    try t.expectEqualStrings("/e/app/x", m.obj(p.steps[1].obj).original_path);
}

fn stepsText(t: anytype, m: *Model, p: Plan) ![]u8 {
    _ = t;
    var out: std.ArrayList(u8) = .empty;
    for (p.steps) |s| {
        try stepLine(&out, std.testing.allocator, s);
        try out.append(std.testing.allocator, '\n');
    }
    _ = m;
    return out.toOwnedSlice(std.testing.allocator);
}

test "plan: dpkg's status rotation (link to -old, rename -new over it)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // unlink status-old (X); link status status-old (A); create status-new
    // (N); rename status-new -> status (to_before: A's original, which the
    // link did not save). A's original comes from the rename; status gets
    // it back over N, status-old is X again.
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/status-old\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "x0") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"link\",\"path\":\"/e/status-old\",\"id\":{s},\"target\":\"/e/status\",\"prior\":0,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/status-new\",\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/status-new\",\"id\":{s},\"of\":2,\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/status-new\",\"to\":\"/e/status\",\"id\":{s},\"prior\":2,\"to_before\":{s},\"to_id\":{s},\"before\":null,\"after\":null", .{ try l.id(3, "file"), try l.before(2, "file", "a0"), try l.id(2, "file") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try stepsText(t, m, p);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\replace   /e/status  (original back, the session's file goes)
        \\unlink    /e/status-old  (link added in the session)
        \\recreate  /e/status-old  (removed in the session)
        \\
    , txt);
    try t.expectEqual(@as(usize, 0), p.left.len);
}

test "plan: debconf's rotation (x -> x-old, x-new -> x): the original moves back over the session's file" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // write c (A); create c.new (N); rename c -> c.old over C (pre); rename
    // c.new -> c (c was empty); write c (N). Back: A from c.old over N at
    // c, C recreated at c.old, A's content restored.
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/c\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "a0") }));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/c.new\",\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/c.new\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/c\",\"to\":\"/e/c.old\",\"id\":{s},\"prior\":0,\"to_before\":{s},\"to_id\":{s},\"before\":null,\"after\":null", .{ try l.id(1, "file"), try l.before(3, "file", "c0"), try l.id(3, "file") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/c.new\",\"to\":\"/e/c\",\"id\":{s},\"prior\":1,\"to_prior\":0,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/c\",\"id\":{s},\"prior\":0,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try stepsText(t, m, p);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\move back /e/c.old -> /e/c  (over the session's file)
        \\recreate  /e/c.old  (removed in the session)
        \\restore   /e/c  (changed in step 1)
        \\
    , txt);
}

test "plan: a file created after its directory moved into a cache tree is removed" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `mv /e/app /var/cache/app; echo n > /var/cache/app/new`: rollback
    // moves app back to /e, so new would be left in /e/app; it is removed.
    // A file created in /var/cache itself is left.
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/app\",\"to\":\"/var/cache/app\",\"id\":{s},\"before\":{s},\"to_before\":null,\"after\":null", .{ try l.id(1, "dir"), try l.before(1, "dir", "") }));
    try l.ev(2, "\"op\":\"create\",\"path\":\"/var/cache/app/new\",\"before\":null,\"after\":null");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/var/cache/app/new\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(3, "\"op\":\"create\",\"path\":\"/var/cache/other\",\"before\":null,\"after\":null");
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/var/cache/other\",\"id\":{s},\"of\":3,\"before\":null,\"after\":null", .{try l.id(3, "file")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    try t.expectEqual(@as(usize, 2), p.steps.len);
    try t.expect(p.steps[0].kind == .remove and std.mem.eql(u8, p.steps[0].path, "/var/cache/app/new"));
    try t.expect(p.steps[1].kind == .move and std.mem.eql(u8, p.steps[1].path, "/e/app"));
}

test "plan: pre-session file moved into a new directory that is renamed" {
    // mkdir n; mv f n/f; mv n m  -> move m/f back to f, move m back to n,
    // remove n. The new directory is moved back so f's path is right.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, "\"op\":\"mkdir\",\"path\":\"/e/n\",\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/n\",\"id\":{s},\"of\":0,\"before\":null,\"after\":null", .{try l.id(1, "dir")}));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/f\",\"to\":\"/e/n/f\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "f0") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/n\",\"to\":\"/e/m\",\"id\":{s},\"prior\":0,\"to_before\":null,\"before\":null,\"after\":null", .{try l.id(1, "dir")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\rollback plan for 20261210T091502.114Z-a1b2c3: 3 actions
        \\step 1
        \\  move back /e/m -> /e/n
        \\  move back /e/n/f -> /e/f
        \\  remove    /e/n  (new in the session)
        \\the session did not end cleanly (no final events): changes from seq 3 (2026-12-10 09:15:03 UTC) on are conflicts (ctime, judged once before the first change)
        \\
    , txt);
}

/// `final` events: path, object number, kind ("" for absent).
fn finalEvs(l: *TestLog, fs: []const [3][]const u8) !void {
    for (fs) |f| {
        if (f[2].len == 0) {
            try l.ev(0, try std.fmt.allocPrint(l.a, "\"op\":\"final\",\"path\":\"{s}\",\"state\":null,\"before\":null,\"after\":null", .{f[0]}));
            continue;
        }
        const n = try std.fmt.parseInt(u32, f[1], 10);
        try l.ev(0, try std.fmt.allocPrint(l.a, "\"op\":\"final\",\"path\":\"{s}\",\"id\":{s},\"state\":{{\"kind\":\"{s}\"}},\"before\":null,\"after\":null", .{ f[0], try l.id(n, f[2]), f[2] }));
    }
}

/// mkdir P and its identity (object n).
fn mkdirEv(l: *TestLog, step: u32, p: []const u8, n: u32) !void {
    const seq = l.seq;
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"mkdir\",\"path\":\"{s}\",\"before\":null,\"after\":null", .{p}));
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"identity\",\"path\":\"{s}\",\"id\":{s},\"of\":{d},\"before\":null,\"after\":null", .{ p, try l.id(n, "dir"), seq }));
}

fn createEv(l: *TestLog, step: u32, p: []const u8, n: u32) !void {
    const seq = l.seq;
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"create\",\"path\":\"{s}\",\"before\":null,\"after\":null", .{p}));
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"identity\",\"path\":\"{s}\",\"id\":{s},\"of\":{d},\"before\":null,\"after\":null", .{ p, try l.id(n, "file"), seq }));
}

/// rename of an object the session created (object n).
fn renameNew(l: *TestLog, step: u32, from: []const u8, to: []const u8, n: u32, kind: []const u8) !void {
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"{s}\",\"id\":{s},\"prior\":0,\"to_before\":null,\"before\":null,\"after\":null", .{ from, to, try l.id(n, kind) }));
}

/// rename of a pre-session object (object n, first touch).
fn renamePre(l: *TestLog, step: u32, from: []const u8, to: []const u8, n: u32, kind: []const u8) !void {
    try l.ev(step, try std.fmt.allocPrint(l.a, "\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"{s}\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ from, to, try l.id(n, kind), try l.before(n, kind, if (std.mem.eql(u8, kind, "dir")) "" else "x0") }));
}

fn planText(t: anytype, log: []const u8, range: model.Range) ![]const u8 {
    const m = try model.loadRange(t.allocator, model.test_meta, log, range);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    // The header names the transaction; the steps are what matters here.
    const i = std.mem.indexOfScalar(u8, txt, '\n').? + 1;
    return std.heap.page_allocator.dupe(u8, txt[i..]);
}

test "plan: a directory the session created stays at its final name (dpkg's .dpkg-new)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    // dpkg: mkdir d.dpkg-new, rename to d, a file in it the same way; a
    // log directory made the same way.
    try mkdirEv(&l, 1, "/e/d.dpkg-new", 1);
    try renameNew(&l, 1, "/e/d.dpkg-new", "/e/d", 1, "dir");
    try createEv(&l, 1, "/e/d/f.dpkg-new", 2);
    try renameNew(&l, 1, "/e/d/f.dpkg-new", "/e/d/f", 2, "file");
    try mkdirEv(&l, 1, "/var/log/x.dpkg-new", 3);
    try renameNew(&l, 1, "/var/log/x.dpkg-new", "/var/log/x", 3, "dir");
    try finalEvs(&l, &.{ .{ "/e/d", "1", "dir" }, .{ "/e/d/f", "2", "file" }, .{ "/var/log/x", "3", "dir" }, .{ "/e/d.dpkg-new", "", "" }, .{ "/var/log/x.dpkg-new", "", "" } });
    const txt = try planText(t, l.buf.items, .{});
    defer std.heap.page_allocator.free(txt);
    try t.expectEqualStrings(
        \\step 1
        \\  remove    /e/d/f  (new in the session)
        \\  remove    /e/d  (new in the session)
        \\left as they are:
        \\  /var/log/x  (log, never restored)
        \\
    , txt);
}

test "plan: a database the session installed stays whole (dpkg's .dpkg-new), without final events too" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |ended| for ([_]bool{ true, false }) |identified| {
        var l = TestLog{ .a = arena.allocator() };
        const d = "/var/lib/postgresql";
        if (identified) {
            try mkdirEv(&l, 1, d ++ ".dpkg-new", 1);
            try renameNew(&l, 1, d ++ ".dpkg-new", d, 1, "dir");
        } else {
            try l.ev(1, "\"op\":\"mkdir\",\"path\":\"" ++ d ++ ".dpkg-new\",\"before\":null,\"after\":null");
            try l.ev(1, "\"op\":\"identity\",\"path\":\"" ++ d ++ ".dpkg-new\",\"id\":null,\"of\":0,\"reason\":\"gone\",\"before\":null,\"after\":null");
            try l.ev(1, "\"op\":\"rename\",\"path\":\"" ++ d ++ ".dpkg-new\",\"to\":\"" ++ d ++ "\",\"prior\":0,\"to_before\":null,\"before\":null,\"after\":null");
        }
        try mkdirEv(&l, 1, d ++ "/18", 2);
        try createEv(&l, 1, d ++ "/18/PG_VERSION", 3);
        try createEv(&l, 1, "/e/f", 4);
        if (ended) try finalEvs(&l, &.{ .{ d, "1", "dir" }, .{ d ++ "/18", "2", "dir" }, .{ d ++ "/18/PG_VERSION", "3", "file" }, .{ "/e/f", "4", "file" }, .{ d ++ ".dpkg-new", "", "" } });
        const m = try model.load(t.allocator, model.test_meta, l.buf.items);
        defer m.deinit();
        const p = try plan(m, .{});
        try t.expectEqual(@as(usize, 1), p.steps.len);
        try t.expectEqualStrings("/e/f", p.steps[0].path);
        try t.expectEqual(@as(usize, 3), p.left.len);
    };
}

test "appData: by the object, where its path does not say what it is" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    const d = "/var/lib/postgresql";
    const mv = struct {
        fn f(x: *TestLog, from: []const u8, to: []const u8, n: u32, kind: []const u8) !void {
            try x.ev(1, try std.fmt.allocPrint(x.a, "\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"{s}\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ from, to, try x.id(n, kind), try x.before(n, kind, "aa") }));
        }
    }.f;
    try mv(&l, d ++ "/16", "/srv/new", 1, "dir");
    try l.ev(1, "\"op\":\"checkpoint\",\"n\":1,\"label\":\"c\",\"before\":null,\"after\":null");
    const cp = l.seq - 1;
    try createEv(&l, 1, "/srv/new/t9", 2); // in the moved directory
    try mv(&l, d ++ "/t2", "/etc/x/t2", 3, "file"); // the path says what it is
    try mv(&l, "/etc/x/t3", "/srv/t3", 4, "file");
    try mv(&l, d ++ "/t4", "/mnt/t4", 5, "file"); // failed (another filesystem), then a copy
    try createEv(&l, 1, "/mnt/t4", 6);
    // Made elsewhere, moved in, moved out; written there, from elsewhere and /etc.
    try createEv(&l, 1, "/srv/r", 7);
    try mv(&l, "/srv/r", d ++ "/r", 7, "file");
    try mv(&l, d ++ "/r", "/srv/r2", 7, "file");
    for ([_][]const u8{ "/srv/w", "/etc/x/w", "/srv/v" }, 8..) |from, n| {
        try mv(&l, from, d ++ "/w", @intCast(n), "file");
        const at = if (n == 10) "/srv/v2" else d ++ "/w"; // (v: written only outside)
        if (n == 10) try mv(&l, d ++ "/w", at, 10, "file");
        try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"write\",\"path\":\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ at, try l.id(@intCast(n), "file"), try l.before(@intCast(n), "file", "aa") }));
        if (n < 10) try mv(&l, d ++ "/w", if (n == 8) "/srv/w2" else "/srv/e2", @intCast(n), "file");
    }
    for ([_]?u64{ null, cp }) |after| {
        const m = try model.loadRange(t.allocator, model.test_meta, l.buf.items, .{ .after = after });
        defer m.deinit();
        for ([_][]const u8{ "/srv/new/t9", "/etc/x/t2", "/srv/t3", "/mnt/t4", "/srv/r2", "/srv/w2", "/srv/e2", "/srv/v2" }, [_]?[]const u8{ d ++ "/16/t9", null, null, null, d ++ "/r", d ++ "/w", null, null }) |p, want| {
            const got = appData(m, m.names.get(p).?, p);
            if (want) |w| try t.expectEqualStrings(w, got orelse return error.TestExpectedEqual) else try t.expectEqual(null, got);
        }
    }
}

test "lastCopies: a copy's files, and directories only as part of one" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    const d = "/var/lib/postgresql";
    // rm -rf /var/lib/postgresql/16/main, with an empty pg_notify in it; a copy
    // at /mnt/new, and /etc/postgresql/16/main made anew.
    const gone = [_][3][]const u8{ .{ d ++ "/16/main/PG_VERSION", "file", "unlink" }, .{ d ++ "/16/main/pg_notify", "dir", "rmdir" }, .{ d ++ "/16/main", "dir", "rmdir" } };
    for (gone, 1..) |g, i| try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"{s}\",\"path\":\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ g[2], g[0], try l.id(@intCast(i), g[1]), try l.before(@intCast(i), g[1], "aa") }));
    const made = [_][]const u8{ "/mnt/new", "/mnt/new/main", "/mnt/new/main/pg_notify", "/mnt/new/other", "/etc/postgresql", "/etc/postgresql/16", "/etc/postgresql/16/main" };
    for (made, 10..) |p, i| try mkdirEv(&l, 1, p, @intCast(i));
    try createEv(&l, 1, "/mnt/new/main/PG_VERSION", 20);
    try createEv(&l, 1, "/etc/postgresql/16/main/postgresql.conf", 21);
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    var kept: usize = 0;
    for (p.steps, try lastCopies(m.alloc(), m, p.steps)) |s, x| {
        const want = std.mem.eql(u8, s.path, "/mnt/new/main") or std.mem.eql(u8, s.path, "/mnt/new/main/pg_notify") or std.mem.eql(u8, s.path, "/mnt/new/main/PG_VERSION");
        try t.expectEqual(want, x != null);
        kept += @intFromBool(x != null);
    }
    try t.expectEqual(@as(usize, 3), kept);
}

test "lastCopies: a copy written into an old file that then got the name" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    // cp /var/lib/postgresql/t1 /mnt/t1.tmp; mv /mnt/t1.tmp /mnt/t1; the same with
    // a name nothing deleted had (/mnt/u); rm /var/lib/postgresql/t1.
    for ([_][2][]const u8{ .{ "/mnt/t1.tmp", "/mnt/t1" }, .{ "/mnt/u.tmp", "/mnt/u" } }, 1..) |x, i| {
        const n: u32 = @intCast(i);
        try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"write\",\"path\":\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ x[0], try l.id(n, "file"), try l.before(n, "file", "aa") }));
        try renameNew(&l, 1, x[0], x[1], n, "file");
    }
    try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"unlink\",\"path\":\"/var/lib/postgresql/t1\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "bb") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    var kinds: [2]usize = .{ 0, 0 };
    for (p.steps, try lastCopies(m.alloc(), m, p.steps)) |s, x| {
        if (s.kind != .move and s.kind != .restore) continue;
        try t.expectEqual(std.mem.eql(u8, s.path, "/mnt/t1.tmp"), x != null);
        kinds[@intFromBool(s.kind == .move)] += @intFromBool(x != null);
    }
    try t.expectEqual([2]usize{ 1, 1 }, kinds);
}

test "lastCopies: a file of /etc moved out of it, and a copy made there" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var l = TestLog{ .a = arena.allocator() };
    // echo >> /etc/x/t1; mv /etc/x/t1 /srv/t1; cp /var/lib/postgresql/t2 /etc/x/t2;
    // mv /etc/x/t2 /srv/t2; rm /var/lib/postgresql/t1 /var/lib/postgresql/t2.
    try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"write\",\"path\":\"/etc/x/t1\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "aa") }));
    try renameNew(&l, 1, "/etc/x/t1", "/srv/t1", 1, "file");
    try createEv(&l, 1, "/etc/x/t2", 2);
    try renameNew(&l, 1, "/etc/x/t2", "/srv/t2", 2, "file");
    for ([_][]const u8{ "t1", "t2" }, 3..) |n, i|
        try l.ev(1, try std.fmt.allocPrint(l.a, "\"op\":\"unlink\",\"path\":\"/var/lib/postgresql/{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ n, try l.id(@intCast(i), "file"), try l.before(@intCast(i), "file", "bb") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    var held: usize = 0;
    for (p.steps, try lastCopies(m.alloc(), m, p.steps)) |s, x| {
        try t.expectEqual(std.mem.endsWith(u8, s.path, "/t2"), x != null);
        held += @intFromBool(x != null);
    }
    try t.expect(held > 0 and held < p.steps.len);
}

test sameContent {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = struct {
        fn f(a: std.mem.Allocator, x: []const u8) !Value {
            return @import("../view/jsonread.zig").parse(a, x);
        }
    }.f;
    const a = arena.allocator();
    try t.expect(sameContent(try v(a, "{\"link\":\"x\",\"uid\":0}"), try v(a, "{\"link\":\"x\",\"uid\":1}")));
    try t.expect(!sameContent(try v(a, "{\"link\":\"x\"}"), try v(a, "{\"link\":\"y\"}")));
    try t.expect(!sameContent(try v(a, "{\"link\":\"x\"}"), try v(a, "{\"sha256\":\"aa\"}")));
    try t.expect(!sameContent(null, null));
}

test "plan: a new directory in a cache tree that held a pre-session one is moved back" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    // mkdir /e/new; mv /e/app /e/new/app; mv /e/new /var/cache/new; echo > /var/cache/new/other
    for ([_]bool{ true, false }) |ended| {
        var l = TestLog{ .a = arena.allocator() };
        try mkdirEv(&l, 1, "/e/new", 1);
        try renamePre(&l, 1, "/e/app", "/e/new/app", 2, "dir");
        try renameNew(&l, 1, "/e/new", "/var/cache/new", 1, "dir");
        try createEv(&l, 1, "/var/cache/new/other", 3);
        if (ended) try finalEvs(&l, &.{ .{ "/var/cache/new", "1", "dir" }, .{ "/var/cache/new/app", "2", "dir" }, .{ "/var/cache/new/other", "3", "file" }, .{ "/e/new", "", "" }, .{ "/e/app", "", "" } });
        const m = try model.load(t.allocator, model.test_meta, l.buf.items);
        defer m.deinit();
        const p = try plan(m, .{});
        try t.expectEqual(@as(usize, 0), p.left.len);
        const want = [_][]const u8{ "/var/cache/new/other", "/e/new", "/e/app", "/e/new" };
        try t.expectEqual(want.len, p.steps.len);
        for (want, p.steps) |x, s| try t.expectEqualStrings(x, s.path);
    }
}

test "plan: a new directory that held a pre-session object, or took its name, is moved back" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // mkdir n; mv f n/f; mv n m: f moves back out of n, so n goes back
        // to its name first.
        var l = TestLog{ .a = a };
        try mkdirEv(&l, 1, "/e/n", 1);
        try renamePre(&l, 1, "/e/f", "/e/n/f", 2, "file");
        try renameNew(&l, 1, "/e/n", "/e/m", 1, "dir");
        try finalEvs(&l, &.{ .{ "/e/m", "1", "dir" }, .{ "/e/m/f", "2", "file" }, .{ "/e/n", "", "" }, .{ "/e/f", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\step 1
            \\  move back /e/m -> /e/n
            \\  move back /e/n/f -> /e/f
            \\  remove    /e/n  (new in the session)
            \\
        , txt);
    }
    {
        // mv x x.old; mkdir x.new; mv x.new x: the original needs x back.
        var l = TestLog{ .a = a };
        try renamePre(&l, 1, "/e/x", "/e/x.old", 1, "dir");
        try mkdirEv(&l, 1, "/e/x.new", 2);
        try renameNew(&l, 1, "/e/x.new", "/e/x", 2, "dir");
        try finalEvs(&l, &.{ .{ "/e/x", "2", "dir" }, .{ "/e/x.old", "1", "dir" }, .{ "/e/x.new", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\step 1
            \\  move back /e/x -> /e/x.new
            \\  remove    /e/x.new  (new in the session)
            \\  move back /e/x.old -> /e/x
            \\
        , txt);
    }
    {
        // No identity learned for it: moved back, when in doubt.
        var l = TestLog{ .a = a };
        try l.ev(1, "\"op\":\"mkdir\",\"path\":\"/e/u.tmp\",\"before\":null,\"after\":null");
        try l.ev(1, "\"op\":\"identity\",\"path\":\"/e/u.tmp\",\"id\":null,\"of\":0,\"reason\":\"gone\",\"before\":null,\"after\":null");
        try l.ev(1, "\"op\":\"rename\",\"path\":\"/e/u.tmp\",\"to\":\"/e/u\",\"prior\":0,\"to_before\":null,\"before\":null,\"after\":null");
        try finalEvs(&l, &.{ .{ "/e/u.tmp", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expect(std.mem.indexOf(u8, txt, "move back /e/u -> /e/u.tmp") != null);
    }
}

test "plan: a new directory renamed over a pre-session one, and one kept by class over a removed original" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // mkdir x.new; mv -T x.new x (x: an empty pre-session directory).
        var l = TestLog{ .a = a };
        try mkdirEv(&l, 1, "/e/x.new", 2);
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/x.new\",\"to\":\"/e/x\",\"id\":{s},\"prior\":0,\"to_before\":{s},\"to_id\":{s},\"before\":null,\"after\":null", .{ try l.id(2, "dir"), try l.before(1, "dir", ""), try l.id(1, "dir") }));
        try finalEvs(&l, &.{ .{ "/e/x", "2", "dir" }, .{ "/e/x.new", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\step 1
            \\  move back /e/x -> /e/x.new
            \\  recreate  /e/x  (removed in the session)
            \\  remove    /e/x.new  (new in the session)
            \\
        , txt);
    }
    {
        // A package purged and installed again: its pre-session log
        // directory removed, a new one made by dpkg. The original is
        // never restored (log), so the new one stays at its name, kept.
        var l = TestLog{ .a = a };
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rmdir\",\"path\":\"/var/log/app\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "dir"), try l.before(1, "dir", "") }));
        try mkdirEv(&l, 2, "/var/log/app.dpkg-new", 2);
        try renameNew(&l, 2, "/var/log/app.dpkg-new", "/var/log/app", 2, "dir");
        try finalEvs(&l, &.{ .{ "/var/log/app", "2", "dir" }, .{ "/var/log/app.dpkg-new", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\left as they are:
            \\  /var/log/app  (log, never restored)
            \\
        , txt);
    }
}

test "plan: a new directory beneath a pre-session directory the session renamed" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // mkdir p/d.new; mv p/d.new p/d; mv p q
        var l = TestLog{ .a = a };
        try mkdirEv(&l, 1, "/e/p/d.new", 2);
        try renameNew(&l, 1, "/e/p/d.new", "/e/p/d", 2, "dir");
        try renamePre(&l, 2, "/e/p", "/e/q", 1, "dir");
        try finalEvs(&l, &.{ .{ "/e/q", "1", "dir" }, .{ "/e/q/d", "2", "dir" }, .{ "/e/p", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\step 2
            \\  move back /e/q -> /e/p
            \\step 1
            \\  remove    /e/p/d  (new in the session)
            \\
        , txt);
    }
    {
        // mv p q; mkdir q/d.new; mv q/d.new q/d
        var l = TestLog{ .a = a };
        try renamePre(&l, 1, "/e/p", "/e/q", 1, "dir");
        try mkdirEv(&l, 2, "/e/q/d.new", 2);
        try renameNew(&l, 2, "/e/q/d.new", "/e/q/d", 2, "dir");
        try finalEvs(&l, &.{ .{ "/e/q", "1", "dir" }, .{ "/e/q/d", "2", "dir" }, .{ "/e/p", "", "" } });
        const txt = try planText(t, l.buf.items, .{});
        defer std.heap.page_allocator.free(txt);
        try t.expectEqualStrings(
            \\step 2
            \\  remove    /e/q/d  (new in the session)
            \\step 1
            \\  move back /e/q -> /e/p
            \\
        , txt);
    }
}

test "plan --to: a directory created before the checkpoint and renamed after it is moved back like an original" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try mkdirEv(&l, 1, "/e/d.new", 1);
    try mkdirEv(&l, 1, "/e/c.new", 3);
    try l.ev(2, "\"op\":\"checkpoint\",\"path\":null,\"n\":1,\"label\":\"cp\",\"before\":null,\"after\":null"); // 4
    try renamePre(&l, 3, "/e/d.new", "/e/d", 1, "dir");
    try mkdirEv(&l, 3, "/e/n.new", 2);
    try renameNew(&l, 3, "/e/n.new", "/e/n", 2, "dir");
    try finalEvs(&l, &.{ .{ "/e/d", "1", "dir" }, .{ "/e/n", "2", "dir" }, .{ "/e/c.new", "3", "dir" }, .{ "/e/d.new", "", "" }, .{ "/e/n.new", "", "" } });
    const to = try planText(t, l.buf.items, .{ .after = 4 });
    defer std.heap.page_allocator.free(to);
    try t.expectEqualStrings(
        \\step 3
        \\  remove    /e/n  (new in the session)
        \\  move back /e/d -> /e/d.new
        \\
    , to);
    // The full rollback: both stay where the session left them.
    const full = try planText(t, l.buf.items, .{});
    defer std.heap.page_allocator.free(full);
    try t.expectEqualStrings(
        \\step 3
        \\  remove    /e/n  (new in the session)
        \\step 1
        \\  remove    /e/c.new  (new in the session)
        \\  remove    /e/d  (new in the session)
        \\
    , full);
}

test "plan: refusals (none for the package database)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/var/lib/dpkg/status\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "d0") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    // The package database is restored like any file (step 10).
    try t.expect(p.steps.len == 1 and p.steps[0].kind == .restore);
    // A device the filesystem map does not know: steps refused.
    var l2 = TestLog{ .a = a };
    try l2.ev(1, "\"op\":\"write\",\"path\":\"/srv/x\",\"id\":{\"dev\":\"0:61\",\"ino\":5,\"btime\":\"1.0\",\"kind\":\"file\"},\"before\":{\"kind\":\"file\",\"sha256\":\"x0\"},\"after\":null");
    const m2 = try model.load(t.allocator, model.test_meta, l2.buf.items);
    defer m2.deinit();
    const p2 = try plan(m2, .{});
    try t.expectEqual(@as(usize, 1), p2.steps.len);
    try t.expectEqualStrings("device not in the filesystem map", p2.steps[0].refused.?);
}

test "plan: exchange, mv over a pre-session file, rmdir, uncaptured, edit beneath a renamed dir" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    // step 1: mv /e/a /e/b (both pre-session)
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/a\",\"to\":\"/e/b\",\"id\":{s},\"before\":{s},\"to_id\":{s},\"to_before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "a0"), try l.id(2, "file"), try l.before(2, "file", "b0") }));
    // step 2: exchange /e/x <-> /e/y
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/x\",\"to\":\"/e/y\",\"exchange\":true,\"id\":{s},\"before\":{s},\"to_id\":{s},\"to_before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "x0"), try l.id(4, "file"), try l.before(4, "file", "y0") }));
    // step 3: rm -r /e/d (pre-session dir with one file)
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/d/f\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(5, "file"), try l.before(5, "file", "f0") }));
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"rmdir\",\"path\":\"/e/d\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(6, "dir"), try l.before(6, "dir", "") }));
    // step 4: mv /e/new /e/big where /e/big (pre-session) was too large to save
    try l.ev(4, "\"op\":\"create\",\"path\":\"/e/new\",\"flags\":577,\"before\":null,\"after\":null"); // 4
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/new\",\"id\":{s},\"of\":4,\"before\":null,\"after\":null", .{try l.id(7, "file")}));
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"rename\",\"path\":\"/e/big\",\"id\":{s},\"reason\":\"file over --max-copy-size\",\"before\":{{\"kind\":\"file\",\"mode\":420}},\"after\":null", .{try l.id(8, "file")}));
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/new\",\"to\":\"/e/big\",\"id\":{s},\"prior\":4,\"to_id\":{s},\"to_prior\":6,\"before\":null,\"after\":null", .{ try l.id(7, "file"), try l.id(8, "file") }));
    // step 5: mv /e/etc /e/etc2; edit /e/etc2/c
    try l.ev(5, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/etc\",\"to\":\"/e/etc2\",\"id\":{s},\"before\":{s},\"to_before\":null,\"after\":null", .{ try l.id(9, "dir"), try l.before(9, "dir", "") }));
    try l.ev(5, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/etc2/c\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(10, "file"), try l.before(10, "file", "c0") }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\rollback plan for 20261210T091502.114Z-a1b2c3: 7 actions
        \\step 5
        \\  move back /e/etc2 -> /e/etc
        \\step 3
        \\  recreate  /e/d  (removed in the session)
        \\  recreate  /e/d/f  (removed in the session)
        \\step 2
        \\  swap back /e/x <-> /e/y
        \\step 1
        \\  move back /e/b -> /e/a
        \\  recreate  /e/b  (removed in the session)
        \\then content and metadata:
        \\  restore   /e/etc/c  (changed in step 5)
        \\left as they are:
        \\  /e/big  (original not saved: file over --max-copy-size)
        \\the session did not end cleanly (no final events): changes from seq 9 (2026-12-10 09:15:09 UTC) on are conflicts (ctime, judged once before the first change)
        \\
    , txt);
}

test "plan: a session file over an original that cannot be put back stays" {
    // rm /e/f (too large to save); echo > /e/f  -> nothing to do at /e/f.
    // rm /var/log/l; echo > /var/log/l  -> logs are never restored.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"unlink\",\"path\":\"/e/f\",\"id\":{s},\"reason\":\"file over --max-copy-size\",\"before\":{{\"kind\":\"file\"}},\"after\":null", .{try l.id(1, "file")}));
    try l.ev(1, "\"op\":\"create\",\"path\":\"/e/f\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/f\",\"id\":{s},\"of\":1,\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/var/log/l\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try l.before(3, "file", "l0") }));
    try l.ev(2, "\"op\":\"create\",\"path\":\"/var/log/l\",\"flags\":577,\"before\":null,\"after\":null");
    // A created file elsewhere is still removed.
    try l.ev(2, "\"op\":\"create\",\"path\":\"/e/g\",\"flags\":577,\"before\":null,\"after\":null");
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/g\",\"id\":{s},\"of\":5,\"before\":null,\"after\":null", .{try l.id(4, "file")}));
    // One whose identity never came (crash): left, reported.
    try l.ev(2, "\"op\":\"create\",\"path\":\"/e/h\",\"flags\":577,\"before\":null,\"after\":null");
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    try t.expectEqual(@as(usize, 1), p.steps.len);
    try t.expect(p.steps[0].kind == .remove and std.mem.eql(u8, p.steps[0].path, "/e/g"));
    try t.expectEqual(@as(usize, 3), p.left.len);
    try t.expect(p.left[0].why == .unidentified and std.mem.eql(u8, p.left[0].path, "/e/h"));
}

test "plan: immutable and append-only flags are steps of their own" {
    // A pre-session immutable file edited in the session (chattr -i, edit,
    // chattr +i), and a directory made immutable after a file was created
    // in it. Crashed session: end flags from the last setattr.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    const bf = try std.mem.replaceOwned(u8, a, try l.before(1, "file", "f0"), "\"xattrs\":{}", "\"xattrs\":{},\"flags\":16");
    const bd = try std.mem.replaceOwned(u8, a, try l.before(2, "dir", ""), "\"xattrs\":{}", "\"xattrs\":{},\"flags\":0");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"setattr\",\"path\":\"/e/f\",\"id\":{s},\"flags_before\":16,\"flags_new\":0,\"before\":{s},\"after\":null", .{ try l.id(1, "file"), bf }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/f\",\"id\":{s},\"prior\":0,\"before\":null,\"after\":null", .{try l.id(1, "file")}));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"setattr\",\"path\":\"/e/f\",\"id\":{s},\"flags_before\":0,\"flags_new\":16,\"prior\":0,\"before\":null,\"after\":null", .{try l.id(1, "file")}));
    try l.ev(2, "\"op\":\"create\",\"path\":\"/e/d/n\",\"flags\":193,\"before\":null,\"after\":null"); // 3
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/d/n\",\"id\":{s},\"of\":3,\"before\":null,\"after\":null", .{try l.id(5, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"setattr\",\"path\":\"/e/d\",\"id\":{s},\"flags_before\":0,\"flags_new\":16,\"before\":{s},\"after\":null", .{ try l.id(2, "dir"), bd }));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\rollback plan for 20261210T091502.114Z-a1b2c3: 6 actions
        \\step 2
        \\  clear +i  /e/d  (so it can be changed)
        \\  remove    /e/d/n  (new in the session)
        \\then content and metadata:
        \\  clear +i  /e/f  (so it can be changed)
        \\  restore   /e/f  (changed in step 1)
        \\  restore   /e/d  (changed in step 2)
        \\  set +i    /e/f  (as before the session)
        \\the session did not end cleanly (no final events): changes from seq 5 (2026-12-10 09:15:05 UTC) on are conflicts (ctime, judged once before the first change)
        \\
    , txt);
}

test "plan: directory times are steps of their own, from the first record" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    const pb = struct {
        fn f(al: std.mem.Allocator, ll: *TestLog, n: u32, mt: u32) ![]const u8 {
            return std.fmt.allocPrint(al, "{{\"id\":{s},\"atime\":\"{d}.000000000\",\"mtime\":\"{d}.000000000\",\"ctime\":\"{d}.000000000\"}}", .{ try ll.id(n, "dir"), mt, mt, mt });
        }
    }.f;
    // step 1: touch /e/d/n (d first changed: mtime 100); step 2: mv
    // /e/x /e/d/x (d already recorded; /e first: 200); then chmod /e/d
    // (its own before has the changed mtime 150).
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"create\",\"path\":\"/e/d/n\",\"flags\":193,\"parent_before\":{s},\"before\":null,\"after\":null", .{try pb(a, &l, 2, 100)})); // 0
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/d/n\",\"id\":{s},\"of\":0,\"before\":null,\"after\":null", .{try l.id(5, "file")}));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/x\",\"to\":\"/e/d/x\",\"id\":{s},\"to_before\":null,\"parent_before\":{s},\"before\":{s},\"after\":null", .{ try l.id(3, "file"), try pb(a, &l, 1, 200), try l.before(3, "file", "x0") }));
    const bd = try std.mem.replaceOwned(u8, a, try l.before(2, "dir", ""), "\"mtime\":\"5.000000000\"", "\"mtime\":\"150.000000000\"");
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"chmod\",\"path\":\"/e/d\",\"id\":{s},\"new_mode\":448,\"before\":{s},\"after\":null", .{ try l.id(2, "dir"), bd }));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e\",\"id\":{s},\"state\":{{\"kind\":\"dir\"}},\"before\":null,\"after\":null", .{try l.id(1, "dir")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const d = m.obj(m.names.get("/e/d").?);
    try t.expect(!d.parent_only and d.touched and d.times != null);
    try t.expectEqualStrings("100.000000000", Value.str(d.origTimes().?.get("mtime")).?);
    const e = m.obj(m.names.get("/e").?);
    try t.expect(e.parent_only and e.final != null);
    try t.expectEqualStrings("200.000000000", Value.str(e.origTimes().?.get("mtime")).?);
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expectEqualStrings(
        \\rollback plan for 20261210T091502.114Z-a1b2c3: 5 actions
        \\step 2
        \\  move back /e/d/x -> /e/x
        \\step 1
        \\  remove    /e/d/n  (new in the session)
        \\then content and metadata:
        \\  restore   /e/d  (changed in step 3)
        \\  times     /e/d  (changed in step 1)
        \\  times     /e  (changed in step 2)
        \\
    , txt);
}

test "plan: transactions without directory times say so" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/f\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "f0") }));
    try l.ev(0, "\"op\":\"final\",\"path\":\"/e/f\",\"state\":null,\"before\":null,\"after\":null");
    const v1 = try std.mem.replaceOwned(u8, a, model.test_meta, "\"rollback_data\":2", "\"rollback_data\":1");
    const m = try model.load(t.allocator, v1, l.buf.items);
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expect(std.mem.find(u8, txt, "recorded without directory times (rollback_data 1)") != null);
}

test "plan: a directory's utimes is a times step, not a restore" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"utimes\",\"path\":\"/e/d\",\"id\":{s},\"new_atime\":\"now\",\"new_mtime\":\"now\",\"before\":{s},\"after\":null", .{ try l.id(2, "dir"), try l.before(2, "dir", "") }));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/d\",\"id\":{s},\"state\":{{\"kind\":\"dir\"}},\"before\":null,\"after\":null", .{try l.id(2, "dir")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const d = m.obj(m.names.get("/e/d").?);
    try t.expect(!d.touched and d.times != null);
    const p = try plan(m, .{});
    try t.expectEqual(@as(usize, 1), p.steps.len);
    try t.expect(p.steps[0].kind == .times);
}

test "plan --to: the checkpoint's state, held files marked, unsaved states refused" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    try model.checkpointLog(&l);
    try l.ev(4, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"write\",\"path\":\"/e/big\",\"id\":{s},\"reason\":\"file over --max-copy-size\",\"before\":{{\"kind\":\"file\"}},\"after\":null", .{try l.id(8, "file")}));
    const m = try model.loadRange(t.allocator, model.test_meta, l.buf.items, .{ .after = 3 });
    defer m.deinit();
    const p = try plan(m, .{});
    const txt = try render(t.allocator, m, p, null);
    defer t.allocator.free(txt);
    try t.expect(std.mem.indexOf(u8, txt, "remove    /e/m  (new in the session)") != null);
    try t.expect(std.mem.indexOf(u8, txt, "recreate  /e/old  (removed in the session)") != null);
    try t.expect(std.mem.indexOf(u8, txt, "restore   /e/h  (changed in step 1)  (saved while held open for writing: may contain part of a write)") != null);
    try t.expect(std.mem.indexOf(u8, txt, "restore   /e/n  (changed in step 2)\n") != null);
    try t.expect(std.mem.indexOf(u8, txt, "keep      /e/big  REFUSED: its state at the checkpoint was not saved: file over --max-copy-size") != null);
    try t.expect(std.mem.indexOf(u8, txt, "left as they are") == null);
    // A full rollback leaves /e/big as it is, no refusal.
    const f = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer f.deinit();
    const pf = try plan(f, .{});
    for (pf.steps) |st| try t.expect(st.refused == null and !st.held);
    try t.expectEqual(@as(usize, 1), pf.left.len);
}

fn planTextExt(t: anytype, log: []const u8, ext: []const Ext) ![]const u8 {
    const m = try model.loadRange(t.allocator, model.test_meta, log, .{});
    defer m.deinit();
    const p = try plan(m, .{ .ext = ext });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    const zone = tz.Zone.utc;
    try body(&out, t.allocator, m, p, null, &zone);
    return std.heap.page_allocator.dupe(u8, out.items);
}

fn testExt(path: []const u8, size: u64, mtime: []const u8) Ext {
    return .{ .path = path, .pkg = "p", .version = "1.0", .deb = "debs/p_1.0_all.deb", .deb_sha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd", .member = path, .data = path, .sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .size = size, .mtime = mtime };
}

test "plan: a package file from a kept .deb never goes over application data" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bef = "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":9,\"nlink\":1,\"ino\":1001,\"mtime\":\"5.000000000\"}";
    // /opt/p/big (not saved) goes under: the data itself; a copy named as a
    // file of it that the session deleted; a file of the session's.
    for ([_][]const u8{ "/var/lib/postgresql/t1", "/srv/c", "/srv/c" }, [_][]const u8{ "", "big", "t1" }) |from, deleted| {
        var l = TestLog{ .a = a };
        if (deleted.len > 0) {
            try createEv(&l, 1, from, 2);
            try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/var/lib/postgresql/{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ deleted, try l.id(3, "file"), try l.before(3, "file", "bb") }));
        }
        const useq = l.seq;
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"rename\",\"path\":\"/opt/p/big\",\"reason\":\"size\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), bef }));
        const own = if (deleted.len > 0) "null" else try l.before(2, "file", "aa");
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"{s}\",\"to\":\"/opt/p/big\",\"id\":{s},\"to_prior\":{d},\"to_id\":{s},\"before\":{s},\"after\":null", .{ from, try l.id(2, "file"), useq, try l.id(1, "file"), own }));
        const m = try model.load(t.allocator, model.test_meta, l.buf.items);
        defer m.deinit();
        const p = try plan(m, .{ .ext = &.{testExt("/opt/p/big", 9, "5.000000000")} });
        var seen = false;
        for (p.steps, try lastCopies(m.alloc(), m, p.steps)) |s, copy| if (s.ext != null) {
            seen = true;
            try t.expectEqual(.replace, s.kind);
            try t.expectEqual(deleted.len == 0, s.data == .last);
            try t.expectEqual(std.mem.eql(u8, deleted, "big"), copy != null);
        };
        try t.expect(seen);
    }
}

test "plan: package files from a kept .deb (D24): dpkg's replace, a purge, not the package's version, hard links" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = TestLog{ .a = a };
    const bef = "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":9,\"nlink\":2,\"ino\":1001,\"mtime\":\"5.000000000\"}";
    // dpkg over /e/p/big (object 1, not saved): backup link, new file,
    // rename over, backup removed.
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"link\",\"path\":\"/e/p/big.dpkg-tmp\",\"target\":\"/e/p/big\",\"id\":{s},\"before\":null,\"after\":null", .{try l.id(1, "file")}));
    const cseq = l.seq;
    try createEv(&l, 1, "/e/p/big.dpkg-new", 10);
    const useq = l.seq;
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"rename\",\"path\":\"/e/p/big\",\"reason\":\"size 9 exceeds --max-copy-size 1\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), bef }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/p/big.dpkg-new\",\"to\":\"/e/p/big\",\"id\":{s},\"prior\":{d},\"to_prior\":{d},\"to_id\":{s},\"before\":null,\"after\":null", .{ try l.id(10, "file"), cseq, useq, try l.id(1, "file") }));
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/p/big.dpkg-tmp\",\"id\":{s},\"prior\":{d},\"before\":null,\"after\":null", .{ try l.id(1, "file"), useq }));
    // A purge: /e/p/gone (object 2) and the two names of object 3.
    for ([_][]const u8{ "/e/p/gone", "/e/p/h1", "/e/p/h2" }, [_]u32{ 2, 3, 3 }) |p, n| {
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"uncaptured\",\"for\":\"unlink\",\"path\":\"{s}\",\"reason\":\"size 9 exceeds --max-copy-size 1\",\"id\":{s},\"before\":{s},\"after\":null", .{ p, try l.id(n, "file"), bef }));
        try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"{s}\",\"id\":{s},\"prior\":{d},\"before\":null,\"after\":null", .{ p, try l.id(n, "file"), l.seq - 1 }));
    }
    try finalEvs(&l, &.{ .{ "/e/p/big", "10", "file" }, .{ "/e/p/big.dpkg-new", "", "" }, .{ "/e/p/big.dpkg-tmp", "", "" }, .{ "/e/p/gone", "", "" }, .{ "/e/p/h1", "", "" }, .{ "/e/p/h2", "", "" } });
    const ext = [_]Ext{
        testExt("/e/p/big", 9, "5.000000000"),
        // Another mtime than the original's: not the package's version.
        testExt("/e/p/gone", 9, "6.000000000"),
        testExt("/e/p/h1", 9, "5.000000000"),
        testExt("/e/p/h2", 9, "5.000000000"),
    };
    const txt = try planTextExt(t, l.buf.items, &ext);
    defer std.heap.page_allocator.free(txt);
    errdefer std.debug.print("{s}\n", .{txt});
    const has = struct {
        fn f(s: []const u8, x: []const u8) !usize {
            return std.mem.indexOf(u8, s, x) orelse error.TestExpectedEqual;
        }
    }.f;
    const big = try has(txt, "  replace   /e/p/big  (original back, the session's file goes)  (from the package archive: p 1.0)\n");
    // Each name of a hard link gets its own step.
    _ = try has(txt, "  recreate  /e/p/h1  (removed in the session)  (from the package archive: p 1.0)\n");
    _ = try has(txt, "  recreate  /e/p/h2  (removed in the session)  (from the package archive: p 1.0)\n");
    _ = try has(txt, "  /e/p/gone  (the original was not the package's version; not restored: size 9 exceeds --max-copy-size 1, and its size or mtime differ from the kept .deb's)\n");
    // After the other content steps, before the directory times.
    if (std.mem.indexOf(u8, txt, "  times ")) |ti| try t.expect(big < ti);
    try t.expect(std.mem.indexOf(u8, txt, "/e/p/gone  (removed") == null);
    // dpkg's backup name is the session's, not the object's before it.
    try t.expect(std.mem.indexOf(u8, txt, "big.dpkg-tmp  (original not saved") == null);
    // The list apart.
    _ = try has(txt, "to be restored from the package archive (the original's content was not recorded; size and mtime match the package's):\n  /e/p/big  (p 1.0)\n  /e/p/h1  (p 1.0)\n  /e/p/h2  (p 1.0)\n");
    try std.testing.expect(std.mem.indexOf(u8, txt, "separate copies") == null);
}
