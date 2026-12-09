//! Transaction directory: <state>/tx/<txid>/{meta.json,events.jsonl,undo/}.
//! Everything is 0700/0600: undo blobs can hold secrets.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");

pub const Tx = struct {
    id_buf: [32]u8 = undefined,
    id: []const u8 = "",
    dir_buf: [4096]u8 = undefined,
    dir: []const u8 = "",
    dirfd: sys.fd_t = -1,
    undofd: sys.fd_t = -1,
    eventsfd: sys.fd_t = -1,

    pub fn create(tx: *Tx, state_dir: []const u8) !void {
        try mkdirP(state_dir, 0o700);
        var b: [4096]u8 = undefined;
        const txroot = sys.bufPrintZ(&b, "{s}/tx", .{state_dir});
        sys.mkdirat(sys.AT_FDCWD, txroot, 0o700) catch if (sys.last_errno != sys.EEXIST) return error.Sys;

        const now = sys.clockRealtime();
        var ts: [16]u8 = undefined;
        var rnd: [3]u8 = undefined;
        sys.getrandom(&rnd);
        // 20261208T184012.345Z-a1b2c3: sorts in creation order (to the ms).
        const c = json.formatCompactTs(&ts, now.sec);
        tx.id = std.fmt.bufPrint(&tx.id_buf, "{s}.{d:0>3}Z-{x}", .{ c[0 .. c.len - 1], @as(u64, @intCast(@divFloor(now.nsec, 1_000_000))), rnd }) catch unreachable;
        const dir = sys.bufPrintZ(&tx.dir_buf, "{s}/tx/{s}", .{ state_dir, tx.id });
        tx.dir = dir;
        try sys.mkdirat(sys.AT_FDCWD, dir, 0o700);
        tx.dirfd = try sys.open(dir, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        try sys.mkdirat(tx.dirfd, "undo", 0o700);
        tx.undofd = try sys.openat(tx.dirfd, "undo", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        tx.eventsfd = try sys.openat(tx.dirfd, "events.jsonl", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_APPEND | sys.O_CLOEXEC, 0o600);
        try sys.fsync(tx.dirfd);
        const txrootfd = try sys.open(txroot, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        defer sys.close(txrootfd);
        try sys.fsync(txrootfd);
    }

    /// Reopen an existing transaction to continue its log (a resumed
    /// rollback). A last line without its newline (a write cut by a power
    /// loss) is cut off; the log stays a prefix. Returns the log's bytes.
    pub fn open(tx: *Tx, a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ![]const u8 {
        if (id.len > tx.id_buf.len) return error.Sys;
        @memcpy(tx.id_buf[0..id.len], id);
        tx.id = tx.id_buf[0..id.len];
        const dir = sys.bufPrintZ(&tx.dir_buf, "{s}/tx/{s}", .{ state_dir, id });
        tx.dir = dir;
        tx.dirfd = try sys.open(dir, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        tx.undofd = try sys.openat(tx.dirfd, "undo", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        tx.eventsfd = try sys.openat(tx.dirfd, "events.jsonl", sys.O_RDWR | sys.O_APPEND | sys.O_CLOEXEC, 0);
        var data: std.ArrayList(u8) = .empty;
        var buf: [65536]u8 = undefined;
        var off: u64 = 0;
        while (true) {
            const n = try sys.pread(tx.eventsfd, &buf, off);
            if (n == 0) break;
            try data.appendSlice(a, buf[0..n]);
            off += n;
        }
        const keep = if (std.mem.findScalarLast(u8, data.items, '\n')) |i| i + 1 else 0;
        if (keep != data.items.len) {
            try sys.ftruncate(tx.eventsfd, keep);
            try sys.fsync(tx.eventsfd);
        }
        return data.items[0..keep];
    }

    /// A new file in the transaction dir (0600), e.g. the bash rcfile of a
    /// shell session. Not synced: only needed while the session runs.
    pub fn writeFile(tx: *Tx, name: [*:0]const u8, content: []const u8) !void {
        const fd = try sys.openat(tx.dirfd, name, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, content);
    }

    /// Atomically replace meta.json.
    pub fn writeMeta(tx: *Tx, content: []const u8) !void {
        const fd = try sys.openat(tx.dirfd, "meta.json.tmp", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600);
        defer sys.close(fd);
        try sys.writeAll(fd, content);
        try sys.fsync(fd);
        try sys.renameat(tx.dirfd, "meta.json.tmp", tx.dirfd, "meta.json");
        try sys.fsync(tx.dirfd);
    }
};

pub fn mkdirP(path: []const u8, mode: u32) !void {
    var b: [4096]u8 = undefined;
    if (path.len == 0 or path.len >= b.len) return error.Sys;
    @memcpy(b[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or b[i] == '/') {
            const saved = b[i];
            b[i] = 0;
            const z: [*:0]const u8 = @ptrCast(&b);
            sys.mkdirat(sys.AT_FDCWD, z, mode) catch if (sys.last_errno != sys.EEXIST) return error.Sys;
            if (i < path.len) b[i] = saved;
        }
    }
}
