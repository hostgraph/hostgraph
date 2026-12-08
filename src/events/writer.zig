//! Append-only events.jsonl writer.
//!
//! Each event is encoded into one buffer and written with a single write(2)
//! on an O_APPEND fd, so a crash cannot interleave lines. Events that precede
//! a mutation are synced with fdatasync before the supervisor lets the
//! syscall continue (invariant 1); exec events are not synced on their own,
//! the next synced event flushes them too. Readers must ignore a trailing
//! line without '\n' (a write cut short by power loss).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const event = @import("event.zig");
const Stats = @import("../tx/stats.zig").Stats;

pub const Writer = struct {
    fd: sys.fd_t,
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    next_seq: u64 = 0,
    stats: *Stats,

    pub fn nextSeq(w: *Writer) u64 {
        return w.next_seq;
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
        try sys.writeAll(w.fd, w.buf.items);
        w.next_seq += 1;
        w.stats.events += 1;
        if (sync) {
            try sys.fdatasync(w.fd);
            w.stats.fsyncs += 1;
        }
        return ev.seq;
    }
};
