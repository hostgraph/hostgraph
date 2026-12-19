//! Loss signals (phase 3 step 5, D13 as decided at the step 1 review):
//! pure decisions over samples. The watcher samples the login socket's
//! TCP_INFO every 5 s (sock_diag, read-only) and follows the session's
//! step events for the idle limit. A signal only starts a `loss` clock;
//! life on the connection cancels it (clock.zig).
//!
//! - (d) unacked output: `unacked` > 0 and no ACK for 90 s is a loss; an
//!   ACK (the time since the last one falls, or nothing is unacked any
//!   more) is life.
//! - (e) keepalive: 3 unanswered probes are a loss; the count back to 0
//!   is life (spike 1a: 39-41 s after a silent cut with 30/10/127; back
//!   to 0 within 9-11 s of an answer).
//! - idle: at the prompt (after a step's end, before the next typed
//!   line) for `--idle` is a loss; a typed line is life.

const std = @import("std");
const TcpInfo = @import("../linux/sockdiag.zig").TcpInfo;

pub const SAMPLE_MS: u64 = 5_000;
pub const UNACKED_MS: u32 = 90_000;
pub const PROBES: u8 = 3;

pub const Signal = union(enum) {
    none,
    loss: []const u8,
    life: []const u8,
};

/// The login socket's signals, (d) and (e), across samples.
pub const Socket = struct {
    keepalive: bool,
    /// The signal that fired and has not seen life since.
    fired: ?[]const u8 = null,
    prev_last_ack: ?u32 = null,

    pub fn sample(s: *Socket, t: TcpInfo) Signal {
        const prev = s.prev_last_ack;
        s.prev_last_ack = t.last_ack_recv;
        if (s.fired) |f| {
            const acked = t.unacked == 0 or (prev != null and t.last_ack_recv < prev.?);
            if (std.mem.eql(u8, f, "unacked") and acked) {
                s.fired = null;
                return .{ .life = "an ACK of the outstanding output" };
            }
            if (std.mem.eql(u8, f, "keepalive") and t.probes == 0) {
                s.fired = null;
                return .{ .life = "the keepalive probe count back to 0" };
            }
            return .none;
        }
        if (t.unacked > 0 and t.last_ack_recv >= UNACKED_MS) {
            s.fired = "unacked";
            return .{ .loss = "unacked" };
        }
        if (s.keepalive and t.probes >= PROBES) {
            s.fired = "keepalive";
            return .{ .loss = "keepalive" };
        }
        return .none;
    }

    /// The socket is gone (sshd closed it): not a loss signal by itself,
    /// the hangup is (the root gets SIGHUP and exits: an `exit` clock).
    pub fn gone(s: *Socket) void {
        s.fired = null;
    }
};

/// The idle limit: from the step events (`step` at a typed line,
/// `step_end` at its end). Times in ms of one clock.
pub const Idle = struct {
    limit_ms: u64,
    /// At the prompt since (the last step's end, or the session's start).
    prompt_since: ?u64,
    fired: bool = false,

    pub fn typedLine(i: *Idle) Signal {
        i.prompt_since = null;
        if (i.fired) {
            i.fired = false;
            return .{ .life = "a typed line" };
        }
        return .none;
    }

    pub fn stepEnd(i: *Idle, t: u64) void {
        i.prompt_since = t;
    }

    pub fn check(i: *Idle, now: u64) Signal {
        if (i.limit_ms == 0 or i.fired) return .none;
        const since = i.prompt_since orelse return .none;
        if (now >= since + i.limit_ms) {
            i.fired = true;
            return .{ .loss = "idle" };
        }
        return .none;
    }

    /// The idle limit's deadline (for the watcher's next wakeup).
    pub fn due(i: *const Idle) ?u64 {
        if (i.limit_ms == 0 or i.fired) return null;
        return (i.prompt_since orelse return null) + i.limit_ms;
    }
};

fn ti(unacked: u32, last_ack: u32, probes: u8) TcpInfo {
    return .{ .state = 1, .retransmits = 0, .probes = probes, .backoff = 0, .unacked = unacked, .last_ack_recv = last_ack, .last_data_sent = 0 };
}

test "unacked output: loss at 90 s, life at the next ACK" {
    var s: Socket = .{ .keepalive = true };
    try std.testing.expect(s.sample(ti(1, 60_000, 0)) == .none);
    try std.testing.expectEqualStrings("unacked", s.sample(ti(1, 90_000, 0)).loss);
    try std.testing.expect(s.sample(ti(1, 95_000, 0)) == .none);
    try std.testing.expect(s.sample(ti(1, 200, 0)) == .life);
    try std.testing.expect(s.sample(ti(0, 5_000, 0)) == .none);
}

test "keepalive: loss at 3 probes, life at 0" {
    var s: Socket = .{ .keepalive = true };
    try std.testing.expect(s.sample(ti(0, 30_000, 2)) == .none);
    try std.testing.expectEqualStrings("keepalive", s.sample(ti(0, 40_000, 3)).loss);
    try std.testing.expect(s.sample(ti(0, 50_000, 4)) == .none);
    try std.testing.expect(s.sample(ti(0, 52_000, 0)) == .life);
    // Without (e) the probe count is not a signal.
    var n: Socket = .{ .keepalive = false };
    try std.testing.expect(n.sample(ti(0, 40_000, 3)) == .none);
}

test "idle limit at the prompt only" {
    var i: Idle = .{ .limit_ms = 1_800_000, .prompt_since = 0 };
    try std.testing.expect(i.check(1_000_000) == .none);
    try std.testing.expect(i.typedLine() == .none);
    // A command runs: no idle limit.
    try std.testing.expect(i.check(5_000_000) == .none);
    i.stepEnd(5_000_000);
    try std.testing.expectEqual(@as(?u64, 6_800_000), i.due());
    try std.testing.expectEqualStrings("idle", i.check(6_800_000).loss);
    try std.testing.expect(i.check(7_000_000) == .none);
    try std.testing.expect(i.typedLine() == .life);
}
