//! Process table for `chain` and `step`. Pure bookkeeping; the caller feeds it
//! what it reads from /proc.
//!
//! - Every process is keyed by tgid.
//! - step 0 is the session root itself. Each direct child of the root gets a
//!   new step when first seen (a top-level command: an external command or a
//!   subshell, including redirections it performs before exec). Descendants
//!   inherit the step of their parent.
//! - Orphans are reparented to the supervisor (subreaper). If we never saw the
//!   orphan before it was reparented, its ancestry is unknown: every session
//!   process descends from the root, so its chain is [root, "?", ...].

const std = @import("std");

pub const Proc = struct {
    ppid: i32,
    name: []u8,
    step: u32,
};

pub const Procs = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(i32, Proc) = .empty,
    root: i32,
    supervisor: i32,
    next_step: u32 = 1,

    pub fn deinit(p: *Procs) void {
        var it = p.map.valueIterator();
        while (it.next()) |v| p.gpa.free(v.name);
        p.map.deinit(p.gpa);
    }

    pub fn get(p: *Procs, tgid: i32) ?*Proc {
        return p.map.getPtr(tgid);
    }

    /// Record (or refresh) a process. `ppid` and `name` come from
    /// /proc/<tgid>/status at notification time.
    pub fn observe(p: *Procs, tgid: i32, ppid: i32, name: []const u8) !*Proc {
        if (p.map.getPtr(tgid)) |e| {
            if (e.ppid == ppid or ppid == p.supervisor or tgid == p.root) return e;
            // Same pid, different parent: the pid was reused.
            p.remove(tgid);
        }
        var step: u32 = 0;
        if (tgid == p.root) {
            step = 0;
        } else if (ppid == p.root) {
            step = p.next_step;
            p.next_step += 1;
        } else if (p.map.getPtr(ppid)) |parent| {
            step = parent.step;
        }
        const owned = try p.gpa.dupe(u8, name);
        errdefer p.gpa.free(owned);
        try p.map.put(p.gpa, tgid, .{ .ppid = ppid, .name = owned, .step = step });
        return p.map.getPtr(tgid).?;
    }

    pub fn setName(p: *Procs, tgid: i32, name: []const u8) !void {
        const e = p.map.getPtr(tgid) orelse return;
        const owned = try p.gpa.dupe(u8, name);
        p.gpa.free(e.name);
        e.name = owned;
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

test "steps and chains" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer p.deinit();
    _ = try p.observe(100, 99, "bash");
    const a = try p.observe(101, 100, "bash"); // forked child of root
    try std.testing.expectEqual(@as(u32, 1), a.step);
    try p.setName(101, "sed");
    const b = try p.observe(102, 101, "sed"); // grandchild
    try std.testing.expectEqual(@as(u32, 1), b.step);
    const c = try p.observe(103, 100, "bash");
    try std.testing.expectEqual(@as(u32, 2), c.step);
    // Seeing 101 again does not create a new step.
    try std.testing.expectEqual(@as(u32, 1), (try p.observe(101, 100, "sed")).step);

    var buf: [8][]const u8 = undefined;
    const ch = p.chain(102, &buf);
    try std.testing.expectEqual(@as(usize, 3), ch.len);
    try std.testing.expectEqualStrings("bash", ch[0]);
    try std.testing.expectEqualStrings("sed", ch[1]);
    try std.testing.expectEqualStrings("sed", ch[2]);
    try std.testing.expectEqual(@as(usize, 1), p.chain(100, &buf).len);
}

test "orphans and pid reuse" {
    const gpa = std.testing.allocator;
    var p = Procs{ .gpa = gpa, .root = 100, .supervisor = 99 };
    defer p.deinit();
    _ = try p.observe(100, 99, "sh");
    _ = try p.observe(101, 100, "sh");
    _ = try p.observe(102, 101, "sleep");
    // 101 exits, 102 is reparented to the supervisor: keep known ancestry.
    const o = try p.observe(102, 99, "sleep");
    try std.testing.expectEqual(@as(i32, 101), o.ppid);
    // Unknown orphan.
    _ = try p.observe(200, 99, "daemon");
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
    const r = try p.observe(102, 100, "cat");
    try std.testing.expectEqual(@as(i32, 100), r.ppid);
    try std.testing.expectEqualStrings("cat", r.name);
}
