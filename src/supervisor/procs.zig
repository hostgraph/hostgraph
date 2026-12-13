//! Process table for `chain` and `step`. Pure bookkeeping; the caller feeds it
//! what it reads from /proc.
//!
//! - Every process is keyed by tgid.
//! - Typed lines (bash step hooks, see shellrc.zig) are intervals
//!   [start, end) of process creation, keyed by (start time in clock ticks,
//!   pid). A direct child of the root created inside a line's interval
//!   belongs to that line's step, with all its descendants, even if it first
//!   acts after the line ended (`cmd &`). What the root does itself belongs to
//!   the open line, or to step 0 between lines.
//! - Startup (bash with hooks, `startup`): everything the shell starts before
//!   the first typed line (~/.bashrc: lesspipe, dircolors, ...; the first
//!   prompt's PROMPT_COMMAND and PS1 substitutions) is step 0, so typed lines
//!   start at step 1. Startup ends with the first line-start report.
//! - Process rule (no line covers it: sh, `trace`, bash without hooks, prompt
//!   command substitutions): each direct child of the root gets its own step.
//!   That step is allocated lazily, when the first event needs it, so
//!   Hostgraph's own hook processes (`internal`) never consume one.
//! - Descendants share the step of their direct-child-of-root ancestor (the
//!   `anchor`).
//! - Orphans are reparented to the supervisor (subreaper). If we never saw the
//!   orphan before it was reparented, its ancestry is unknown: every session
//!   process descends from the root, so its chain is [root, "?", ...] and its
//!   step is 0.

const std = @import("std");

/// Process creation order: start time (clock ticks since boot, from
/// /proc/<pid>/stat), then pid within one tick (pids grow monotonically; a
/// wrap within one tick is not a concern).
pub const Key = struct {
    ticks: u64,
    pid: i32,

    pub fn lessThan(a: Key, b: Key) bool {
        if (a.ticks != b.ticks) return a.ticks < b.ticks;
        return a.pid < b.pid;
    }
};

pub const Line = struct {
    step: u32,
    start: Key,
    /// null while the line runs.
    end: ?Key = null,
};

pub const Proc = struct {
    ppid: i32,
    name: []u8,
    /// The direct child of the root whose step this process shares (itself
    /// for direct children, the root for the root and unknown orphans).
    anchor: i32,
    /// null: not decided yet (process rule, allocated on first need).
    step: ?u32,
    /// Hostgraph's own hook process (`hostgraph _step`): never gets a step.
    internal: bool = false,
    /// Netlink protocols this process has opened a socket of since its
    /// exec (bit per syscalls.NetlinkProto): one `net` event each.
    netlink: u8 = 0,
};

pub const Procs = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(i32, Proc) = .empty,
    root: i32,
    supervisor: i32,
    next_step: u32 = 1,
    lines: std.ArrayList(Line) = .empty,
    /// bash with step hooks: children created before the first prompt are
    /// step 0 (see the module comment).
    startup: bool = false,
    /// Key of the first hook report; null while the shell starts up.
    startup_end: ?Key = null,

    pub fn deinit(p: *Procs) void {
        var it = p.map.valueIterator();
        while (it.next()) |v| p.gpa.free(v.name);
        p.map.deinit(p.gpa);
        p.lines.deinit(p.gpa);
    }

    pub fn get(p: *Procs, tgid: i32) ?*Proc {
        return p.map.getPtr(tgid);
    }

    /// Record (or refresh) a process. `ppid` and `name` come from
    /// /proc/<tgid>/status at notification time; `start` is only needed (and
    /// only read) for direct children of the root.
    pub fn observe(p: *Procs, tgid: i32, ppid: i32, name: []const u8, start: ?Key) !*Proc {
        if (p.map.getPtr(tgid)) |e| {
            if (e.ppid == ppid or ppid == p.supervisor or tgid == p.root) return e;
            // Same pid, different parent: the pid was reused.
            p.remove(tgid);
        }
        var anchor: i32 = p.root;
        var step: ?u32 = 0;
        if (tgid == p.root) {
            step = 0;
        } else if (ppid == p.root) {
            anchor = tgid;
            step = if (start) |k| p.lineFor(k) orelse p.startupStep(k) else null;
        } else if (p.map.getPtr(ppid)) |parent| {
            anchor = parent.anchor;
            step = parent.step;
        }
        const owned = try p.gpa.dupe(u8, name);
        errdefer p.gpa.free(owned);
        try p.map.put(p.gpa, tgid, .{ .ppid = ppid, .name = owned, .anchor = anchor, .step = step });
        return p.map.getPtr(tgid).?;
    }

    fn lineFor(p: *const Procs, k: Key) ?u32 {
        var i = p.lines.items.len;
        while (i > 0) {
            i -= 1;
            const l = p.lines.items[i];
            if (Key.lessThan(l.start, k) and (l.end == null or Key.lessThan(k, l.end.?))) return l.step;
            if (!Key.lessThan(k, l.start)) break; // k is after this line's start: older lines are older still
        }
        return null;
    }

    fn startupStep(p: *const Procs, k: Key) ?u32 {
        if (!p.startup) return null;
        const e = p.startup_end orelse return 0;
        return if (Key.lessThan(k, e)) 0 else null;
    }

    fn openLine(p: *Procs) ?*Line {
        if (p.lines.items.len == 0) return null;
        const l = &p.lines.items[p.lines.items.len - 1];
        return if (l.end == null) l else null;
    }

    /// Step of the line that is running, or 0.
    pub fn currentLineStep(p: *Procs) u32 {
        return if (p.openLine()) |l| l.step else 0;
    }

    /// A typed line starts; `start` is the key of the hook process that
    /// reported it (created after bash read the line, before it forks the
    /// line's commands). Closes a line left open (hook removed). Returns the
    /// new step.
    pub fn startLine(p: *Procs, start: Key) !u32 {
        if (p.startup_end == null) p.startup_end = start;
        if (p.openLine()) |l| l.end = start;
        const step = p.next_step;
        p.next_step += 1;
        try p.lines.append(p.gpa, .{ .step = step, .start = start });
        return step;
    }

    /// The running line ends at `end` (key of the end hook process). Returns
    /// its step, or null if no line was open.
    pub fn endLine(p: *Procs, end: Key) ?u32 {
        const l = p.openLine() orelse return null;
        l.end = end;
        return l.step;
    }

    pub fn markInternal(p: *Procs, tgid: i32, internal: bool) void {
        if (p.map.getPtr(tgid)) |e| e.internal = internal;
    }

    /// Step for an event of `tgid`, allocating a process-rule step if needed.
    pub fn stepOf(p: *Procs, tgid: i32) u32 {
        if (tgid == p.root) return p.currentLineStep();
        const e = p.map.getPtr(tgid) orelse return 0;
        if (e.internal) return p.currentLineStep();
        if (e.step) |s| return s;
        const s = blk: {
            if (e.anchor != tgid) {
                if (p.map.getPtr(e.anchor)) |a| {
                    if (a.step == null) {
                        a.step = p.next_step;
                        p.next_step += 1;
                    }
                    break :blk a.step.?;
                }
            }
            // Its own anchor, or the anchor already exited.
            const n = p.next_step;
            p.next_step += 1;
            break :blk n;
        };
        e.step = s;
        return s;
    }

    pub fn setName(p: *Procs, tgid: i32, name: []const u8) !void {
        const e = p.map.getPtr(tgid) orelse return;
        const owned = try p.gpa.dupe(u8, name);
        p.gpa.free(e.name);
        e.name = owned;
        e.netlink = 0;
    }

    /// Forget an exited process. The root's entry is kept: chains of orphans
    /// are anchored at it.
    pub fn remove(p: *Procs, tgid: i32) void {
        if (tgid == p.root) return;
        if (p.map.fetchRemove(tgid)) |kv| p.gpa.free(kv.value.name);
    }

    fn unknownAncestry(p: *Procs, tmp: *[64][]const u8, n_in: usize) usize {
        var n = n_in;
        tmp[n] = "?";
        n += 1;
        if (p.map.getPtr(p.root)) |r| {
            tmp[n] = r.name;
            n += 1;
        }
        return n;
    }

    /// Chain of names from the session root down to tgid, written into out.
    pub fn chain(p: *Procs, tgid: i32, out: [][]const u8) []const []const u8 {
        var tmp: [64][]const u8 = undefined;
        var n: usize = 0;
        var cur = tgid;
        while (n < tmp.len - 2) {
            const e = p.map.getPtr(cur) orelse {
                n = p.unknownAncestry(&tmp, n);
                break;
            };
            tmp[n] = e.name;
            n += 1;
            if (cur == p.root) break;
            if (e.ppid == p.supervisor or e.ppid <= 1) {
                n = p.unknownAncestry(&tmp, n);
                break;
            }
            cur = e.ppid;
        }
        const m = @min(n, out.len);
        for (0..m) |i| out[i] = tmp[n - 1 - i];
        return out[0..m];
    }
};

test "process rule: lazy steps, descendants share their anchor's" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer p.deinit();
    _ = try p.observe(100, 99, "bash", null);
    _ = try p.observe(101, 100, "bash", .{ .ticks = 5, .pid = 101 }); // forked child of root
    try p.setName(101, "sed");
    _ = try p.observe(102, 101, "sed", null); // grandchild, seen before 101 acts
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(102));
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(101));
    _ = try p.observe(103, 100, "bash", .{ .ticks = 6, .pid = 103 });
    // An internal hook process never consumes a step.
    _ = try p.observe(104, 100, "hostgraph", .{ .ticks = 6, .pid = 104 });
    p.markInternal(104, true);
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(104));
    try std.testing.expectEqual(@as(u32, 2), p.stepOf(103));
    // Seeing 101 again does not create a new step.
    _ = try p.observe(101, 100, "sed", null);
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(101));
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(100));

    var buf: [8][]const u8 = undefined;
    const ch = p.chain(102, &buf);
    try std.testing.expectEqual(@as(usize, 3), ch.len);
    try std.testing.expectEqualStrings("bash", ch[0]);
    try std.testing.expectEqualStrings("sed", ch[1]);
    try std.testing.expectEqualStrings("sed", ch[2]);
    try std.testing.expectEqual(@as(usize, 1), p.chain(100, &buf).len);
}

test "typed lines: creation order decides, not activity time" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer p.deinit();
    _ = try p.observe(100, 99, "bash", null);
    // Line 1 starts (hook pid 110 at tick 50).
    const s1 = try p.startLine(.{ .ticks = 50, .pid = 110 });
    try std.testing.expectEqual(@as(u32, 1), s1);
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(100)); // the shell's own redirections
    // Pipeline members and a background subshell, same tick as the hook.
    _ = try p.observe(111, 100, "grep", .{ .ticks = 50, .pid = 111 });
    _ = try p.observe(112, 100, "bash", .{ .ticks = 50, .pid = 112 });
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(111));
    // Line ends (end hook pid 113, same tick); prompt substitution after it.
    try std.testing.expectEqual(@as(?u32, 1), p.endLine(.{ .ticks = 50, .pid = 113 }));
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(100));
    _ = try p.observe(114, 100, "git", .{ .ticks = 50, .pid = 114 });
    // Line 2 starts; the background subshell 112 acts only now: still line 1.
    const s2 = try p.startLine(.{ .ticks = 70, .pid = 120 });
    try std.testing.expectEqual(@as(u32, 1), p.stepOf(112));
    _ = try p.observe(121, 100, "sed", .{ .ticks = 71, .pid = 121 });
    try std.testing.expectEqual(s2, p.stepOf(121));
    // The prompt child got a process-rule step of its own.
    const g = p.stepOf(114);
    try std.testing.expect(g != 1 and g != s2 and g != 0);
    // A line left open is closed by the next start.
    const s3 = try p.startLine(.{ .ticks = 90, .pid = 130 });
    try std.testing.expectEqual(@as(?Key, Key{ .ticks = 90, .pid = 130 }), p.lines.items[1].end);
    try std.testing.expectEqual(s3, p.currentLineStep());
}

test "startup up to the first typed line is step 0" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99, .startup = true };
    defer p.deinit();
    _ = try p.observe(100, 99, "bash", null);
    _ = try p.observe(101, 100, "lesspipe", .{ .ticks = 10, .pid = 101 });
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(101));
    // First PROMPT_COMMAND report (before the first prompt): no line open.
    try std.testing.expectEqual(@as(?u32, null), p.endLine(.{ .ticks = 20, .pid = 102 }));
    // The first prompt's PS1 substitution: still startup.
    _ = try p.observe(104, 100, "git", .{ .ticks = 21, .pid = 104 });
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(104));
    // The first typed line is step 1.
    try std.testing.expectEqual(@as(u32, 1), try p.startLine(.{ .ticks = 30, .pid = 105 }));
    // A child that was created during startup but acts later: still step 0.
    _ = try p.observe(103, 101, "sh", null);
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(103));
    // A PS1 substitution between lines: process rule.
    try std.testing.expectEqual(@as(?u32, 1), p.endLine(.{ .ticks = 40, .pid = 106 }));
    _ = try p.observe(107, 100, "git", .{ .ticks = 41, .pid = 107 });
    try std.testing.expectEqual(@as(u32, 2), p.stepOf(107));
    // Without `startup` the same child gets a process-rule step.
    var q = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer q.deinit();
    _ = try q.observe(100, 99, "bash", null);
    _ = try q.observe(101, 100, "lesspipe", .{ .ticks = 10, .pid = 101 });
    try std.testing.expectEqual(@as(u32, 1), q.stepOf(101));
}

test "orphans and pid reuse" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer p.deinit();
    _ = try p.observe(100, 99, "sh", null);
    _ = try p.observe(101, 100, "sh", .{ .ticks = 1, .pid = 101 });
    _ = try p.observe(102, 101, "sleep", null);
    // 101 exits, 102 is reparented to the supervisor: keep known ancestry.
    const o = try p.observe(102, 99, "sleep", null);
    try std.testing.expectEqual(@as(i32, 101), o.ppid);
    // The anchor exited before its step was decided: 102 gets its own.
    p.remove(101);
    try std.testing.expect(p.stepOf(102) != 0);
    // Unknown orphan: step 0.
    _ = try p.observe(200, 99, "daemon", null);
    try std.testing.expectEqual(@as(u32, 0), p.stepOf(200));
    var buf: [8][]const u8 = undefined;
    const ch = p.chain(200, &buf);
    try std.testing.expectEqual(@as(usize, 3), ch.len);
    try std.testing.expectEqualStrings("sh", ch[0]);
    try std.testing.expectEqualStrings("?", ch[1]);
    try std.testing.expectEqualStrings("daemon", ch[2]);
    // The root's entry survives its exit.
    p.remove(100);
    try std.testing.expectEqualStrings("sh", p.chain(200, &buf)[0]);
    // pid 102 reused by a child of the root.
    const r = try p.observe(102, 100, "cat", .{ .ticks = 9, .pid = 102 });
    try std.testing.expectEqual(@as(i32, 100), r.ppid);
    try std.testing.expectEqualStrings("cat", r.name);
}
