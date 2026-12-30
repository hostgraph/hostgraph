//! The .deb cache of a transaction (`tx/<txid>/debs/`): at session end,
//! for each changed package that owned a path whose original could not be
//! saved, the old version's .deb, from /var/cache/apt/archives or else
//! `apt-get download` (with a time limit: a session whose SSH connection
//! was lost must still end). Each is checked with `dpkg-deb -f` (package,
//! version, architecture) and recorded with its sha256 in meta.json
//! `packages.debs`; rollback checks the hash before it uses one.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const dpkg = @import("dpkg.zig");
const txpkg = @import("txpkg.zig");
const member = @import("member.zig");
const planmod = @import("../rollback/plan.zig");
const Value = @import("../view/jsonread.zig").Value;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const archives = "/var/cache/apt/archives";
/// The whole download of one package, apt-get's own retries included.
pub const download_timeout_ms: u64 = 60_000;
/// All downloads of one session end (or one rollback's end) together.
pub const download_total_ms: u64 = 300_000;

pub const KeepOpts = struct {
    /// Test only (`--test-apt-config`): APT_CONFIG for apt-get download.
    apt_config: ?[]const u8 = null,
    /// The transaction directory whose `stopped` (a rollback stopped the
    /// session) or `rollback-started` (a rollback of it started while
    /// session end runs) cancels the downloads: a `try`'s deadline does
    /// not wait for one.
    cancel_dir: ?[]const u8 = null,
    /// apt's archive cache only, no download (a rollback at boot).
    cache_only: bool = false,
    per_ms: u64 = download_timeout_ms,
    total_ms: u64 = download_total_ms,
    /// Print what is fetched and what could not be kept (stderr).
    say: bool = true,
};

fn cancelled(ctx: ?*anyopaque) bool {
    const d: *const []const u8 = @ptrCast(@alignCast(ctx orelse return false));
    for ([_][]const u8{ "stopped", "rollback-started" }) |n| {
        var b: [4200]u8 = undefined;
        const p = sys.bufPrintZ(&b, "{s}/{s}", .{ d.*, n });
        var st: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, p, sys.AT_SYMLINK_NOFOLLOW, &st)) |_| return true else |_| {}
    }
    return false;
}

/// What a waiting rollback leaves session end (or a rollback's end) for
/// the local work on the .debs it keeps (verify, copy, the member
/// passes): `member_grace_ms` from the moment it sees the rollback, one
/// clock for all packages. Downloads stop at once. The rollback waits 10 s
/// for the end (`endSessionEnd`): 8 s leaves 2 s for the rest of it
/// (meta.json, rollback.sh). What it buys: the member hashes, without
/// which an unsaved package file cannot be put back (exit 4).
pub const member_grace_ms: u64 = 8_000;

/// One clock for all of keep(): a hard end (`total_ms` from the start)
/// and the grace once a waiting rollback is seen. Every wait inside
/// keep() checks it: `dpkg-deb -f`, the copy of each .deb (per MiB),
/// the member passes, the downloads.
pub const Clock = struct {
    dir: []const u8 = "",
    seen_ms: ?u64 = null,
    end_ms: u64 = std.math.maxInt(u64),

    fn now() u64 {
        return monoMs();
    }
    /// A rollback is waiting (also remembers when it was first seen).
    pub fn rollbackSeen(c: *Clock) bool {
        if (c.seen_ms != null) return true;
        if (c.dir.len == 0) return false;
        if (cancelled(@ptrCast(&c.dir))) {
            c.seen_ms = now();
            return true;
        }
        return false;
    }
    pub fn expired(c: *Clock) bool {
        _ = c.rollbackSeen();
        const t = now();
        if (t >= c.end_ms) return true;
        if (c.seen_ms) |s0| return t - s0 > member_grace_ms;
        return false;
    }
    pub fn why(c: *Clock) []const u8 {
        return if (c.seen_ms != null and now() < c.end_ms) "stopped: a rollback of it was waiting" else "out of time";
    }
    /// For local work: stops when the clock has run out.
    fn localF(ctx: ?*anyopaque) bool {
        const c: *Clock = @ptrCast(@alignCast(ctx orelse return false));
        return c.expired();
    }
    /// For a download: stops at once when a rollback is seen.
    fn downloadF(ctx: ?*anyopaque) bool {
        const c: *Clock = @ptrCast(@alignCast(ctx orelse return false));
        return c.rollbackSeen() or c.expired();
    }
    pub fn local(c: *Clock) sys.Cancel {
        return .{ .ctx = @ptrCast(c), .f = localF };
    }
    pub fn download(c: *Clock) sys.Cancel {
        return .{ .ctx = @ptrCast(c), .f = downloadF };
    }
};

fn monoMs() u64 {
    const t = sys.clockMonotonic();
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}

/// A member of a kept .deb that a rollback may take out (D24):
/// `meta.json` `packages.debs[].members[]`.
pub const Member = struct {
    /// The live path (as capture names it) and the member's name in the
    /// archive (`./usr/x`); `data`: the member whose bytes it has (its
    /// target when it is a hard link, else itself).
    path: []const u8,
    member: []const u8,
    data: []const u8,
    sha256: ?[64]u8 = null,
    size: u64 = 0,
    mtime_s: i64 = 0,
    mtime_ns: u32 = 0,
    /// Why it cannot be taken out (not in the archive, not a file).
    err: ?[]const u8 = null,
};

pub const Kept = struct {
    pkg: dpkg.Pkg,
    path: []const u8,
    why: []const u8,
    /// Every path of the package whose original was not saved (conffiles
    /// left out); `path` when the analysis has no list.
    paths: []const []const u8 = &.{},
    members: []const Member = &.{},
    /// `debs/<file>` relative to the transaction directory; null: none.
    deb: ?[]const u8 = null,
    sha256: ?[64]u8 = null,
    source: ?[]const u8 = null,
    /// Why there is no .deb.
    err: ?[]const u8 = null,
};

const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "DEBIAN_FRONTEND=noninteractive" };

/// `dpkg-deb -f FILE` names package `p` (name, version, architecture).
pub fn verify(a: std.mem.Allocator, file: []const u8, p: dpkg.Pkg) bool {
    return verifyC(a, file, p, null);
}

fn verifyC(a: std.mem.Allocator, file: []const u8, p: dpkg.Pkg, cancel: ?sys.Cancel) bool {
    const fz = a.dupeSentinel(u8, file, 0) catch return false;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/dpkg-deb", "-f", fz, "Package", "Version", "Architecture" };
    const out = a.alloc(u8, 4096) catch return false;
    const r = sys.runCaptureCancel(&argv, &env, null, out, 30_000, true, null, cancel) catch return false;
    if (r.status != 0 or r.cancelled or r.timed_out) return false;
    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var arch: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, r.out, '\n');
    while (it.next()) |line| {
        const c = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const v = std.mem.trim(u8, line[c + 1 ..], " ");
        const k = line[0..c];
        if (std.mem.eql(u8, k, "Package")) name = v else if (std.mem.eql(u8, k, "Version")) version = v else if (std.mem.eql(u8, k, "Architecture")) arch = v;
    }
    return eqlOpt(name, p.name) and eqlOpt(version, p.version) and eqlOpt(arch, p.arch);
}

fn eqlOpt(x: ?[]const u8, y: []const u8) bool {
    return if (x) |s| std.mem.eql(u8, s, y) else false;
}

/// Copy `src` to `dirfd/name` (through a temp name, fsynced): its sha256.
const Copied = union(enum) { sha: [64]u8, failed, out_of_time };

/// `src` into `dirfd/name` with its sha256: a hard link where the
/// filesystem allows (apt's cache and the state dir on one filesystem;
/// apt replaces a cached .deb by rename, never in place), else a copy;
/// the hash by our own read either way, every MiB under the clock.
fn copyInto(src: [*:0]const u8, dirfd: sys.fd_t, name: [:0]const u8, buf: []u8, clk: *Clock) Copied {
    sys.keep = sys.RESERVE; // no fixed size
    defer sys.keep = 0;
    const in = sys.open(src, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return .failed;
    defer sys.close(in);
    var tb: [300]u8 = undefined;
    const tmp = sys.bufPrintZ(&tb, ".{s}.tmp", .{name});
    sys.unlinkat(dirfd, tmp, 0) catch {};
    var linked = true;
    sys.linkat(sys.AT_FDCWD, src, dirfd, tmp, 0) catch {
        linked = false;
    };
    const out: sys.fd_t = if (linked) -1 else sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o644) catch return .failed;
    var ok = false;
    defer {
        if (out >= 0) sys.close(out);
        if (!ok) sys.unlinkat(dirfd, tmp, 0) catch {};
    }
    var h = Sha256.init(.{});
    while (true) {
        if (clk.expired()) return .out_of_time;
        const n = sys.read(in, buf) catch return .failed;
        if (n == 0) break;
        h.update(buf[0..n]);
        if (out >= 0) sys.writeAll(out, buf[0..n]) catch return .failed;
    }
    // It stands for originals: on disk, also when apt's own copy is not yet.
    sys.fsync(if (linked) in else out) catch return .failed;
    sys.renameat(dirfd, tmp, dirfd, name) catch return .failed;
    ok = true;
    var d: [32]u8 = undefined;
    h.final(&d);
    return .{ .sha = std.fmt.bytesToHex(d, .lower) };
}

/// Keep the .debs of `need` in `txdir/debs/`. Prints what it fetches,
/// and each package it could not keep. Downloads stop at the first one
/// that timed out (the mirror is not answering: the next would wait as
/// long), after `total_ms` in all, and when `cancel_path` exists.
pub fn keep(a: std.mem.Allocator, txdir: []const u8, need: []const txpkg.Need, ko: KeepOpts) ![]Kept {
    var out: std.ArrayList(Kept) = .empty;
    if (need.len == 0) return out.toOwnedSlice(a);
    const dz = try std.fmt.allocPrintSentinel(a, "{s}/debs", .{txdir}, 0);
    sys.mkdirat(sys.AT_FDCWD, dz, 0o755) catch if (sys.last_errno != sys.EEXIST) return error.Unavailable;
    const dirfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return error.Unavailable;
    defer sys.close(dirfd);
    const buf = try a.alloc(u8, 1 << 20);
    var envl: std.ArrayList(?[*:0]const u8) = .empty;
    try envl.appendSlice(a, &env);
    if (ko.apt_config) |c| try envl.append(a, (try std.fmt.allocPrintSentinel(a, "APT_CONFIG={s}", .{c}, 0)).ptr);
    const envz = try a.allocSentinel(?[*:0]const u8, envl.items.len, null);
    @memcpy(envz, envl.items);
    const t0 = monoMs();
    var clk = Clock{ .dir = ko.cancel_dir orelse "", .end_ms = t0 + ko.total_ms };
    // Why no more downloads are tried (null: they are).
    var stop: ?[]const u8 = if (ko.cache_only) "not in apt's archive cache (no download at boot)" else null;
    for (need) |n| {
        var k: Kept = .{ .pkg = n.pkg, .path = n.path, .why = n.why };
        {
            const ps = try a.alloc([]const u8, n.paths.len);
            for (n.paths, ps) |x, *y| y.* = x.path;
            k.paths = ps;
        }
        defer {
            if (k.err) |e| if (ko.say) sys.stderrPrint("hostgraph: {s} {s}: no .deb kept ({s}): {s} cannot be put back if this is rolled back (to repair then: apt-get install --reinstall {s}={s})\n", .{ n.pkg.name, n.pkg.version, e, n.path, n.pkg.name, n.pkg.version });
            out.append(a, k) catch {};
        }
        // Untrusted bytes from the status file: only names dpkg allows go
        // into a file name or an apt-get argument.
        if (!dpkg.validName(n.pkg.name) or !dpkg.validVersion(n.pkg.version) or !dpkg.validArch(n.pkg.arch)) {
            k.err = "unusual package name, version or architecture";
            continue;
        }
        const file = try dpkg.debName(a, n.pkg);
        const fz = try a.dupeSentinel(u8, file, 0);
        const arch_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ archives, file }, 0);
        if (clk.expired()) {
            k.err = try std.fmt.allocPrint(a, "not kept: {s}", .{clk.why()});
            continue;
        }
        if (verifyC(a, arch_path, n.pkg, clk.local())) {
            switch (copyInto(arch_path, dirfd, fz, buf, &clk)) {
                .sha => |sha| {
                    k.deb = try std.fmt.allocPrint(a, "debs/{s}", .{file});
                    k.sha256 = sha;
                    k.source = "archives";
                    try members(a, txdir, &k, n, &clk);
                    continue;
                },
                .out_of_time => {
                    k.err = try std.fmt.allocPrint(a, "not kept: {s}", .{clk.why()});
                    continue;
                },
                .failed => {},
            }
        }
        if (stop == null and clk.rollbackSeen()) stop = "not fetched: a rollback of the session started";
        const used = monoMs() - t0;
        if (stop == null and used >= ko.total_ms) stop = try std.fmt.allocPrint(a, "not fetched: the downloads took {d} s in all", .{ko.total_ms / 1000});
        if (stop) |why| {
            k.err = why;
            continue;
        }
        const limit = @min(ko.per_ms, ko.total_ms - used);
        if (ko.say) sys.stderrPrint("hostgraph: fetching {s} {s} (apt-get download, up to {d} s): its files were not all saved\n", .{ n.pkg.name, n.pkg.version, (limit + 999) / 1000 });
        const tmpd = try std.fmt.allocPrintSentinel(a, "{s}/debs/.download", .{txdir}, 0);
        sys.mkdirat(sys.AT_FDCWD, tmpd, 0o755) catch {};
        const spec = try std.fmt.allocPrintSentinel(a, "{s}:{s}={s}", .{ n.pkg.name, n.pkg.arch, n.pkg.version }, 0);
        const argv = [_:null]?[*:0]const u8{ "/usr/bin/apt-get", "download", "-q", "-o", "Acquire::http::Timeout=20", "-o", "Acquire::Retries=0", spec };
        const ob = try a.alloc(u8, 2048);
        const r = sys.runCaptureCancel(&argv, envz, tmpd, ob, limit, true, null, clk.download()) catch {
            k.err = "apt-get download could not be started";
            continue;
        };
        const got = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ tmpd, file }, 0);
        if (r.status == 0 and !r.cancelled and !r.timed_out and verifyC(a, got, n.pkg, clk.local())) {
            switch (copyInto(got, dirfd, fz, buf, &clk)) {
                .sha => |sha| {
                    k.deb = try std.fmt.allocPrint(a, "debs/{s}", .{file});
                    k.sha256 = sha;
                    k.source = "download";
                    try members(a, txdir, &k, n, &clk);
                },
                .out_of_time => k.err = try std.fmt.allocPrint(a, "not kept: {s}", .{clk.why()}),
                .failed => k.err = "copy failed",
            }
        } else if (r.cancelled and !clk.rollbackSeen()) {
            k.err = try std.fmt.allocPrint(a, "not fetched: the downloads took {d} s in all", .{ko.total_ms / 1000});
            stop = k.err;
        } else if (r.cancelled) {
            k.err = "download cancelled: a rollback of the session started";
            stop = "not fetched: a rollback of the session started";
        } else if (r.timed_out) {
            k.err = try std.fmt.allocPrint(a, "apt-get download timed out after {d} s", .{(limit + 999) / 1000});
            // The mirror is not answering: the next download would wait
            // as long.
            stop = "not fetched: an earlier download timed out";
        } else {
            const last = lastLine(r.out);
            k.err = if (last.len > 0) try a.dupe(u8, last) else "apt-get download failed";
        }
        sys.unlinkat(sys.AT_FDCWD, got, 0) catch {};
        sys.unlinkat(sys.AT_FDCWD, tmpd, sys.AT_REMOVEDIR) catch {};
    }
    sys.fsync(dirfd) catch {};
    return out.toOwnedSlice(a);
}

/// The members of the kept .deb that `n`'s paths need: one pass over it
/// hashing those members; a second only for the targets of hard links
/// among them (the target comes first in the archive, the link names it).
fn members(a: std.mem.Allocator, txdir: []const u8, k: *Kept, n: txpkg.Need, clk: *Clock) error{OutOfMemory}!void {
    if (n.paths.len == 0) return;
    const deb = try std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, k.deb.? });
    // A rollback waiting for session end does not cancel this pass (its
    // result is what that rollback needs): the clock bounds it.
    const cancel: ?sys.Cancel = clk.local();
    var want: std.StringHashMapUnmanaged(void) = .empty;
    for (n.paths) |np| try want.put(a, try member.memberName(a, np.line), {});
    var ps = try member.pass(a, deb, &want, null, 120_000, cancel);
    if (ps.err == null) {
        var targets: std.StringHashMapUnmanaged(void) = .empty;
        var it = want.keyIterator();
        while (it.next()) |nm| if (ps.entries.get(nm.*)) |info| if (info.typ == '1') if (ps.entries.get(info.link)) |t| if (t.sha256 == null) {
            try targets.put(a, info.link, {});
        };
        if (targets.count() > 0) {
            const ps2 = try member.pass(a, deb, &targets, null, 120_000, cancel);
            if (ps2.err != null) ps = ps2 else {
                var ti = targets.keyIterator();
                while (ti.next()) |nm| if (ps2.entries.get(nm.*)) |info| try ps.entries.put(a, nm.*, info);
            }
        }
    }
    var out: std.ArrayList(Member) = .empty;
    for (n.paths) |np| {
        const name = try member.memberName(a, np.line);
        var mr = Member{ .path = np.path, .member = name, .data = name };
        defer out.append(a, mr) catch {};
        if (ps.err) |e| {
            mr.err = if (ps.stderr.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ e, ps.stderr }) else e;
            continue;
        }
        const info = ps.entries.get(name) orelse {
            mr.err = "not in the archive";
            continue;
        };
        var d = info;
        if (info.typ == '1') {
            mr.data = info.link;
            d = ps.entries.get(info.link) orelse {
                mr.err = "a hard link to a member not in the archive";
                continue;
            };
        }
        if (d.sha256 == null) {
            mr.err = "not a regular file in the archive";
            continue;
        }
        mr.sha256 = d.sha256;
        mr.size = d.size;
        mr.mtime_s = info.mtime_s;
        mr.mtime_ns = info.mtime_ns;
    }
    k.members = out.items;
}

fn lastLine(s: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, s, "\n ");
    const i = std.mem.lastIndexOfScalar(u8, t, '\n') orelse return t;
    return t[i + 1 ..];
}

/// meta.json `packages.debs`.
pub fn writeKept(w: anytype, kept: []const Kept) !void {
    try w.key("debs");
    try w.beginArray();
    for (kept) |k| {
        try w.beginObject();
        try w.fieldStr("name", k.pkg.name);
        try w.fieldStr("arch", k.pkg.arch);
        try w.fieldStr("version", k.pkg.version);
        try w.fieldStr("path", k.path);
        try w.fieldStr("why", k.why);
        try w.key("paths");
        try w.beginArray();
        if (k.paths.len == 0) try w.str(k.path) else for (k.paths) |x| try w.str(x);
        try w.endArray();
        try w.fieldOptStr("deb", k.deb);
        if (k.sha256) |*s| try w.fieldStr("sha256", s) else try w.fieldNull("sha256");
        try w.fieldOptStr("source", k.source);
        try w.fieldOptStr("error", k.err);
        if (k.deb != null) {
            try w.key("members");
            try w.beginArray();
            for (k.members) |mr| {
                try w.beginObject();
                try w.fieldStr("path", mr.path);
                try w.fieldStr("member", mr.member);
                try w.fieldStr("data", mr.data);
                if (mr.sha256) |*h| try w.fieldStr("sha256", h) else try w.fieldNull("sha256");
                try w.fieldInt("size", mr.size);
                var tb: [40]u8 = undefined;
                try w.fieldStr("mtime", std.fmt.bufPrint(&tb, "{d}.{d:0>9}", .{ mr.mtime_s, mr.mtime_ns }) catch "");
                try w.fieldOptStr("error", mr.err);
                try w.endObject();
            }
            try w.endArray();
        }
        try w.endObject();
    }
    try w.endArray();
}

/// The members a rollback can take out of kept .debs (`meta.json`
/// `packages.debs[].members[]`, D24), for the plan. A transaction kept
/// before D24 has none: its unsaved package files stay "original not
/// saved".
pub fn readExt(a: std.mem.Allocator, meta: Value) []const planmod.Ext {
    var out: std.ArrayList(planmod.Ext) = .empty;
    const pk = meta.get("packages") orelse return &.{};
    const arr = pk.get("debs") orelse return &.{};
    if (!arr.isArray()) return &.{};
    for (arr.array) |d| {
        const deb = Value.str(d.get("deb")) orelse continue;
        // `debs/<file>`, nothing else: it is joined to the directory.
        const file = if (std.mem.startsWith(u8, deb, "debs/")) deb[5..] else continue;
        if (file.len == 0 or file[0] == '.' or std.mem.indexOfAny(u8, file, "/\n") != null) continue;
        const dsha = Value.str(d.get("sha256")) orelse continue;
        const ms = d.get("members") orelse continue;
        if (!ms.isArray()) continue;
        for (ms.array) |mr| {
            if (Value.str(mr.get("error")) != null) continue;
            const sha = Value.str(mr.get("sha256")) orelse continue;
            const size = Value.int(mr.get("size")) orelse continue;
            out.append(a, .{
                .path = Value.str(mr.get("path")) orelse continue,
                .pkg = Value.str(d.get("name")) orelse "",
                .version = Value.str(d.get("version")) orelse "",
                .deb = deb,
                .deb_sha256 = dsha,
                .member = Value.str(mr.get("member")) orelse continue,
                .data = Value.str(mr.get("data")) orelse continue,
                .sha256 = sha,
                .size = @intCast(@max(0, size)),
                .mtime = Value.str(mr.get("mtime")) orelse continue,
            }) catch return out.items;
        }
    }
    return out.items;
}
