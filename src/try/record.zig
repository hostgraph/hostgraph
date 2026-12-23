//! `try.jsonl` (D19): the record of a `try`, in its transaction directory.
//! JSON lines like events.jsonl (`v`, `seq`, `ts`), plus `type`: armed,
//! watcher, keepalive, clock, clock_cancelled, check, notice, loss,
//! warned, confirmed, expired, aborted, rolled_back; and root_exit, which
//! the supervisor writes when it reaps the session's root. `events.jsonl`
//! stays closed at the session's end; this log keeps going until the
//! wait ends.
//!
//! Several processes write it (`try`, the watcher, `confirm`, the
//! backstop): each append takes an exclusive `flock` on the file, reads
//! the last complete line's `seq`, and writes one line with one write(2)
//! on an O_APPEND fd. A record appended with `sync` is fdatasync'ed
//! before `append` returns. Readers ignore a trailing line without '\n'
//! (a write cut short by power loss), as for events.jsonl.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");
const jsonread = @import("../view/jsonread.zig");
const own = @import("../own.zig");

pub const NAME = "try.jsonl";

pub const Type = enum {
    armed,
    watcher,
    keepalive,
    clock,
    clock_cancelled,
    check,
    notice,
    loss,
    warned,
    confirmed,
    expired,
    /// A person's `hostgraph rollback` took the decision (`requested`).
    requested,
    aborted,
    /// A check failed `--check-failures` times in a row: the decision
    /// `check_failed` (its name and output).
    check_failed,
    rolled_back,
    root_exit,
};

/// One record being built: `w` takes the record's own fields after
/// `v`, `seq`, `ts` and `type`, which `append` writes.
pub const Fields = struct {
    buf: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,
    w: json.W,

    pub fn init(a: std.mem.Allocator) *Fields {
        const f = a.create(Fields) catch @panic("out of memory");
        f.* = .{ .a = a, .w = undefined };
        f.w = .{ .buf = &f.buf, .gpa = a, .need_comma = true };
        return f;
    }
};

/// The seq after the last complete line of `body` (0 for none).
pub fn nextSeq(body: []const u8) u64 {
    var end = body.len;
    // Ignore a trailing line without '\n'.
    while (end > 0 and body[end - 1] != '\n') end -= 1;
    if (end == 0) return 0;
    const before = body[0 .. end - 1];
    const start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
    const line = before[start..];
    const k = "\"seq\":";
    const at = std.mem.find(u8, line, k) orelse return 0;
    var i = at + k.len;
    const s = i;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
    const n = std.fmt.parseInt(u64, line[s..i], 10) catch return 0;
    return n + 1;
}

/// The line for one record (with '\n').
pub fn encode(a: std.mem.Allocator, seq: u64, ts_sec: i64, ts_nsec: i64, t: Type, fields: []const u8) ![]u8 {
    var tb: [24]u8 = undefined;
    const ts = json.formatTs(&tb, ts_sec, ts_nsec);
    return std.fmt.allocPrint(a, "{{\"v\":1,\"seq\":{d},\"ts\":\"{s}\",\"type\":\"{s}\"{s}}}\n", .{ seq, ts, @tagName(t), fields });
}

/// Appends one record to `<txdir>/try.jsonl`. Returns its seq.
pub fn append(a: std.mem.Allocator, txdir: []const u8, t: Type, f: ?*Fields, sync: bool) !u64 {
    return (try appendUnless(a, txdir, t, f, sync, &.{})) orelse unreachable;
}

/// Appends one record unless the log already holds a record of one of
/// the types in `unless` (null then: nothing written); the check and the
/// write are under the file's lock. Not an arbiter (that is the decision,
/// decision.zig): it keeps a follower's `confirmed` from doubling one.
pub fn appendUnless(a: std.mem.Allocator, txdir: []const u8, t: Type, f: ?*Fields, sync: bool, unless: []const Type) !?u64 {
    const p = try std.fmt.allocPrintSentinel(a, "{s}/" ++ NAME, .{txdir}, 0);
    const fd = try sys.open(p, sys.O_RDWR | sys.O_APPEND | sys.O_CREAT | sys.O_CLOEXEC, 0o600);
    defer sys.close(fd);
    try sys.flock(fd, sys.LOCK_EX);
    // The file is small (tens of records): read it whole when a check
    // needs it, else its tail (the last line's seq).
    const size = try sys.lseek(fd, 0, 2);
    const tail_len: u64 = if (unless.len > 0) size else @min(size, 64 * 1024);
    const tail = try a.alloc(u8, @intCast(tail_len));
    var got: usize = 0;
    while (got < tail.len) {
        const n = try sys.pread(fd, tail[got..], size - tail_len + got);
        if (n == 0) break;
        got += n;
    }
    if (unless.len > 0) {
        const recs = try parseAll(a, tail[0..got]);
        for (unless) |u| if (last(recs, u) != null) return null;
    }
    const seq = nextSeq(tail[0..got]);
    // A cut-short last line (power loss) would glue onto ours: end it.
    var lead: []const u8 = "";
    if (got > 0 and tail[got - 1] != '\n') lead = "\n";
    const now = sys.clockRealtime();
    const line = try encode(a, seq, now.sec, now.nsec, t, if (f) |x| x.buf.items else "");
    const all = try std.mem.concat(a, u8, &.{ lead, line });
    try sys.writeAll(fd, all);
    if (sync) try sys.fdatasync(fd);
    return seq;
}

/// Every complete record of `<txdir>/try.jsonl` (empty if there is none).
pub fn readAll(a: std.mem.Allocator, txdir: []const u8) ![]jsonread.Value {
    const p = try std.fmt.allocPrintSentinel(a, "{s}/" ++ NAME, .{txdir}, 0);
    const fd = sys.open(p, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch |e| {
        if (sys.last_errno == sys.ENOENT) return &.{};
        return e;
    };
    defer sys.close(fd);
    var body: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        try body.appendSlice(a, buf[0..n]);
    }
    return parseAll(a, body.items);
}

pub fn parseAll(a: std.mem.Allocator, body: []const u8) ![]jsonread.Value {
    var out: std.ArrayList(jsonread.Value) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        // The last piece has no '\n' after it: empty, or cut short.
        if (it.peek() == null) break;
        if (l.len == 0) continue;
        const v = jsonread.parse(a, l) catch continue;
        try out.append(a, v);
    }
    return out.items;
}

/// The records, with three answers (own.zig): a file without its `armed`
/// record, the first one written, is damaged. A complete line that does
/// not parse is a write cut short that a later one ended: skipped.
pub fn load(a: std.mem.Allocator, txdir: []const u8) own.Answer([]jsonread.Value) {
    const p = std.fmt.allocPrint(a, "{s}/" ++ NAME, .{txdir}) catch return .{ .err = "out of memory" };
    return switch (own.read(a, p, 64 << 20)) {
        .absent => .absent,
        .err => |e| .{ .err = e },
        .there => |b| blk: {
            const recs = parseAll(a, b) catch break :blk .{ .err = "out of memory" };
            if (last(recs, .armed) == null) break :blk .{ .err = "damaged: no `armed` record" };
            break :blk .{ .there = recs };
        },
    };
}

/// The last record of type `t`, if any.
pub fn last(recs: []const jsonread.Value, t: Type) ?jsonread.Value {
    var i = recs.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, jsonread.Value.str(recs[i].get("type")) orelse "", @tagName(t))) return recs[i];
    }
    return null;
}

test nextSeq {
    try std.testing.expectEqual(@as(u64, 0), nextSeq(""));
    try std.testing.expectEqual(@as(u64, 1), nextSeq("{\"v\":1,\"seq\":0,\"type\":\"armed\"}\n"));
    try std.testing.expectEqual(@as(u64, 8), nextSeq("{\"v\":1,\"seq\":6}\n{\"v\":1,\"seq\":7}\n{\"v\":1,\"se"));
}

test "encode and parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = Fields.init(a);
    try f.w.fieldStr("source", "exit");
    try f.w.fieldInt("deadline_boot_ns", @as(u64, 123));
    const l0 = try encode(a, 0, 1_797_000_000, 5_000_000, .armed, "");
    const l1 = try encode(a, 1, 1_797_000_001, 0, .clock, f.buf.items);
    const body = try std.mem.concat(a, u8, &.{ l0, l1, "{\"v\":1,\"seq\":2,\"ty" });
    const recs = try parseAll(a, body);
    try std.testing.expectEqual(@as(usize, 2), recs.len);
    try std.testing.expectEqualStrings("clock", jsonread.Value.str(recs[1].get("type")).?);
    try std.testing.expectEqualStrings("exit", jsonread.Value.str(recs[1].get("source")).?);
    try std.testing.expectEqual(@as(?i64, 123), jsonread.Value.int(recs[1].get("deadline_boot_ns")));
    try std.testing.expect(last(recs, .clock) != null);
    try std.testing.expect(last(recs, .confirmed) == null);
    try std.testing.expectEqual(@as(u64, 2), nextSeq(body));
}

test {
    std.testing.refAllDecls(@This());
}
