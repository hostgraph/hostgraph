//! `hg-testhelper risk-bench`: the cost of a risk-zone pre-copy (phase 2
//! step 14, measure before proposing). Not Hostgraph code: a measurement
//! of what a session start and end would pay, with the same syscalls the
//! capture code uses (statx, xattrs, read + sha256, write, fsync).
//!
//!   risk-bench MODE ROOT OUT
//!     manifest       walk ROOT: statx, xattrs, sha256 of every regular
//!                    file, symlink targets; OUT/manifest, one fsync
//!     blobs-seq      + one blob per distinct content in OUT/undo/, each
//!                    fsynced as written (the capture code's order)
//!     blobs-conc     + blobs written first, then fsynced by 16 processes
//!                    at once, then their directories
//!     blobs-syncfs   + blobs written, then one syncfs of OUT's filesystem
//!     blobs-nosync   + blobs written, not synced; only the manifest is
//!     tar            + one pax tar OUT/etc.tar (xattrs as SCHILY.xattr.*,
//!                    readable by `tar --xattrs`), one fsync
//!     rescan         walk ROOT again against OUT/manifest: statx only,
//!                    sha256 of regular files whose identity, size, mtime or
//!                    ctime differ; the diff counted (the session end)
//!
//! Prints one line: entries, bytes, blobs, fsyncs, milliseconds.

const std = @import("std");
const sys = @import("sys");
const linux = std.os.linux;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Mode = enum { manifest, blobs_seq, blobs_conc, blobs_syncfs, blobs_nosync, tar, rescan };

const Rec = struct { ino: u64, size: u64, mtime: [16]u8, ctime: [16]u8, mode: u16, hash: [64]u8 };

const B = struct {
    a: std.mem.Allocator,
    mode: Mode,
    out: []const u8,
    manifest: std.ArrayList(u8) = .empty,
    tarf: ?sys.fd_t = null,
    tar_off: u64 = 0,
    blobs: std.ArrayList([:0]const u8) = .empty,
    seen_blob: std.StringHashMapUnmanaged(void) = .empty,
    old: std.StringHashMapUnmanaged(Rec) = .empty,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    entries: u64 = 0,
    files: u64 = 0,
    bytes: u64 = 0,
    fsyncs: u64 = 0,
    hashed: u64 = 0,
    changed: u64 = 0,
    added: u64 = 0,
    removed: u64 = 0,
    buf: []u8,
};

fn ms(t0: sys.timespec) u64 {
    const t = sys.clockMonotonic();
    return @intCast(@divFloor((t.sec - t0.sec) * 1_000_000_000 + (t.nsec - t0.nsec), 1_000_000));
}

fn hashFd(b: *B, fd: sys.fd_t, keep: ?*std.ArrayList(u8)) ![64]u8 {
    var h = Sha256.init(.{});
    while (true) {
        const n = try sys.read(fd, b.buf);
        if (n == 0) break;
        h.update(b.buf[0..n]);
        if (keep) |k| try k.appendSlice(b.a, b.buf[0..n]);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

fn writeAll(fd: sys.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) off += try sys.write(fd, data[off..]);
}

fn fsyncPath(path: [*:0]const u8) void {
    const fd = sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(fd);
    sys.fsync(fd) catch {};
}

fn blob(b: *B, hash: []const u8, data: []const u8) !void {
    if (b.seen_blob.contains(hash)) return;
    try b.seen_blob.put(b.a, try b.a.dupe(u8, hash), {});
    var pb: [4096]u8 = undefined;
    const dir = sys.bufPrintZ(&pb, "{s}/undo/{s}", .{ b.out, hash[0..2] });
    sys.mkdirat(sys.AT_FDCWD, dir, 0o700) catch {};
    const p = try b.a.dupeSentinel(u8, sys.bufPrintZ(&pb, "{s}/undo/{s}/{s}", .{ b.out, hash[0..2], hash }), 0);
    const fd = try sys.open(p, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600);
    defer sys.close(fd);
    try writeAll(fd, data);
    if (b.mode == .blobs_seq) {
        try sys.fsync(fd);
        b.fsyncs += 1;
    }
    try b.blobs.append(b.a, p);
}

/// One pax entry: an `x` header with path, xattrs and sizes, then the
/// ustar header and the data, padded to 512.
fn tarEntry(b: *B, path: []const u8, st: *const sys.Statx, typ: u8, link: []const u8, xattrs: []const [2][]const u8, data: []const u8) !void {
    const fd = b.tarf.?;
    var pax: std.ArrayList(u8) = .empty;
    const rec = struct {
        fn add(a: std.mem.Allocator, l: *std.ArrayList(u8), k: []const u8, v: []const u8) !void {
            const body = k.len + v.len + 3; // " k=v\n"
            var n = body + 1;
            while (true) {
                const digits = std.fmt.count("{d}", .{n});
                if (digits + body == n) break;
                n = digits + body;
            }
            try l.print(a, "{d} {s}={s}\n", .{ n, k, v });
        }
    };
    try rec.add(b.a, &pax, "path", path);
    if (link.len > 0) try rec.add(b.a, &pax, "linkpath", link);
    const mt = sys.statxTime(&st.mtime);
    try rec.add(b.a, &pax, "mtime", try std.fmt.allocPrint(b.a, "{d}.{d:0>9}", .{ mt.sec, @as(u64, @intCast(mt.nsec)) }));
    for (xattrs) |x| try rec.add(b.a, &pax, try std.fmt.allocPrint(b.a, "SCHILY.xattr.{s}", .{x[0]}), x[1]);
    try header(b, fd, "PaxHeader", 'x', pax.items.len, st, "");
    try writeAll(fd, pax.items);
    try pad(b, fd, pax.items.len);
    b.tar_off += 512 + pax.items.len;
    const short = if (path.len > 99) path[path.len - 99 ..] else path;
    try header(b, fd, short, typ, data.len, st, if (link.len > 99) link[0..99] else link);
    try writeAll(fd, data);
    try pad(b, fd, data.len);
    b.tar_off += 512 + data.len;
}

fn pad(b: *B, fd: sys.fd_t, n: usize) !void {
    _ = b;
    const zeros: [512]u8 = @splat(0);
    if (n % 512 != 0) try writeAll(fd, zeros[0 .. 512 - n % 512]);
}

fn header(b: *B, fd: sys.fd_t, name: []const u8, typ: u8, size: usize, st: *const sys.Statx, link: []const u8) !void {
    _ = b;
    var h: [512]u8 = @splat(0);
    @memcpy(h[0..name.len], name);
    _ = std.fmt.bufPrint(h[100..107], "{o:0>7}", .{st.mode & 0o7777}) catch {};
    _ = std.fmt.bufPrint(h[108..115], "{o:0>7}", .{st.uid}) catch {};
    _ = std.fmt.bufPrint(h[116..123], "{o:0>7}", .{st.gid}) catch {};
    _ = std.fmt.bufPrint(h[124..135], "{o:0>11}", .{size}) catch {};
    const mt = sys.statxTime(&st.mtime);
    _ = std.fmt.bufPrint(h[136..147], "{o:0>11}", .{@as(u64, @intCast(@max(mt.sec, 0)))}) catch {};
    h[156] = typ;
    @memcpy(h[157 .. 157 + link.len], link);
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |c| sum += c;
    _ = std.fmt.bufPrint(h[148..155], "{o:0>6}\x00", .{sum}) catch {};
    try writeAll(fd, &h);
}

fn walk(b: *B, dirfd: sys.fd_t, path: []const u8) !void {
    var dbuf: [8192]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &dbuf, .fd = dirfd };
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next()) |e| try names.append(b.a, try b.a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    for (names.items) |name| {
        const full = try std.fmt.allocPrint(b.a, "{s}/{s}", .{ path, name });
        const fz = try b.a.dupeSentinel(u8, full, 0);
        const nz = try b.a.dupeSentinel(u8, name, 0);
        var st: sys.Statx = undefined;
        sys.statx(dirfd, nz, sys.AT_SYMLINK_NOFOLLOW, &st) catch continue;
        b.entries += 1;
        const fmt = @as(u32, st.mode) & sys.S_IFMT;
        if (b.mode == .rescan) {
            try b.visited.put(b.a, full, {});
            const old = b.old.get(full) orelse {
                b.added += 1;
                if (fmt == sys.S_IFDIR) {
                    const d = sys.openat(dirfd, nz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
                    defer sys.close(d);
                    try walk(b, d, full);
                }
                continue;
            };
            var diff = old.ino != st.ino or old.size != st.size or old.mode != st.mode or
                !std.mem.eql(u8, &old.mtime, &st.mtime) or !std.mem.eql(u8, &old.ctime, &st.ctime);
            if (diff and fmt == sys.S_IFREG) {
                const fd = sys.openat(dirfd, nz, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
                defer sys.close(fd);
                const h = try hashFd(b, fd, null);
                b.hashed += 1;
                diff = !std.mem.eql(u8, &h, &old.hash) or old.mode != st.mode or old.ino != st.ino;
            }
            if (diff) b.changed += 1;
            if (fmt == sys.S_IFDIR) {
                const d = sys.openat(dirfd, nz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
                defer sys.close(d);
                try walk(b, d, full);
            }
            continue;
        }
        // xattrs
        var xs: std.ArrayList([2][]const u8) = .empty;
        var lb: [8192]u8 = undefined;
        if (sys.llistxattr(fz, &lb)) |n| {
            var xi = std.mem.splitScalar(u8, lb[0..n], 0);
            while (xi.next()) |xn| {
                if (xn.len == 0) continue;
                var vb: [8192]u8 = undefined;
                const xnz = try b.a.dupeSentinel(u8, xn, 0);
                const vl = sys.lgetxattr(fz, xnz, &vb) catch continue;
                try xs.append(b.a, .{ try b.a.dupe(u8, xn), try b.a.dupe(u8, vb[0..vl]) });
            }
        } else |_| {}
        var hash: [64]u8 = @splat('-');
        var link: []const u8 = "";
        var data: std.ArrayList(u8) = .empty;
        const keep = b.mode != .manifest;
        if (fmt == sys.S_IFREG) {
            const fd = sys.openat(dirfd, nz, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
            defer sys.close(fd);
            hash = try hashFd(b, fd, if (keep) &data else null);
            b.files += 1;
            b.bytes += st.size;
            switch (b.mode) {
                .blobs_seq, .blobs_conc, .blobs_syncfs, .blobs_nosync => try blob(b, &hash, data.items),
                else => {},
            }
        } else if (fmt == sys.S_IFLNK) {
            var rb: [4096]u8 = undefined;
            link = try b.a.dupe(u8, sys.readlinkat(dirfd, nz, &rb) catch "");
        }
        const bt = sys.statxTime(&st.btime);
        const ct = sys.statxTime(&st.ctime);
        const mt = sys.statxTime(&st.mtime);
        try b.manifest.print(b.a, "{s}\t{o}\t{d}:{d}\t{d}:{d}:{d}\t{d}\t{d}.{d}\t{d}.{d}\t{d}\t{s}\t{s}\t{d}\n", .{
            full, st.mode, st.uid, st.gid, st.dev_major, st.dev_minor, st.ino, bt.sec, ct.sec, ct.nsec, mt.sec, mt.nsec, st.size, hash, link, xs.items.len,
        });
        if (b.mode == .tar) {
            const typ: u8 = switch (fmt) {
                sys.S_IFREG => '0',
                sys.S_IFLNK => '2',
                sys.S_IFDIR => '5',
                else => '0',
            };
            if (fmt == sys.S_IFREG or fmt == sys.S_IFLNK or fmt == sys.S_IFDIR)
                try tarEntry(b, full[1..], &st, typ, link, xs.items, data.items);
        }
        if (fmt == sys.S_IFDIR) {
            const d = sys.openat(dirfd, nz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
            defer sys.close(d);
            try walk(b, d, full);
        }
    }
}

fn loadManifest(b: *B) !void {
    var pb: [4096]u8 = undefined;
    const p = sys.bufPrintZ(&pb, "{s}/manifest", .{b.out});
    const fd = try sys.open(p, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var all: std.ArrayList(u8) = .empty;
    while (true) {
        const n = try sys.read(fd, b.buf);
        if (n == 0) break;
        try all.appendSlice(b.a, b.buf[0..n]);
    }
    var lines = std.mem.splitScalar(u8, all.items, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        var f = std.mem.splitScalar(u8, l, '\t');
        const path = f.next().?;
        const mode = try std.fmt.parseInt(u16, f.next().?, 8);
        _ = f.next(); // uid:gid
        var id = std.mem.splitScalar(u8, f.next().?, ':');
        _ = id.next();
        _ = id.next();
        const ino = try std.fmt.parseInt(u64, id.next().?, 10);
        _ = f.next(); // btime
        const ct = f.next().?;
        const mt = f.next().?;
        const size = try std.fmt.parseInt(u64, f.next().?, 10);
        const hash = f.next().?;
        var r = Rec{ .ino = ino, .size = size, .mode = mode, .mtime = undefined, .ctime = undefined, .hash = undefined };
        @memcpy(&r.hash, hash[0..64]);
        r.ctime = statxBytes(ct);
        r.mtime = statxBytes(mt);
        try b.old.put(b.a, path, r);
    }
}

/// "sec.nsec" back into statx's 16-byte timestamp layout.
fn statxBytes(s: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return out;
    const sec = std.fmt.parseInt(i64, s[0..dot], 10) catch 0;
    const nsec = std.fmt.parseInt(u32, s[dot + 1 ..], 10) catch 0;
    std.mem.writeInt(i64, out[0..8], sec, .little);
    std.mem.writeInt(u32, out[8..12], nsec, .little);
    return out;
}

pub fn main(mode_s: []const u8, root: []const u8, out: []const u8) u8 {
    const mode: Mode = if (std.mem.eql(u8, mode_s, "manifest")) .manifest else if (std.mem.eql(u8, mode_s, "blobs-seq")) .blobs_seq else if (std.mem.eql(u8, mode_s, "blobs-conc")) .blobs_conc else if (std.mem.eql(u8, mode_s, "blobs-syncfs")) .blobs_syncfs else if (std.mem.eql(u8, mode_s, "blobs-nosync")) .blobs_nosync else if (std.mem.eql(u8, mode_s, "tar")) .tar else if (std.mem.eql(u8, mode_s, "rescan")) .rescan else return 2;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();
    var b = B{ .a = a, .mode = mode, .out = out, .buf = a.alloc(u8, 1 << 20) catch return 1 };
    var pb: [4096]u8 = undefined;
    if (mode == .rescan) loadManifest(&b) catch {
        sys.stderrPrint("risk-bench: no {s}/manifest (run manifest first)\n", .{out});
        return 1;
    } else {
        sys.mkdirat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "{s}/undo", .{out}), 0o700) catch {};
    }
    if (mode == .tar) b.tarf = sys.open(sys.bufPrintZ(&pb, "{s}/etc.tar", .{out}), sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch return 1;
    const rz = a.dupeSentinel(u8, root, 0) catch return 1;
    const t0 = sys.clockMonotonic();
    const rfd = sys.open(rz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return 1;
    walk(&b, rfd, root) catch |e| {
        sys.stderrPrint("risk-bench: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (mode == .rescan) {
        var it = b.old.keyIterator();
        while (it.next()) |k| if (!b.visited.contains(k.*)) {
            b.removed += 1;
        };
        out1(&b, ms(t0));
        return 0;
    }
    if (b.tarf) |fd| {
        const zeros: [1024]u8 = @splat(0);
        writeAll(fd, &zeros) catch return 1;
        sys.fsync(fd) catch return 1;
        b.fsyncs += 1;
        sys.close(fd);
    }
    switch (mode) {
        .blobs_conc => {
            const K = 16;
            var pids: [K]i32 = undefined;
            for (0..K) |k| {
                const pid = sys.fork() catch return 1;
                if (pid == 0) {
                    var i = k;
                    while (i < b.blobs.items.len) : (i += K) fsyncPath(b.blobs.items[i]);
                    sys.exit(0);
                }
                pids[k] = pid;
            }
            for (pids) |pid| {
                var info: sys.SigInfo = undefined;
                sys.waitid(sys.P_PID, pid, &info, sys.WEXITED) catch {};
            }
            b.fsyncs += b.blobs.items.len;
            var dirs = b.seen_blob.keyIterator();
            var done: std.StringHashMapUnmanaged(void) = .empty;
            while (dirs.next()) |h| {
                if (done.contains(h.*[0..2])) continue;
                done.put(a, h.*[0..2], {}) catch {};
                fsyncPath(sys.bufPrintZ(&pb, "{s}/undo/{s}", .{ out, h.*[0..2] }));
                b.fsyncs += 1;
            }
        },
        .blobs_seq => {
            var dirs = b.seen_blob.keyIterator();
            var done: std.StringHashMapUnmanaged(void) = .empty;
            while (dirs.next()) |h| {
                if (done.contains(h.*[0..2])) continue;
                done.put(a, h.*[0..2], {}) catch {};
                fsyncPath(sys.bufPrintZ(&pb, "{s}/undo/{s}", .{ out, h.*[0..2] }));
                b.fsyncs += 1;
            }
        },
        .blobs_syncfs => {
            const fd = sys.open(sys.bufPrintZ(&pb, "{s}", .{out}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return 1;
            _ = linux.syscall1(.syncfs, @bitCast(@as(isize, fd)));
            sys.close(fd);
            b.fsyncs += 1;
        },
        else => {},
    }
    // The manifest, one fsync, and the directory.
    const mf = sys.open(sys.bufPrintZ(&pb, "{s}/manifest", .{out}), sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch return 1;
    writeAll(mf, b.manifest.items) catch return 1;
    sys.fsync(mf) catch return 1;
    sys.close(mf);
    if (mode != .blobs_nosync) {
        fsyncPath(sys.bufPrintZ(&pb, "{s}/undo", .{out}));
        b.fsyncs += 1;
    }
    fsyncPath(sys.bufPrintZ(&pb, "{s}", .{out}));
    b.fsyncs += 2;
    out1(&b, ms(t0));
    return 0;
}

fn out1(b: *B, t: u64) void {
    var ob: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&ob, "risk-bench {s}: entries={d} files={d} bytes={d} blobs={d} tar_bytes={d} fsyncs={d} hashed={d} changed={d} added={d} removed={d} ms={d}\n", .{
        @tagName(b.mode), b.entries, b.files, b.bytes, b.blobs.items.len, b.tar_off, b.fsyncs, b.hashed, b.changed, b.added, b.removed, t,
    }) catch return;
    _ = sys.write(1, s) catch {};
}
