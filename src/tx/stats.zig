//! Counters written to meta.json, used for the overhead benchmark.

pub const Stats = struct {
    notifications: u64 = 0,
    events: u64 = 0,
    captured_files: u64 = 0,
    deduplicated_files: u64 = 0,
    bytes_copied: u64 = 0,
    fsyncs: u64 = 0,
    uncaptured: u64 = 0,
    /// Notifications whose request died before we answered (ENOENT on SEND
    /// or ID_VALID).
    stale_notifications: u64 = 0,
    /// Nanoseconds spent handling notifications (from RECV to SEND).
    handle_ns: u64 = 0,
    /// Longest single notification handling time, nanoseconds.
    max_handle_ns: u64 = 0,
};
