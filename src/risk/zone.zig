//! Risk zone (phase 2 step 14, docs/rollback.md -> Changes outside the
//! session): a pre-copy of each zone (default /etc) at session start, so
//! that what daemons acting for the session (PID 1 for `systemctl
//! set-property`, hostnamed, timedated, ...) change there has an original.
//!
//! At session start a forked child walks each zone and writes
//! `risk/<n>.tar` (a pax tar: `tar --xattrs -xf` extracts it without
//! Hostgraph) and `risk/<n>.manifest.jsonl` (one line per entry: path,
//! `id`, the full `before` metadata as in events, the content's place in
//! the tar), both fsynced with their directory, and `risk/<n>.done` (a
//! summary). The supervisor loads the manifests. Rescans (at checkpoints
//! and at session end) compare the zone with them; capture turns each
//! difference the session did not make into an `external` event
//! (src/capture/capture.zig), with the original copied from the tar into
//! `undo/` first. The tar is deleted at session end (kept for a crashed
//! session).
//!
//! Not crossed: mount points (named in the summary), the state dir and
//! paths of a record-only class. Caps: MAX_FILE per file and MAX_TOTAL per
//! session; a file over either is in the manifest with its hash only.
//!
//! Directories the session created (anywhere, risk zone or not) are
//! walked the same way at checkpoints and at the end, as zones with an
//! empty manifest (`rescanDirs`): what a daemon the session started puts
//! there is `created` outside the session. A new subtree (an entry the
//! session does not own, with everything beneath it) over MAX_NEW_ENTRIES
//! entries or MAX_NEW_BYTES of files is one difference, `capped`, for its
//! top: never attributed, never descended.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const ownfile = @import("../own.zig");
const event = @import("../events/event.zig");
const json = @import("../events/json.zig");
const jsonread = @import("../view/jsonread.zig");
const capmeta = @import("../capture/meta.zig");
const pathclass = @import("../pathclass.zig");
const pathutil = @import("../capture/pathutil.zig");
const Value = jsonread.Value;
const Time = event.Time;
const live = @import("../rollback/live.zig");
const systemd = @import("../units/systemd.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MAX_FILE: u64 = 1 << 20;
pub const MAX_TOTAL: u64 = 64 << 20;
pub const DEFAULT = "/etc";
/// Caps of a new subtree (see the file comment): entries the session does
/// not own, and the bytes of its files (`final` hashes each of them).
pub const MAX_NEW_ENTRIES: u64 = 1000;
pub const MAX_NEW_BYTES: u64 = 64 << 20;
pub const DIR = "risk";

// ------------------------------------------------------------ pre-copy

const Walker = struct {
    a: std.mem.Allocator,
    zone: []const u8,
    state_dir: []const u8,
    dev_major: u32 = 0,
    dev_minor: u32 = 0,
    tarfd: sys.fd_t,
    tar_off: u64 = 0,
    tbuf: std.ArrayList(u8) = .empty,
    manifest: std.ArrayList(u8) = .empty,
    copied: u64 = 0,
    entries: u64 = 0,
    files: u64 = 0,
    bytes: u64 = 0,
    capped: u64 = 0,
    not_covered: std.ArrayList([]const u8) = .empty,
    buf: []u8,

    fn flushTar(w: *Walker) !void {
        try sys.writeAll(w.tarfd, w.tbuf.items);
        w.tbuf.clearRetainingCapacity();
    }

    fn tarWrite(w: *Walker, data: []const u8) !void {
        try w.tbuf.appendSlice(w.a, data);
        w.tar_off += data.len;
        if (w.tbuf.items.len >= 1 << 20) try w.flushTar();
    }

    fn tarPad(w: *Walker, n: u64) !void {
        const zeros: [512]u8 = @splat(0);
        if (n % 512 != 0) try w.tarWrite(zeros[0..@intCast(512 - n % 512)]);
    }
};

fn paxRecord(a: std.mem.Allocator, l: *std.ArrayList(u8), k: []const u8, v: []const u8) !void {
    const body = k.len + v.len + 3; // " k=v\n"
    var n = body + 1;
    while (true) {
        const digits = std.fmt.count("{d}", .{n});
        if (digits + body == n) break;
        n = digits + body;
    }
    try l.print(a, "{d} {s}={s}\n", .{ n, k, v });
}

fn ustar(name: []const u8, typ: u8, size: u64, b: *const event.Before, link: []const u8) [512]u8 {
    var h: [512]u8 = @splat(0);
    const nm = if (name.len > 99) name[name.len - 99 ..] else name;
    @memcpy(h[0..nm.len], nm);
    _ = std.fmt.bufPrint(h[100..107], "{o:0>7}", .{b.mode & 0o7777}) catch {};
    _ = std.fmt.bufPrint(h[108..115], "{o:0>7}", .{@min(b.uid, 0o7777777)}) catch {};
    _ = std.fmt.bufPrint(h[116..123], "{o:0>7}", .{@min(b.gid, 0o7777777)}) catch {};
    _ = std.fmt.bufPrint(h[124..135], "{o:0>11}", .{size}) catch {};
    const mt: u64 = if (b.mtime) |t| @intCast(@max(t.sec, 0)) else 0;
    _ = std.fmt.bufPrint(h[136..147], "{o:0>11}", .{@min(mt, 0o77777777777)}) catch {};
    h[156] = typ;
    const ln = if (link.len > 99) link[0..99] else link;
    @memcpy(h[157 .. 157 + ln.len], ln);
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |c| sum += c;
    _ = std.fmt.bufPrint(h[148..155], "{o:0>6}\x00", .{sum}) catch {};
    return h;
}

/// One tar entry: a pax `x` header (path, linkpath, mtime with
/// nanoseconds, uid, gid, SCHILY.xattr.*), the ustar header, the data.
/// Returns the offset of the data in the tar.
fn tarEntry(w: *Walker, path: []const u8, b: *const event.Before, data: []const u8) !u64 {
    const typ: u8 = switch (b.kind) {
        .file => '0',
        .symlink => '2',
        .dir => '5',
        else => return 0,
    };
    const rel = if (path.len > 1 and path[0] == '/') path[1..] else path;
    const name = if (b.kind == .dir) try std.mem.concat(w.a, u8, &.{ rel, "/" }) else rel;
    var pax: std.ArrayList(u8) = .empty;
    try paxRecord(w.a, &pax, "path", name);
    const link = b.link orelse "";
    if (link.len > 0) try paxRecord(w.a, &pax, "linkpath", link);
    var tb: [32]u8 = undefined;
    if (b.mtime) |t| try paxRecord(w.a, &pax, "mtime", t.format(&tb));
    if (b.atime) |t| try paxRecord(w.a, &pax, "atime", t.format(&tb));
    try paxRecord(w.a, &pax, "uid", try std.fmt.allocPrint(w.a, "{d}", .{b.uid}));
    try paxRecord(w.a, &pax, "gid", try std.fmt.allocPrint(w.a, "{d}", .{b.gid}));
    if (b.xattrs) |xs| for (xs) |x| {
        try paxRecord(w.a, &pax, try std.mem.concat(w.a, u8, &.{ "SCHILY.xattr.", x.name }), x.value);
    };
    const ph = ustar("PaxHeader", 'x', pax.items.len, b, "");
    try w.tarWrite(&ph);
    try w.tarWrite(pax.items);
    try w.tarPad(pax.items.len);
    const uh = ustar(name, typ, data.len, b, link);
    try w.tarWrite(&uh);
    const off = w.tar_off;
    try w.tarWrite(data);
    try w.tarPad(data.len);
    return off;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn excluded(w: *const Walker, path: []const u8) enum { no, skip, skip_tree } {
    if (pathutil.isOwn(path, w.state_dir)) return .skip_tree;
    if (pathclass.recordOnly(pathclass.classify(path)))
        return if (pathclass.subtreeRecordOnly(path)) .skip_tree else .skip;
    return .no;
}

fn walkEntry(w: *Walker, dirfd: sys.fd_t, name: [:0]const u8, path: []const u8) anyerror!void {
    const ex = excluded(w, path);
    if (ex == .skip_tree) return;
    const pfd = sys.openat(dirfd, name, sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(pfd);
    var stx: sys.Statx = undefined;
    sys.fstatx(pfd, &stx) catch return;
    const kind = event.kindFromMode(stx.mode);
    if (stx.dev_major != w.dev_major or stx.dev_minor != w.dev_minor) {
        // A mount point (or a bind-mounted file): not covered.
        try w.not_covered.append(w.a, try w.a.dupe(u8, path));
        return;
    }
    if (ex == .no) try record(w, pfd, &stx, path);
    if (kind == .dir) {
        var pb: [48]u8 = undefined;
        const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{pfd}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
        defer sys.close(dfd);
        try walkDir(w, dfd, path);
    }
}

fn walkDir(w: *Walker, dfd: sys.fd_t, path: []const u8) anyerror!void {
    var db: [16384]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &db, .fd = dfd };
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next() catch null) |e| try names.append(w.a, try w.a.dupe(u8, e.name));
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |n| {
        const full = if (std.mem.eql(u8, path, "/")) try std.mem.concat(w.a, u8, &.{ "/", n }) else try std.mem.concat(w.a, u8, &.{ path, "/", n });
        try walkEntry(w, dfd, try w.a.dupeSentinel(u8, n, 0), full);
    }
}

fn record(w: *Walker, pfd: sys.fd_t, stx: *const sys.Statx, path: []const u8) !void {
    w.entries += 1;
    var b = event.Before{
        .kind = event.kindFromMode(stx.mode),
        .mode = stx.mode & 0o7777,
        .uid = stx.uid,
        .gid = stx.gid,
        .size = stx.size,
        .nlink = stx.nlink,
        .ino = stx.ino,
    };
    _ = capmeta.fill(w.a, &b, pfd, path, stx);
    const id = capmeta.idOfFd(pfd, stx);
    var data: []const u8 = &.{};
    var capped: ?[]const u8 = null;
    switch (b.kind) {
        .file => {
            w.files += 1;
            var pb: [48]u8 = undefined;
            const pp = sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{pfd});
            const fd = sys.open(pp, sys.O_RDONLY | sys.O_NOATIME | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch
                sys.open(pp, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch return line(w, path, id, &b, null, null, "unreadable");
            defer sys.close(fd);
            var h = Sha256.init(.{});
            var got: std.ArrayList(u8) = .empty;
            var total: u64 = 0;
            const keep = stx.size <= MAX_FILE and w.copied + stx.size <= MAX_TOTAL;
            while (true) {
                const n = sys.read(fd, w.buf) catch return line(w, path, id, &b, null, null, "unreadable");
                if (n == 0) break;
                h.update(w.buf[0..n]);
                total += n;
                if (keep and total <= MAX_FILE) try got.appendSlice(w.a, w.buf[0..n]);
            }
            var d: [32]u8 = undefined;
            h.final(&d);
            b.sha256 = std.fmt.bytesToHex(d, .lower);
            b.size = total; // what was read: the header and the hash agree
            if (keep and total <= MAX_FILE and w.copied + total <= MAX_TOTAL) {
                data = got.items;
                w.copied += total;
                w.bytes += total;
            } else {
                capped = if (total > MAX_FILE) "size" else "total";
                w.capped += 1;
            }
        },
        .symlink => {
            const lb = try w.a.alloc(u8, 4096);
            b.link = try w.a.dupe(u8, sys.readlinkat(pfd, "", lb) catch "");
        },
        else => {},
    }
    var off: ?u64 = null;
    if (capped == null and (b.kind == .file or b.kind == .symlink or b.kind == .dir)) off = try tarEntry(w, path, &b, data);
    try line(w, path, id, &b, off, if (b.kind == .file and capped == null) data.len else null, capped);
}

fn line(w: *Walker, path: []const u8, id: event.Id, b: *const event.Before, off: ?u64, size: ?usize, capped: ?[]const u8) !void {
    var jw = json.W{ .buf = &w.manifest, .gpa = w.a };
    try jw.beginObject();
    try jw.fieldStr("path", path);
    try event.writeId(&jw, "id", id);
    try jw.key("before");
    try event.writeBefore(&jw, b.*);
    if (b.xattrs) |xs| try jw.fieldStr("xattrs_sha256", &(try event.xattrsHash(w.a, xs)));
    if (off) |o| {
        try jw.key("tar");
        try jw.beginObject();
        try jw.fieldInt("off", o);
        try jw.fieldInt("size", size orelse 0);
        try jw.endObject();
    }
    if (capped) |c| try jw.fieldStr("capped", c);
    try jw.endObject();
    try w.manifest.append(w.a, '\n');
}

/// Pre-copy zone `n` (`zone`, canonical) into `risk/` of the transaction
/// (`riskfd`: that directory). Writes `<n>.tar`, `<n>.manifest.jsonl`
/// and, last, `<n>.done`: one JSON line, the summary or the error.
pub fn precopy(a: std.mem.Allocator, riskfd: sys.fd_t, n: usize, zone: []const u8, state_dir: []const u8) void {
    sys.records = false; // no fixed size
    defer sys.records = true;
    const t0 = sys.clockMonotonic();
    var nb: [64]u8 = undefined;
    var w: Walker = undefined;
    const err: ?[]const u8 = blk: {
        const tarfd = sys.openat(riskfd, sys.bufPrintZ(&nb, "{d}.tar", .{n}), sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch
            break :blk std.fmt.allocPrint(a, "cannot create the tar: errno {d}", .{sys.last_errno}) catch "cannot create the tar";
        defer sys.close(tarfd);
        w = .{ .a = a, .zone = zone, .state_dir = state_dir, .tarfd = tarfd, .buf = a.alloc(u8, 1 << 20) catch break :blk "out of memory" };
        const zz = a.dupeSentinel(u8, zone, 0) catch break :blk "out of memory";
        var rst: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, zz, sys.AT_SYMLINK_NOFOLLOW, &rst) catch
            break :blk std.fmt.allocPrint(a, "{s}: errno {d}", .{ zone, sys.last_errno }) catch "unreadable";
        if (rst.mode & sys.S_IFMT != sys.S_IFDIR) break :blk std.fmt.allocPrint(a, "{s} is not a directory", .{zone}) catch "not a directory";
        w.dev_major = rst.dev_major;
        w.dev_minor = rst.dev_minor;
        walkEntry(&w, sys.AT_FDCWD, zz, zone) catch |e| break :blk std.fmt.allocPrint(a, "walking {s}: {s}", .{ zone, @errorName(e) }) catch "walk failed";
        const zeros: [1024]u8 = @splat(0);
        w.tarWrite(&zeros) catch break :blk "tar write failed";
        w.flushTar() catch break :blk std.fmt.allocPrint(a, "tar write failed: errno {d}", .{sys.last_errno}) catch "tar write failed";
        sys.fsync(tarfd) catch break :blk "tar fsync failed";
        const mfd = sys.openat(riskfd, sys.bufPrintZ(&nb, "{d}.manifest.jsonl", .{n}), sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch
            break :blk "cannot create the manifest";
        defer sys.close(mfd);
        sys.writeAll(mfd, w.manifest.items) catch break :blk "manifest write failed";
        sys.fsync(mfd) catch break :blk "manifest fsync failed";
        break :blk null;
    };
    const t1 = sys.clockMonotonic();
    const ms: u64 = @intCast(@max(0, @divFloor((t1.sec - t0.sec) * 1000 * 1000 * 1000 + (t1.nsec - t0.nsec), 1000 * 1000)));
    var out: std.ArrayList(u8) = .empty;
    var jw = json.W{ .buf = &out, .gpa = a };
    jw.beginObject() catch return;
    jw.fieldStr("zone", zone) catch return;
    if (err) |e| {
        jw.fieldStr("error", e) catch return;
    } else {
        jw.fieldInt("entries", w.entries) catch return;
        jw.fieldInt("files", w.files) catch return;
        jw.fieldInt("bytes", w.bytes) catch return;
        jw.fieldInt("tar_bytes", w.tar_off) catch return;
        jw.fieldInt("capped", w.capped) catch return;
        jw.key("not_covered") catch return;
        jw.beginArray() catch return;
        for (w.not_covered.items) |p| jw.str(p) catch return;
        jw.endArray() catch return;
    }
    jw.fieldInt("ms", ms) catch return;
    jw.endObject() catch return;
    out.append(a, '\n') catch return;
    const dfd = sys.openat(riskfd, sys.bufPrintZ(&nb, "{d}.done", .{n}), sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return;
    defer sys.close(dfd);
    sys.writeAll(dfd, out.items) catch return;
    sys.fsync(dfd) catch {};
    sys.fsync(riskfd) catch {};
}

// ------------------------------------------------------------ manifest

pub const Entry = struct {
    zone: u32,
    kind: event.FileKind,
    mode: u32,
    uid: u32,
    gid: u32,
    size: u64,
    ino: u64,
    dev: []const u8,
    mtime: []const u8,
    ctime: []const u8,
    sha256: ?[]const u8,
    link: ?[]const u8,
    xattrs_sha256: ?[]const u8,
    flags: ?i64,
    id: Value,
    before: Value,
    tar_off: ?u64,
    tar_size: u64,
    capped: ?[]const u8,
    /// The entry was replaced in memory at a checkpoint: its content is in
    /// `undo/` (sha256), not in the tar.
    in_undo: bool = false,
};

pub const Summary = struct {
    zone: []const u8,
    /// The `.done` line as written (meta.json `risk_zone`), or null.
    raw: ?Value,
    err: ?[]const u8,
};

pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    zones: []const []const u8,
    summaries: []Summary,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    tars: []sys.fd_t,
    /// The pre-copy's start (realtime): a ctime within the clock's
    /// resolution of it may hide a change in the same tick.
    start: Time,
    state_dir: []const u8,

    pub fn get(m: *const Manifest, path: []const u8) ?*Entry {
        return m.entries.getPtr(path);
    }

    /// The zone `path` is in, or null.
    pub fn zoneOf(m: *const Manifest, path: []const u8) ?u32 {
        for (m.zones, 0..) |z, i| if (std.mem.eql(u8, path, z) or pathutil.isUnder(path, z)) {
            if (m.summaries[i].err != null) return null;
            return @intCast(i);
        };
        return null;
    }

    /// In a zone and covered by its pre-copy: not beneath the state dir,
    /// not of a record-only class, not on another filesystem (a mount
    /// point the pre-copy did not cross).
    pub fn covered(m: *const Manifest, path: []const u8) bool {
        const z = m.zoneOf(path) orelse return false;
        if (pathutil.isOwn(path, m.state_dir)) return false;
        if (pathclass.recordOnly(pathclass.classify(path))) return false;
        if (m.summaries[z].raw) |r| if (r.get("not_covered")) |nc| if (nc.isArray()) for (nc.array) |x| {
            if (x == .string and (std.mem.eql(u8, path, x.string) or pathutil.isUnder(path, x.string))) return false;
        };
        return true;
    }

    /// The content of a file entry, from the tar, checked against its hash.
    pub fn content(m: *Manifest, a: std.mem.Allocator, e: *const Entry) ?[]u8 {
        const off = e.tar_off orelse return null;
        const buf = a.alloc(u8, e.tar_size) catch return null;
        var got: usize = 0;
        while (got < buf.len) {
            const n = sys.pread(m.tars[e.zone], buf[got..], off + got) catch return null;
            if (n == 0) return null;
            got += n;
        }
        var d: [32]u8 = undefined;
        Sha256.hash(buf, &d, .{});
        const hex = std.fmt.bytesToHex(d, .lower);
        if (e.sha256 == null or !std.mem.eql(u8, &hex, e.sha256.?)) return null;
        return buf;
    }

    pub fn deinit(m: *Manifest) void {
        for (m.tars) |fd| if (fd >= 0) sys.close(fd);
        m.arena.deinit();
    }
};

fn parseEntry(a: std.mem.Allocator, zone: u32, v: Value) ?struct { path: []const u8, e: Entry } {
    const path = Value.str(v.get("path")) orelse return null;
    const b = v.get("before") orelse return null;
    const id = v.get("id") orelse return null;
    const tar = v.get("tar");
    _ = a;
    return .{ .path = path, .e = .{
        .zone = zone,
        .kind = std.meta.stringToEnum(event.FileKind, Value.str(b.get("kind")) orelse "") orelse .unknown,
        .mode = @intCast(Value.int(b.get("mode")) orelse 0),
        .uid = @intCast(Value.int(b.get("uid")) orelse 0),
        .gid = @intCast(Value.int(b.get("gid")) orelse 0),
        .size = @intCast(Value.int(b.get("size")) orelse 0),
        .ino = @intCast(Value.int(id.get("ino")) orelse 0),
        .dev = Value.str(id.get("dev")) orelse "",
        .mtime = Value.str(b.get("mtime")) orelse "",
        .ctime = Value.str(b.get("ctime")) orelse "",
        .sha256 = Value.str(b.get("sha256")),
        .link = Value.str(b.get("link")),
        .xattrs_sha256 = Value.str(v.get("xattrs_sha256")),
        .flags = Value.int(b.get("flags")),
        .id = id,
        .before = b,
        .tar_off = if (tar) |t| @intCast(Value.int(t.get("off")) orelse 0) else null,
        .tar_size = if (tar) |t| @intCast(Value.int(t.get("size")) orelse 0) else 0,
        .capped = Value.str(v.get("capped")),
    } };
}

/// Read what the pre-copy child wrote (after it exited).
pub fn load(gpa: std.mem.Allocator, riskfd: sys.fd_t, zones: []const []const u8, start: Time, state_dir: []const u8) Manifest {
    var m = Manifest{ .arena = std.heap.ArenaAllocator.init(gpa), .zones = zones, .summaries = &.{}, .tars = &.{}, .start = start, .state_dir = state_dir };
    const a = m.arena.allocator();
    m.summaries = a.alloc(Summary, zones.len) catch return m;
    m.tars = a.alloc(sys.fd_t, zones.len) catch return m;
    var nb: [64]u8 = undefined;
    for (zones, 0..) |z, i| {
        m.tars[i] = -1;
        m.summaries[i] = .{ .zone = z, .raw = null, .err = "the pre-copy did not finish" };
        const done = readAt(a, riskfd, sys.bufPrintZ(&nb, "{d}.done", .{i}), 1 << 20) orelse continue;
        const dv = jsonread.parse(a, std.mem.trimEnd(u8, done, "\n")) catch continue;
        m.summaries[i].raw = dv;
        if (Value.str(dv.get("error"))) |e| {
            m.summaries[i].err = e;
            continue;
        }
        const text = readAt(a, riskfd, sys.bufPrintZ(&nb, "{d}.manifest.jsonl", .{i}), 256 << 20) orelse {
            m.summaries[i].err = "the manifest is unreadable";
            continue;
        };
        m.tars[i] = sys.openat(riskfd, sys.bufPrintZ(&nb, "{d}.tar", .{i}), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch -1;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            const v = jsonread.parse(a, l) catch continue;
            const pe = parseEntry(a, @intCast(i), v) orelse continue;
            m.entries.put(a, pe.path, pe.e) catch {};
        }
        m.summaries[i].err = null;
    }
    return m;
}

fn readAt(a: std.mem.Allocator, dirfd: sys.fd_t, name: [:0]const u8, max: usize) ?[]u8 {
    const fd = sys.openat(dirfd, name, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch return null;
        if (n == 0) break;
        if (out.items.len + n > max) return null;
        out.appendSlice(a, buf[0..n]) catch return null;
    }
    return out.items;
}

// ------------------------------------------------------------ compare

/// The live object at a path, for a rescan or a first touch.
pub const Live = struct {
    stx: sys.Statx,
    kind: event.FileKind,
};

fn devStr(buf: []u8, stx: *const sys.Statx) []const u8 {
    return std.fmt.bufPrint(buf, "{d}:{d}", .{ stx.dev_major, stx.dev_minor }) catch "";
}

fn timeStr(buf: *[32]u8, t: *const [16]u8) []const u8 {
    return Time.of(t).format(buf);
}

/// unread: it could not be looked at (`sys.last_errno`), nothing is known.
pub const Verdict = enum { same, changed, replaced, unread };

/// Compare a manifest entry with the live object behind `pfd` (O_PATH, at
/// `path`). Times alone never count (a touch without a change, and a
/// directory whose entries changed: those show up as their own entries).
/// `racy`: compare everything even when stat says nothing changed.
pub fn compare(a: std.mem.Allocator, e: *const Entry, pfd: sys.fd_t, path: []const u8, stx: *const sys.Statx, racy: bool) Verdict {
    var db: [32]u8 = undefined;
    const kind = event.kindFromMode(stx.mode);
    if (kind != e.kind or stx.ino != e.ino or !std.mem.eql(u8, devStr(&db, stx), e.dev)) return .replaced;
    if (stx.mode & 0o7777 != e.mode or stx.uid != e.uid or stx.gid != e.gid) return .changed;
    var tb: [32]u8 = undefined;
    var tb2: [32]u8 = undefined;
    const quiet = stx.size == e.size and std.mem.eql(u8, timeStr(&tb, &stx.mtime), e.mtime) and std.mem.eql(u8, timeStr(&tb2, &stx.ctime), e.ctime);
    if (quiet and !racy) return .same;
    // Something may have changed: content, link target, xattrs, flags.
    var b = event.Before{ .kind = kind, .mode = 0, .uid = 0, .gid = 0, .size = 0, .nlink = 0, .ino = 0 };
    if (capmeta.fill(a, &b, pfd, path, stx)) |e_no| {
        sys.last_errno = e_no;
        return .unread;
    }
    if (b.xattrs) |xs| {
        const h = event.xattrsHash(a, xs) catch return .changed;
        if (e.xattrs_sha256 == null or !std.mem.eql(u8, &h, e.xattrs_sha256.?)) return .changed;
    }
    // Only the flags a process can change: the filesystem sets the others
    // itself (ext4's htree index once a directory outgrows a block).
    const fm: i64 = live.FLAGS_MODIFIABLE;
    if (b.flags != null and e.flags != null and (@as(i64, b.flags.?) & fm) != (e.flags.? & fm)) return .changed;
    switch (kind) {
        .file => {
            hashed_count += 1;
            const h = hashFd(pfd) orelse return .unread;
            if (e.sha256 == null or !std.mem.eql(u8, &h, e.sha256.?)) return .changed;
        },
        .symlink => {
            var lb: [4096]u8 = undefined;
            const l = sys.readlinkat(pfd, "", &lb) catch return .unread;
            if (e.link == null or !std.mem.eql(u8, l, e.link.?)) return .changed;
        },
        else => {},
    }
    return .same;
}

pub fn hashFd(opath: sys.fd_t) ?[64]u8 {
    var pb: [48]u8 = undefined;
    const p = sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{opath});
    const fd = sys.open(p, sys.O_RDONLY | sys.O_NOATIME | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch
        sys.open(p, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var h = Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// A ctime this close to the pre-copy's start may hide a change made in
/// the same clock tick after the copy: compare in full.
pub fn isRacy(m: *const Manifest, e: *const Entry, res_ns: u64) bool {
    const ct = parseTime(e.ctime) orelse return true;
    const d = (@as(i128, m.start.sec) - ct.sec) * 1_000_000_000 + (@as(i128, m.start.nsec) - ct.nsec);
    return d <= @as(i128, res_ns) * 2;
}

pub fn parseTime(s: []const u8) ?Time {
    const dot = std.mem.findScalar(u8, s, '.') orelse return null;
    return .{ .sec = std.fmt.parseInt(i64, s[0..dot], 10) catch return null, .nsec = std.fmt.parseInt(u32, s[dot + 1 ..], 10) catch return null };
}

// ------------------------------------------------------------ rescan

/// `replaced`: another object at the path (an atomic replace: temp and
/// rename), the entry's object removed and the live one created; the two
/// events are attributed together.
pub const Change = enum { modified, created, removed, replaced };

pub const Diff = struct {
    path: []const u8,
    change: Change,
    /// modified, removed, replaced: the manifest's entry.
    entry: ?*Entry = null,
    /// modified, created, replaced: the live object (ctime for attribution)
    /// and its identity.
    stx: ?sys.Statx = null,
    id: ?event.Id = null,
    /// created: a new subtree over the caps, reported by its top alone
    /// (why), never attributed.
    capped: ?[]const u8 = null,
};

/// What a walk could not look at: nothing is known of it, so it is no
/// difference (never `removed`), and the caller says so.
pub const Unread = struct {
    n: usize = 0,
    errno: u16 = 0,
    first: []const u8 = "",
};

/// The caller's test: is this path, or this object, the session's own?
pub const Owned = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, path: []const u8, id: event.Id) bool,
    /// Owned by its path alone (the session's events name it), without a
    /// look at the object: a walk skips such a non-directory unopened.
    by_path: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,
    /// Not walked at all, nor beneath: the top of a new subtree an earlier
    /// rescan reported as over the caps.
    prune: ?*const fn (ctx: *anyopaque, id: event.Id) bool = null,
    /// An object no longer at its path (removed, replaced): the session's
    /// doing? (`f` when null.)
    gone: ?*const fn (ctx: *anyopaque, path: []const u8, id: event.Id) bool = null,

    pub fn owns(o: Owned, path: []const u8, id: event.Id) bool {
        return o.f(o.ctx, path, id);
    }

    pub fn ownsPath(o: Owned, path: []const u8) bool {
        return if (o.by_path) |f| f(o.ctx, path) else false;
    }

    pub fn prunes(o: Owned, id: event.Id) bool {
        return if (o.prune) |f| f(o.ctx, id) else false;
    }

    pub fn ownsGone(o: Owned, path: []const u8, id: event.Id) bool {
        return if (o.gone) |f| f(o.ctx, path, id) else o.f(o.ctx, path, id);
    }
};

/// A directory the session renamed or removed (`ns_dirs`), as it is now.
pub const DirState = enum {
    /// Not there, or an object the session did not create.
    other,
    /// Created in the session, nothing pre-session moved beneath it.
    created,
    /// Created in the session, and a pre-session object was moved or
    /// linked beneath it (objset `holds_pre`).
    created_holds_pre,
};

/// The ownership rule of the rescans: the session owns a path its events
/// name, an object it touched (by identity: also an object it created,
/// learned from its `identity` event), and everything beneath a directory
/// it renamed or removed (its tree moved with it), except beneath a
/// directory it created itself: dpkg's `dir.dpkg-new` -> `dir` must not
/// make a daemon's entries in `dir` the session's. A created directory
/// that holds a pre-session object counts as renamed (the untouched
/// entries of what moved in are the session's). `present` false: the
/// object is no longer at `path` (a pre-copy entry removed or replaced):
/// any directory above it the session renamed or removed explains that,
/// whatever is at that path now (`mv d d.old; mkdir d`). `ctx` has
/// sessionPath(path), touchedId(id), nsDir(path) and dirState(path).
pub fn ownedBy(ctx: anytype, path: []const u8, id: event.Id, present: bool) bool {
    if (ctx.sessionPath(path)) return true;
    if (ctx.touchedId(id)) return true;
    var p = path;
    while (true) {
        if (ctx.nsDir(p)) {
            if (!present) return true;
            switch (ctx.dirState(p)) {
                .created => {},
                .other, .created_holds_pre => return true,
            }
        }
        p = std.fs.path.dirname(p) orelse break;
        if (p.len <= 1) break;
    }
    return false;
}

/// The identity of a manifest entry's object, as `meta.idOf` gives it.
pub fn entryId(e: *const Entry) event.Id {
    var id = event.Id{ .dev_major = parseDevMajor(e.dev), .dev_minor = parseDevMinor(e.dev), .ino = e.ino, .kind = e.kind };
    if (Value.str(e.id.get("btime"))) |b| id.btime = parseTime(b);
    if (Value.int(e.id.get("gen"))) |g| id.gen = @intCast(g);
    return id;
}

const DT_DIR = 4;
const DT_UNKNOWN = 0;

const Rescan = struct {
    /// null: a walk of a directory the session created (no manifest:
    /// everything not the session's is new).
    m: ?*Manifest,
    state_dir: []const u8,
    a: std.mem.Allocator,
    owned: Owned,
    res_ns: u64,
    dev_major: u32,
    dev_minor: u32,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    out: std.ArrayList(Diff) = .empty,
    unread: *Unread,
    /// The paths of `unread`: nothing at or beneath them is `removed`.
    blind: std.StringHashMapUnmanaged(void) = .empty,
    /// Beneath a new entry whose subtree is within the caps.
    in_new: bool = false,

    /// `path` failed with `sys.last_errno`; true if it is gone, else it
    /// could not be looked at.
    fn gone(r: *Rescan, path: []const u8) !bool {
        const e = sys.last_errno;
        if (e == sys.ENOENT or e == sys.ENOTDIR) return true;
        if (r.unread.n == 0) r.unread.* = .{ .errno = e, .first = try r.a.dupe(u8, path) };
        r.unread.n += 1;
        try r.blind.put(r.a, path, {});
        return false;
    }

    fn isBlind(r: *const Rescan, path: []const u8) bool {
        if (r.blind.count() == 0) return false;
        var p = path;
        while (true) {
            if (r.blind.contains(p)) return true;
            p = std.fs.path.dirname(p) orelse return false;
        }
    }

    fn skipped(r: *const Rescan, path: []const u8) bool {
        if (pathutil.isOwn(path, r.state_dir)) return true;
        return pathclass.recordOnly(pathclass.classify(path)) and pathclass.subtreeRecordOnly(path);
    }

    /// `dtype`: the entry's d_type from its directory (DT_UNKNOWN: not
    /// known, e.g. a walk's root).
    fn entry(r: *Rescan, dirfd: sys.fd_t, name: [:0]const u8, path: []const u8, dtype: u8) anyerror!void {
        if (r.skipped(path)) return;
        visited_count += 1;
        const cls = pathclass.classify(path);
        // A file the session's events name: its own, nothing to look at.
        if (dtype != DT_UNKNOWN and dtype != DT_DIR and !pathclass.recordOnly(cls) and r.owned.ownsPath(path)) {
            try r.seen.put(r.a, path, {});
            return;
        }
        const pfd = sys.openat(dirfd, name, sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch {
            _ = try r.gone(path);
            return;
        };
        defer sys.close(pfd);
        var stx: sys.Statx = undefined;
        sys.fstatx(pfd, &stx) catch {
            _ = try r.gone(path);
            return;
        };
        if (stx.dev_major != r.dev_major or stx.dev_minor != r.dev_minor) {
            // Mount points are not covered (nor what was there before).
            try r.seen.put(r.a, path, {});
            return;
        }
        const kind = event.kindFromMode(stx.mode);
        if (r.owned.prunes(capmeta.idOfFd(pfd, &stx))) {
            try r.seen.put(r.a, path, {});
            return;
        }
        const outer_new = r.in_new;
        defer r.in_new = outer_new;
        if (!pathclass.recordOnly(cls)) {
            try r.seen.put(r.a, path, {});
            const id = capmeta.idOfFd(pfd, &stx);
            const owned = r.owned.owns(path, id);
            if (if (r.m) |m| m.get(path) else null) |e| {
                if (!owned) {
                    const racy = isRacy(r.m.?, e, r.res_ns);
                    switch (compare(r.a, e, pfd, path, &stx, racy)) {
                        .same => {},
                        .unread => _ = try r.gone(path),
                        .changed => try r.out.append(r.a, .{ .path = path, .change = .modified, .entry = e, .stx = stx, .id = id }),
                        .replaced => if (!r.owned.ownsGone(path, entryId(e)))
                            try r.out.append(r.a, .{ .path = path, .change = .replaced, .entry = e, .stx = stx, .id = id }),
                    }
                }
            } else if (!owned) {
                var d = Diff{ .path = path, .change = .created, .stx = stx, .id = id };
                if (!r.in_new) {
                    // The top of a new subtree: within the caps?
                    var n: u64 = 0;
                    var bytes: u64 = 0;
                    if (!try r.countNew(pfd, path, &stx, true, &n, &bytes)) {
                        d.capped = if (n > MAX_NEW_ENTRIES)
                            try std.fmt.allocPrint(r.a, "a new subtree over the cap (more than {d} entries): not attributed, not descended", .{MAX_NEW_ENTRIES})
                        else
                            try std.fmt.allocPrint(r.a, "a new subtree over the cap (more than {d} MiB of files): not attributed, not descended", .{MAX_NEW_BYTES >> 20});
                        try r.out.append(r.a, d);
                        return;
                    }
                    r.in_new = true;
                }
                try r.out.append(r.a, d);
            }
        }
        if (kind == .dir) {
            var pb: [48]u8 = undefined;
            const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{pfd}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch {
                _ = try r.gone(path);
                return;
            };
            defer sys.close(dfd);
            const names = r.list(dfd) catch |e| {
                if (e != error.Sys) return e;
                _ = try r.gone(path);
                return;
            };
            for (names) |n| {
                const full = try std.mem.concat(r.a, u8, &.{ path, "/", n.name });
                try r.entry(dfd, try r.a.dupeSentinel(u8, n.name, 0), full, n.kind);
            }
        }
    }

    const Name = struct { name: []const u8, kind: u8 };

    /// A directory's entries, sorted by name.
    fn list(r: *Rescan, dfd: sys.fd_t) ![]Name {
        var db: [16384]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &db, .fd = dfd };
        var names: std.ArrayList(Name) = .empty;
        while (try it.next()) |e| try names.append(r.a, .{ .name = try r.a.dupe(u8, e.name), .kind = e.kind });
        std.mem.sort(Name, names.items, {}, struct {
            fn lt(_: void, x: Name, y: Name) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.lt);
        return names.items;
    }

    /// Count a new entry (`pfd`, `stx`; `is_new` false: one the session
    /// owns, not counted itself) and what beneath it the session does not
    /// own, with the bytes of their files, as the walk would see them;
    /// false once past a cap (the counts then say which).
    fn countNew(r: *Rescan, pfd: sys.fd_t, path: []const u8, stx: *const sys.Statx, is_new: bool, n: *u64, bytes: *u64) !bool {
        if (is_new) {
            n.* += 1;
            if (stx.mode & sys.S_IFMT == sys.S_IFREG) bytes.* += stx.size;
            if (n.* > MAX_NEW_ENTRIES or bytes.* > MAX_NEW_BYTES) return false;
        }
        if (stx.mode & sys.S_IFMT != sys.S_IFDIR) return true;
        var pb: [48]u8 = undefined;
        const dfd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{pfd}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return true;
        defer sys.close(dfd);
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        var sub = r.*;
        sub.a = ar.allocator();
        const names = try sub.list(dfd);
        for (names) |e| {
            const full = try std.mem.concat(sub.a, u8, &.{ path, "/", e.name });
            if (r.skipped(full)) continue;
            const recd = pathclass.recordOnly(pathclass.classify(full));
            if (e.kind != DT_UNKNOWN and e.kind != DT_DIR and (recd or r.owned.ownsPath(full))) continue;
            const cfd = sys.openat(dfd, try sub.a.dupeSentinel(u8, e.name, 0), sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
            defer sys.close(cfd);
            var cst: sys.Statx = undefined;
            sys.fstatx(cfd, &cst) catch continue;
            if (cst.dev_major != r.dev_major or cst.dev_minor != r.dev_minor) continue;
            const child_new = !recd and !r.owned.owns(full, capmeta.idOfFd(cfd, &cst));
            if (!try r.countNew(cfd, full, &cst, child_new, n, bytes)) return false;
        }
        return true;
    }
};

fn parseDevMajor(d: []const u8) u32 {
    const c = std.mem.findScalar(u8, d, ':') orelse return 0;
    return std.fmt.parseInt(u32, d[0..c], 10) catch 0;
}

fn parseDevMinor(d: []const u8) u32 {
    const c = std.mem.findScalar(u8, d, ':') orelse return 0;
    return std.fmt.parseInt(u32, d[c + 1 ..], 10) catch 0;
}

/// Walk every zone against the manifest. Differences come out removals
/// first (deepest first), then changes, then creations (shallowest
/// first): a reverse replay undoes creations children first and puts
/// removed trees back parents first.
pub fn rescan(m: *Manifest, a: std.mem.Allocator, owned: Owned, res_ns: u64, unread: *Unread) ![]Diff {
    var all: std.ArrayList(Diff) = .empty;
    for (m.zones, 0..) |z, i| {
        if (m.summaries[i].err != null) continue;
        const zz = try a.dupeSentinel(u8, z, 0);
        var rst: sys.Statx = undefined;
        const ok = if (sys.statx(sys.AT_FDCWD, zz, sys.AT_SYMLINK_NOFOLLOW, &rst)) |_| true else |_| false;
        const no = sys.last_errno;
        var r = Rescan{ .unread = unread, .m = m, .state_dir = m.state_dir, .a = a, .owned = owned, .res_ns = res_ns, .dev_major = if (ok) rst.dev_major else 0, .dev_minor = if (ok) rst.dev_minor else 0 };
        if (ok) try r.entry(sys.AT_FDCWD, zz, z, DT_UNKNOWN) else {
            sys.last_errno = no;
            _ = try r.gone(z);
        }
        try all.appendSlice(a, r.out.items);
        // What the manifest has and the walk did not find: removed.
        var it = m.entries.iterator();
        while (it.next()) |kv| {
            const e = kv.value_ptr;
            if (e.zone != i or r.seen.contains(kv.key_ptr.*)) continue;
            const p = kv.key_ptr.*;
            if (r.isBlind(p) or owned.ownsGone(p, entryId(e))) continue;
            try all.append(a, .{ .path = p, .change = .removed, .entry = e });
        }
    }
    const order = struct {
        fn rank(c: Change) u8 {
            return switch (c) {
                .removed => 0,
                .modified, .replaced => 1,
                .created => 2,
            };
        }
        fn lt(_: void, x: Diff, y: Diff) bool {
            if (rank(x.change) != rank(y.change)) return rank(x.change) < rank(y.change);
            const o = std.mem.order(u8, x.path, y.path);
            return if (x.change == .removed) o == .gt else o == .lt;
        }
    };
    std.mem.sort(Diff, all.items, {}, order.lt);
    return all.items;
}

/// Walk directories the session created (`roots`: live, none beneath
/// another, none in a zone the zone rescan covers) as zones with an empty
/// manifest: every entry the session does not own is `created`,
/// shallowest first. Same exclusions as a zone: the state dir, mount
/// points, record-only subtrees (app-data: recorded, never removed).
pub fn rescanDirs(a: std.mem.Allocator, roots: []const []const u8, owned: Owned, state_dir: []const u8, res_ns: u64, unread: *Unread) ![]Diff {
    var all: std.ArrayList(Diff) = .empty;
    for (roots) |root| {
        const rz = try a.dupeSentinel(u8, root, 0);
        var rst: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, rz, sys.AT_SYMLINK_NOFOLLOW, &rst) catch {
            if (sys.last_errno != sys.ENOENT and sys.last_errno != sys.ENOTDIR) {
                if (unread.n == 0) unread.* = .{ .errno = sys.last_errno, .first = root };
                unread.n += 1;
            }
            continue;
        };
        if (rst.mode & sys.S_IFMT != sys.S_IFDIR) continue;
        var r = Rescan{ .unread = unread, .m = null, .state_dir = state_dir, .a = a, .owned = owned, .res_ns = res_ns, .dev_major = rst.dev_major, .dev_minor = rst.dev_minor };
        try r.entry(sys.AT_FDCWD, rz, root, DT_UNKNOWN);
        try all.appendSlice(a, r.out.items);
    }
    std.mem.sort(Diff, all.items, {}, struct {
        fn lt(_: void, x: Diff, y: Diff) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lt);
    return all.items;
}

// ------------------------------------------------------------ daemon clients

/// The run of a daemon client (`systemctl enable`, `hostnamectl set-*`,
/// ...: view/model.zig isDaemonClient) in the session, from its exec to
/// its exit: what a daemon wrote for it falls in between (attribution).
pub const Window = struct {
    step: u32,
    start: Time,
    /// null: still running, or its exit was not observed (no free slot).
    end: ?Time = null,
    label: []const u8,
    /// Units the client starts or restarts (systemd.startedUnits): what
    /// they do after it returns may be the session's too (capture's
    /// rule (b) for new entries in a directory the session created).
    units: []const []const u8 = &.{},
};

pub const Windows = struct {
    pub const SLOTS = 8;
    gpa: std.mem.Allocator,
    list: std.ArrayList(Window) = .empty,
    slots: [SLOTS]struct { fd: sys.fd_t = -1, i: usize = 0 } = @splat(.{}),

    pub fn add(w: *Windows, tgid: i32, step: u32, argv: []const []const u8) void {
        const label = std.mem.join(w.gpa, " ", argv[0..@min(argv.len, 4)]) catch "";
        var us: std.StringHashMapUnmanaged(void) = .empty;
        systemd.startedUnits(w.gpa, argv, &us) catch {};
        var ul: std.ArrayList([]const u8) = .empty;
        var it = us.keyIterator();
        // Copies: a typed name is a slice of argv, which is not ours.
        while (it.next()) |k| ul.append(w.gpa, w.gpa.dupe(u8, k.*) catch continue) catch {};
        us.deinit(w.gpa);
        w.list.append(w.gpa, .{ .step = step, .start = nowTime(), .label = label, .units = ul.items }) catch return;
        const fd = sys.pidfdOpen(tgid) catch return;
        for (&w.slots) |*s| if (s.fd < 0) {
            s.* = .{ .fd = fd, .i = w.list.items.len - 1 };
            return;
        };
        sys.close(fd); // no slot: its end stays open (a wider window)
    }

    pub fn fillPoll(w: *const Windows, fds: []sys.pollfd) void {
        for (w.slots, 0..) |s, k| fds[k] = .{ .fd = s.fd, .events = sys.POLLIN, .revents = 0 };
    }

    pub fn service(w: *Windows, fds: []const sys.pollfd) void {
        for (&w.slots, 0..) |*s, k| {
            if (s.fd < 0 or fds[k].revents == 0) continue;
            w.list.items[s.i].end = nowTime();
            sys.close(s.fd);
            s.fd = -1;
        }
    }

    /// The window `t` falls in (widened by the clock's resolution), or
    /// null. The last one wins when several do.
    pub fn at(w: *const Windows, t: Time, res_ns: u64) ?*const Window {
        var found: ?*const Window = null;
        const tt = toNs(t);
        const pad: i128 = @as(i128, res_ns) + 1_000_000;
        for (w.list.items) |*x| {
            const s = toNs(x.start) - pad;
            const e = (if (x.end) |e| toNs(e) else toNs(nowTime())) + pad;
            if (tt >= s and tt <= e) found = x;
        }
        return found;
    }
};

fn toNs(t: Time) i128 {
    return @as(i128, t.sec) * 1_000_000_000 + t.nsec;
}

pub fn nowTime() Time {
    const t = sys.clockRealtime();
    return .{ .sec = t.sec, .nsec = @intCast(t.nsec) };
}

// ------------------------------------------------------------ concurrent transactions

/// Paths that other transactions of the state dir, running while this
/// session ran, logged: a change there is theirs, never attributed here.
/// `unread`: a file of one that may have run meanwhile cannot be read: no
/// change is attributed then (any could be its), only recorded.
pub const Concurrent = struct {
    paths: std.StringHashMapUnmanaged([]const u8) = .empty,
    unread: ?[]const u8 = null,
};

pub fn concurrentPaths(a: std.mem.Allocator, state_dir: []const u8, own: []const u8, start: Time) Concurrent {
    var res: Concurrent = .{};
    const out = &res.paths;
    const txd = std.fmt.allocPrintSentinel(a, "{s}/tx", .{state_dir}, 0) catch return .{ .unread = state_dir };
    const dfd = sys.open(txd, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return .{ .unread = txd };
    defer sys.close(dfd);
    var db: [16384]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &db, .fd = dfd };
    while (it.next() catch blk: {
        res.unread = txd;
        break :blk null;
    }) |e| {
        if (e.name.len == 0 or e.name[0] == '.' or std.mem.eql(u8, e.name, own)) continue;
        const name = a.dupe(u8, e.name) catch continue;
        const mp = std.fmt.allocPrint(a, "{s}/{s}/meta.json", .{ txd, name }) catch continue;
        const mv = blk: {
            switch (ownfile.read(a, mp, 64 << 20)) {
                .absent => continue,
                .there => |b| if (jsonread.parse(a, b)) |v| (if (v.isObject()) break :blk v) else |_| {},
                .err => {},
            }
            // When it ran is not known: not meanwhile if its log is older.
            if (!loggedBefore(dfd, a, name, start)) res.unread = mp;
            continue;
        };
        const status = Value.str(mv.get("status")) orelse "";
        const end = Value.str(mv.get("end"));
        if (std.mem.eql(u8, status, "running") or std.mem.eql(u8, status, "arming")) {
            // Still running, or crashed (then it ran meanwhile only if its
            // log changed after our start).
            const pid = if (mv.get("supervisor")) |sv| Value.int(sv.get("pid")) else null;
            if (!(pid != null and hostgraphAlive(pid.?))) {
                if (loggedBefore(dfd, a, name, start)) continue;
            }
        } else {
            const e_ = end orelse continue;
            if (!endsAfter(e_, start)) continue;
        }
        const lp = std.fmt.allocPrint(a, "{s}/{s}/events.jsonl", .{ txd, name }) catch continue;
        const log = switch (ownfile.read(a, lp, 512 << 20)) {
            .there => |b| b,
            .absent => continue,
            .err => {
                res.unread = lp;
                continue;
            },
        };
        var li = std.mem.splitScalar(u8, log, '\n');
        while (li.next()) |l| {
            if (l.len == 0) continue;
            const v = jsonread.parse(a, l) catch continue;
            if (Value.str(v.get("path"))) |p| out.put(a, p, name) catch {};
            if (Value.str(v.get("to"))) |p| out.put(a, p, name) catch {};
        }
    }
    return res;
}

/// Its log's last write (or there is none) came before `t`.
fn loggedBefore(dfd: sys.fd_t, a: std.mem.Allocator, name: []const u8, t: Time) bool {
    var st: sys.Statx = undefined;
    const lp = std.fmt.allocPrintSentinel(a, "{s}/events.jsonl", .{name}, 0) catch return false;
    sys.statx(dfd, lp, 0, &st) catch return sys.last_errno == sys.ENOENT;
    // File times come from the coarse clock: 10 ms of slack.
    const mt = Time.of(&st.mtime);
    const mt_ms = mt.sec * 1000 + @divTrunc(@as(i64, mt.nsec), 1_000_000);
    const st_ms = t.sec * 1000 + @divTrunc(@as(i64, t.nsec), 1_000_000);
    return mt_ms + 10 < st_ms;
}

fn hostgraphAlive(pid: i64) bool {
    if (pid <= 0) return false;
    var pb: [64]u8 = undefined;
    var lb: [4096]u8 = undefined;
    const target = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/exe", .{pid}), &lb) catch return false;
    return std.mem.startsWith(u8, std.fs.path.basename(target), "hostgraph");
}

/// meta.json `end` (RFC 3339 UTC, "2026-12-08T18:40:12.345Z", written
/// truncated to the millisecond) at or after `t`. Unparseable: counts as
/// after (never attribute on doubt). A transaction that ended before our
/// start changed nothing the pre-copy did not already see.
fn endsAfter(end: []const u8, t: Time) bool {
    const ms = rfc3339Ms(end) orelse return true;
    const t_ms = t.sec * 1000 + @divTrunc(@as(i64, t.nsec), 1_000_000);
    return ms + 1 >= t_ms;
}

pub fn parseRfc3339(s: []const u8) ?i64 {
    return rfc3339Sec(s);
}

/// Milliseconds since the epoch; fraction digits beyond three ignored.
fn rfc3339Ms(s: []const u8) ?i64 {
    const sec = rfc3339Sec(s) orelse return null;
    var ms: i64 = 0;
    if (s.len > 20 and s[19] == '.') {
        var i: usize = 20;
        var scale: i64 = 100;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            ms += (s[i] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    return sec * 1000 + ms;
}

fn rfc3339Sec(s: []const u8) ?i64 {
    if (s.len < 19) return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const se = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    // Days from civil (Howard Hinnant).
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + h * 3600 + mi * 60 + se;
}

// ------------------------------------------------------------ tests

fn noneOwned(_: *anyopaque, _: []const u8, _: event.Id) bool {
    return false;
}

/// `hostgraph _risk-zone precopy ZONE DIR` / `rescan ZONE DIR`: the
/// pre-copy alone, and a rescan against it printing one line per
/// difference (`change path`) and the count of files hashed. For tests
/// (e2e rb-external, the tar round trip); not in the usage text.
pub fn debugMain(gpa: std.mem.Allocator, args: []const [*:0]const u8) u8 {
    if (args.len != 3) {
        sys.stderrPrint("usage: hostgraph _risk-zone precopy|rescan ZONE DIR\n", .{});
        return 2;
    }
    const mode = std.mem.span(args[0]);
    const z = std.mem.span(args[1]);
    const dir = args[2];
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const dfd = sys.open(dir, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch {
        sys.stderrPrint("_risk-zone: cannot open {s}\n", .{dir});
        return 1;
    };
    defer sys.close(dfd);
    if (std.mem.eql(u8, mode, "precopy")) {
        precopy(a, dfd, 0, z, "");
        const done = readAt(a, dfd, "0.done", 1 << 20) orelse return 1;
        sys.writeAll(1, done) catch {};
        return 0;
    }
    if (!std.mem.eql(u8, mode, "rescan")) return 2;
    const zones = a.alloc([]const u8, 1) catch return 1;
    zones[0] = z;
    var m = load(a, dfd, zones, nowTime(), "");
    if (m.summaries[0].err) |e| {
        sys.stderrPrint("_risk-zone: {s}\n", .{e});
        return 1;
    }
    var dummy: u8 = 0;
    var unread: Unread = .{};
    const diffs = rescan(&m, a, .{ .ctx = &dummy, .f = noneOwned }, @intCast(@max(1, sys.coarseResolutionNs())), &unread) catch return 1;
    if (unread.n > 0) sys.stderrPrint("_risk-zone: {d} paths not looked at (errno {d}), the first {s}\n", .{ unread.n, unread.errno, unread.first });
    var out: std.ArrayList(u8) = .empty;
    for (diffs) |d| {
        out.print(a, "{s} {s}", .{ @tagName(d.change), d.path }) catch return 1;
        if (d.entry) |e| if (e.kind == .file and d.change != .created) {
            const ok = m.content(a, e) != null;
            out.print(a, " original={s}", .{if (ok) "ok" else if (e.capped) |c| c else "bad"}) catch return 1;
        };
        out.append(a, '\n') catch return 1;
    }
    out.print(a, "hashed {d}\n", .{hashed_count}) catch return 1;
    sys.writeAll(1, out.items) catch {};
    return 0;
}

/// Entries the rescans visited (their cost).
pub var visited_count: u64 = 0;

/// Files `compare` hashed (the rescan's cost; tests check it stays 0
/// when nothing changed).
pub var hashed_count: u64 = 0;

test rfc3339Sec {
    try std.testing.expectEqual(@as(?i64, 0), rfc3339Sec("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1609556645), rfc3339Sec("2021-01-02T03:04:05.123Z"));
    try std.testing.expectEqual(@as(?i64, 1609556645123), rfc3339Ms("2021-01-02T03:04:05.123Z"));
    try std.testing.expectEqual(@as(?i64, 1609556645120), rfc3339Ms("2021-01-02T03:04:05.12Z"));
    try std.testing.expectEqual(@as(?i64, 1609556645000), rfc3339Ms("2021-01-02T03:04:05Z"));
    const t: Time = .{ .sec = 1609556645, .nsec = 200_000_000 };
    try std.testing.expect(!endsAfter("2021-01-02T03:04:05.123Z", t));
    try std.testing.expect(endsAfter("2021-01-02T03:04:05.199Z", t));
    try std.testing.expect(endsAfter("2021-01-02T03:04:06.000Z", t));
    try std.testing.expect(endsAfter("garbage", t));
}

/// A session for ownedBy's tests: its event paths, renamed or removed
/// directories with their state now, touched inodes.
const FakeSession = struct {
    paths: []const []const u8 = &.{},
    ns: []const struct { []const u8, DirState } = &.{},
    inos: []const u64 = &.{},

    fn sessionPath(f: *const FakeSession, p: []const u8) bool {
        for (f.paths) |x| if (std.mem.eql(u8, x, p)) return true;
        return false;
    }
    fn touchedId(f: *const FakeSession, id: event.Id) bool {
        for (f.inos) |x| if (x == id.ino) return true;
        return false;
    }
    fn nsDir(f: *const FakeSession, p: []const u8) bool {
        for (f.ns) |x| if (std.mem.eql(u8, x[0], p)) return true;
        return false;
    }
    fn dirState(f: *const FakeSession, p: []const u8) DirState {
        for (f.ns) |x| if (std.mem.eql(u8, x[0], p)) return x[1];
        return .other;
    }
};

fn testId(ino: u64) event.Id {
    return .{ .dev_major = 8, .dev_minor = 1, .ino = ino, .kind = .file };
}

test "ownership: a directory the session created and renamed" {
    const t = std.testing;
    // dpkg: mkdir /var/lib/x.dpkg-new; rename -> /var/lib/x. A daemon's
    // entries in it are not the session's.
    const dpkg = FakeSession{
        .paths = &.{ "/var/lib/x.dpkg-new", "/var/lib/x" },
        .ns = &.{ .{ "/var/lib/x.dpkg-new", .other }, .{ "/var/lib/x", .created } },
    };
    try t.expect(ownedBy(&dpkg, "/var/lib/x", testId(1), true));
    try t.expect(!ownedBy(&dpkg, "/var/lib/x/body", testId(2), true));
    try t.expect(!ownedBy(&dpkg, "/var/lib/x/body/f", testId(3), true));
    // mkdir d.tmp; touch d.tmp/f; mv d.tmp d: f is the session's by its
    // identity (its `identity` event), its sibling is not.
    const tmp = FakeSession{
        .paths = &.{ "/srv/d.tmp", "/srv/d.tmp/f", "/srv/d" },
        .ns = &.{ .{ "/srv/d.tmp", .other }, .{ "/srv/d", .created } },
        .inos = &.{ 10, 11 },
    };
    try t.expect(ownedBy(&tmp, "/srv/d/f", testId(11), true));
    try t.expect(!ownedBy(&tmp, "/srv/d/g", testId(12), true));
    // mv /etc/old /etc/new.tmp/; mv /etc/new.tmp /etc/new: what old held
    // and the session never touched is the session's (new holds a
    // pre-session object).
    const moved = FakeSession{
        .paths = &.{ "/etc/old", "/etc/new.tmp/old", "/etc/new.tmp", "/etc/new" },
        .ns = &.{ .{ "/etc/old", .other }, .{ "/etc/new.tmp/old", .other }, .{ "/etc/new.tmp", .other }, .{ "/etc/new", .created_holds_pre } },
        .inos = &.{20},
    };
    try t.expect(ownedBy(&moved, "/etc/new/old/f", testId(21), true));
    try t.expect(ownedBy(&moved, "/etc/new/old/sub/g", testId(22), true));
    // A pre-session directory renamed: its whole tree, as before.
    const pre = FakeSession{ .paths = &.{ "/etc/a", "/etc/b" }, .ns = &.{ .{ "/etc/a", .other }, .{ "/etc/b", .other } } };
    try t.expect(ownedBy(&pre, "/etc/b/f", testId(30), true));
    try t.expect(!ownedBy(&pre, "/etc/c/f", testId(31), true));
    // A created directory beneath a renamed pre-session one: the outer
    // rename still makes the tree the session's.
    const nested = FakeSession{ .ns = &.{ .{ "/etc/b", .other }, .{ "/etc/b/new", .created } } };
    try t.expect(ownedBy(&nested, "/etc/b/new/f", testId(40), true));
    // mv c.d c.d.old; mkdir c.d: c.d/a (pre-session, untouched) is gone
    // from its path by the session's rename, though a directory the
    // session created is at c.d now; a new entry in that one is not.
    const again = FakeSession{
        .paths = &.{ "/etc/t/c.d", "/etc/t/c.d.old" },
        .ns = &.{ .{ "/etc/t/c.d", .created }, .{ "/etc/t/c.d.old", .other } },
    };
    try t.expect(ownedBy(&again, "/etc/t/c.d/a", testId(50), false));
    try t.expect(!ownedBy(&again, "/etc/t/c.d/a", testId(51), true));
    try t.expect(ownedBy(&again, "/etc/t/c.d.old/a", testId(50), true));
}

test "ustar header checksum and pax record length" {
    var l: std.ArrayList(u8) = .empty;
    defer l.deinit(std.testing.allocator);
    try paxRecord(std.testing.allocator, &l, "path", "etc/hostname");
    try std.testing.expectEqualStrings("21 path=etc/hostname\n", l.items);
    const b = event.Before{ .kind = .file, .mode = 0o644, .uid = 0, .gid = 0, .size = 3, .nlink = 1, .ino = 1 };
    const h = ustar("etc/x", '0', 3, &b, "");
    var sum: u32 = 0;
    for (h, 0..) |c, i| sum += if (i >= 148 and i < 156) ' ' else c;
    const got = std.fmt.parseInt(u32, std.mem.sliceTo(h[148..155], 0), 8) catch 0;
    try std.testing.expectEqual(sum, got);
}

test {
    std.testing.refAllDecls(@This());
}
