//! What is known about a session's end (docs/rollback.md -> The session's
//! end): one file per session, `<session txdir>/end_state`, whoever finds
//! it out, the supervisor, a rollback by the binary or by rollback.sh.
//!
//!   v=1
//!   E|CASE|RT_NS|BT_NS|BOOT|.          the session's end E (sessend.zig),
//!                                      only without `final` events
//!   O|KEY|s|...|.                      an object: what the session left,
//!   O|KEY|l|...|.                      the same, changed after its last event
//!   O|KEY|c|WHY|CTIME|.                not the session's: why, its ctime
//!   O|KEY|m|.                          not found where the session left it
//!   O|KEY|f|REF|ok|.                   a directory with a `final` event: its
//!   O|KEY|f|REF|kept|CTIME|.           times go back or are kept; REF: the
//!                                      `final` event's log, `session` or a
//!                                      rollback's txid
//!
//! KEY: the object's identity in the session's log ("dev ino stamp",
//! model.idKey), so a line says the same to every plan. The first E and an
//! object's first line stand; nothing is ever changed or removed. A line
//! without its last field `|.` was cut by a crash and says nothing.
//! Appended under flock on the file, synced, in one write: the supervisor
//! and a rollback may both add to it.
//!
//! The judging is one function for all (Judge.one). The lines feed the
//! comparison with what the session left; they do not change the plan.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const event = @import("../events/event.zig");
const jsonread = @import("../view/jsonread.zig");
const vmodel = @import("../view/model.zig");
const tz = @import("../view/tz.zig");
const model = @import("model.zig");
const live = @import("live.zig");
const sessend = @import("sessend.zig");
const leftovers = @import("leftovers.zig");
const Value = jsonread.Value;

pub const NAME = "end_state";

/// Why an object is not the session's.
pub const Why = enum {
    /// Clearly after L, and nothing the session left running could reach it.
    left,
    /// At or after E (a rollback's stop, or a later boot's start).
    end,
    /// After the session's last event, with neither L nor such an E: a
    /// process that has ended since may have written it.
    last,
    /// A process of the session that the stop could not end may still
    /// change it.
    running,
};

pub const State = struct {
    kind: []const u8,
    mode: u32,
    uid: u32,
    gid: u32,
    size: u64,
    mtime: event.Time,
    /// xattrs_sha256 (null: unreadable then, not compared).
    xah: ?[]const u8 = null,
    /// The flags rollback compares (live.FLAGS_MODIFIABLE; null: not read).
    flags: ?u32 = null,
    projid: ?u32 = null,
    /// Regular files up to the size a `final` event hashes.
    sha: ?[]const u8 = null,
    /// Changed clearly after the object's own last event: counted as the
    /// session's, and listed in the report.
    late: bool = false,
};

pub const Verdict = union(enum) {
    state: State,
    changed: struct { why: Why, ctime: event.Time },
    missing,
};

/// A directory's times, judged against a `final` event: null, they go
/// back; else its ctime when it was found changed (they are kept).
pub const Times = struct { kept: ?event.Time };

pub const File = struct {
    e: ?sessend.Rec = null,
    v: std.StringHashMapUnmanaged(Verdict) = .empty,
    /// By timesKey.
    t: std.StringHashMapUnmanaged(Times) = .empty,

    pub fn verdict(f: *const File, o: *const model.Obj) ?Verdict {
        return f.v.get(o.id orelse return null);
    }

    /// `lines` as appended (a run's own, a dry run's): what the file has
    /// stands.
    pub fn add(f: *File, a: std.mem.Allocator, lines: []const u8) !void {
        try parseInto(a, f, try a.dupe(u8, lines));
    }

    pub fn times(f: *const File, a: std.mem.Allocator, o: *const model.Obj) !?Times {
        return f.t.get(try timesKey(a, o.id orelse return null, ref(o)));
    }
};

/// Whose `final` event an object has.
pub fn ref(o: *const model.Obj) []const u8 {
    return o.final_of orelse "session";
}

fn timesKey(a: std.mem.Allocator, key: []const u8, r: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}|{s}", .{ key, r });
}

/// `v` without the file's text: a verdict per object is what a run keeps
/// (a large session's file is read, added to and read again, and gone).
pub const Keeper = struct {
    a: std.mem.Allocator,
    /// Most files have the same few hashes of xattrs, and kinds.
    same: std.StringHashMapUnmanaged(void) = .empty,

    pub fn keep(k: *Keeper, v: ?Verdict) !?Verdict {
        var x = v orelse return null;
        if (x != .state) return x;
        x.state.kind = try k.once(x.state.kind);
        if (x.state.xah) |h| x.state.xah = try k.once(h);
        if (x.state.sha) |h| x.state.sha = try k.a.dupe(u8, h);
        return x;
    }

    fn once(k: *Keeper, s: []const u8) ![]const u8 {
        if (k.same.getKey(s)) |have| return have;
        const c = try k.a.dupe(u8, s);
        try k.same.put(k.a, c, {});
        return c;
    }
};

/// A judged object's state as a `final` event's, for live.differsExcept.
pub fn asFinal(a: std.mem.Allocator, s: State) !Value {
    var fs: std.ArrayList(jsonread.Field) = .empty;
    const num = struct {
        fn f(al: std.mem.Allocator, l: *std.ArrayList(jsonread.Field), k: []const u8, v: u64) !void {
            try l.append(al, .{ .key = k, .value = .{ .number = try std.fmt.allocPrint(al, "{d}", .{v}) } });
        }
    }.f;
    try fs.append(a, .{ .key = "kind", .value = .{ .string = s.kind } });
    try num(a, &fs, "mode", s.mode);
    try num(a, &fs, "uid", s.uid);
    try num(a, &fs, "gid", s.gid);
    try num(a, &fs, "size", s.size);
    var tb: [32]u8 = undefined;
    try fs.append(a, .{ .key = "mtime", .value = .{ .string = try a.dupe(u8, s.mtime.format(&tb)) } });
    if (s.sha) |h| try fs.append(a, .{ .key = "sha256", .value = .{ .string = h } });
    if (s.xah) |h| try fs.append(a, .{ .key = "xattrs_sha256", .value = .{ .string = h } });
    if (s.flags) |f| try num(a, &fs, "flags", f);
    if (s.projid) |pj| {
        var inner: std.ArrayList(jsonread.Field) = .empty;
        try num(a, &inner, "projid", pj);
        try fs.append(a, .{ .key = "fsx", .value = .{ .object = inner.items } });
    }
    return .{ .object = fs.items };
}

// ------------------------------------------------------------ format

/// Inode flags rollback compares (live.FLAGS_MODIFIABLE) as lsattr
/// letters (script.zig, script.sh).
pub const flag_letters = [_]struct { bit: u32, c: u8 }{
    .{ .bit = 0x1, .c = 's' },     .{ .bit = 0x2, .c = 'u' },     .{ .bit = 0x4, .c = 'c' },
    .{ .bit = 0x8, .c = 'S' },     .{ .bit = 0x10, .c = 'i' },    .{ .bit = 0x20, .c = 'a' },
    .{ .bit = 0x40, .c = 'd' },    .{ .bit = 0x80, .c = 'A' },    .{ .bit = 0x8000, .c = 't' },
    .{ .bit = 0x10000, .c = 'D' }, .{ .bit = 0x20000, .c = 'T' },
};

/// Flags as sorted lsattr letters (only those rollback compares).
pub fn letters(a: std.mem.Allocator, f: u32) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    for (flag_letters) |x| if (f & x.bit != 0) try t.append(a, x.c);
    std.mem.sort(u8, t.items, {}, std.sort.asc(u8));
    return t.items;
}

pub fn fromLetters(s: []const u8) ?u32 {
    var f: u32 = 0;
    for (s) |c| {
        for (flag_letters) |x| {
            if (x.c == c) {
                f |= x.bit;
                break;
            }
        } else return null;
    }
    return f;
}

/// "2020-09-13 12:26:40.123456789 +0000": how `stat -c %y` prints a time
/// with TZ=UTC0: a year before 0 has its sign, one that no C `tm` holds is
/// left as "SECONDS.NANOSECONDS".
pub fn statTime(a: std.mem.Allocator, sec: i64, nsec: u32) ![]const u8 {
    const c = tz.civil(sec);
    if (@abs(c.y - 1900) > std.math.maxInt(i32)) return std.fmt.allocPrint(a, "{d}.{d:0>9}", .{ sec, nsec });
    var yb: [16]u8 = undefined;
    const y = if (c.y < 0) std.fmt.bufPrint(&yb, "-{d:0>3}", .{@abs(c.y)}) else std.fmt.bufPrint(&yb, "{d:0>4}", .{@abs(c.y)});
    return std.fmt.allocPrint(a, "{s}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>9} +0000", .{
        y catch unreachable, c.m, c.d, c.hh, c.mm, c.ss, nsec,
    });
}

/// The inverse of statTime (UTC, nine digits of nanoseconds).
pub fn parseStatTime(text: []const u8) ?event.Time {
    // YYYY-MM-DD HH:MM:SS.nnnnnnnnn +0000, the year of any length
    const k = std.mem.findScalarPos(u8, text, 1, '-') orelse return event.parseTime(text);
    if (k < 4) return null;
    const s = text[k - 4 ..];
    if (s.len != 35 or s[4] != '-' or s[7] != '-' or s[10] != ' ' or s[13] != ':' or s[16] != ':' or s[19] != '.' or
        !std.mem.eql(u8, s[29..], " +0000")) return null;
    const num = struct {
        fn f(x: []const u8) ?i64 {
            for (x) |c| if (c < '0' or c > '9') return null;
            return std.fmt.parseInt(i64, x, 10) catch null;
        }
    }.f;
    const neg = text[0] == '-';
    const year = num(text[@intFromBool(neg)..k]) orelse return null;
    if (year > std.math.maxInt(i32) + 1900) return null;
    const y = if (neg) -year else year;
    const mo = num(s[5..7]) orelse return null;
    const d = num(s[8..10]) orelse return null;
    const hh = num(s[11..13]) orelse return null;
    const mi = num(s[14..16]) orelse return null;
    const ss = num(s[17..19]) orelse return null;
    const nsec = num(s[20..29]) orelse return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31 or hh > 23 or mi > 59 or ss > 60) return null;
    return .{ .sec = tz.daysFromCivil(y, mo, d) * 86400 + hh * 3600 + mi * 60 + ss, .nsec = @intCast(nsec) };
}

pub fn lineE(o: *std.ArrayList(u8), a: std.mem.Allocator, r: sessend.Rec) !void {
    if (std.mem.findAny(u8, r.boot, "\n|") != null) return error.BadField;
    try o.print(a, "E|{s}|{d}|{d}|{s}|.\n", .{ @tagName(r.case), r.rt_ns, r.bt_ns, r.boot });
}

pub fn lineO(o: *std.ArrayList(u8), a: std.mem.Allocator, key: []const u8, v: Verdict) !void {
    if (std.mem.findAny(u8, key, "\n|") != null) return error.BadField;
    switch (v) {
        .state => |s| {
            try o.print(a, "O|{s}|{s}|{s}|{d}|{d}|{d}|{d}|{s}|{s}|", .{ key, if (s.late) "l" else "s", s.kind, s.mode, s.uid, s.gid, s.size, try statTime(a, s.mtime.sec, s.mtime.nsec), s.xah orelse "" });
            if (s.flags) |f| try o.appendSlice(a, try letters(a, f)) else try o.append(a, '-');
            try o.append(a, '|');
            if (s.projid) |pj| try o.print(a, "{d}", .{pj});
            try o.print(a, "|{s}|.\n", .{s.sha orelse ""});
        },
        .changed => |c| {
            try o.print(a, "O|{s}|c|{s}|{s}|.\n", .{ key, @tagName(c.why), try statTime(a, c.ctime.sec, c.ctime.nsec) });
        },
        .missing => try o.print(a, "O|{s}|m|.\n", .{key}),
    }
}

pub fn lineT(o: *std.ArrayList(u8), a: std.mem.Allocator, ob: *const model.Obj, t: Times) !void {
    const key = ob.id orelse return;
    if (t.kept) |c| {
        try o.print(a, "O|{s}|f|{s}|kept|{s}|.\n", .{ key, ref(ob), try statTime(a, c.sec, c.nsec) });
    } else try o.print(a, "O|{s}|f|{s}|ok|.\n", .{ key, ref(ob) });
}

/// Strings are slices of `body`. Lines this version does not know the
/// meaning of are an error: they may be what stands.
pub fn parse(a: std.mem.Allocator, body: []const u8) !File {
    var f: File = .{};
    try parseInto(a, &f, body);
    return f;
}

fn parseInto(a: std.mem.Allocator, f: *File, body: []const u8) !void {
    var rest = body;
    while (std.mem.findScalar(u8, rest, '\n')) |nl| {
        const l = rest[0..nl];
        rest = rest[nl + 1 ..];
        if (std.mem.startsWith(u8, l, "v=")) {
            if (!std.mem.eql(u8, l, "v=1")) return error.Malformed;
            continue;
        }
        // Cut by a crash (a later writer ended the line).
        if (!std.mem.endsWith(u8, l, "|.")) continue;
        parseLine(a, f, l[0 .. l.len - 2]) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Malformed,
        };
    }
}

fn parseLine(a: std.mem.Allocator, f: *File, l: []const u8) !void {
    var it = std.mem.splitScalar(u8, l, '|');
    const N = struct {
        fn next(i: *std.mem.SplitIterator(u8, .scalar)) error{Bad}![]const u8 {
            return i.next() orelse error.Bad;
        }
        fn num(comptime T: type, i: *std.mem.SplitIterator(u8, .scalar)) error{Bad}!T {
            return std.fmt.parseInt(T, try next(i), 10) catch error.Bad;
        }
        fn hash(x: []const u8) error{Bad}!?[]const u8 {
            if (x.len == 0) return null;
            return if (x.len == 64) x else error.Bad;
        }
    };
    const t = try N.next(&it);
    if (std.mem.eql(u8, t, "E")) {
        const r = sessend.Rec{
            .case = std.meta.stringToEnum(sessend.Case, try N.next(&it)) orelse return error.Bad,
            .rt_ns = try N.num(i64, &it),
            .bt_ns = try N.num(i64, &it),
            .boot = try N.next(&it),
        };
        if (it.next() != null or r.case == .finals or r.rt_ns <= 0) return error.Bad;
        if (f.e == null) f.e = r;
        return;
    }
    if (!std.mem.eql(u8, t, "O")) return error.Bad;
    const key = try N.next(&it);
    const tag = try N.next(&it);
    if (std.mem.eql(u8, tag, "f")) {
        const r = try N.next(&it);
        const what = try N.next(&it);
        const v: Times = if (std.mem.eql(u8, what, "ok")) .{ .kept = null } else if (std.mem.eql(u8, what, "kept")) .{ .kept = parseStatTime(try N.next(&it)) orelse return error.Bad } else return error.Bad;
        if (it.next() != null) return error.Bad;
        const g = try f.t.getOrPut(a, try timesKey(a, key, r));
        if (!g.found_existing) g.value_ptr.* = v;
        return;
    }
    const v: Verdict = if (std.mem.eql(u8, tag, "s") or std.mem.eql(u8, tag, "l")) blk: {
        var s = State{
            .kind = try N.next(&it),
            .mode = try N.num(u32, &it),
            .uid = try N.num(u32, &it),
            .gid = try N.num(u32, &it),
            .size = try N.num(u64, &it),
            .mtime = parseStatTime(try N.next(&it)) orelse return error.Bad,
            .late = tag[0] == 'l',
        };
        s.xah = try N.hash(try N.next(&it));
        const fl = try N.next(&it);
        s.flags = if (std.mem.eql(u8, fl, "-")) null else fromLetters(fl) orelse return error.Bad;
        const pj = try N.next(&it);
        s.projid = if (pj.len == 0) null else std.fmt.parseInt(u32, pj, 10) catch return error.Bad;
        s.sha = try N.hash(try N.next(&it));
        break :blk .{ .state = s };
    } else if (std.mem.eql(u8, tag, "c")) blk: {
        const why = std.meta.stringToEnum(Why, try N.next(&it)) orelse return error.Bad;
        break :blk .{ .changed = .{ .why = why, .ctime = parseStatTime(try N.next(&it)) orelse return error.Bad } };
    } else if (std.mem.eql(u8, tag, "m")) .missing else return error.Bad;
    if (it.next() != null) return error.Bad;
    const g = try f.v.getOrPut(a, key);
    if (!g.found_existing) g.value_ptr.* = v;
}

/// The session's file: empty without one.
pub fn read(a: std.mem.Allocator, txdir: []const u8) !File {
    const p = try std.fmt.allocPrintSentinel(a, "{s}/" ++ NAME, .{txdir}, 0);
    const fd = sys.open(p, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch {
        if (sys.last_errno == sys.ENOENT) return .{};
        return error.Unreadable;
    };
    defer sys.close(fd);
    return parse(a, try readFd(a, fd));
}

fn readFd(a: std.mem.Allocator, fd: sys.fd_t) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const buf = try a.alloc(u8, 1 << 16);
    var off: u64 = 0;
    while (true) {
        const n = sys.pread(fd, buf, off) catch return error.Unreadable;
        if (n == 0) return out.items;
        try out.appendSlice(a, buf[0..n]);
        off += n;
    }
}

/// Appends `lines` (lineE, lineO, lineT) and returns the file as it is
/// then, what others added before included: what stands. Durable, file and
/// directory, when this returns; before it, what is at `left`, the paths
/// `lines` tell the state of.
pub fn append(a: std.mem.Allocator, txdir: []const u8, lines: []const u8, left: []const []const u8) !File {
    try @import("../tx/fsmap.zig").onDisk(a, left);
    const dfd = try sys.open(try a.dupeSentinel(u8, txdir, 0), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dfd);
    const fd = try sys.openat(dfd, NAME, sys.O_RDWR | sys.O_CREAT | sys.O_APPEND | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o600);
    defer sys.close(fd);
    try sys.flock(fd, sys.LOCK_EX);
    const have = try readFd(a, fd);
    // Nothing is added to a file that says something not understood.
    _ = try parse(a, have);
    var o: std.ArrayList(u8) = .empty;
    if (have.len == 0) try o.appendSlice(a, "v=1\n") else if (have[have.len - 1] != '\n') try o.append(a, '\n');
    try o.appendSlice(a, lines);
    try sys.writeAll(fd, o.items);
    try sys.fsync(fd);
    try sys.fsync(dfd);
    return parse(a, try readFd(a, fd));
}

// ------------------------------------------------------------ judging

pub const Judge = struct {
    a: std.mem.Allocator,
    /// The whole log's model (no range).
    m: *const model.Model,
    host: *live.Host,
    paths: []const ?[]const u8,
    /// Per object its own last event, ns (0: none).
    own_ns: []const i64,
    /// L, E (cases `stopped`, `boot`) and the session's last event as
    /// instants file times are compared with (sessend.threshold).
    left_ns: ?i64,
    end_ns: ?i64 = null,
    last_ns: i64,
    window_ns: i64,
    when: When,
    /// Without L: what the processes there now hold open for writing.
    held: []const []const u8 = &.{},
    /// Not everything they hold could be seen: any object may be held.
    held_all: bool = false,

    pub const When = enum {
        /// Processes of the session run and will be stopped: only what
        /// the stop cannot change is judged.
        before_stop,
        /// The same, with a supervisor alive that has not recorded L: the
        /// session's command may still run, any change may be its own.
        no_left_yet,
        /// The end: nothing of the session runs.
        ended,
        /// The stop could not end them.
        stop_failed,
    };

    pub fn init(a: std.mem.Allocator, m: *const model.Model, host: *live.Host, window_ns: i64, clk: Clock, when: When) !Judge {
        return .{
            .a = a,
            .m = m,
            .host = host,
            .paths = try model.endPaths(a, m),
            .own_ns = try ownLast(a, m),
            .left_ns = if (m.left) |l| sessend.threshold(.{ .case = .stopped, .rt_ns = l.rt_ns, .bt_ns = l.bt_ns, .boot = l.boot }, clk.rt, clk.bt, clk.boot) else null,
            .last_ns = (vmodel.parseTsMs(m.last_ts) orelse 0) * std.time.ns_per_ms,
            .window_ns = window_ns,
            .when = when,
        };
    }

    /// The files `one` hashes, in the order of the objects.
    pub fn hashed(j: *const Judge, skip: *const File) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (j.when == .before_stop or j.when == .no_left_yet) return &.{};
        for (j.m.objs.items, j.paths) |*ob, p| {
            if (p == null or ob.id == null or !std.mem.eql(u8, ob.kind, "file") or never(ob) or skip.verdict(ob) != null) continue;
            try out.append(j.a, p.?);
        }
        return out.items;
    }

    fn never(ob: *const model.Obj) bool {
        const pathclass = @import("../pathclass.zig");
        return pathclass.policy(pathclass.classify(ob.original_path)).restore == .never;
    }

    /// The object's verdict, or null: none yet (decided after the stop).
    /// error.Unreadable: it could not be looked at (`host.errno`); that says
    /// nothing about it.
    pub fn one(j: *const Judge, o: u32) !?Verdict {
        const ob = j.m.obj(o);
        const w = live.Want.fromKey(ob.id orelse return null, j.m.meta.get("filesystems") orelse .null) orelse return null;
        const p1 = j.paths[o];
        // Gone when the session ended: nothing to judge.
        const p2 = try model.beforeLastMove(j.host.sa, j.m, p1 orelse return null);
        var unread: ?u16 = null;
        for ([_]?[]const u8{ p1, p2 }) |at| {
            const p = at orelse continue;
            const st, const fd = j.find(p, w) catch |e| {
                if (e != error.Unreadable) return e;
                // Found under its other name, it is known all the same.
                unread = j.host.errno;
                continue;
            } orelse continue;
            defer sys.close(fd);
            const ct = ns(st.ctime);
            if (j.notSessions(o, ct)) |why| return .{ .changed = .{ .why = why, .ctime = st.ctime } };
            if (j.when == .before_stop or j.when == .no_left_yet) return null;
            return .{ .state = .{
                .kind = @tagName(st.kind),
                .mode = st.mode,
                .uid = st.uid,
                .gid = st.gid,
                .size = st.size,
                .mtime = st.mtime,
                .xah = if (st.xattrs) |xs| try j.a.dupe(u8, &(try event.xattrsHash(j.host.sa, xs))) else null,
                .flags = if (st.flags) |f| f & live.FLAGS_MODIFIABLE else null,
                .projid = if (st.fsx) |fx| fx.projid else null,
                .sha = if (st.kind == .file and !never(ob) and st.size <= j.host.max_hash) try j.a.dupe(u8, &(try j.host.hashAt(p, fd, .{ .dev = st.dev, .ino = st.ino, .size = st.size, .mtime = st.mtime, .ctime = st.ctime }))) else null,
                .late = ct > j.own_ns[o] + j.window_ns,
            } };
        }
        if (unread) |e| {
            j.host.errno = e;
            return error.Unreadable;
        }
        return if (j.when == .ended or j.when == .stop_failed) .missing else null;
    }

    /// The object, if it is what is at `p`: its state, and open.
    fn find(j: *const Judge, p: []const u8, w: live.Want) live.Error!?struct { live.State, sys.fd_t } {
        // A symlink on the way: something else is there now.
        const fd = (j.host.openPath(p) catch |e| return if (e == error.Symlink) null else e) orelse return null;
        errdefer sys.close(fd);
        const st = try j.host.stateMeta(fd, p);
        if (j.host.holds(&st, p, w)) return .{ st, fd };
        sys.close(fd);
        return null;
    }

    /// Whether what runs now may still change the object.
    pub fn mayChange(j: *const Judge, o: u32) bool {
        if (j.when == .no_left_yet) return true;
        return if (j.left_ns != null) j.m.obj(o).reach else j.isHeld(o);
    }

    /// Whether it changed clearly after the session's last event.
    pub fn changedSinceLast(j: *const Judge, o: u32) !bool {
        const w = live.Want.fromKey(j.m.obj(o).id orelse return false, j.m.meta.get("filesystems") orelse .null) orelse return false;
        const p = j.paths[o] orelse return false;
        // Cannot be looked at: it may have.
        const st, const fd = (j.find(p, w) catch |e| return if (e == error.Unreadable) true else e) orelse return false;
        sys.close(fd);
        return ns(st.ctime) > j.last_ns + j.window_ns;
    }

    /// The rule (docs/rollback.md -> The session's end): why a change at
    /// `ct` is not the session's, or null.
    fn notSessions(j: *const Judge, o: u32, ct: i64) ?Why {
        const reach = if (j.left_ns != null) j.m.obj(o).reach else j.isHeld(o);
        // Whatever its ctime: the process is still there.
        if (j.when == .stop_failed and reach) return .running;
        if (j.left_ns) |l| if (!reach) return if (ct > l) .left else null;
        switch (j.when) {
            .no_left_yet => return null,
            // Without a supervisor a process writes only through what it
            // has open already.
            .before_stop => return if (j.left_ns == null and !reach and ct > j.last_ns + j.window_ns) .last else null,
            .ended, .stop_failed => {},
        }
        if (j.end_ns) |e| return if (ct >= e - j.window_ns) .end else null;
        return if (ct >= j.last_ns - j.window_ns) .last else null;
    }

    fn isHeld(j: *const Judge, o: u32) bool {
        if (j.held_all) return true;
        const k = j.m.obj(o).id orelse return false;
        for (j.held) |h| if (k.len > h.len and std.mem.startsWith(u8, k, h) and k[h.len] == ' ') return true;
        return false;
    }
};

/// Per object the time of its last event in the session, ns (0: none).
pub fn ownLast(a: std.mem.Allocator, m: *const model.Model) ![]i64 {
    const own = try a.alloc(i64, m.objs.items.len);
    @memset(own, 0);
    for (m.events) |*e| {
        if (e.op == .final or (e.obj == null and e.to_obj == null)) continue;
        const t = (vmodel.parseTsMs(e.str("ts") orelse continue) orelse continue) * std.time.ns_per_ms;
        if (e.obj) |o| own[o] = t;
        if (e.to_obj) |o| own[o] = t;
    }
    return own;
}

pub const Clock = struct { rt: i64, bt: i64, boot: []const u8 };

pub fn ns(t: event.Time) i64 {
    return t.sec * std.time.ns_per_s + t.nsec;
}

/// The supervisor, around the `final` events of a session that left
/// processes: the lines for what is not the session's, which the `final`
/// events hold as if it were. By the log as written so far.
pub fn supervisorLines(gpa: std.mem.Allocator, txdir: []const u8, max_hash: u64, window_ns: i64, clk: Clock) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const view = @import("../cmd/view.zig");
    const meta = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}), 64 << 20);
    const evs = try view.mapLog(a, try std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}));
    const m = try model.load(gpa, meta, evs);
    defer m.deinit();
    if (m.left == null) return;
    var host = try live.Host.init(a, max_hash);
    const j = try Judge.init(a, m, &host, window_ns, clk, .before_stop);
    const f = try read(a, txdir);
    var o: std.ArrayList(u8) = .empty;
    for (m.objs.items, 0..) |*ob, i| {
        if (f.verdict(ob) != null) continue;
        // Not looked at: no line, a rollback judges it.
        const v = j.one(@intCast(i)) catch |e| if (e == error.Unreadable) continue else return e;
        if (v) |x| try lineO(&o, a, ob.id.?, x);
    }
    if (o.items.len > 0) _ = try append(a, txdir, o.items, &.{});
}

/// Whether a rollback's log holds an action: any event but the stop of
/// what the session left running, which comes before the record. A log
/// without one: that rollback has not started. (A torn last line was not
/// durable, so nothing that needed it happened.)
pub fn holdsAction(a: std.mem.Allocator, wal: []const u8) bool {
    var it = std.mem.splitScalar(u8, wal, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const v = jsonread.parse(a, line) catch continue;
        if (std.mem.eql(u8, Value.str(v.get("op")) orelse "", "exec")) if (v.get("argv")) |av| {
            if (std.mem.eql(u8, Value.str(av.first()) orelse "", "stop")) continue;
        };
        return true;
    }
    return false;
}

test holdsAction {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stop = "{\"v\":1,\"seq\":0,\"op\":\"exec\",\"path\":\"/sys/fs/cgroup/hostgraph/x\",\"argv\":[\"stop\",\"12\"]}\n";
    try t.expect(!holdsAction(a, ""));
    try t.expect(!holdsAction(a, stop));
    try t.expect(!holdsAction(a, stop ++ "{\"v\":1,\"seq\":1,\"op\":\"ren"));
    try t.expect(holdsAction(a, stop ++ "{\"v\":1,\"seq\":1,\"op\":\"rename\",\"path\":\"/a\",\"rb_step\":0}\n"));
    try t.expect(holdsAction(a, "{\"v\":1,\"seq\":0,\"op\":\"exec\",\"path\":\"/usr/bin/systemctl\",\"argv\":[\"systemctl\",\"stop\",\"x\"]}\n"));
}

test "statTime round trip" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lo, const hi = .{ std.math.minInt(i64), std.math.maxInt(i64) };
    for ([_]i64{ 0, 1, 951782400, 1600000000, 1766300000, 4102444800, -1, -86401, 999999999999, -62167219201, -99999999999, 67768036191676799, 67768036191676800, -67768040609740800, -67768040609740801, lo, hi }) |sec| {
        const s = try statTime(a, sec, 123456789);
        const back = parseStatTime(s).?;
        try t.expectEqual(sec, back.sec);
        try t.expectEqual(@as(u32, 123456789), back.nsec);
    }
    try t.expectEqualStrings("2020-09-13 12:26:40.000000007 +0000", try statTime(a, 1600000000, 7));
    // As GNU stat prints them (9.4, 9.7).
    try t.expectEqualStrings("33658-09-27 01:46:39.000000000 +0000", try statTime(a, 999999999999, 0));
    try t.expectEqualStrings("-001-12-31 23:59:59.000000000 +0000", try statTime(a, -62167219201, 0));
    try t.expectEqualStrings("-1199-02-15 14:13:21.000000000 +0000", try statTime(a, -99999999999, 0));
    try t.expectEqualStrings("-9223372036854775808.000000000", try statTime(a, lo, 0));
    try t.expect(parseStatTime("2020-09-13 12:26:40.000000007 +0200") == null);
    try t.expect(parseStatTime("2020-09-13 12:26:40.00000007 +0000") == null);
}

test "letters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("ai", try letters(a, 0x30));
    try t.expectEqual(@as(?u32, 0x30), fromLetters("ia"));
    try t.expectEqual(@as(?u32, 0), fromLetters(""));
    try t.expectEqual(@as(?u32, null), fromLetters("e"));
}

test "format, parse, what stands" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "v=1\n");
    try lineE(&o, a, .{ .case = .stopped, .rt_ns = 7, .bt_ns = 5, .boot = "b1" });
    try lineO(&o, a, "253:1 1001 g5", .{ .state = .{ .kind = "file", .mode = 0o644, .uid = 0, .gid = 1, .size = 3, .mtime = .{ .sec = 1600000000, .nsec = 5 }, .sha = sha, .flags = 0x80, .projid = 0, .late = true } });
    try lineO(&o, a, "253:1 1002 -", .{ .changed = .{ .why = .left, .ctime = .{ .sec = 1600000001, .nsec = 0 } } });
    try lineO(&o, a, "253:1 1003 -", .missing);
    const od = model.Obj{ .origin = .pre, .id = "253:1 1004 -", .kind = "dir" };
    try lineT(&o, a, &od, .{ .kept = null });
    var or_ = od;
    or_.final_of = "R1";
    try lineT(&o, a, &or_, .{ .kept = .{ .sec = 1600000002, .nsec = 9 } });
    try t.expect(std.mem.indexOf(u8, o.items, "O|253:1 1001 g5|l|file|420|0|1|3|2020-09-13 12:26:40.000000005 +0000||A|0|" ++ sha ++ "|.\n") != null);
    // Later lines of the same object, a second E, a cut line.
    try lineE(&o, a, .{ .case = .boot, .rt_ns = 9, .bt_ns = 0, .boot = "b2" });
    try lineO(&o, a, "253:1 1002 -", .missing);
    try o.appendSlice(a, "O|253:1 1005 -|c|le\nO|253:1 1006 -|m|.\nO|253:1 1007 -|m|");
    const f = try parse(a, o.items);
    try t.expectEqual(sessend.Case.stopped, f.e.?.case);
    try t.expectEqualStrings("b1", f.e.?.boot);
    const s = f.v.get("253:1 1001 g5").?.state;
    try t.expect(s.late and s.mode == 0o644 and s.flags.? == 0x80 and s.projid.? == 0 and s.xah == null);
    try t.expectEqualStrings(sha, s.sha.?);
    try t.expectEqual(Why.left, f.v.get("253:1 1002 -").?.changed.why);
    try t.expect(f.v.get("253:1 1003 -").? == .missing and f.v.get("253:1 1006 -").? == .missing);
    try t.expect(f.v.get("253:1 1005 -") == null and f.v.get("253:1 1007 -") == null);
    try t.expect((try f.times(a, &od)).?.kept == null);
    try t.expectEqual(@as(i64, 1600000002), (try f.times(a, &or_)).?.kept.?.sec);
    // A whole line it cannot read may be what stands.
    try t.expectError(error.Malformed, parse(a, "v=1\nO|x|z|.\n"));
    try t.expectError(error.Malformed, parse(a, "v=2\n"));
}
