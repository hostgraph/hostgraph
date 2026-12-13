//! Session end (phase 2 step 13): one `netstate` event per network object
//! that differs between `net/before.txt` and `net/after.txt`, attributed
//! from the session's own events (src/net/attr.zig). Written before the
//! `final` events, group-committed: the snapshots hold the state, these
//! events only say what changed and who changed it, and `show` and
//! rollback compute the same from the snapshots and the log.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const capture = @import("../capture/capture.zig");
const event = @import("../events/event.zig");
const snapshot = @import("snapshot.zig");
const diff = @import("diff.zig");
const attr = @import("attr.zig");

pub const Summary = struct {
    changes: usize = 0,
    session: usize = 0,
};

fn readAt(a: std.mem.Allocator, dirfd: sys.fd_t, name: [*:0]const u8) ![]u8 {
    const fd = try sys.openat(dirfd, name, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

/// The changes between two snapshot texts of a transaction, with their
/// attribution (also used by `show` and rollback).
pub const Analysis = struct {
    changes: []const diff.Change,
    attributions: []const attr.Attribution,
    dropped: []const []const u8,
};

pub fn analyze(a: std.mem.Allocator, before: []const u8, after: []const u8, events: []const u8, listener: attr.Listener) !?Analysis {
    const s = (try snapshot.parse(a, before)) orelse return null;
    const e = (try snapshot.parse(a, after)) orelse return null;
    var dropped: std.ArrayList([]const u8) = .empty;
    const c = try snapshot.common(a, &s, &e, &dropped);
    const so = try diff.objects(a, &c.s);
    const eo = try diff.objects(a, &c.e);
    const changes = try diff.diff(a, &so, &eo);
    const log = try attr.fromEvents(a, events, listener);
    const at = try a.alloc(attr.Attribution, changes.len);
    for (changes, 0..) |ch, i| at[i] = try attr.attribute(a, &log, ch.source, ch.key);
    return .{ .changes = changes, .attributions = at, .dropped = dropped.items };
}

/// Write the `netstate` events of the session in transaction directory
/// `dirfd` (its log flushed first, so the commit events are in it).
pub fn write(dirfd: sys.fd_t, listener: attr.Listener, h: *capture.Handler) Summary {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = readAt(a, dirfd, "net/before.txt") catch return .{};
    const after = readAt(a, dirfd, "net/after.txt") catch return .{};
    const events = readAt(a, dirfd, "events.jsonl") catch return .{};
    const an = (analyze(a, before, after, events, listener) catch return .{}) orelse return .{};
    var sum = Summary{ .changes = an.changes.len };
    for (an.changes, an.attributions) |ch, at| {
        var ev = event.Event{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = if (at.steps.len == 1) at.steps[0] else 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .netstate,
            .path = null,
            .object = ch.key,
            .source = @tagName(ch.source),
            .change = @tagName(ch.what),
            .by = @tagName(at.by),
            .steps = if (at.steps.len > 0) at.steps else null,
            .outside = if (at.outside.len > 0) at.outside else null,
        };
        if (at.by != .external) sum.session += 1;
        ev.ppid = null;
        _ = h.emit(ev, false) catch {};
    }
    return sum;
}
