//! The clock of a `try` (phase 3 step 5): pure. One deadline per `try`,
//! from the clocks that run:
//! - a firm clock (`exit`: the root exited; `crash`: the supervisor died
//!   without ending the session; `max`: the maximum duration), which
//!   nothing cancels;
//! - a `loss` clock (a loss signal while the root runs), which life on
//!   the connection cancels.
//! The earliest start holds: a root that exits while a `loss` clock runs
//! keeps that deadline, and the clock becomes an `exit` clock that life
//! no longer cancels. The deadline is the start plus DUR. Times are
//! CLOCK_BOOTTIME ns (a restarted watcher keeps the deadline; a reboot
//! ends the `try` through the boot units anyway).

const std = @import("std");

pub const Source = enum { exit, crash, loss, max };

pub const Running = struct {
    source: Source,
    start_ns: u64,
    /// For `loss`: the signal that started it (idle, unacked, keepalive).
    signal: []const u8 = "",
};

pub const Clock = struct {
    dur_ns: u64,
    firm: ?Running = null,
    loss: ?Running = null,
    /// The deadline in the armed marker (arm.setDeadline: try.jsonl could
    /// not be read): it stands whatever else starts, nothing cancels it.
    fixed: ?u64 = null,

    /// What a change produces, for the record: a `clock` record (a new
    /// clock or a change of its source), a `clock_cancelled` record, or
    /// nothing (the change does not move anything).
    pub const Change = union(enum) {
        none,
        started: Running,
        cancelled: struct { signal: []const u8, evidence: []const u8 },
    };

    pub fn running(c: *const Clock) bool {
        return c.fixed != null or c.firm != null or c.loss != null;
    }

    /// The clock that sets the deadline (the earliest start).
    pub fn current(c: *const Clock) ?Running {
        if (c.firm) |f| {
            if (c.loss) |l| if (l.start_ns < f.start_ns) return l;
            return f;
        }
        return c.loss;
    }

    pub fn deadline(c: *const Clock) ?u64 {
        if (c.fixed) |f| return f;
        const r = c.current() orelse return null;
        return r.start_ns + c.dur_ns;
    }

    fn firmAt(c: *Clock, s: Source, t: u64) Change {
        if (c.firm) |f| if (f.start_ns <= t) return .none;
        // The root exits while a loss clock runs: the exit clock keeps
        // the loss clock's start ("the earliest start holds").
        var start = t;
        if (s == .exit or s == .crash) if (c.loss) |l| {
            if (l.start_ns < start) start = l.start_ns;
            c.loss = null;
        };
        c.firm = .{ .source = s, .start_ns = start };
        return .{ .started = c.firm.? };
    }

    /// The session's root exited at `t`.
    pub fn onExit(c: *Clock, t: u64) Change {
        return c.firmAt(.exit, t);
    }

    /// The supervisor died without ending the session (found at `t`).
    pub fn onCrash(c: *Clock, t: u64) Change {
        return c.firmAt(.crash, t);
    }

    /// The maximum duration was reached at `t`. A running loss clock
    /// stays (it may be earlier, and cancellable); the max clock is firm.
    pub fn onMax(c: *Clock, t: u64) Change {
        if (c.firm) |f| if (f.start_ns <= t) return .none;
        c.firm = .{ .source = .max, .start_ns = t };
        return .{ .started = c.firm.? };
    }

    /// A loss signal fired at `t`. Nothing new if any clock runs already
    /// that is not later.
    pub fn onLoss(c: *Clock, signal: []const u8, t: u64) Change {
        if (c.loss != null) return .none;
        if (c.firm) |f| if (f.start_ns <= t) return .none;
        c.loss = .{ .source = .loss, .start_ns = t, .signal = signal };
        return .{ .started = c.loss.? };
    }

    /// Life on the connection (an ACK, the probe count back to 0, a typed
    /// line): cancels a loss clock, never a firm one.
    pub fn onLife(c: *Clock, evidence: []const u8) Change {
        const l = c.loss orelse return .none;
        c.loss = null;
        return .{ .cancelled = .{ .signal = l.signal, .evidence = evidence } };
    }
};

test "the marker's deadline stands" {
    const t = std.testing;
    var c: Clock = .{ .dur_ns = 100, .fixed = 500 };
    try t.expect(c.running());
    _ = c.onExit(10);
    try t.expectEqual(@as(?u64, 500), c.deadline());
    _ = c.onLoss("idle", 5);
    _ = c.onLife("ack");
    try t.expectEqual(@as(?u64, 500), c.deadline());
}

/// When to warn: 60 s before the deadline (at once if the clock started
/// less than 60 s before it).
pub const WARN_BEFORE_NS: u64 = 60 * std.time.ns_per_s;

pub fn warnAt(deadline_ns: u64) u64 {
    return if (deadline_ns > WARN_BEFORE_NS) deadline_ns - WARN_BEFORE_NS else 0;
}

const s_ = std.time.ns_per_s;

test "exit clock" {
    var c: Clock = .{ .dur_ns = 300 * s_ };
    try std.testing.expect(c.deadline() == null);
    try std.testing.expect(c.onExit(10 * s_) == .started);
    try std.testing.expectEqual(@as(?u64, 310 * s_), c.deadline());
    // Life never cancels a firm clock.
    try std.testing.expect(c.onLife("ack") == .none);
    try std.testing.expectEqual(@as(?u64, 310 * s_), c.deadline());
    // A later exit or loss changes nothing.
    try std.testing.expect(c.onLoss("idle", 20 * s_) == .none);
    try std.testing.expect(c.onCrash(30 * s_) == .none);
}

test "loss, life, loss again" {
    var c: Clock = .{ .dur_ns = 300 * s_ };
    try std.testing.expect(c.onLoss("unacked", 5 * s_) == .started);
    try std.testing.expectEqual(@as(?u64, 305 * s_), c.deadline());
    const ch = c.onLife("ack");
    try std.testing.expectEqualStrings("unacked", ch.cancelled.signal);
    try std.testing.expect(c.deadline() == null);
    try std.testing.expect(c.onLoss("keepalive", 50 * s_) == .started);
    try std.testing.expectEqual(@as(?u64, 350 * s_), c.deadline());
}

test "root exits during a loss clock: the loss start holds, firm" {
    var c: Clock = .{ .dur_ns = 300 * s_ };
    _ = c.onLoss("idle", 5 * s_);
    const ch = c.onExit(100 * s_);
    try std.testing.expectEqual(Source.exit, ch.started.source);
    try std.testing.expectEqual(@as(u64, 5 * s_), ch.started.start_ns);
    try std.testing.expectEqual(@as(?u64, 305 * s_), c.deadline());
    try std.testing.expect(c.onLife("typed line") == .none);
    try std.testing.expectEqual(@as(?u64, 305 * s_), c.deadline());
}

test "max during a loss clock: the loss clock leads until cancelled" {
    var c: Clock = .{ .dur_ns = 300 * s_ };
    _ = c.onLoss("keepalive", 5 * s_);
    try std.testing.expect(c.onMax(60 * s_) == .started);
    try std.testing.expectEqual(@as(?u64, 305 * s_), c.deadline());
    try std.testing.expectEqual(Source.loss, c.current().?.source);
    _ = c.onLife("probes 0");
    try std.testing.expectEqual(@as(?u64, 360 * s_), c.deadline());
    try std.testing.expectEqual(Source.max, c.current().?.source);
}

test warnAt {
    try std.testing.expectEqual(@as(u64, 240 * s_), warnAt(300 * s_));
    try std.testing.expectEqual(@as(u64, 0), warnAt(30 * s_));
}
