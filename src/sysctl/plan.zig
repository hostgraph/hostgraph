//! The sysctl part of a rollback plan (pure; docs/rollback.md -> Sysctl).
//!
//! Keys the session wrote (op `sysctl` events) go back to their value
//! before the range when the live value is still the one the session left
//! (its `final`, or at `--to` the value when the checkpoint was taken);
//! otherwise it is a conflict, like a file changed after the session.
//! Keys that differ between the snapshots at the range's start and end
//! without an event were changed outside the session's tree: put back
//! only when a step of the session started or reloaded a service (D6), else
//! reported. All of it only in the session's boot: after a reboot the
//! kernel starts from defaults and systemd-sysctl applies the restored
//! files.
const std = @import("std");
const sysctl = @import("sysctl.zig");

/// A key the session wrote, from the model.
pub const Written = struct {
    rel: []const u8,
    /// The value before the range (the first `value_before` in it).
    before: []const u8,
    /// The value at the range's end; null: unknown (the session crashed).
    end: ?[]const u8,
    /// Not known yet: what the session left running may still write it.
    later: bool = false,
    /// The first event of the key in the range, and its session step.
    of: u64,
    step: u32,
};

pub const Inputs = struct {
    written: []const Written,
    /// Snapshots at the range's start and end (null: none).
    start: ?sysctl.Snapshot = null,
    end: ?sysctl.Snapshot = null,
    /// Steps that started or reloaded a service (model.startsCode), ascending.
    daemon_steps: []const u32 = &.{},
    same_boot: bool = true,
};

pub const Action = struct {
    rel: []const u8,
    key: []const u8,
    /// The value to write back.
    want: []const u8,
    /// The value the range left; null: unknown.
    end: ?[]const u8,
    later: bool = false,
    /// Changed outside the session's tree (from the snapshots, D6).
    external: bool = false,
    step: u32 = 0,
    of: u64 = 0,
    reason: []const u8 = "",
};

pub const Left = struct { key: []const u8, rel: []const u8, before: []const u8, why: []const u8 };

pub const Plan = struct {
    actions: []const Action = &.{},
    left: []const Left = &.{},
    /// Why nothing is put back (another boot); "" otherwise.
    why_not: []const u8 = "",
};

pub fn plan(a: std.mem.Allocator, in: Inputs) !Plan {
    if (in.written.len == 0 and (in.start == null or in.end == null)) return .{};
    if (!in.same_boot) return .{ .why_not = "the host rebooted since the session: runtime values were reset and are not written back" };
    var acts: std.ArrayList(Action) = .empty;
    var left: std.ArrayList(Left) = .empty;
    var written: std.StringHashMapUnmanaged(void) = .empty;
    for (in.written) |w| {
        try written.put(a, w.rel, {});
        try acts.append(a, .{ .rel = w.rel, .key = try sysctl.keyOf(a, w.rel), .want = w.before, .end = w.end, .later = w.later, .step = w.step, .of = w.of, .reason = "set by the session" });
    }
    if (in.start) |s| if (in.end) |e| {
        // Both are sorted: merge.
        var i: usize = 0;
        var j: usize = 0;
        while (i < s.entries.len and j < e.entries.len) {
            const x = s.entries[i];
            const y = e.entries[j];
            switch (std.mem.order(u8, x.rel, y.rel)) {
                // A key that appeared or went (an interface): not a value
                // to put back.
                .lt => i += 1,
                .gt => j += 1,
                .eq => {
                    i += 1;
                    j += 1;
                    if (written.contains(x.rel) or sysctl.same(x.value, y.value)) continue;
                    const key = try sysctl.keyOf(a, x.rel);
                    if (in.daemon_steps.len > 0) {
                        try acts.append(a, .{
                            .rel = x.rel,
                            .key = key,
                            .want = x.value,
                            .end = y.value,
                            .external = true,
                            .step = in.daemon_steps[0],
                            .reason = try daemonReason(a, in.daemon_steps),
                        });
                    } else {
                        try left.append(a, .{ .key = key, .rel = x.rel, .before = x.value, .why = "changed during the session, not by the session (no step started or reloaded a service)" });
                    }
                },
            }
        }
    };
    return .{ .actions = acts.items, .left = left.items };
}

fn daemonReason(a: std.mem.Allocator, steps: []const u32) ![]const u8 {
    if (steps.len == 1) return std.fmt.allocPrint(a, "changed outside the session during it; step {d} started or reloaded a service", .{steps[0]});
    return std.fmt.allocPrint(a, "changed outside the session during it; steps {d}-{d} started or reloaded services", .{ steps[0], steps[steps.len - 1] });
}

pub const Verdict = union(enum) {
    /// Already as wanted.
    done,
    /// To write.
    run,
    /// The live value is neither the end value nor the wanted one.
    conflict: []const u8,
    /// Judged after the stop of what the session left running.
    later,
    /// Cannot be read now.
    skipped: []const u8,
};

/// Judge action `x` against the live value (null: unreadable).
pub fn evaluate(a: std.mem.Allocator, x: Action, live: ?[]const u8) Verdict {
    const v = live orelse return .{ .skipped = "cannot read it now" };
    if (sysctl.same(v, x.want)) return .done;
    if (x.later) return .later;
    const e = x.end orelse return .{ .conflict = std.fmt.allocPrint(a, "the value the session left is unknown (now {s})", .{show(a, v)}) catch "the value the session left is unknown" };
    if (sysctl.same(v, e)) return .run;
    return .{ .conflict = std.fmt.allocPrint(a, "changed after the session: now {s}, the session left {s}", .{ show(a, v), show(a, e) }) catch "changed after the session" };
}

/// A value for a report line: whitespace collapsed, quoted when empty or
/// spaced, cut at 60 bytes.
pub fn show(a: std.mem.Allocator, v: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " \t\n");
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n > 0) out.append(a, ' ') catch {};
        out.appendSlice(a, tok) catch {};
    }
    var s = out.items;
    if (s.len > 60) s = std.fmt.allocPrint(a, "{s}...", .{s[0..57]}) catch s[0..60];
    if (n != 1) return std.fmt.allocPrint(a, "\"{s}\"", .{s}) catch s;
    return s;
}

const t = std.testing;

test "plan: written and external keys" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = sysctl.Snapshot{ .entries = &.{
        .{ .rel = "net/ipv4/conf/all/forwarding", .value = "0" },
        .{ .rel = "net/ipv4/ip_forward", .value = "0" },
        .{ .rel = "vm/dirty_ratio", .value = "20" },
        .{ .rel = "vm/swappiness", .value = "60" },
    } };
    const end = sysctl.Snapshot{ .entries = &.{
        .{ .rel = "net/ipv4/conf/all/forwarding", .value = "1" },
        .{ .rel = "net/ipv4/conf/veth0/forwarding", .value = "1" },
        .{ .rel = "net/ipv4/ip_forward", .value = "1" },
        .{ .rel = "vm/dirty_ratio", .value = "20" },
        .{ .rel = "vm/swappiness", .value = "10" },
    } };
    const w = [_]Written{.{ .rel = "net/ipv4/ip_forward", .before = "0", .end = "1", .of = 7, .step = 2 }};
    const p = try plan(a, .{ .written = &w, .start = start, .end = end });
    try t.expectEqual(@as(usize, 1), p.actions.len);
    try t.expectEqualStrings("net.ipv4.ip_forward", p.actions[0].key);
    // Not attributed: reported (forwarding is a side effect of ip_forward;
    // the rollback reports it only if it is still changed at the end).
    try t.expectEqual(@as(usize, 2), p.left.len);
    try t.expectEqualStrings("net.ipv4.conf.all.forwarding", p.left[0].key);
    try t.expectEqualStrings("vm.swappiness", p.left[1].key);
    const p2 = try plan(a, .{ .written = &w, .start = start, .end = end, .daemon_steps = &.{3} });
    try t.expectEqual(@as(usize, 3), p2.actions.len);
    try t.expect(p2.actions[2].external);
    try t.expectEqualStrings("60", p2.actions[2].want);
    try t.expectEqualStrings("changed outside the session during it; step 3 started or reloaded a service", p2.actions[2].reason);
    const p3 = try plan(a, .{ .written = &w, .start = start, .end = end, .same_boot = false });
    try t.expectEqual(@as(usize, 0), p3.actions.len);
    try t.expect(p3.why_not.len > 0);
}

test "evaluate" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = Action{ .rel = "net/ipv4/tcp_rmem", .key = "net.ipv4.tcp_rmem", .want = "4096\t131072\t6291456", .end = "4096 87380 6291456" };
    try t.expect(evaluate(a, x, "4096\t131072\t6291456") == .done);
    try t.expect(evaluate(a, x, "4096\t87380\t6291456") == .run);
    try t.expectEqualStrings("changed after the session: now \"1 2 3\", the session left \"4096 87380 6291456\"", evaluate(a, x, "1 2 3").conflict);
    try t.expect(evaluate(a, x, null) == .skipped);
    var y = x;
    y.end = null;
    try t.expect(evaluate(a, y, "1 2 3") == .conflict);
    try t.expect(evaluate(a, y, "4096 131072 6291456") == .done);
}
