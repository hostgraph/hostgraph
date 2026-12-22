//! The session's end E (docs/rollback.md -> The session's end): the
//! earliest instant after which no process of the session could write, as
//! far as a rollback can prove it. A change before E is the session's; a
//! change after E is a conflict (judged by D17). In order:
//!   1. `finals`: session end finished; its `final` events are the end
//!      state (no instant needed);
//!   2. `stopped`: this rollback emptied the session's cgroup: that
//!      instant, durable before the supervisor is killed;
//!   3. `boot`: the session's boot is over: the start of the first later
//!      boot in which the rollback ran, recorded on that pass;
//!   4. `last_event`: none of these: the session's last event (a crashed
//!      session, D4).
//! Cases 2 and 3 are kept in the rollback transaction's `session_end`
//! (key=value lines, read by `rollback.sh --pending` too) and in its
//! meta.json; a `rollback.sh` run by hand keeps its own next to the
//! script (`<script>.session_end`). Pure.

const std = @import("std");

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
    if (!have or (r.case != .stopped and r.case != .boot) or r.rt_ns <= 0) return null;
    return r;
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
        .stopped => "this rollback emptied the session's cgroup",
        .boot => "the session's boot is over: the start of the first later boot this rollback ran in",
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
