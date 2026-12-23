//! The decision of a `try` (phase 3 step 5, D15): `<txdir>/decision`, one
//! per `try`, `confirmed`, `expired` or `requested` (a person's
//! `hostgraph rollback` before the deadline: the deadline's rollback
//! started early, Q2). It is the only arbiter between
//! `confirm` and the deadline: whoever creates it decides, the other reads
//! it and says what happened. Created by one exclusive operation: a temp
//! file with the whole content, synced, then link(2) to `decision` (EEXIST:
//! someone decided first), then the directory synced. Nothing acts on a
//! decision before it is durable: not a rollback step, not the removal of
//! the marker, the watcher or the timer. A crash before the directory sync
//! may lose an undurable decision, never one anybody acted on.
//!
//! Plain `key=value` lines, as the markers are: `kind`, `ts` (UTC, as in the logs),
//! `by` (`confirm`, `watcher`, `backstop`, `rollback --unattended REASON`),
//! `pid`. The `confirmed` and `expired` records of try.jsonl are written
//! after it, by the winner: they describe, they do not decide.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");
const own = @import("../own.zig");
const pending = @import("../pending.zig");
const arm = @import("arm.zig");
const record = @import("record.zig");

pub const NAME = "decision";

pub const Kind = enum {
    confirmed,
    expired,
    requested,
    /// A health check failed `--check-failures` times in a row (phase 3
    /// step 6): the watcher rolls back before the deadline.
    check_failed,

    /// Rolled back: everything but `confirmed`.
    pub fn rollsBack(k: Kind) bool {
        return k != .confirmed;
    }

    /// The unattended rollback's reason for this decision.
    pub fn reason(k: Kind) [:0]const u8 {
        return switch (k) {
            .confirmed, .expired => "expired",
            .requested => "requested",
            .check_failed => "check-failed",
        };
    }
};

pub const Decision = struct {
    kind: Kind,
    ts: []const u8,
    by: []const u8,
    pid: i64 = 0,
    /// The decider's start (`/proc/PID/stat` field 22): a follower leaves
    /// the rest to a decider that still runs.
    start_ticks: u64 = 0,
    /// The decider's boot: in another boot it is gone, whatever runs
    /// under its pid now.
    boot: []const u8 = "",
};

pub const Outcome = union(enum) {
    /// This call decided.
    won: Decision,
    /// Someone decided first: what they decided.
    lost: Decision,
};

pub fn format(a: std.mem.Allocator, d: Decision) ![]u8 {
    return std.fmt.allocPrint(a, "kind={s}\nts={s}\nby={s}\npid={d}\nstart_ticks={d}\nboot={s}\n", .{ @tagName(d.kind), d.ts, d.by, d.pid, d.start_ticks, d.boot });
}

pub fn parse(body: []const u8) ?Decision {
    var d: Decision = .{ .kind = .expired, .ts = "", .by = "" };
    var have_kind = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const eq = std.mem.findScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = l[eq + 1 ..];
        if (std.mem.eql(u8, k, "kind")) {
            d.kind = std.meta.stringToEnum(Kind, v) orelse return null;
            have_kind = true;
        } else if (std.mem.eql(u8, k, "ts")) {
            d.ts = v;
        } else if (std.mem.eql(u8, k, "by")) {
            d.by = v;
        } else if (std.mem.eql(u8, k, "pid")) {
            d.pid = std.fmt.parseInt(i64, v, 10) catch 0;
        } else if (std.mem.eql(u8, k, "boot")) {
            d.boot = v;
        } else if (std.mem.eql(u8, k, "start_ticks")) {
            d.start_ticks = std.fmt.parseInt(u64, v, 10) catch 0;
        }
    }
    return if (have_kind) d else null;
}

fn thisBoot() []const u8 {
    const S = struct {
        var buf: [64]u8 = undefined;
    };
    return std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &S.buf) catch "", "\n");
}

/// The decider still runs: same boot, same pid and start.
pub fn deciderAlive(d: Decision) bool {
    if (d.pid <= 0 or d.start_ticks == 0) return false;
    if (d.boot.len > 0 and !std.mem.eql(u8, d.boot, thisBoot())) return false;
    return @import("watch.zig").sameProcess(@intCast(d.pid), d.start_ticks);
}

/// What an unattended process goes by.
pub const Fate = union(enum) {
    undecided,
    decided: Decision,
    /// It is there and cannot be read, nothing else says what it was, and
    /// the `try` is not armed any more: nothing runs unattended.
    unknown: []const u8,
};

/// The decision of the `try` in `txdir`, if one was made, made durable
/// first (the directory synced): whoever acts on a decision it did not
/// make acts only on a durable one. One that cannot be read is tried
/// again (own.zig), then the evidence says what it was.
pub fn follow(a: std.mem.Allocator, txdir: []const u8) Fate {
    const why = while (true) switch (read(a, txdir)) {
        .absent => return .undecided,
        .there => |d| {
            syncDir(a, txdir);
            return .{ .decided = d };
        },
        .err => |e| if (!own.again()) break e,
    };
    // Read after the last try of the file: a `confirm` that has just
    // decided needs a moment for its record and the marker.
    const tx = std.fs.path.basename(txdir);
    const Seen = struct { kind: Kind, what: []const u8 };
    const s: Seen = if (pending.of(a, tx).orNull()) |rid|
        .{ .kind = .expired, .what = std.fmt.allocPrint(a, "its rollback {s} is pending", .{rid}) catch "its rollback is pending" }
    else if (recorded(record.load(a, txdir).orNull() orelse &.{})) |k|
        .{ .kind = k, .what = std.fmt.allocPrint(a, record.NAME ++ " says {s}", .{@tagName(k)}) catch record.NAME }
    else if (own.exists(std.fmt.allocPrint(a, arm.ARMED_DIR ++ "/{s}", .{tx}) catch ""))
        .{ .kind = .expired, .what = "nothing says it was confirmed, and it is still armed" }
    else
        return .{ .unknown = why };
    return .{ .decided = .{
        .kind = s.kind,
        .ts = "a time not known",
        .by = std.fmt.allocPrint(a, "{s}/" ++ NAME ++ " cannot be read, {s}; {s}", .{ txdir, why, s.what }) catch NAME ++ " cannot be read",
    } };
}

/// The decision the records of the `try` tell of.
fn recorded(recs: []const @import("../view/jsonread.zig").Value) ?Kind {
    if (record.last(recs, .confirmed) != null) return .confirmed;
    if (record.last(recs, .requested) != null) return .requested;
    if (record.last(recs, .check_failed) != null) return .check_failed;
    if (record.last(recs, .expired) != null or record.last(recs, .rolled_back) != null) return .expired;
    return null;
}

fn syncDir(a: std.mem.Allocator, txdir: []const u8) void {
    const dz = a.dupeSentinel(u8, txdir, 0) catch return;
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(dfd);
    sys.fsync(dfd) catch {};
}

/// The decision of the `try` in `txdir`, if one was made (for messages:
/// nothing may act on it, see `follow`).
pub fn read(a: std.mem.Allocator, txdir: []const u8) own.Answer(Decision) {
    const p = std.fmt.allocPrint(a, "{s}/" ++ NAME, .{txdir}) catch return .{ .err = "out of memory" };
    return switch (own.read(a, p, 1 << 16)) {
        .absent => .absent,
        .err => |e| .{ .err = e },
        .there => |b| .{ .there = parse(b) orelse return .{ .err = "damaged" } },
    };
}

/// Decides `kind`, unless someone decided first. The decision is durable
/// (file and directory synced) when this returns `won`. One that is there
/// and cannot be read: by hand an error, unattended as `follow` says.
pub fn take(a: std.mem.Allocator, txdir: []const u8, kind: Kind, by: []const u8) !Outcome {
    const dz = try a.dupeSentinel(u8, txdir, 0);
    const dfd = try sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dfd);
    if (try first(a, txdir)) |d| {
        try sys.fsync(dfd);
        return .{ .lost = d };
    }
    var tb: [24]u8 = undefined;
    const now = sys.clockRealtime();
    const d: Decision = .{ .kind = kind, .ts = try a.dupe(u8, json.formatTs(&tb, now.sec, now.nsec)), .by = by, .pid = sys.getpid(), .start_ticks = @import("arming.zig").selfStartTicks(), .boot = try a.dupe(u8, thisBoot()) };
    var nb: [64]u8 = undefined;
    const tmp = sys.bufPrintZ(&nb, ".decision.{d}.tmp", .{sys.getpid()});
    {
        // A temp left by a crash after its link is the decision's inode:
        // never written into, removed.
        sys.unlinkat(dfd, tmp, 0) catch {};
        const fd = try sys.openat(dfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, try format(a, d));
        try sys.fsync(fd);
    }
    defer sys.unlinkat(dfd, tmp, 0) catch {};
    sys.linkat(dfd, tmp, dfd, NAME, 0) catch {
        if (sys.last_errno == sys.EEXIST) {
            const other = (try first(a, txdir)) orelse return error.DecisionUnreadable;
            try sys.fsync(dfd);
            return .{ .lost = other };
        }
        return error.DecisionLink;
    };
    try sys.fsync(dfd);
    return .{ .won = d };
}

fn first(a: std.mem.Allocator, txdir: []const u8) !?Decision {
    if (!own.unattended) return switch (read(a, txdir)) {
        .there => |d| d,
        .absent => null,
        .err => error.DecisionUnreadable,
    };
    return switch (follow(a, txdir)) {
        .undecided => null,
        .decided => |d| d,
        .unknown => error.DecisionUnknown,
    };
}

test recorded {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const armed = "{\"v\":1,\"seq\":0,\"type\":\"armed\"}\n";
    try std.testing.expect(recorded(try record.parseAll(a, armed)) == null);
    try std.testing.expectEqual(Kind.confirmed, recorded(try record.parseAll(a, armed ++ "{\"type\":\"confirmed\"}\n")).?);
    try std.testing.expectEqual(Kind.requested, recorded(try record.parseAll(a, armed ++ "{\"type\":\"requested\"}\n{\"type\":\"rolled_back\"}\n")).?);
    try std.testing.expectEqual(Kind.expired, recorded(try record.parseAll(a, armed ++ "{\"type\":\"rolled_back\"}\n")).?);
}

test "format and parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d: Decision = .{ .kind = .confirmed, .ts = "2026-12-20T19:11:35.308Z", .by = "confirm", .pid = 42 };
    const p = parse(try format(a, d)).?;
    try std.testing.expectEqual(Kind.confirmed, p.kind);
    try std.testing.expectEqualStrings("confirm", p.by);
    try std.testing.expectEqual(@as(i64, 42), p.pid);
    try std.testing.expect(parse("by=x\n") == null);
    try std.testing.expect(parse("kind=maybe\n") == null);
}
