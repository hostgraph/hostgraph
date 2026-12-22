//! The session's end E (docs/rollback.md -> The session's end): the
//! earliest instant after which no process of the session could write, as
//! far as a rollback can prove it. A change before E is the session's; a
//! change after E is a conflict (judged by D17). In order:
//!   1. `finals`: session end finished; its `final` events are the end
//!      state (no instant needed);
//!   2. `stopped`: a rollback emptied the session's cgroup: that
//!      instant, durable before the supervisor is killed;
//!   3. `boot`: the session's boot is over: the start of the first later
//!      boot in which a rollback ran;
//!   4. `last_event`: none of these: the session's last event (a crashed
//!      session, D4).
//! E is a fact about the session: cases 2 to 4 are recorded once, in
//! `<session txdir>/session_end` (key=value lines), by the first run that
//! judges by it, the binary or rollback.sh, also one that then refuses;
//! every later run reads it and nobody moves it (`take`: an exclusive,
//! durable create).

const std = @import("std");
const sys = @import("../linux/sys.zig");

pub const NAME = "session_end";

pub const Case = enum { finals, stopped, boot, last_event };

pub const Rec = struct {
    case: Case,
    /// E on CLOCK_REALTIME (file times use it), ns.
    rt_ns: i64,
    /// The same instant on CLOCK_BOOTTIME, ns, and the boot it was taken
    /// in: a later clock step within that boot is seen from the change
    /// of REALTIME - BOOTTIME.
    bt_ns: i64,
    boot: []const u8,
};

pub fn format(a: std.mem.Allocator, r: Rec) ![]u8 {
    if (std.mem.findAny(u8, r.boot, "\n=") != null) return error.BadBoot;
    return std.fmt.allocPrint(a, "case={s}\nrt_ns={d}\nbt_ns={d}\nboot={s}\n", .{ @tagName(r.case), r.rt_ns, r.bt_ns, r.boot });
}

/// Values are slices of `body`.
pub fn parse(body: []const u8) ?Rec {
    var r: Rec = .{ .case = .last_event, .rt_ns = 0, .bt_ns = 0, .boot = "" };
    var have = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const eq = std.mem.findScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = l[eq + 1 ..];
        if (std.mem.eql(u8, k, "case")) {
            r.case = std.meta.stringToEnum(Case, v) orelse return null;
            have = true;
        } else if (std.mem.eql(u8, k, "rt_ns")) {
            r.rt_ns = std.fmt.parseInt(i64, v, 10) catch return null;
        } else if (std.mem.eql(u8, k, "bt_ns")) {
            r.bt_ns = std.fmt.parseInt(i64, v, 10) catch return null;
        } else if (std.mem.eql(u8, k, "boot")) {
            r.boot = v;
        }
    }
    if (!have or r.case == .finals or r.rt_ns <= 0) return null;
    return r;
}

/// The recorded E of the session in `txdir`: null without one.
pub fn read(a: std.mem.Allocator, txdir: []const u8) !?Rec {
    const p = try std.fmt.allocPrintSentinel(a, "{s}/" ++ NAME, .{txdir}, 0);
    const buf = try a.alloc(u8, 4096);
    const body = sys.readFile(p, buf) catch {
        if (sys.last_errno == sys.ENOENT) return null;
        return error.Unreadable;
    };
    return parse(body) orelse error.Malformed;
}

/// Records E, unless a run did before: what is recorded then, durable
/// (file and directory synced) when this returns.
pub fn take(a: std.mem.Allocator, txdir: []const u8, r: Rec) !Rec {
    const dfd = try sys.open(try a.dupeSentinel(u8, txdir, 0), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dfd);
    if (try read(a, txdir)) |have| {
        try sys.fsync(dfd);
        return have;
    }
    var nb: [64]u8 = undefined;
    const tmp = sys.bufPrintZ(&nb, "." ++ NAME ++ ".{d}.tmp", .{sys.getpid()});
    {
        // A temp left by a crash after its link is the record's inode:
        // never written into, removed.
        sys.unlinkat(dfd, tmp, 0) catch {};
        const fd = try sys.openat(dfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, try format(a, r));
        try sys.fsync(fd);
    }
    defer sys.unlinkat(dfd, tmp, 0) catch {};
    sys.linkat(dfd, tmp, dfd, NAME, 0) catch |e| {
        if (sys.last_errno != sys.EEXIST) return e;
    };
    try sys.fsync(dfd);
    return (try read(a, txdir)) orelse error.Unreadable;
}

/// The instant a ctime is compared with, on this boot's REALTIME clock,
/// moved so that a clock step makes changes conflicts, never the
/// session's:
/// - in E's boot, a step back since E (REALTIME - BOOTTIME smaller now)
///   moves E back by the step; a step forward changes nothing;
/// - in a later boot (whose clock E's boot's offsets say nothing about),
///   E is at most this boot's start on this boot's clock: what this boot
///   changed is after it.
/// Not seen: a step back and forward again between E and now within one
/// boot (the net offset is what is compared), and a step in a boot
/// between E's and this one whose changes are judged here.
pub fn threshold(r: Rec, now_rt: i64, now_bt: i64, now_boot: []const u8) i64 {
    if (std.mem.eql(u8, r.boot, now_boot)) {
        const d = (now_rt - now_bt) - (r.rt_ns - r.bt_ns);
        return r.rt_ns + @min(d, 0);
    }
    return @min(r.rt_ns, now_rt - now_bt);
}

/// For the report: what set E.
pub fn why(c: Case) []const u8 {
    return switch (c) {
        .finals => "session end recorded it",
        .stopped => "a rollback emptied the session's cgroup",
        .boot => "the session's boot is over: the start of the first later boot a rollback ran in",
        .last_event => "the session's last event (its end is not recorded)",
    };
}

test "format, parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = parse(try format(arena.allocator(), .{ .case = .stopped, .rt_ns = 1_700_000_000_123_456_789, .bt_ns = 5_000_000_000, .boot = "b1" })).?;
    try std.testing.expectEqual(Case.stopped, r.case);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123_456_789), r.rt_ns);
    try std.testing.expectEqualStrings("b1", r.boot);
    try std.testing.expectEqual(Case.last_event, parse("case=last_event\nrt_ns=5\nbt_ns=1\nboot=b\n").?.case);
    try std.testing.expect(parse("case=finals\nrt_ns=1\n") == null);
    try std.testing.expect(parse("case=boot\n") == null);
}

test threshold {
    const t = std.testing;
    const e: Rec = .{ .case = .stopped, .rt_ns = 1000_000, .bt_ns = 100_000, .boot = "b1" };
    // Same boot, no step.
    try t.expectEqual(@as(i64, 1000_000), threshold(e, 1500_000, 600_000, "b1"));
    // A step back by 300 us: E moves back with it.
    try t.expectEqual(@as(i64, 700_000), threshold(e, 1200_000, 600_000, "b1"));
    // A step forward: unchanged.
    try t.expectEqual(@as(i64, 1000_000), threshold(e, 1900_000, 600_000, "b1"));
    // A later boot whose clock is behind E: its start.
    try t.expectEqual(@as(i64, 800_000), threshold(e, 850_000, 50_000, "b2"));
    // A later boot after E: E.
    try t.expectEqual(@as(i64, 1000_000), threshold(e, 5000_000, 50_000, "b2"));
}
