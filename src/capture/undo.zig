//! Content-addressed undo store: undo/<first 2 hex>/<sha256 hex>.
//!
//! A file that fits in the copy buffer is read and hashed first: if a blob
//! with that hash is already durable in this transaction, nothing is
//! written (no temp file, no fsync). Otherwise the blob is written to a temp
//! file (hashing larger files in the same pass), fsynced, renamed into place
//! with RENAME_NOREPLACE (an existing blob with the same hash is kept, the
//! temp file is dropped), and the containing directory is fsynced. Only then
//! is the hash recorded as durable. Blobs are always real copies, never
//! hardlinks. Blobs are 0600: they can hold copies of /etc/shadow and
//! private keys.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const stats_mod = @import("../tx/stats.zig");
const Stats = stats_mod.Stats;
const Sha256 = @import("../sha256.zig").Sha256;

pub const Result = union(enum) {
    saved: struct { sha256: [64]u8, size: u64 },
    /// Reason, valid until the next call.
    uncaptured: []const u8,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    dirfd: sys.fd_t,
    max_copy_size: u64,
    stats: *Stats,
    buf: []u8,
    /// A rollback's store: what it has yet to put back on this filesystem
    /// (`exec.Run.to_put`). Its copies get only the room that leaves.
    to_put: ?*const u64 = null,
    tmp_counter: u64 = 0,
    /// Errno of the last `save` that must not be answered with
    /// `uncaptured` (see `failed`); null: none.
    look: ?u16 = null,
    reason_buf: [128]u8 = undefined,
    /// Blobs written and fsynced (with their directory) in this
    /// transaction. A hit here may skip the copy: the blob was durable
    /// before the syscall of the capture that wrote it continued.
    durable: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    /// Deferred sync (a rollback's batch): blobs are written and renamed
    /// without fsync; the caller makes them durable with one syncfs, then
    /// calls `commitPending`, before any event naming them is written.
    defer_sync: bool = false,
    pending: std.AutoHashMapUnmanaged([32]u8, void) = .empty,

    /// The deferred blobs are durable now (the caller synced the
    /// filesystem): they count for deduplication like any other.
    pub fn commitPending(s: *Store) void {
        var it = s.pending.keyIterator();
        while (it.next()) |k| s.durable.put(s.gpa, k.*, {}) catch {};
        s.pending.clearRetainingCapacity();
    }

    /// A copy of the content `hex` is in the store.
    pub fn holds(s: *Store, hex: *const [64]u8) bool {
        var b: [80]u8 = undefined;
        var st: sys.Statx = undefined;
        sys.statx(s.dirfd, sys.bufPrintZ(&b, "{s}/{s}", .{ hex[0..2], hex }), 0, &st) catch return false;
        return true;
    }

    fn known(s: *Store, d: [32]u8) bool {
        return s.durable.contains(d) or (s.defer_sync and s.pending.contains(d));
    }

    fn reason(s: *Store, comptime fmt: []const u8, args: anytype) Result {
        const r = std.fmt.bufPrint(&s.reason_buf, fmt, args) catch "error";
        return .{ .uncaptured = r };
    }

    /// Copy the regular file behind `opath_fd` (an O_PATH fd) into the store.
    /// The original could not be read (`from_source`), or not stored: an
    /// `uncaptured` reason. `look` is set when that is no answer to go on
    /// with (Call.answer in capture.zig): anything about reading it except
    /// "not permitted", and what the supervisor itself ran out of.
    fn failed(s: *Store, from_source: bool, comptime what: []const u8) Result {
        const e = sys.last_errno;
        const barred = e == sys.EACCES or e == sys.EPERM;
        if ((from_source and !barred) or e == sys.EMFILE or e == sys.ENFILE or e == sys.ENOMEM) s.look = e;
        return s.reason(what ++ ": errno {d}", .{e});
    }

    pub fn save(s: *Store, opath_fd: sys.fd_t, size_hint: u64) Result {
        s.look = null;
        const was = sys.keep;
        sys.keep = if (s.to_put == null and size_hint <= 1 << 20) sys.RESERVE / 2 else sys.RESERVE;
        defer sys.keep = was;
        if (size_hint > s.max_copy_size) return s.reason("size {d} exceeds --max-copy-size {d}", .{ size_hint, s.max_copy_size });

        var pbuf: [64]u8 = undefined;
        const proc_path = sys.bufPrintZ(&pbuf, "/proc/self/fd/{d}", .{opath_fd});
        const src = sys.open(proc_path, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NOATIME | sys.O_NONBLOCK, 0) catch blk: {
            if (sys.last_errno == sys.EPERM) {
                break :blk sys.open(proc_path, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NONBLOCK, 0) catch
                    return s.failed(true, "open for reading failed");
            }
            return s.failed(true, "open for reading failed");
        };
        defer sys.close(src);

        // Up to one buffer first: most originals fit, and a duplicate is
        // then recognised before anything is written.
        var first: usize = 0;
        while (first < s.buf.len) {
            const n = sys.read(src, s.buf[first..]) catch return s.failed(true, "read failed");
            if (n == 0) break;
            first += n;
        }
        if (first > s.max_copy_size) return s.reason("file grew beyond --max-copy-size {d} while copying", .{s.max_copy_size});
        const whole = first < s.buf.len; // EOF seen
        var h = Sha256.init();
        h.update(s.buf[0..first]);
        if (whole) {
            var one = h;
            const digest = one.final();
            if (s.known(digest)) {
                s.stats.deduplicated_files += 1;
                s.stats.captured_files += 1;
                return .{ .saved = .{ .sha256 = std.fmt.bytesToHex(digest, .lower), .size = first } };
            }
        }

        // A rollback puts back before it copies.
        if (s.to_put) |n| if ((sys.available(s.dirfd) catch 0) < std.mem.alignForward(u64, size_hint, 4096) + n.*)
            return s.reason("no room besides what is still to be put back: errno {d}", .{sys.ENOSPC});

        var tname_buf: [48]u8 = undefined;
        s.tmp_counter += 1;
        const tname = sys.bufPrintZ(&tname_buf, ".tmp-{d}", .{s.tmp_counter});
        const tmp = sys.openat(s.dirfd, tname, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch
            return s.failed(false, "undo store: create temp failed");
        var tmp_open = true;
        defer if (tmp_open) sys.close(tmp);
        var keep_tmp = false;
        defer if (!keep_tmp) sys.unlinkat(s.dirfd, tname, 0) catch {};

        sys.writeAll(tmp, s.buf[0..first]) catch return s.failed(false, "undo store: write failed");
        var total: u64 = first;
        while (!whole) {
            const n = sys.read(src, s.buf) catch return s.failed(true, "read failed");
            if (n == 0) break;
            total += n;
            if (total > s.max_copy_size) return s.reason("file grew beyond --max-copy-size {d} while copying", .{s.max_copy_size});
            h.update(s.buf[0..n]);
            sys.writeAll(tmp, s.buf[0..n]) catch return s.failed(false, "undo store: write failed");
        }
        if (!s.defer_sync) {
            const t0 = stats_mod.monoNs();
            sys.fsync(tmp) catch return s.failed(false, "undo store: fsync failed");
            s.stats.fsync(.undo_blob, stats_mod.monoNs() - t0);
        }
        sys.close(tmp);
        tmp_open = false;

        const digest = h.final();
        const hex = std.fmt.bytesToHex(digest, .lower);

        var sub_buf: [3]u8 = .{ hex[0], hex[1], 0 };
        const sub: [*:0]const u8 = @ptrCast(&sub_buf);
        var new_subdir = true;
        sys.mkdirat(s.dirfd, sub, 0o700) catch {
            if (sys.last_errno != sys.EEXIST) return s.failed(false, "undo store: mkdir failed");
            new_subdir = false;
        };

        var final_buf: [80]u8 = undefined;
        const final = sys.bufPrintZ(&final_buf, "{s}/{s}", .{ hex[0..2], hex[0..] });
        const rc = std.os.linux.syscall5(.renameat2, @bitCast(@as(isize, s.dirfd)), @intFromPtr(tname.ptr), @bitCast(@as(isize, s.dirfd)), @intFromPtr(final.ptr), sys.RENAME_NOREPLACE);
        const e = sys.errnoOf(rc);
        if (e == sys.EEXIST) {
            s.stats.deduplicated_files += 1;
            if (s.defer_sync) {
                if (!s.known(digest)) s.pending.put(s.gpa, digest, {}) catch {};
            } else if (!s.durable.contains(digest)) {
                // Left by a capture that failed after its rename: make the
                // directory entry durable before relying on it.
                const t1 = stats_mod.monoNs();
                if (!fsyncDirAt(s.dirfd, sub)) return s.failed(false, "undo store: fsync dir failed");
                s.stats.fsync(.undo_blob_dir, stats_mod.monoNs() - t1);
                s.durable.put(s.gpa, digest, {}) catch {};
            }
        } else if (e != 0) {
            return s.reason("undo store: rename failed: errno {d}", .{e});
        } else if (s.defer_sync) {
            keep_tmp = true;
            s.pending.put(s.gpa, digest, {}) catch {};
        } else {
            keep_tmp = true;
            const t1 = stats_mod.monoNs();
            if (!fsyncDirAt(s.dirfd, sub)) return s.failed(false, "undo store: fsync dir failed");
            s.stats.fsync(.undo_blob_dir, stats_mod.monoNs() - t1);
            if (new_subdir) {
                const t2 = stats_mod.monoNs();
                if (!fsyncDirAt(s.dirfd, ".")) return s.failed(false, "undo store: fsync dir failed");
                s.stats.fsync(.undo_dir, stats_mod.monoNs() - t2);
            }
            s.durable.put(s.gpa, digest, {}) catch {}; // out of memory: no dedup, still correct
        }
        s.stats.captured_files += 1;
        s.stats.bytes_copied += total;
        return .{ .saved = .{ .sha256 = hex, .size = total } };
    }
};

fn fsyncDirAt(dirfd: sys.fd_t, name: [*:0]const u8) bool {
    const fd = sys.openat(dirfd, name, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return false;
    defer sys.close(fd);
    sys.fsync(fd) catch return false;
    return true;
}
