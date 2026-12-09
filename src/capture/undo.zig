//! Content-addressed undo store: undo/<first 2 hex>/<sha256 hex>.
//!
//! A blob is written to a temp file while hashing in one pass, fsynced, then
//! renamed into place with RENAME_NOREPLACE (an existing blob with the same
//! hash is kept, the temp file is dropped), and the containing directory is
//! fsynced. Blobs are always real copies, never hardlinks. Blobs are 0600:
//! they can hold copies of /etc/shadow and private keys.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const stats_mod = @import("../tx/stats.zig");
const Stats = stats_mod.Stats;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Result = union(enum) {
    saved: struct { sha256: [64]u8, size: u64 },
    /// Reason, valid until the next call.
    uncaptured: []const u8,
};

pub const Store = struct {
    dirfd: sys.fd_t,
    max_copy_size: u64,
    stats: *Stats,
    buf: []u8,
    tmp_counter: u64 = 0,
    reason_buf: [128]u8 = undefined,

    fn reason(s: *Store, comptime fmt: []const u8, args: anytype) Result {
        const r = std.fmt.bufPrint(&s.reason_buf, fmt, args) catch "error";
        return .{ .uncaptured = r };
    }

    /// Copy the regular file behind `opath_fd` (an O_PATH fd) into the store.
    pub fn save(s: *Store, opath_fd: sys.fd_t, size_hint: u64) Result {
        if (size_hint > s.max_copy_size) return s.reason("size {d} exceeds --max-copy-size {d}", .{ size_hint, s.max_copy_size });

        var pbuf: [64]u8 = undefined;
        const proc_path = sys.bufPrintZ(&pbuf, "/proc/self/fd/{d}", .{opath_fd});
        const src = sys.open(proc_path, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NOATIME | sys.O_NONBLOCK, 0) catch blk: {
            if (sys.last_errno == sys.EPERM) {
                break :blk sys.open(proc_path, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NONBLOCK, 0) catch
                    return s.reason("open for reading failed: errno {d}", .{sys.last_errno});
            }
            return s.reason("open for reading failed: errno {d}", .{sys.last_errno});
        };
        defer sys.close(src);

        var tname_buf: [48]u8 = undefined;
        s.tmp_counter += 1;
        const tname = sys.bufPrintZ(&tname_buf, ".tmp-{d}", .{s.tmp_counter});
        const tmp = sys.openat(s.dirfd, tname, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch
            return s.reason("undo store: create temp failed: errno {d}", .{sys.last_errno});
        var tmp_open = true;
        defer if (tmp_open) sys.close(tmp);
        var keep_tmp = false;
        defer if (!keep_tmp) sys.unlinkat(s.dirfd, tname, 0) catch {};

        var h = Sha256.init(.{});
        var total: u64 = 0;
        while (true) {
            const n = sys.read(src, s.buf) catch return s.reason("read failed: errno {d}", .{sys.last_errno});
            if (n == 0) break;
            total += n;
            if (total > s.max_copy_size) return s.reason("file grew beyond --max-copy-size {d} while copying", .{s.max_copy_size});
            h.update(s.buf[0..n]);
            sys.writeAll(tmp, s.buf[0..n]) catch return s.reason("undo store: write failed: errno {d}", .{sys.last_errno});
        }
        const t0 = stats_mod.monoNs();
        sys.fsync(tmp) catch return s.reason("undo store: fsync failed: errno {d}", .{sys.last_errno});
        s.stats.fsync(.undo_blob, stats_mod.monoNs() - t0);
        sys.close(tmp);
        tmp_open = false;

        var digest: [32]u8 = undefined;
        h.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);

        var sub_buf: [3]u8 = .{ hex[0], hex[1], 0 };
        const sub: [*:0]const u8 = @ptrCast(&sub_buf);
        var new_subdir = true;
        sys.mkdirat(s.dirfd, sub, 0o700) catch {
            if (sys.last_errno != sys.EEXIST) return s.reason("undo store: mkdir failed: errno {d}", .{sys.last_errno});
            new_subdir = false;
        };

        var final_buf: [80]u8 = undefined;
        const final = sys.bufPrintZ(&final_buf, "{s}/{s}", .{ hex[0..2], hex[0..] });
        const rc = std.os.linux.syscall5(.renameat2, @bitCast(@as(isize, s.dirfd)), @intFromPtr(tname.ptr), @bitCast(@as(isize, s.dirfd)), @intFromPtr(final.ptr), sys.RENAME_NOREPLACE);
        const e = sys.errnoOf(rc);
        if (e == sys.EEXIST) {
            s.stats.deduplicated_files += 1;
        } else if (e != 0) {
            return s.reason("undo store: rename failed: errno {d}", .{e});
        } else {
            keep_tmp = true;
            const t1 = stats_mod.monoNs();
            if (!fsyncDirAt(s.dirfd, sub)) return s.reason("undo store: fsync dir failed: errno {d}", .{sys.last_errno});
            s.stats.fsync(.undo_blob_dir, stats_mod.monoNs() - t1);
            if (new_subdir) {
                const t2 = stats_mod.monoNs();
                if (!fsyncDirAt(s.dirfd, ".")) return s.reason("undo store: fsync dir failed: errno {d}", .{sys.last_errno});
                s.stats.fsync(.undo_dir, stats_mod.monoNs() - t2);
            }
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
