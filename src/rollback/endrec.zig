//! The session's missing end record (docs/rollback.md -> The session's
//! end): a session without `final` events has no state to judge an
//! object by, only time. The record belongs to one rollback, which takes
//! it at its start, in this order: stop the session's processes, judge,
//! write the record, change. It is read only to continue that same
//! rollback (a resumed run, a later boot, `rollback.sh --pending`), and
//! never built later: a rollback that has changed something without one
//! is refused. A rerun to the same target after an incomplete rollback
//! (exit 4) is a later run of the same rollback, and reads it too.
//!
//! Judged: for every object a step compares "as the session left it", its
//! ctime against E (cases 2 and 3) or the session's last event (case 4).
//! Before: the object's state then is the session's end state (the
//! `final` layout without a content hash: content is its size and mtime,
//! over the window of the rollback's own run). At or after: a conflict,
//! with why and that ctime. From then on every step is judged by state,
//! as with `final` events, never by time again.
//!
//! The record feeds the judgment only: it is not the session's `final`
//! events and does not change the plan (`has_final` stays false).
//!
//! Kept in the rollback transaction's `end_record` (a standalone
//! `rollback.sh`: next to the script, `<script>.end_record`): key=value
//! lines, then one line per object, fields split by `|` (times as
//! `stat -c %y` prints them with TZ=UTC0, so rollback.sh compares them as
//! they are). Pure.

const std = @import("std");
const event = @import("../events/event.zig");
const jsonread = @import("../view/jsonread.zig");
const model = @import("model.zig");
const planmod = @import("plan.zig");
const sessend = @import("sessend.zig");
const Value = jsonread.Value;

pub const NAME = "end_record";
pub const VERSION = 1;

/// Why an object is not the session's.
pub const Why = enum {
    /// Its ctime is at or after E (cases 2 and 3).
    end,
    /// At or after the session's last event (case 4).
    last,
    /// Case 4, and its own last change was about the last event: the two
    /// cannot be told apart.
    at_end,
    /// rollback.sh only: stat prints no nanoseconds.
    no_ns,
    /// A process of the session that the stop could not end (it sleeps
    /// uninterruptibly) may still change it.
    running,
    /// In memory only (never written): a process the session left running
    /// may have changed it; judged again after its stop.
    provisional,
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
    /// E is a later boot's start (case 3) and it changed after the
    /// session's last event: counted as the session's, and listed.
    late: bool = false,
};

pub const Verdict = union(enum) {
    /// The session's: its state when the record was taken.
    state: State,
    /// Changed at or after the session's end. `ctime`: null for `no_ns`
    /// only (rollback.sh had no time to judge by, and writes `-`).
    changed: struct { why: Why, ctime: ?event.Time },
    /// Not found where the session left it when the record was taken.
    missing,
};

pub const Head = struct {
    steps: usize,
    objs: usize,
    /// "hostgraph" or "rollback.sh".
    taken_by: []const u8,
    /// When it was taken (CLOCK_REALTIME, ns).
    at_ns: i64,
    case: sessend.Case,
    /// How long the pass that took it ran; null: not in the file (one
    /// written before the field).
    ms: ?u64 = null,
};

pub const Record = struct {
    head: Head,
    /// Per plan object (Plan.start.len): its verdict, null where no step
    /// judges it.
    v: []?Verdict,
};

/// The objects a step judges against the session's end state (exec.zig
/// vsFinal): what a restore overwrites, what a replace or move displaces,
/// a file a remove takes away.
pub fn judged(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan) ![]bool {
    const out = try a.alloc(bool, p.start.len);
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

/// Where a step judges object `o`, when that is not where the log says
/// the session left it (`endPath`): the object is looked for there too. A
/// last rename that was logged and never ran (the machine or the
/// supervisor died before the syscall, or it failed) left the object at
/// its old name, which is the path of the step that puts it back.
pub fn otherPath(m: *const model.Model, p: planmod.Plan, o: u32) ?[]const u8 {
    const end = model.endPath(m, o) orelse "";
    for (p.steps) |s| {
        const here = switch (s.kind) {
            .restore, .remove => s.obj == o,
            .replace, .move => s.displaces == o,
            else => false,
        };
        if (here and !std.mem.eql(u8, s.path, end)) return s.path;
    }
    return null;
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
            if (av == .array and av.array.len > 0 and std.mem.eql(u8, Value.str(av.array[0]) orelse "", "stop")) continue;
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

/// A judged object's state as a `final` without a content hash, for
/// live.differsExcept.
pub fn asFinal(a: std.mem.Allocator, s: State) !Value {
    var fs: std.ArrayList(jsonread.Field) = .empty;
    try fs.append(a, .{ .key = "kind", .value = .{ .string = s.kind } });
    try fs.append(a, .{ .key = "mode", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{s.mode}) } });
    try fs.append(a, .{ .key = "uid", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{s.uid}) } });
    try fs.append(a, .{ .key = "gid", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{s.gid}) } });
    try fs.append(a, .{ .key = "size", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{s.size}) } });
    var tb: [32]u8 = undefined;
    try fs.append(a, .{ .key = "mtime", .value = .{ .string = try a.dupe(u8, s.mtime.format(&tb)) } });
    if (s.xah) |h| try fs.append(a, .{ .key = "xattrs_sha256", .value = .{ .string = h } });
    if (s.flags) |f| try fs.append(a, .{ .key = "flags", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{f}) } });
    if (s.projid) |pj| {
        const inner = try a.alloc(jsonread.Field, 1);
        inner[0] = .{ .key = "projid", .value = .{ .number = try std.fmt.allocPrint(a, "{d}", .{pj}) } };
        try fs.append(a, .{ .key = "fsx", .value = .{ .object = inner } });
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
/// with TZ=UTC0.
pub fn statTime(a: std.mem.Allocator, sec: i64, nsec: u32) ![]const u8 {
    const days = @divFloor(sec, 86400);
    const sod: u32 = @intCast(sec - days * 86400);
    // Civil from days (H. Hinnant).
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const mo = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @intFromBool(mo <= 2);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>9} +0000", .{
        @as(u64, @intCast(y)), @as(u64, @intCast(mo)), @as(u64, @intCast(d)), sod / 3600, sod / 60 % 60, sod % 60, nsec,
    });
}

/// The inverse of statTime (UTC, nine digits of nanoseconds).
pub fn parseStatTime(s: []const u8) ?event.Time {
    // YYYY-MM-DD HH:MM:SS.nnnnnnnnn +0000
    if (s.len != 35 or s[4] != '-' or s[7] != '-' or s[10] != ' ' or s[13] != ':' or s[16] != ':' or s[19] != '.' or
        !std.mem.eql(u8, s[29..], " +0000")) return null;
    const num = struct {
        fn f(x: []const u8) ?i64 {
            for (x) |c| if (c < '0' or c > '9') return null;
            return std.fmt.parseInt(i64, x, 10) catch null;
        }
    }.f;
    var y = num(s[0..4]) orelse return null;
    const mo = num(s[5..7]) orelse return null;
    const d = num(s[8..10]) orelse return null;
    const hh = num(s[11..13]) orelse return null;
    const mi = num(s[14..16]) orelse return null;
    const ss = num(s[17..19]) orelse return null;
    const ns = num(s[20..29]) orelse return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31 or hh > 23 or mi > 59 or ss > 60) return null;
    // Days from civil (H. Hinnant).
    if (mo <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return .{ .sec = days * 86400 + hh * 3600 + mi * 60 + ss, .nsec = @intCast(ns) };
}

pub fn format(a: std.mem.Allocator, r: Record) ![]u8 {
    if (std.mem.findAny(u8, r.head.taken_by, "\n=|") != null) return error.BadField;
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "v={d}\nsteps={d}\nobjs={d}\ntaken_by={s}\nat_ns={d}\ncase={s}\n", .{
        VERSION, r.head.steps, r.head.objs, r.head.taken_by, r.head.at_ns, @tagName(r.head.case),
    });
    if (r.head.ms) |ms| try o.print(a, "ms={d}\n", .{ms});
    for (r.v, 0..) |x, i| {
        const v = x orelse continue;
        switch (v) {
            .state => |s| {
                if (std.mem.findAny(u8, s.kind, "|\n") != null) return error.BadField;
                try o.print(a, "{d}|{s}|{s}|{d}|{d}|{d}|{d}|{s}|{s}|", .{ i, if (s.late) "l" else "s", s.kind, s.mode, s.uid, s.gid, s.size, try statTime(a, s.mtime.sec, s.mtime.nsec), s.xah orelse "" });
                if (s.flags) |f| try o.appendSlice(a, try letters(a, f)) else try o.append(a, '-');
                try o.append(a, '|');
                if (s.projid) |pj| try o.print(a, "{d}", .{pj});
                try o.append(a, '\n');
            },
            .changed => |c| {
                if (c.why == .provisional) return error.Provisional;
                if (c.ctime == null and c.why != .no_ns) return error.BadField;
                try o.print(a, "{d}|c|{s}|{s}\n", .{ i, @tagName(c.why), if (c.ctime) |t| try statTime(a, t.sec, t.nsec) else "-" });
            },
            .missing => try o.print(a, "{d}|m\n", .{i}),
        }
    }
    try o.appendSlice(a, "end\n");
    return o.items;
}

pub const ParseError = error{ OutOfMemory, Bad, OtherPlan };

/// Strings are slices of `body`. `objs` is the plan's object count; a
/// record for another plan (step or object count, or a judged object
/// without a verdict) is error.OtherPlan; a malformed or cut one
/// error.Bad.
pub fn parse(a: std.mem.Allocator, body: []const u8, steps: usize, objs: usize, want: []const bool) ParseError!Record {
    var h: Head = .{ .steps = 0, .objs = 0, .taken_by = "", .at_ns = 0, .case = .last_event };
    var seen: u8 = 0;
    const v = try a.alloc(?Verdict, objs);
    @memset(v, null);
    var ended = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        if (ended) return error.Bad;
        if (std.mem.eql(u8, l, "end")) {
            ended = true;
            continue;
        }
        if (std.mem.findScalar(u8, l, '|') == null) {
            const eq = std.mem.findScalar(u8, l, '=') orelse return error.Bad;
            const k = l[0..eq];
            const x = l[eq + 1 ..];
            if (std.mem.eql(u8, k, "v")) {
                if (!std.mem.eql(u8, x, "1")) return error.Bad;
                seen |= 1;
            } else if (std.mem.eql(u8, k, "steps")) {
                h.steps = std.fmt.parseInt(usize, x, 10) catch return error.Bad;
                seen |= 2;
            } else if (std.mem.eql(u8, k, "objs")) {
                h.objs = std.fmt.parseInt(usize, x, 10) catch return error.Bad;
                seen |= 4;
            } else if (std.mem.eql(u8, k, "taken_by")) {
                h.taken_by = x;
            } else if (std.mem.eql(u8, k, "at_ns")) {
                h.at_ns = std.fmt.parseInt(i64, x, 10) catch return error.Bad;
            } else if (std.mem.eql(u8, k, "case")) {
                h.case = std.meta.stringToEnum(sessend.Case, x) orelse return error.Bad;
            } else if (std.mem.eql(u8, k, "ms")) {
                h.ms = std.fmt.parseInt(u64, x, 10) catch return error.Bad;
            }
            continue;
        }
        if (seen != 7) return error.Bad;
        if (h.steps != steps or h.objs != objs) return error.OtherPlan;
        var f = std.mem.splitScalar(u8, l, '|');
        const o = std.fmt.parseInt(usize, f.next().?, 10) catch return error.Bad;
        if (o >= objs) return error.Bad;
        const tag = f.next() orelse return error.Bad;
        if (std.mem.eql(u8, tag, "s") or std.mem.eql(u8, tag, "l")) {
            const kind = f.next() orelse return error.Bad;
            const mode = std.fmt.parseInt(u32, f.next() orelse return error.Bad, 10) catch return error.Bad;
            const uid = std.fmt.parseInt(u32, f.next() orelse return error.Bad, 10) catch return error.Bad;
            const gid = std.fmt.parseInt(u32, f.next() orelse return error.Bad, 10) catch return error.Bad;
            const size = std.fmt.parseInt(u64, f.next() orelse return error.Bad, 10) catch return error.Bad;
            const mt = parseStatTime(f.next() orelse return error.Bad) orelse return error.Bad;
            const xah = f.next() orelse return error.Bad;
            const fl = f.next() orelse return error.Bad;
            const pj = f.next() orelse return error.Bad;
            if (f.next() != null) return error.Bad;
            if (xah.len != 0 and xah.len != 64) return error.Bad;
            v[o] = .{ .state = .{
                .kind = kind,
                .mode = mode,
                .uid = uid,
                .gid = gid,
                .size = size,
                .mtime = mt,
                .xah = if (xah.len > 0) xah else null,
                .flags = if (std.mem.eql(u8, fl, "-")) null else (fromLetters(fl) orelse return error.Bad),
                .projid = if (pj.len == 0) null else (std.fmt.parseInt(u32, pj, 10) catch return error.Bad),
                .late = tag[0] == 'l',
            } };
        } else if (std.mem.eql(u8, tag, "c")) {
            const why = std.meta.stringToEnum(Why, f.next() orelse return error.Bad) orelse return error.Bad;
            if (why == .provisional) return error.Bad;
            const ts = f.next() orelse return error.Bad;
            const ct: ?event.Time = if (why == .no_ns and std.mem.eql(u8, ts, "-")) null else parseStatTime(ts) orelse return error.Bad;
            if (f.next() != null) return error.Bad;
            v[o] = .{ .changed = .{ .why = why, .ctime = ct } };
        } else if (std.mem.eql(u8, tag, "m")) {
            if (f.next() != null) return error.Bad;
            v[o] = .missing;
        } else return error.Bad;
    }
    if (!ended or seen != 7) return error.Bad;
    if (h.steps != steps or h.objs != objs) return error.OtherPlan;
    for (want, 0..) |w, o| if (w and v[o] == null) return error.OtherPlan;
    return .{ .head = h, .v = v };
}

test "statTime round trip" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]i64{ 0, 1, 951782400, 1600000000, 1766300000, 4102444800, -1, -86401 }) |sec| {
        const s = try statTime(a, sec, 123456789);
        const back = parseStatTime(s).?;
        try t.expectEqual(sec, back.sec);
        try t.expectEqual(@as(u32, 123456789), back.nsec);
    }
    try t.expectEqualStrings("2020-09-13 12:26:40.000000007 +0000", try statTime(a, 1600000000, 7));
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

test "a record rollback.sh wrote without nanoseconds" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = [_]bool{true};
    // As script.sh writes it when stat prints none (or mktemp failed).
    const body = "v=1\nsteps=1\nobjs=1\ntaken_by=rollback.sh\nat_ns=1600000000000000000\ncase=last_event\n0|c|no_ns|-\nend\n";
    const r = try parse(a, body, 1, 1, &want);
    try t.expectEqual(Why.no_ns, r.v[0].?.changed.why);
    try t.expect(r.v[0].?.changed.ctime == null);
    try t.expectEqualStrings(body, try format(a, r));
    // Any other verdict has its time.
    try t.expectError(error.Bad, parse(a, try std.mem.replaceOwned(u8, a, body, "no_ns", "last"), 1, 1, &want));
}

test "format and parse" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try a.alloc(?Verdict, 5);
    v[0] = .{ .state = .{ .kind = "file", .mode = 0o644, .uid = 0, .gid = 0, .size = 3, .mtime = .{ .sec = 1600000000, .nsec = 5 }, .xah = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .flags = 0x80, .projid = 0 } };
    v[1] = null;
    v[2] = .{ .changed = .{ .why = .end, .ctime = .{ .sec = 1600000001, .nsec = 0 } } };
    v[3] = .missing;
    v[4] = .{ .state = .{ .kind = "dir", .mode = 0o755, .uid = 1, .gid = 2, .size = 4096, .mtime = .{ .sec = 7, .nsec = 0 } } };
    const r = Record{ .head = .{ .steps = 9, .objs = 5, .taken_by = "hostgraph", .at_ns = 42, .case = .stopped, .ms = 17 }, .v = v };
    const body = try format(a, r);
    try t.expect(std.mem.indexOf(u8, body, "0|s|file|420|0|0|3|2020-09-13 12:26:40.000000005 +0000|" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ "|A|0\n") != null);
    try t.expect(std.mem.indexOf(u8, body, "4|s|dir|493|1|2|4096|1970-01-01 00:00:07.000000000 +0000||-|\n") != null);
    const want = [_]bool{ true, false, true, true, true };
    const back = try parse(a, body, 9, 5, &want);
    try t.expectEqualStrings("hostgraph", back.head.taken_by);
    try t.expectEqual(sessend.Case.stopped, back.head.case);
    try t.expectEqual(@as(?u64, 17), back.head.ms);
    // A record written before the field.
    const old = try std.mem.replaceOwned(u8, a, body, "ms=17\n", "");
    try t.expectEqual(@as(?u64, null), (try parse(a, old, 9, 5, &want)).head.ms);
    try t.expectEqual(@as(u32, 0x80), back.v[0].?.state.flags.?);
    try t.expect(back.v[1] == null);
    try t.expectEqual(Why.end, back.v[2].?.changed.why);
    try t.expect(back.v[3].? == .missing);
    try t.expect(back.v[4].?.state.flags == null and back.v[4].?.state.xah == null and back.v[4].?.state.projid == null);
    // Another plan, a judged object without a verdict, a cut file.
    try t.expectError(error.OtherPlan, parse(a, body, 8, 5, &want));
    const want2 = [_]bool{ true, true, true, true, true };
    try t.expectError(error.OtherPlan, parse(a, body, 9, 5, &want2));
    try t.expectError(error.Bad, parse(a, body[0 .. body.len - 4], 9, 5, &want));
    // Never a provisional verdict on disk.
    v[2] = .{ .changed = .{ .why = .provisional, .ctime = .{ .sec = 1, .nsec = 0 } } };
    try t.expectError(error.Provisional, format(a, r));
}
