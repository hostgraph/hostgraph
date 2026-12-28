//! `hostgraph list`, `show` and `blame`: read meta.json and events.jsonl of
//! transactions (and, for line counts, undo blobs and the current files).
//! They read nothing else of the supervisor and work on a running or
//! crashed transaction (the log is a prefix).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const own = @import("../own.zig");
const model = @import("../view/model.zig");
const Value = @import("../view/jsonread.zig").Value;
const render = @import("../view/render.zig");
const diff = @import("../view/diff.zig");
const tz = @import("../view/tz.zig");
const systemd = @import("../units/systemd.zig");
const rbmodel = @import("../rollback/model.zig");
const live = @import("../rollback/live.zig");
const sysctl = @import("../sysctl/sysctl.zig");

pub const usage_view =
    \\  hostgraph list [--state-dir DIR] [--json]
    \\  hostgraph show TX [--state-dir DIR] [--files] [--tree] [--all] [--json]
    \\                                 TX: full txid, short id, a unique prefix, or 'last'
    \\  hostgraph blame PATH [--state-dir DIR]   who changed PATH, newest first
    \\
;

fn fail(code: u8, comptime fmt: []const u8, args: anytype) u8 {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    return code;
}

fn getenv(envp: [*:null]const ?[*:0]const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        if (s.len > name.len and s[name.len] == '=' and std.mem.eql(u8, s[0..name.len], name)) return s[name.len + 1 ..];
    }
    return null;
}

/// UTF-8 output if the locale says so (LC_ALL, then LC_CTYPE, then LANG).
fn utf8Locale(envp: [*:null]const ?[*:0]const u8) bool {
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |k| {
        const v = getenv(envp, k) orelse continue;
        if (v.len == 0) continue;
        var buf: [64]u8 = undefined;
        const low = std.ascii.lowerString(buf[0..@min(v.len, buf.len)], v[0..@min(v.len, buf.len)]);
        return std.mem.find(u8, low, "utf-8") != null or std.mem.find(u8, low, "utf8") != null;
    }
    return false;
}

fn style(a: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8, all: bool) render.Style {
    const w: usize = if (sys.termCols(1)) |c| c else 80;
    return .{ .utf8 = utf8Locale(envp), .width = @max(w, 20), .all = all, .zone = loadZone(a, envp) };
}

/// The local time zone, as libc would pick it: TZ unset means
/// /etc/localtime; TZ empty means UTC; TZ=[:]Area/City (or an absolute
/// path) names a TZif file; anything else is read as a POSIX TZ string.
/// Whatever cannot be read falls back to UTC, which the output names.
pub fn loadZone(a: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8) *const tz.Zone {
    const z = a.create(tz.Zone) catch return &tz.Zone.utc;
    const v = getenv(envp, "TZ") orelse {
        z.* = zoneFile(a, "/etc/localtime") orelse return &tz.Zone.utc;
        return z;
    };
    const name = if (v.len > 0 and v[0] == ':') v[1..] else v;
    if (name.len == 0) return &tz.Zone.utc;
    if (name[0] == '/') {
        z.* = zoneFile(a, name) orelse return &tz.Zone.utc;
        return z;
    }
    if (std.mem.find(u8, name, "..") == null) {
        if (std.fmt.allocPrint(a, "/usr/share/zoneinfo/{s}", .{name})) |path| {
            if (zoneFile(a, path)) |zf| {
                z.* = zf;
                return z;
            }
        } else |_| {}
    }
    const p = tz.parsePosix(name) catch return &tz.Zone.utc;
    z.* = .{ .posix = p };
    return z;
}

fn zoneFile(a: std.mem.Allocator, path: []const u8) ?tz.Zone {
    const data = readAll(a, path, 1 << 20) catch return null;
    return tz.parseTzif(a, data) catch null;
}

/// Whole file, up to `max` bytes.
pub fn readAll(gpa: std.mem.Allocator, path: []const u8, max: u64) ![]u8 {
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    const fd = try sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var stx: sys.Statx = undefined;
    try sys.fstatx(fd, &stx);
    if (stx.size > max) return error.TooLarge;
    var buf = try gpa.alloc(u8, @intCast(stx.size));
    var n: usize = 0;
    while (n < buf.len) {
        const r = try sys.read(fd, buf[n..]);
        if (r == 0) break;
        n += r;
    }
    // A running session appends: keep only what was there at fstat time.
    return buf[0..n];
}

/// A transaction's log as `readAll` gives it, mapped instead of copied:
/// a log can be larger than the memory a rollback may use, and its pages
/// are the kernel's to drop and read again. Read in full first, so a disk
/// error is an error here; one met later (a dropped page read again) ends
/// the process like a crash: with a message and `map_exit`, resumed as
/// one. Append-only files only (a cut file's pages are gone); mapped for
/// the life of the process. With `map_logs` off a copy after all.
pub fn mapLog(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const fd = try sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    // The same log again (a rollback's own script is made from it): the
    // mapping there is, not a second read of it all (append-only: the
    // same size is the same text).
    var stx: sys.Statx = undefined;
    try sys.fstatx(fd, &stx);
    const S = struct {
        var maps: [8]struct { key: [3]u64, text: []const u8 } = undefined;
        var n: usize = 0;
    };
    const key = [3]u64{ @as(u64, stx.dev_major) << 32 | stx.dev_minor, stx.ino, stx.size };
    for (S.maps[0..S.n]) |*m| if (std.mem.eql(u64, &m.key, &key)) return m.text;
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    var size: u64 = 0;
    while (true) {
        const n = try sys.pread(fd, buf, size);
        if (n == 0) break;
        size += n;
    }
    if (size == 0) return "";
    if (!map_logs) return readAll(a, path, size);
    try sys.setHandler(sys.SIGBUS, busError);
    const text = try sys.mapRead(fd, @intCast(size));
    if (S.n < S.maps.len and size == stx.size) {
        S.maps[S.n] = .{ .key = key, .text = text };
        S.n += 1;
    }
    return text;
}

/// Off in the supervisor: a page the disk does not give back must not end
/// it in the middle of a session's end.
pub var map_logs = true;

test "mapLog: a copy where a lost page must not end the process" {
    const t = std.testing;
    var pb: [64]u8 = undefined;
    const p = sys.bufPrintZ(&pb, "/tmp/hg-maplog-{d}", .{sys.getpid()});
    const fd = try sys.open(p, sys.O_RDWR | sys.O_CREAT | sys.O_CLOEXEC, 0o600);
    defer sys.close(fd);
    defer sys.unlinkat(sys.AT_FDCWD, p, 0) catch {};
    try sys.writeAll(fd, "{\"seq\":1}\n");
    map_logs = false;
    defer map_logs = true;
    const text = try mapLog(t.allocator, p);
    defer t.allocator.free(text);
    try sys.ftruncate(fd, 0); // a mapped page is gone now
    try t.expectEqualStrings("{\"seq\":1}\n", text);
}

/// What the process ends with when a mapped log cannot be read any more.
pub var map_exit: u8 = 1;

fn busError(_: i32) callconv(.c) void {
    _ = sys.writeAll(2, "hostgraph: reading a transaction's events.jsonl failed (a disk error); stopped here, run it again\n") catch {};
    sys.exit(map_exit);
}

// ------------------------------------------------------------------ files

const FileCtx = struct {
    gpa: std.mem.Allocator,
    txdir: []const u8,
};

fn readRegular(gpa: std.mem.Allocator, path: []const u8) render.Blob {
    const z = gpa.dupeSentinel(u8, path, 0) catch return .missing;
    // Only regular files are opened (never a device or FIFO named in the log).
    var stx: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, z, sys.AT_SYMLINK_NOFOLLOW, &stx) catch return .missing;
    if (stx.mode & sys.S_IFMT != sys.S_IFREG) return .not_regular;
    if (stx.size > diff.MAX_TEXT) return .{ .too_large = stx.size };
    const fd = sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NOFOLLOW | sys.O_NONBLOCK, 0) catch return .missing;
    defer sys.close(fd);
    sys.fstatx(fd, &stx) catch return .missing;
    if (stx.mode & sys.S_IFMT != sys.S_IFREG) return .not_regular;
    if (stx.size > diff.MAX_TEXT) return .{ .too_large = stx.size };
    const buf = gpa.alloc(u8, @intCast(stx.size)) catch return .missing;
    var n: usize = 0;
    while (n < buf.len) {
        const r = sys.read(fd, buf[n..]) catch return .missing;
        if (r == 0) break;
        n += r;
    }
    return .{ .data = buf[0..n] };
}

fn currentFile(ctx: *anyopaque, path: []const u8) render.Blob {
    const c: *FileCtx = @ptrCast(@alignCast(ctx));
    return readRegular(c.gpa, path);
}

fn undoBlob(ctx: *anyopaque, sha: []const u8) render.Blob {
    const c: *FileCtx = @ptrCast(@alignCast(ctx));
    // The log is untrusted input: a sha256 is 64 lowercase hex digits.
    if (sha.len != 64) return .missing;
    for (sha) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return .missing;
    const p = std.fmt.allocPrint(c.gpa, "{s}/undo/{s}/{s}", .{ c.txdir, sha[0..2], sha }) catch return .missing;
    return readRegular(c.gpa, p);
}

// ------------------------------------------------------------ transactions

pub fn txids(gpa: std.mem.Allocator, state_dir: []const u8) ![][]const u8 {
    const d = try std.fmt.allocPrintSentinel(gpa, "{s}/tx", .{state_dir}, 0);
    const fd = sys.open(d, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch |e| {
        if (sys.last_errno == sys.ENOENT) return &.{};
        return e;
    };
    defer sys.close(fd);
    var buf: [4096]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = fd };
    var out: std.ArrayList([]const u8) = .empty;
    while (try it.next()) |e| {
        // `.<txid>`: a session's directory before its first meta.json
        // (Tx.createStaged); never listed.
        if (e.name.len < 8 or e.name[0] == '.' or std.mem.findScalar(u8, e.name, '-') == null) continue;
        try out.append(gpa, try gpa.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn gt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt; // newest first
        }
    }.gt);
    return out.items;
}

fn shortOf(id: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, id, '-')) |i| id[i + 1 ..] else id;
}

/// `none`, `unreadable`: what to tell.
pub const Resolved = union(enum) { one: []const u8, none: []const u8, many: []const []const u8, unreadable: []const u8 };

/// The transaction a person names (`ids`: `txids`, newest first): a full
/// txid, a short id, a unique prefix of either, or `last`: the newest
/// session, never a rollback. One that cannot be read may be it: no older
/// one is taken for it.
pub fn resolve(gpa: std.mem.Allocator, state_dir: []const u8, ids: []const []const u8, arg: []const u8) !Resolved {
    if (std.mem.eql(u8, arg, "last")) {
        for (ids) |id| {
            const p = try std.fmt.allocPrint(gpa, "{s}/tx/{s}/meta.json", .{ state_dir, id });
            const mt = model.parseMeta(gpa, readAll(gpa, p, 64 << 20) catch "") catch return error.OutOfMemory;
            if (!mt.raw.isObject()) return .{ .unreadable = try std.fmt.allocPrint(gpa, "which session is the last one is not known: {s} cannot be read; name it by its id (hostgraph list)", .{p}) };
            if (!std.mem.eql(u8, mt.kind, "rollback")) return .{ .one = id };
        }
        return .{ .none = try std.fmt.allocPrint(gpa, "no session in {s}/tx", .{state_dir}) };
    }
    for (ids) |id| if (std.mem.eql(u8, id, arg)) return .{ .one = id };
    var hits: std.ArrayList([]const u8) = .empty;
    for (ids) |id| if (std.mem.eql(u8, shortOf(id), arg)) try hits.append(gpa, id);
    if (hits.items.len == 0) {
        for (ids) |id| {
            if (std.mem.startsWith(u8, id, arg) or std.mem.startsWith(u8, shortOf(id), arg)) try hits.append(gpa, id);
        }
    }
    return switch (hits.items.len) {
        0 => .{ .none = try std.fmt.allocPrint(gpa, "no transaction matches '{s}' in {s}/tx", .{ arg, state_dir }) },
        1 => .{ .one = hits.items[0] },
        else => .{ .many = hits.items },
    };
}

/// Is the supervisor of a `running` transaction still there? Its pid must
/// run a `hostgraph` binary (pid reuse after a crash gives something else).
fn supervisorAlive(m: *const model.Model) bool {
    const pid = m.meta.supervisor_pid orelse return false;
    var pb: [64]u8 = undefined;
    const p = sys.bufPrintZ(&pb, "/proc/{d}/exe", .{pid});
    if (p.len == 0) return false;
    var lb: [4096]u8 = undefined;
    const target = sys.readlinkat(sys.AT_FDCWD, p, &lb) catch return false;
    const b = if (std.mem.findScalarLast(u8, target, '/')) |i| target[i + 1 ..] else target;
    return std.mem.startsWith(u8, b, "hostgraph");
}

/// Which file loadTx could not read, and why.
var unread_buf: [4200]u8 = undefined;
var unread: []const u8 = "";

/// A file of a transaction; "" (or `{}`) when it is not there, an error
/// (`unread`) when it is and cannot be read.
fn txFile(gpa: std.mem.Allocator, path: []const u8, max: usize, none: []const u8) ![]const u8 {
    if (!own.exists(path)) return gpa.dupe(u8, none);
    return readAll(gpa, path, max) catch |e| {
        unread = std.fmt.bufPrint(&unread_buf, "{s} (errno {d})", .{ path, sys.last_errno }) catch "a file of it";
        return e;
    };
}

fn loadTx(gpa: std.mem.Allocator, state_dir: []const u8, id: []const u8) !*model.Model {
    unread = "";
    const dir = try std.fmt.allocPrint(gpa, "{s}/tx/{s}", .{ state_dir, id });
    defer gpa.free(dir);
    const mp = try std.fmt.allocPrint(gpa, "{s}/meta.json", .{dir});
    defer gpa.free(mp);
    const ep = try std.fmt.allocPrint(gpa, "{s}/events.jsonl", .{dir});
    defer gpa.free(ep);
    const meta = try txFile(gpa, mp, 64 << 20, "{}");
    defer gpa.free(meta);
    const evs = try txFile(gpa, ep, 4 << 30, "");
    defer gpa.free(evs);
    const m = try model.load(gpa, meta, evs);
    if (!m.meta.raw.isObject()) {
        freeTx(gpa, m);
        unread = std.fmt.bufPrint(&unread_buf, "{s} (damaged)", .{mp}) catch "meta.json (damaged)";
        return error.Damaged;
    }
    // The directory name is what `show` resolves; meta.json may disagree
    // (a copied or damaged transaction).
    m.meta.txid = try m.alloc().dupe(u8, id);
    if (std.mem.eql(u8, m.meta.kind, "rollback") and unfinishedStatus(m.meta.status)) {
        var cb: [1024]u8 = undefined;
        if (completedStatus(state_dir, id, &cb)) |st| {
            m.meta.status = if (std.mem.eql(u8, st, "unknown")) "finished, unknown" else try m.alloc().dupe(u8, st);
            m.meta.finished_by = "rollback.sh";
            // The binary's exit code (or none) says nothing about the end.
            m.meta.exit_code = null;
        } else if (needsPerson(state_dir, id)) {
            // A pending run at boot stopped (conflicts, a refusal, a failed
            // step) and removed its marker: `hostgraph rollback` continues it.
            m.meta.status = "needs_person";
        }
    }
    // Finished with exceptions after both reboots of R2' (`reason=limit`):
    // a person decides about what changed again.
    if (std.mem.eql(u8, m.meta.kind, "rollback") and std.mem.eql(u8, m.meta.status, "incomplete") and needsPersonLimit(state_dir, id))
        m.meta.status = "needs_person";
    return m;
}

fn needsPersonLimit(state_dir: []const u8, id: []const u8) bool {
    var pb: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&pb, "{s}/tx/{s}/needs_person", .{ state_dir, id }, 0) catch return false;
    var buf: [2048]u8 = undefined;
    const body = sys.readFile(p, &buf) catch return false;
    return std.mem.find(u8, body, "\nreason=limit\n") != null;
}

fn unfinishedStatus(st: []const u8) bool {
    return std.mem.eql(u8, st, "running") or std.mem.eql(u8, st, "interrupted");
}

/// The status in a rollback transaction's `completed` record, which
/// `rollback.sh --pending` writes when it finishes a rollback the binary
/// did not (docs/events.md -> Rollback transactions): `finished` or
/// `incomplete`; null without a valid record.
pub fn completedStatus(state_dir: []const u8, id: []const u8, buf: []u8) ?[]const u8 {
    var pb: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&pb, "{s}/tx/{s}/completed", .{ state_dir, id }, 0) catch return null;
    // There is enough: a script finished it, how is not known.
    const body = sys.readFile(p, buf) catch return if (own.exists(p)) "unknown" else null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "status=")) {
        const v = l["status=".len..];
        if (std.mem.eql(u8, v, "finished")) return "finished";
        if (std.mem.eql(u8, v, "incomplete")) return "incomplete";
        return "unknown";
    };
    return "unknown";
}

/// A rollback transaction's `needs_person` record: a pending run (at boot,
/// by the binary or rollback.sh) stopped and removed its marker; or
/// (`reason=reboot`) the boot split's reboot was not made (R5): a person
/// is needed while that boot runs, a reboot completes the rollback.
pub fn needsPerson(state_dir: []const u8, id: []const u8) bool {
    var pb: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&pb, "{s}/tx/{s}/needs_person", .{ state_dir, id }, 0) catch return false;
    var buf: [2048]u8 = undefined;
    const body = sys.readFile(p, &buf) catch return sys.last_errno != sys.ENOENT;
    return needsPersonNow(body, currentBoot());
}

fn currentBoot() []const u8 {
    const S = struct {
        var b: [64]u8 = undefined;
    };
    return std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &S.b) catch "", "\n");
}

/// A record for a reboot holds only in the boot it names.
pub fn needsPersonNow(body: []const u8, boot: []const u8) bool {
    var reboot = false;
    var at: []const u8 = "";
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (std.mem.eql(u8, l, "reason=reboot")) reboot = true;
        if (std.mem.startsWith(u8, l, "boot=")) at = l[5..];
    }
    return !reboot or std.mem.eql(u8, at, boot);
}

test "needsPersonNow" {
    const T = std.testing;
    try T.expect(needsPersonNow("v=1\nby=hostgraph\nexit_code=3\n", "b"));
    try T.expect(needsPersonNow("v=1\nreason=reboot\nboot=b\n", "b"));
    try T.expect(!needsPersonNow("v=1\nreason=reboot\nboot=a\n", "b"));
}

/// The `end` in a rollback transaction's `completed` record (UTC,
/// seconds), as milliseconds since the epoch; null without one.
pub fn completedEndNs(state_dir: []const u8, id: []const u8) ?i64 {
    var pb: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&pb, "{s}/tx/{s}/completed", .{ state_dir, id }, 0) catch return null;
    var buf: [1024]u8 = undefined;
    const body = sys.readFile(p, &buf) catch return null;
    return completedEnd(body);
}

/// The end of a `completed` record in nanoseconds: `end_ns` when the
/// script's date had %N, else the start of the second `end` names (the
/// earliest it can mean: a later rollback errs toward conflicts).
pub fn completedEnd(body: []const u8) ?i64 {
    var secs: ?i64 = null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "end_ns=")) {
            const v = l["end_ns=".len..];
            const n = std.fmt.parseInt(i64, v, 10) catch 0;
            if (n > 0) return n;
        } else if (std.mem.startsWith(u8, l, "end=")) {
            if (model.parseTsMs(l["end=".len..])) |ms| secs = @divFloor(ms, 1000);
        }
    }
    return if (secs) |s| s * std.time.ns_per_s else null;
}

test "completedEnd" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 1_765_400_000_123_456_789), completedEnd("v=1\nend=2025-12-10T20:53:20Z\nend_ns=1765400000123456789\n"));
    try t.expectEqual(@as(?i64, 1_765_400_000_000_000_000), completedEnd("v=1\nend=2025-12-10T20:53:20Z\nend_ns=\n"));
    try t.expectEqual(@as(?i64, 1_765_400_000_000_000_000), completedEnd("end=2025-12-10T20:53:20Z\nend_ns=x\n"));
    try t.expectEqual(@as(?i64, null), completedEnd("v=1\nstatus=finished\n"));
}

fn freeTx(gpa: std.mem.Allocator, m: *model.Model) void {
    m.deinit();
    gpa.destroy(m);
}

const Opts = struct {
    state_dir: []const u8 = "/var/lib/hostgraph",
    json: bool = false,
    tree: bool = false,
    all: bool = false,
    files: bool = false,
    tx: ?[]const u8 = null,
};

fn parse(args: []const [*:0]const u8, allow_tx: bool) ?Opts {
    var o = Opts{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--json")) {
            o.json = true;
        } else if (std.mem.eql(u8, a, "--tree") and allow_tx) {
            o.tree = true;
        } else if (std.mem.eql(u8, a, "--all") and allow_tx) {
            o.all = true;
        } else if (std.mem.eql(u8, a, "--files") and allow_tx) {
            o.files = true;
        } else if (std.mem.eql(u8, a, "--state-dir")) {
            i += 1;
            if (i >= args.len) return null;
            o.state_dir = std.mem.span(args[i]);
        } else if (std.mem.startsWith(u8, a, "--state-dir=")) {
            o.state_dir = a["--state-dir=".len..];
        } else if (allow_tx and o.tx == null and !std.mem.startsWith(u8, a, "-")) {
            o.tx = a;
        } else return null;
    }
    while (o.state_dir.len > 1 and o.state_dir[o.state_dir.len - 1] == '/') o.state_dir = o.state_dir[0 .. o.state_dir.len - 1];
    return o;
}

pub fn list(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    const o = parse(args, false) orelse return fail(2, "usage:\n" ++ usage_view, .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = txids(a, o.state_dir) catch return fail(1, "cannot read {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    var rows: std.ArrayList(render.Row) = .empty;
    // Rollback transactions, newest first: target txid -> its rollback state.
    var rolled: std.StringHashMapUnmanaged([]const u8) = .empty;
    const lst = style(a, envp, false);
    for (ids) |id| {
        const m = loadTx(gpa, o.state_dir, id) catch {
            rows.append(a, .{ .txid = id, .kind = "?", .status = "unreadable", .steps = 0, .changes = 0, .command = "" }) catch return 1;
            continue;
        };
        defer freeTx(gpa, m);
        const st = render.status(m, supervisorAlive(m));
        if (rollbackOf(m)) |target| if (!rolled.contains(target)) {
            rolled.put(a, a.dupe(u8, target) catch return 1, rollbackState(a, st, m.meta.raw)) catch return 1;
        };
        var row = render.rowOf(a, m, st, lst) catch return 1;
        // The row outlives the model: copy its strings.
        row.txid = a.dupe(u8, row.txid) catch return 1;
        row.kind = a.dupe(u8, row.kind) catch return 1;
        row.status = a.dupe(u8, row.status) catch return 1;
        row.command = a.dupe(u8, row.command) catch return 1;
        row.user = a.dupe(u8, row.user) catch return 1;
        row.started = a.dupe(u8, row.started) catch return 1;
        if (row.start) |s| row.start = a.dupe(u8, s) catch return 1;
        if (row.end) |s| row.end = a.dupe(u8, s) catch return 1;
        rows.append(a, row) catch return 1;
    }
    for (rows.items) |*r| {
        if (rolled.get(r.txid)) |rs| r.status = rs;
        if (tryState(a, o.state_dir, r.txid)) |ts| {
            r.try_state = ts.word;
            if (!o.json) r.status = std.fmt.allocPrint(a, "{s} ({s})", .{ r.status, ts.word }) catch r.status;
        }
    }
    const out = (if (o.json) render.listJson(a, rows.items) else render.list(a, rows.items, lst)) catch return 1;
    sys.writeAll(1, out) catch {};
    return 0;
}

/// A `try`'s state: `waiting` (armed, undecided), else its decision
/// (`confirmed`, `expired`, `requested`: a person's rollback before the
/// deadline) with who and when; null for anything but a try.
const TryState = struct { word: []const u8, line: []const u8 };
fn tryState(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?TryState {
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id }) catch return null;
    const tj = std.fmt.allocPrintSentinel(a, "{s}/try.jsonl", .{txdir}, 0) catch return null;
    if (!own.exists(tj)) return null;
    const decision = @import("../try/decision.zig");
    switch (decision.read(a, txdir)) {
        .absent => {},
        .err => |e| return .{ .word = "decision unreadable", .line = std.fmt.allocPrint(a, "try: decided, but {s}/" ++ decision.NAME ++ " cannot be read ({s})", .{ txdir, e }) catch "" },
        .there => |d| return .{
            .word = @tagName(d.kind),
            .line = std.fmt.allocPrint(a, "try: {s} at {s} by {s}", .{ switch (d.kind) {
                .confirmed => "confirmed",
                .expired => "expired (the deadline passed)",
                .requested => "rollback requested before the deadline",
                .check_failed => "a health check failed: rolled back before the deadline",
            }, d.ts, d.by }) catch "",
        },
    }
    const mp = std.fmt.allocPrint(a, "/var/lib/hostgraph/armed/{s}", .{id}) catch return null;
    if (own.exists(mp)) return .{ .word = "waiting", .line = "try: waiting for confirmation (hostgraph confirm)" };
    // Not armed, no decision: aborted (nothing was run), else the marker
    // was removed by hand.
    var b: [1 << 16]u8 = undefined;
    const recs = sys.readFile(tj, &b) catch "";
    if (std.mem.find(u8, recs, "\"type\":\"aborted\"") != null) return .{ .word = "aborted", .line = "try: aborted before its command ran (nothing was run)" };
    return .{ .word = "not armed", .line = "try: not armed and not decided (its marker was removed)" };
}

/// The transaction a rollback transaction rolls back.
fn rollbackOf(m: *const model.Model) ?[]const u8 {
    if (!std.mem.eql(u8, m.meta.kind, "rollback")) return null;
    return Value.str(m.meta.raw.get("rolls_back"));
}

/// How a transaction stands after its newest rollback, from that
/// rollback's own status and target ("rolled back to checkpoint 2").
fn rollbackState(a: std.mem.Allocator, st: []const u8, raw: Value) []const u8 {
    var to: []const u8 = "";
    if (raw.get("to_checkpoint")) |tc| if (tc.isObject()) if (Value.int(tc.get("n"))) |n| {
        to = std.fmt.allocPrint(a, " to checkpoint {d}", .{n}) catch "";
    };
    if (std.mem.startsWith(u8, st, "finished, ")) return std.fmt.allocPrint(a, "rolled back{s}, unknown", .{to}) catch "rolled back";
    if (std.mem.eql(u8, st, "finished")) return std.fmt.allocPrint(a, "rolled back{s}", .{to}) catch "rolled back";
    if (std.mem.eql(u8, st, "incomplete")) return std.fmt.allocPrint(a, "rolled back{s}, with exceptions", .{to}) catch "rolled back, with exceptions";
    if (std.mem.eql(u8, st, "running")) return std.fmt.allocPrint(a, "rolling back{s}", .{to}) catch "rolling back";
    return std.fmt.allocPrint(a, "rollback{s} interrupted", .{to}) catch "rollback interrupted";
}

/// What the session did to units, judged as its rollback judges it
/// (systemd.plan), and what is not covered by one (rollback/model.zig).
fn moreOf(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8) !render.More {
    var out = render.More{};
    const read = struct {
        fn f(al: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return readAll(al, try std.fmt.allocPrint(al, "{s}/{s}", .{ dir, name }), 1 << 32) catch "";
        }
    }.f;
    // `not known` is a row too: a missing one would say "nothing".
    if (!m.isRollback()) if (rbmodel.load(a, try read(a, txdir, "meta.json"), try read(a, txdir, "events.jsonl"))) |rm| {
        var notes: std.ArrayList([]const u8) = .empty;
        for (rm.notes.items) |n| if (n.kind == .not_covered) {
            const at = if (n.path) |p| try std.fmt.allocPrint(a, " ({s})", .{p}) else "";
            const text = if (std.mem.startsWith(u8, n.text, "ran ")) n.text[0 .. std.mem.findScalar(u8, n.text, ':') orelse n.text.len] else n.text;
            try notes.append(a, try render.safe(a, try std.fmt.allocPrint(a, "step {d} {s}{s}", .{ n.step, text, at })));
        };
        out.not_covered = notes.items;
    } else |e| {
        out.not_covered = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "not known ({s})", .{@errorName(e)})});
    };
    var snaps: [2]systemd.Snapshot = undefined;
    for (&snaps, [_][]const u8{ "before", "after" }, [_][]const u8{ "start", "end" }) |*s, tag, when|
        s.* = systemd.parse(a, try read(a, txdir, try std.fmt.allocPrint(a, "systemd-{s}.txt", .{tag}))) catch {
            out.units = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "not known: no snapshot of the session's {s}", .{when})});
            return out;
        };
    const before, const after = snaps;
    var typed: systemd.Names = .empty;
    var files: std.StringHashMapUnmanaged(void) = .empty;
    const none: std.StringHashMapUnmanaged(void) = .empty;
    for (m.events) |*e| {
        if (e.op == .exec) try systemd.namedUnits(a, try Value.strings(e.raw.get("argv"), a), &typed);
        // (What the supervisor found: no change of the session.)
        if (e.eff != .external and e.op != .identity and e.op != .final) for ([_]?[]const u8{ e.path, e.to }) |x| if (x) |p| if (systemd.unitOfPath(p)) |u| try files.put(a, u, {});
    }
    const named = try systemd.meant(a, &typed, &snaps);
    const p = try systemd.plan(a, .{ .before = before, .end = after, .named = &named, .files = &files, .removed = &none, .covered = &none, .reload = false, .same_boot = true }, after);
    var units: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for ([_][]const systemd.Action{ p.stop, p.start, p.disable, p.enablement }) |xs| for (xs) |x| {
        const word = if (after.failed(x.unit) and (x.kind == .stop or x.kind == .start)) "failed" else switch (x.kind) {
            .stop => "started",
            .start => "stopped",
            .disable => "enabled",
            .enable => if (std.mem.startsWith(u8, x.reason, "its")) "links changed" else "disabled",
            .mask => "unmasked",
            .unmask => "masked",
            else => continue,
        };
        const g = try units.getOrPut(a, x.unit);
        g.value_ptr.* = try std.fmt.allocPrint(a, "{s} {s}", .{ if (g.found_existing) g.value_ptr.* else x.unit, word });
    };
    out.units = units.values();
    const others = try a.alloc([]const u8, p.left.len);
    for (p.left, others) |l, *s| s.* = try std.fmt.allocPrint(a, "{s} {s}, {s}", .{ l.unit, l.what, l.why });
    out.other_units = others;
    return out;
}

/// The originals a finished session saved, for its end line; null: its log
/// is too large to read once more now, or cannot be read.
pub fn originalsSaved(gpa: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?usize {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const evs = readAll(a, std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, id }) catch return null, 64 << 20) catch return null;
    const m = model.load(gpa, "{}", evs) catch return null;
    defer freeTx(gpa, m);
    return model.originalsSaved(m, model.changes(m, a, model.allEvents(m, a) catch return null) catch return null);
}

pub fn show(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    const o = parse(args, true) orelse return fail(2, "usage:\n" ++ usage_view, .{});
    const arg = o.tx orelse return fail(2, "usage:\n" ++ usage_view, .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = txids(a, o.state_dir) catch return fail(1, "cannot read {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    const id = switch (resolve(a, o.state_dir, ids, arg) catch return 1) {
        .one => |x| x,
        .none, .unreadable => |why| return fail(1, "{s}", .{why}),
        .many => |xs| {
            sys.stderrPrint("hostgraph: '{s}' matches {d} transactions:\n", .{ arg, xs.len });
            for (xs) |x| sys.stderrPrint("  {s}\n", .{x});
            return 2;
        },
    };
    const m = loadTx(gpa, o.state_dir, id) catch return fail(1, "cannot read transaction {s}: {s}", .{ id, if (unread.len > 0) unread else "out of memory" });
    defer freeTx(gpa, m);
    var ctx = FileCtx{ .gpa = a, .txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, id }) catch return 1 };
    const files = render.Files{ .ctx = &ctx, .current = currentFile, .blob = undoBlob };
    const st = render.status(m, supervisorAlive(m));
    var sty = style(a, envp, o.all);
    sty.summary = !o.files and !o.tree and !o.all;
    var after: std.ArrayList(u8) = .empty;
    if (!o.json) {
        // Rollbacks of this transaction, newest first.
        for (ids) |x| {
            if (std.mem.eql(u8, x, id)) continue;
            const rm = loadTx(gpa, o.state_dir, x) catch continue;
            defer freeTx(gpa, rm);
            const target = rollbackOf(rm) orelse continue;
            if (!std.mem.eql(u8, target, id)) continue;
            after.print(a, "{s} by {s} (hostgraph show {s})\n", .{ rollbackState(a, render.status(rm, supervisorAlive(rm)), rm.meta.raw), x, shortOf(x) }) catch break;
        }
        if (tryState(a, o.state_dir, id)) |ts| after.print(a, "{s}\n", .{ts.line}) catch {};
    }
    var more = render.More{};
    if (sty.summary or o.all and !o.tree and !o.json) more = moreOf(a, m, ctx.txdir) catch return fail(1, "out of memory", .{});
    more.after = std.mem.count(u8, after.items, "\n");
    const out = (if (o.json)
        render.showJson(a, m, st, files)
    else if (o.tree)
        render.tree(a, m, st, files, sty)
    else
        render.show(a, m, st, files, sty, more)) catch return fail(1, "out of memory", .{});
    sys.writeAll(1, out) catch {};
    sys.writeAll(1, after.items) catch {};
    return 0;
}

/// A path as the log has it: its directory resolved as far as it exists, its
/// last name (`last`) not followed.
fn loggedPath(a: std.mem.Allocator, p: []const u8, last: bool) ![]const u8 {
    const name = std.fs.path.basename(p);
    const dots = name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
    if (!last or dots) if (sys.open(try a.dupeSentinel(u8, p, 0), sys.O_PATH | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |fd| {
        defer sys.close(fd);
        return a.dupe(u8, try sys.readlinkat(sys.AT_FDCWD, try std.fmt.allocPrintSentinel(a, "/proc/self/fd/{d}", .{fd}, 0), try a.alloc(u8, 4096)));
    } else |e| if (std.fs.path.dirname(p) == null and dots) return e;
    return std.fs.path.resolveAlloc(a, &.{ try loggedPath(a, std.fs.path.dirname(p) orelse ".", false), name });
}

/// Is `path` as the transaction left it? An error: not known.
fn asLeft(a: std.mem.Allocator, m: *const model.Model, path: []const u8) !bool {
    const f = for (m.events) |*e| {
        if (e.op == .final and std.mem.eql(u8, e.path orelse "", path) and e.raw.get("reason") == null) break e.raw;
    } else return error.NoEndState;
    if (sysctl.relOf(path)) |rel| if (Value.str(f.get("value"))) |v| return sysctl.same(v, sysctl.readRel(a, rel) orelse return error.Unreadable);
    const rec = f.get("state") orelse .null;
    const hashed = rec.get("sha256") != null;
    var h = try live.Host.init(a, if (hashed) std.math.maxInt(u64) else 0);
    const st = h.lookup(path, true) catch |e| return if (e == error.Symlink) false else e;
    return if (st) |*x| rec.isObject() and live.differs(a, x, rec, x.kind == .file and !hashed) == null else !rec.isObject();
}

/// THE INVARIANT: "no recorded change" only when every transaction was read.
pub fn blame(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    const o = parse(args, true) orelse Opts{};
    const arg = o.tx orelse "";
    if (arg.len == 0 or o.json or o.tree or o.all or o.files) return fail(2, "usage:\n" ++ usage_view, .{});
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = loggedPath(a, arg, true) catch return fail(1, "cannot resolve {s} (errno {d})", .{ arg, sys.last_errno });
    const ids = txids(a, o.state_dir) catch return fail(1, "cannot read {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    var b = render.Blame{ .a = a, .name = path, .st = style(a, envp, false) };
    var bad: usize = 0;
    for (ids) |id| {
        const m = loadTx(gpa, o.state_dir, id) catch {
            sys.stderrPrint("hostgraph: cannot read transaction {s}: {s}\n", .{ id, if (unread.len > 0) unread else "out of memory" });
            bad += 1;
            continue;
        };
        defer freeTx(gpa, m);
        // (An incomplete last line is damage only in a log that has ended.)
        const damaged = m.bad_lines > 0 or m.partial_tail and std.mem.eql(u8, m.meta.status, "finished");
        const log = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ o.state_dir, id }) catch return 1;
        const why = if (damaged) "damaged lines in events.jsonl" else if (m.meta.raw.get("txid") == null or !own.exists(log)) "a file of it is missing" else "";
        if (why.len > 0) sys.stderrPrint("hostgraph: transaction {s}: {s}\n", .{ id, why });
        bad += @intFromBool(why.len > 0);
        b.add(m) catch return fail(1, "out of memory", .{});
    }
    // Sessions overlap: by the time of the change.
    std.mem.sort(render.Blame.Line, b.rows.items, {}, struct {
        fn newer(_: void, x: render.Blame.Line, y: render.Blame.Line) bool {
            return x.ms > y.ms;
        }
    }.newer);
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "{s}\n", .{render.safe(a, path) catch return 1}) catch return 1;
    for (b.rows.items) |r| out.appendSlice(a, r.text) catch return 1;
    if (b.rows.items.len > 0) {
        const m = loadTx(gpa, o.state_dir, b.rows.items[0].tx) catch return fail(1, "cannot read {s}", .{unread});
        defer freeTx(gpa, m);
        const how = if (asLeft(a, m, path)) |same| if (same) "as left by" else "not as left by" else |e| if (e == error.NoEndState) "not compared, no end state in" else "not compared, it cannot be read; last changed by";
        out.print(a, "now: {s} {s}\n", .{ how, shortOf(m.meta.txid) }) catch return 1;
    } else if (bad == 0) out.print(a, "no recorded change in {d} transaction{s}\n", .{ ids.len, if (ids.len == 1) "" else "s" }) catch return 1;
    if (bad > 0) out.print(a, "not everything was read: {d} of {d} transactions (above) could not be, or not whole\n", .{ bad, ids.len }) catch return 1;
    sys.writeAll(1, out.items) catch {};
    return @intFromBool(bad > 0);
}

test resolve {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids = [_][]const u8{ "20261209T101512.031Z-a1b2c3", "20261209T094401.778Z-0f9e1d", "20261208T093012.002Z-a1ff01" };
    try std.testing.expectEqualStrings(ids[1], (try resolve(a, "/x", &ids, "0f9e1d")).one);
    try std.testing.expectEqualStrings(ids[1], (try resolve(a, "/x", &ids, ids[1])).one);
    try std.testing.expectEqualStrings(ids[2], (try resolve(a, "/x", &ids, "20261208")).one);
    try std.testing.expectEqualStrings(ids[0], (try resolve(a, "/x", &ids, "a1b")).one);
    const many = try resolve(a, "/x", &ids, "a1");
    try std.testing.expectEqual(@as(usize, 2), many.many.len);
    try std.testing.expect(try resolve(a, "/x", &ids, "zz") == .none);
    // `last`: none there; the newest cannot be read: no older one instead.
    try std.testing.expect(try resolve(a, "/x", &.{}, "last") == .none);
    try std.testing.expect(try resolve(a, "/nonexistent", &ids, "last") == .unreadable);
}
