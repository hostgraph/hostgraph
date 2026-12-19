//! The boot split (phase 3 step 5, D14): a pending rollback at boot runs
//! in two parts of one rollback transaction. The early part
//! (`recover --boot`, before `sysinit.target`) runs the file plan and
//! calls to systemd that never wait; the late part (`recover --late`,
//! after `basic.target`, nothing waits for it) resumes the same
//! transaction: units with waiting calls, packages, reports.
//!
//! Pure: the marks' format, the retry rule, and when a unit ran with the
//! session's files in this boot. The marks live in the rollback's
//! transaction directory (docs/events.md -> Rollback transactions):
//!   early        the early part's attempt: `v=1`, `boot`, `starts`
//!                (consecutive boots that started it without an outcome),
//!                `outcome` (`none`, `done`, `timeout`), `at`
//!   files_done   the early part's end: `v=1`, `boot`, `mono_ns`
//!                (CLOCK_MONOTONIC, the clock of systemd's `*Monotonic`
//!                timestamps), `at`
const std = @import("std");

pub const Outcome = enum {
    /// Started, no outcome recorded (a power loss, a crash, a kill).
    none,
    done,
    /// The early part's deadline or the unit's start timeout (SIGTERM).
    timeout,
};

pub const Attempt = struct {
    boot: []const u8,
    starts: u32 = 1,
    outcome: Outcome = .none,
};

pub const FilesDone = struct {
    boot: []const u8,
    mono_ns: u64,
};

fn field(body: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (l.len > key.len and std.mem.startsWith(u8, l, key) and l[key.len] == '=') return l[key.len + 1 ..];
    }
    return null;
}

pub fn parseAttempt(body: []const u8) ?Attempt {
    const boot = field(body, "boot") orelse return null;
    if (boot.len == 0) return null;
    return .{
        .boot = boot,
        .starts = std.fmt.parseInt(u32, field(body, "starts") orelse "1", 10) catch 1,
        .outcome = std.meta.stringToEnum(Outcome, field(body, "outcome") orelse "none") orelse .none,
    };
}

pub fn formatAttempt(a: std.mem.Allocator, x: Attempt, at: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v=1\nboot={s}\nstarts={d}\noutcome={s}\nat={s}\n", .{ x.boot, x.starts, @tagName(x.outcome), at });
}

pub fn parseFilesDone(body: []const u8) ?FilesDone {
    const boot = field(body, "boot") orelse return null;
    if (boot.len == 0) return null;
    return .{ .boot = boot, .mono_ns = std.fmt.parseInt(u64, field(body, "mono_ns") orelse return null, 10) catch return null };
}

pub fn formatFilesDone(a: std.mem.Allocator, x: FilesDone, at: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v=1\nboot={s}\nmono_ns={d}\nat={s}\n", .{ x.boot, x.mono_ns, at });
}

pub const Decision = union(enum) {
    /// Run the early part; `starts` goes into the attempt mark.
    run: u32,
    /// Skip it (reported; the late part resumes the rollback).
    skip: []const u8,
};

/// The retry rule (accepted at the step 1 review): an attempt that timed
/// out is not retried early (a hang repeats); one without an outcome (a
/// power loss or a crash during the early part) is retried once and
/// skipped the second time (two boots in a row that never got past it).
/// A rollback whose files the early part finished in this boot is not run
/// early again in it.
pub fn decide(prev: ?Attempt, files_done: ?FilesDone, boot: []const u8) Decision {
    if (files_done) |f| if (std.mem.eql(u8, f.boot, boot))
        return .{ .skip = "the early part already finished in this boot" };
    const p = prev orelse return .{ .run = 1 };
    const same = std.mem.eql(u8, p.boot, boot);
    switch (p.outcome) {
        .timeout => return .{ .skip = if (same) "the early part timed out in this boot" else "the early part timed out at an earlier boot (a hang repeats)" },
        // Done at an earlier boot, the late part not finished: the early
        // part again (every step is conditional).
        .done => return .{ .run = 1 },
        .none => {
            // Run again in the same boot (by hand): not one more boot.
            if (same) return .{ .run = p.starts };
            if (p.starts >= 2) return .{ .skip = "the early part was interrupted at two boots in a row" };
            return .{ .run = p.starts + 1 };
        },
    }
}

/// Did a unit run with the session's files in this boot: it left the
/// inactive state (`InactiveExitTimestampMonotonic`, µs, 0 = never in this
/// boot) before the early part had put the files back (`files_done` of
/// this boot, ns)? Without a `files_done` mark of this boot (the early
/// part skipped, timed out or not run) every unit that ran did.
pub fn ranBeforeFilesBack(inactive_exit_us: u64, files_done: ?FilesDone, boot: []const u8) bool {
    if (inactive_exit_us == 0) return false;
    const f = files_done orelse return true;
    if (!std.mem.eql(u8, f.boot, boot)) return true;
    return inactive_exit_us * 1000 < f.mono_ns;
}

test "decide: the retry rule" {
    const T = std.testing;
    const b1 = "11111111-1111-1111-1111-111111111111";
    const b2 = "22222222-2222-2222-2222-222222222222";
    const b3 = "33333333-3333-3333-3333-333333333333";
    try T.expectEqual(Decision{ .run = 1 }, decide(null, null, b1));
    // Power loss during the early part at boot 1: retried once at boot 2.
    try T.expectEqual(Decision{ .run = 2 }, decide(.{ .boot = b1, .starts = 1 }, null, b2));
    // Again at boot 2: skipped at boot 3.
    try T.expect(decide(.{ .boot = b2, .starts = 2 }, null, b3) == .skip);
    // Timed out: never retried early.
    try T.expect(decide(.{ .boot = b1, .outcome = .timeout }, null, b2) == .skip);
    try T.expect(decide(.{ .boot = b2, .outcome = .timeout }, null, b2) == .skip);
    // Done at boot 1 (the late part never finished): early again.
    try T.expectEqual(Decision{ .run = 1 }, decide(.{ .boot = b1, .starts = 1, .outcome = .done }, .{ .boot = b1, .mono_ns = 5 }, b2));
    // Already finished in this boot: not again.
    try T.expect(decide(.{ .boot = b2, .outcome = .done }, .{ .boot = b2, .mono_ns = 5 }, b2) == .skip);
    // Started in this boot, no outcome (run again by hand): runs, same count.
    try T.expectEqual(Decision{ .run = 2 }, decide(.{ .boot = b2, .starts = 2 }, null, b2));
}

test "ranBeforeFilesBack" {
    const T = std.testing;
    const b = "b";
    const fd = FilesDone{ .boot = b, .mono_ns = 7_500_000_000 };
    try T.expect(!ranBeforeFilesBack(0, fd, b));
    try T.expect(ranBeforeFilesBack(7_000_000, fd, b)); // 7.0 s < 7.5 s
    try T.expect(!ranBeforeFilesBack(9_000_000, fd, b));
    try T.expect(ranBeforeFilesBack(9_000_000, null, b));
    try T.expect(ranBeforeFilesBack(9_000_000, .{ .boot = "other", .mono_ns = 1 }, b));
}

test "marks round trip" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try formatAttempt(a, .{ .boot = "x", .starts = 2, .outcome = .timeout }, "2026-12-19T00:00:00Z");
    const p = parseAttempt(t).?;
    try T.expectEqualStrings("x", p.boot);
    try T.expectEqual(@as(u32, 2), p.starts);
    try T.expectEqual(Outcome.timeout, p.outcome);
    const f = parseFilesDone(try formatFilesDone(a, .{ .boot = "y", .mono_ns = 42 }, "t")).?;
    try T.expectEqualStrings("y", f.boot);
    try T.expectEqual(@as(u64, 42), f.mono_ns);
    try T.expect(parseAttempt("v=1\n") == null);
}
