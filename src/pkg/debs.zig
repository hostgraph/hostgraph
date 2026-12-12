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
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const archives = "/var/cache/apt/archives";
/// The whole download of one package, apt-get's own retries included.
pub const download_timeout_ms: u64 = 60_000;

pub const Kept = struct {
    pkg: dpkg.Pkg,
    path: []const u8,
    why: []const u8,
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
    const fz = a.dupeSentinel(u8, file, 0) catch return false;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/dpkg-deb", "-f", fz, "Package", "Version", "Architecture" };
    const out = a.alloc(u8, 4096) catch return false;
    const r = sys.runCapture(&argv, &env, null, out, 30_000) catch return false;
    if (r.status != 0) return false;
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
fn copyInto(src: [*:0]const u8, dirfd: sys.fd_t, name: [:0]const u8, buf: []u8) ?[64]u8 {
    const in = sys.open(src, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(in);
    var tb: [300]u8 = undefined;
    const tmp = sys.bufPrintZ(&tb, ".{s}.tmp", .{name});
    sys.unlinkat(dirfd, tmp, 0) catch {};
    const out = sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o644) catch return null;
    var ok = false;
    defer {
        sys.close(out);
        if (!ok) sys.unlinkat(dirfd, tmp, 0) catch {};
    }
    var h = Sha256.init(.{});
    while (true) {
        const n = sys.read(in, buf) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
        sys.writeAll(out, buf[0..n]) catch return null;
    }
    sys.fsync(out) catch return null;
    sys.renameat(dirfd, tmp, dirfd, name) catch return null;
    ok = true;
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// Keep the .debs of `need` in `txdir/debs/`. Prints what it fetches.
pub fn keep(a: std.mem.Allocator, txdir: []const u8, need: []const txpkg.Need) ![]Kept {
    var out: std.ArrayList(Kept) = .empty;
    if (need.len == 0) return out.toOwnedSlice(a);
    const dz = try std.fmt.allocPrintSentinel(a, "{s}/debs", .{txdir}, 0);
    sys.mkdirat(sys.AT_FDCWD, dz, 0o755) catch if (sys.last_errno != sys.EEXIST) return error.Unavailable;
    const dirfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return error.Unavailable;
    defer sys.close(dirfd);
    const buf = try a.alloc(u8, 1 << 20);
    for (need) |n| {
        var k: Kept = .{ .pkg = n.pkg, .path = n.path, .why = n.why };
        defer out.append(a, k) catch {};
        // Untrusted bytes from the status file: only names dpkg allows go
        // into a file name or an apt-get argument.
        if (!dpkg.validName(n.pkg.name) or !dpkg.validVersion(n.pkg.version) or !dpkg.validArch(n.pkg.arch)) {
            k.err = "unusual package name, version or architecture";
            continue;
        }
        const file = try dpkg.debName(a, n.pkg);
        const fz = try a.dupeSentinel(u8, file, 0);
        const arch_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ archives, file }, 0);
        if (verify(a, arch_path, n.pkg)) {
            if (copyInto(arch_path, dirfd, fz, buf)) |sha| {
                k.deb = try std.fmt.allocPrint(a, "debs/{s}", .{file});
                k.sha256 = sha;
                k.source = "archives";
                continue;
            }
        }
        sys.stderrPrint("hostgraph: fetching {s} {s} (apt-get download, up to {d} s): its files were not all saved\n", .{ n.pkg.name, n.pkg.version, download_timeout_ms / 1000 });
        const tmpd = try std.fmt.allocPrintSentinel(a, "{s}/debs/.download", .{txdir}, 0);
        sys.mkdirat(sys.AT_FDCWD, tmpd, 0o755) catch {};
        const spec = try std.fmt.allocPrintSentinel(a, "{s}:{s}={s}", .{ n.pkg.name, n.pkg.arch, n.pkg.version }, 0);
        const argv = [_:null]?[*:0]const u8{ "/usr/bin/apt-get", "download", "-q", "-o", "Acquire::http::Timeout=20", "-o", "Acquire::Retries=0", spec };
        const ob = try a.alloc(u8, 2048);
        const r = sys.runCapture(&argv, &env, tmpd, ob, download_timeout_ms) catch {
            k.err = "apt-get download could not be started";
            continue;
        };
        const got = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ tmpd, file }, 0);
        if (r.status == 0 and verify(a, got, n.pkg)) {
            if (copyInto(got, dirfd, fz, buf)) |sha| {
                k.deb = try std.fmt.allocPrint(a, "debs/{s}", .{file});
                k.sha256 = sha;
                k.source = "download";
            } else k.err = "copy failed";
        } else {
            const last = lastLine(r.out);
            k.err = if (r.timed_out) "apt-get download timed out" else if (last.len > 0) try a.dupe(u8, last) else "apt-get download failed";
        }
        sys.unlinkat(sys.AT_FDCWD, got, 0) catch {};
        sys.unlinkat(sys.AT_FDCWD, tmpd, sys.AT_REMOVEDIR) catch {};
    }
    sys.fsync(dirfd) catch {};
    return out.toOwnedSlice(a);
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
        try w.fieldOptStr("deb", k.deb);
        if (k.sha256) |*s| try w.fieldStr("sha256", s) else try w.fieldNull("sha256");
        try w.fieldOptStr("source", k.source);
        try w.fieldOptStr("error", k.err);
        try w.endObject();
    }
    try w.endArray();
}
