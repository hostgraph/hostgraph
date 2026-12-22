//! Counters written to meta.json, used for the overhead benchmark.

const event = @import("../events/event.zig");
const sys = @import("../linux/sys.zig");

/// What an fsync/fdatasync was for.
pub const FsyncKind = enum {
    /// an undo blob's temp file
    undo_blob,
    /// undo/xx/ after a blob was renamed into it
    undo_blob_dir,
    /// undo/ after a new undo/xx/ was created
    undo_dir,
    /// one event synced before its syscall continued
    event,
    /// one fdatasync covering group-committed events
    group_commit,
};

pub fn monoNs() u64 {
    const t = sys.clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}

pub const Stats = struct {
    notifications: u64 = 0,
    events: u64 = 0,
    captured_files: u64 = 0,
    /// End states kept in undo/ besides the originals (the package
    /// database's status file, for the package diff).
    final_saved: u64 = 0,
    deduplicated_files: u64 = 0,
    /// systemd snapshots (src/units/systemd.zig) taken, and their time.
    systemd_snapshots: u64 = 0,
    systemd_snapshot_ns: u64 = 0,
    /// sysctl snapshots (src/sysctl/sysctl.zig) taken, and their time.
    sysctl_snapshots: u64 = 0,
    sysctl_snapshot_ns: u64 = 0,
    net_snapshots: u64 = 0,
    net_snapshot_ns: u64 = 0,
    bytes_copied: u64 = 0,
    /// fdatasync calls on the event log and undo blobs, group commits included.
    fsyncs: u64 = 0,
    /// Group commits: one fdatasync covering events that did not need to be
    /// synced before their syscall continued.
    group_commits: u64 = 0,
    group_commit_errors: u64 = 0,
    uncaptured: u64 = 0,
    /// Notifications whose request died before we answered (ENOENT on SEND
    /// or ID_VALID).
    stale_notifications: u64 = 0,
    /// Nanoseconds spent handling notifications (from RECV to SEND).
    handle_ns: u64 = 0,
    /// Longest single notification handling time, nanoseconds.
    max_handle_ns: u64 = 0,

    // Per kind: count and total nanoseconds (sum of the kinds = fsyncs).
    fsync_undo_blob: u64 = 0,
    fsync_undo_blob_ns: u64 = 0,
    fsync_undo_blob_dir: u64 = 0,
    fsync_undo_blob_dir_ns: u64 = 0,
    fsync_undo_dir: u64 = 0,
    fsync_undo_dir_ns: u64 = 0,
    fsync_event: u64 = 0,
    fsync_event_ns: u64 = 0,
    fsync_group_commit: u64 = 0,
    fsync_group_commit_ns: u64 = 0,

    // Synced events (fsync_event) by why they were synced (event.syncReason;
    // `policy_all`: only because of --fsync all). Count and total ns of the
    // event's own fdatasync (the blob syncs before it are counted above).
    synced_original: u64 = 0,
    synced_original_ns: u64 = 0,
    synced_unlink: u64 = 0,
    synced_unlink_ns: u64 = 0,
    synced_rmdir: u64 = 0,
    synced_rmdir_ns: u64 = 0,
    synced_rename: u64 = 0,
    synced_rename_ns: u64 = 0,
    synced_setxattr: u64 = 0,
    synced_setxattr_ns: u64 = 0,
    synced_setattr: u64 = 0,
    synced_setattr_ns: u64 = 0,
    synced_uncaptured: u64 = 0,
    synced_uncaptured_ns: u64 = 0,
    synced_checkpoint: u64 = 0,
    synced_checkpoint_ns: u64 = 0,
    synced_left: u64 = 0,
    synced_left_ns: u64 = 0,
    synced_policy_all: u64 = 0,
    synced_policy_all_ns: u64 = 0,

    // Events that would be synced by their op (unlink, rmdir, rename,
    // setxattr, setattr) but were group-committed because every object they touch
    // was created in the session (invariant 1, capture/objset.zig).
    deferred_unlink: u64 = 0,
    deferred_rmdir: u64 = 0,
    deferred_rename: u64 = 0,
    deferred_setxattr: u64 = 0,
    deferred_setattr: u64 = 0,
    /// Events that would be synced (an original, or by their op) but were
    /// group-committed because all their paths are record-only (D8).
    deferred_record_only: u64 = 0,
    /// Objects created in the session whose identity was learned (tracked),
    /// or could not be (the create failed, no proof): the events of an
    /// object there are synced.
    created_tracked: u64 = 0,
    created_untracked: u64 = 0,

    // Phase 2 capture data.
    /// `identity` events (objects created in the session, identity learned).
    identity_events: u64 = 0,
    /// Created objects: µs from the reply to the create until the look that
    /// found the object (median, 99th percentile, longest): what another
    /// process would have to beat to be taken for the session.
    identity_found_p50_us: u64 = 0,
    identity_found_p99_us: u64 = 0,
    identity_found_max_us: u64 = 0,
    /// `held` events (files open for writing at a checkpoint) and time spent.
    held_events: u64 = 0,
    held_ns: u64 = 0,
    /// `final` events at session end, time for the whole pass, and bytes
    /// read to hash file contents for them.
    final_events: u64 = 0,
    final_ns: u64 = 0,
    final_bytes_hashed: u64 = 0,
    /// `final` events of record-only paths (stat fields only, not hashed).
    final_record_only: u64 = 0,

    // Record-only classes (phase 2 step 9): first touches of an existing
    // object whose content was not copied, and the bytes of those files.
    record_only: u64 = 0,
    record_only_bytes: u64 = 0,

    // Risk zone (phase 2 step 14): `external` events, originals copied
    // from the pre-copy into undo/, time in rescans.
    external_events: u64 = 0,
    risk_originals: u64 = 0,
    risk_rescan_ns: u64 = 0,
    /// Directories the session created, walked at checkpoints and at the
    /// end (new entries a daemon made there): candidate paths looked at
    /// (mkdir and directory renames), walks (topmost live ones), entries
    /// visited, time in all walks and in the end's alone.
    created_rescan_candidates: u64 = 0,
    created_rescan_dirs: u64 = 0,
    created_rescan_entries: u64 = 0,
    created_rescan_ns: u64 = 0,
    created_rescan_end_ns: u64 = 0,
    /// Session start: waiting for the pre-copy child after the other
    /// snapshots (its share of the critical path), then loading its manifest.
    risk_wait_ns: u64 = 0,
    risk_load_ns: u64 = 0,

    pub fn deferred(s: *Stats, reason: event.SyncReason) void {
        switch (reason) {
            .unlink => s.deferred_unlink += 1,
            .rmdir => s.deferred_rmdir += 1,
            .rename => s.deferred_rename += 1,
            .setxattr => s.deferred_setxattr += 1,
            .setattr => s.deferred_setattr += 1,
            else => {},
        }
    }

    pub fn fsync(s: *Stats, kind: FsyncKind, ns: u64) void {
        s.fsyncs += 1;
        switch (kind) {
            inline else => |k| {
                @field(s, "fsync_" ++ @tagName(k)) += 1;
                @field(s, "fsync_" ++ @tagName(k) ++ "_ns") += ns;
            },
        }
    }

    pub fn synced(s: *Stats, reason: event.SyncReason, ns: u64) void {
        switch (reason) {
            .none => {
                s.synced_policy_all += 1;
                s.synced_policy_all_ns += ns;
            },
            inline else => |r| {
                @field(s, "synced_" ++ @tagName(r)) += 1;
                @field(s, "synced_" ++ @tagName(r) ++ "_ns") += ns;
            },
        }
    }
};

test "fsync counters" {
    var s = Stats{};
    s.fsync(.undo_blob, 5);
    s.fsync(.event, 7);
    s.synced(.original, 7);
    s.synced(.none, 1);
    try @import("std").testing.expect(s.fsyncs == 2 and s.fsync_undo_blob_ns == 5 and s.fsync_event == 1 and s.synced_original_ns == 7 and s.synced_policy_all == 1);
}
