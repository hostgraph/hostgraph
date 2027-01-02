//! Append-only events.jsonl writer.
//!
//! Each event is encoded into one buffer and written with a single write(2)
//! on an O_APPEND fd, so a crash cannot interleave lines. An event appended
//! with `sync` is fdatasync'ed before append returns (invariant 1: the caller
//! lets the syscall continue only after that). Other events are
//! group-committed: the supervisor loop calls flushIfDue, which fdatasyncs
//! once the oldest unsynced event is `interval_ms` old, and flush at session
//! end. Any fdatasync also makes every earlier line durable, so after a crash
//! the log is always a prefix. Readers must ignore a trailing line without
//! '\n' (a write cut short by power loss).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const event = @import("event.zig");
const stats_mod = @import("../tx/stats.zig");
const Stats = stats_mod.Stats;

pub const Writer = struct {
    fd: sys.fd_t,
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    next_seq: u64 = 0,
    stats: *Stats,
    /// Monotonic ms of the oldest event not yet synced, null if all synced.
    dirty_since_ms: ?i64 = null,
    /// Held events (a rollback's batched write-ahead): numbered and
    /// encoded by `append`, written and synced together by `release`.
    hold: bool = false,
    held: std.ArrayList(u8) = .empty,
    /// Half a line could not be cut off again: nothing can follow it.
    broken: bool = false,

    /// Whole lines or nothing: what follows half a line would be lost with it.
    fn write(w: *Writer, lines: []const u8) !void {
        if (w.broken) return error.Sys;
        const at = try sys.lseek(w.fd, 0, 2);
        sys.writeAll(w.fd, lines) catch |e| {
            const why = sys.last_errno;
            sys.ftruncate(w.fd, at) catch {
                w.broken = true;
            };
            sys.last_errno = why;
            return e;
        };
    }

    /// Fill in seq and ts, write, optionally fdatasync. Returns the seq.
    pub fn append(w: *Writer, ev_in: event.Event, sync: bool) !u64 {
        var ev = ev_in;
        ev.seq = w.next_seq;
        const ts = sys.clockRealtime();
        ev.ts_sec = ts.sec;
        ev.ts_nsec = ts.nsec;
        w.buf.clearRetainingCapacity();
        try event.encode(&w.buf, w.gpa, ev);
        if (w.hold) {
            // `sync` waits for release, which syncs everything held.
            try w.held.appendSlice(w.gpa, w.buf.items);
            w.next_seq += 1;
            w.stats.events += 1;
            return ev.seq;
        }
        try w.write(w.buf.items);
        w.next_seq += 1;
        w.stats.events += 1;
        if (sync) {
            const t0 = stats_mod.monoNs();
            try sys.fdatasync(w.fd);
            const ns = stats_mod.monoNs() - t0;
            w.stats.fsync(.event, ns);
            w.stats.synced(event.syncReason(ev), ns);
            w.dirty_since_ms = null;
        } else if (w.dirty_since_ms == null) {
            w.dirty_since_ms = monoMs();
        }
        return ev.seq;
    }

    /// Write the held events (one write: a crash leaves a prefix) and
    /// fdatasync them, with everything appended before.
    pub fn release(w: *Writer) !void {
        w.hold = false;
        if (w.held.items.len == 0) return;
        try w.write(w.held.items);
        w.held.clearRetainingCapacity();
        const t0 = stats_mod.monoNs();
        try sys.fdatasync(w.fd);
        w.stats.fsync(.event, stats_mod.monoNs() - t0);
        w.dirty_since_ms = null;
    }

    /// Milliseconds until the pending group commit is due; null if nothing
    /// is pending.
    pub fn msUntilDue(w: *const Writer, interval_ms: i64) ?i64 {
        const since = w.dirty_since_ms orelse return null;
        return @max(0, since + interval_ms - monoMs());
    }

    pub fn flushIfDue(w: *Writer, interval_ms: i64) void {
        const due = w.msUntilDue(interval_ms) orelse return;
        if (due == 0) w.flush();
    }

    /// fdatasync now if anything is pending.
    pub fn flush(w: *Writer) void {
        if (w.dirty_since_ms == null) return;
        w.dirty_since_ms = null;
        w.stats.group_commits += 1;
        const t0 = stats_mod.monoNs();
        defer w.stats.fsync(.group_commit, stats_mod.monoNs() - t0);
        sys.fdatasync(w.fd) catch {
            if (w.stats.group_commit_errors == 0)
                sys.stderrPrint("hostgraph: fdatasync of the event log failed (errno {d}); events since the last sync are not durable\n", .{sys.last_errno});
            w.stats.group_commit_errors += 1;
        };
    }
};

fn monoMs() i64 {
    return @intCast(sys.monoMs());
}
