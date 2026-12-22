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
//! E is a fact about the session: cases 2 to 4 are recorded once, in its
//! `end_state` file (endstate.zig), by the first run that judges by it,
//! the binary or rollback.sh, also one that then refuses; every later run
//! reads it and nobody moves it.

const std = @import("std");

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
