//! dpkg's database, read as a file (pure, no syscalls): the stanzas of
//! `/var/lib/dpkg/status`, Debian version comparison, and the package
//! changes between two status files (the original a session saved and its
//! end state). Used by session end (`meta.json` `packages`), `show` and
//! rollback's checks. Format: deb-control(5), dpkg-query(1); version
//! order: deb-version(7), ported from dpkg's lib/dpkg/version.c.
const std = @import("std");

/// One package as the status file lists it. Slices point into the file.
pub const Pkg = struct {
    name: []const u8,
    arch: []const u8,
    version: []const u8,
    /// The third word of `Status:` (not-installed, config-files,
    /// half-installed, unpacked, half-configured, triggers-awaited,
    /// triggers-pending, installed).
    state: []const u8,
    /// The `Conffiles:` lines (" PATH MD5 [obsolete]"), as in the file.
    conffiles: []const u8 = "",

    /// Whether `path` is one of its conffiles (dpkg names them by their
    /// path as the package ships it).
    pub fn isConffile(p: Pkg, path: []const u8) bool {
        var it = std.mem.splitScalar(u8, p.conffiles, '\n');
        while (it.next()) |line| {
            var w = std.mem.tokenizeAny(u8, line, " \t");
            const f = w.next() orelse continue;
            if (std.mem.eql(u8, f, path)) return true;
        }
        return false;
    }

    /// The package's files are on the system (all states but
    /// not-installed and config-files).
    pub fn hasFiles(p: Pkg) bool {
        return !std.mem.eql(u8, p.state, "not-installed") and !std.mem.eql(u8, p.state, "config-files");
    }

    /// Known to dpkg beyond "not installed".
    pub fn present(p: Pkg) bool {
        return !std.mem.eql(u8, p.state, "not-installed");
    }
};

/// The packages of a status file, in file order.
pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]Pkg {
    var out: std.ArrayList(Pkg) = .empty;
    var cur: Pkg = .{ .name = "", .arch = "", .version = "", .state = "" };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var in_conf = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            if (cur.name.len > 0) try out.append(a, cur);
            cur = .{ .name = "", .arch = "", .version = "", .state = "" };
            in_conf = false;
            continue;
        }
        if (line[0] == ' ' or line[0] == '\t') { // continuation
            if (in_conf) {
                const off = @intFromPtr(raw.ptr) - @intFromPtr(text.ptr);
                if (cur.conffiles.len == 0) {
                    cur.conffiles = text[off .. off + raw.len];
                } else {
                    const start = @intFromPtr(cur.conffiles.ptr) - @intFromPtr(text.ptr);
                    cur.conffiles = text[start .. off + raw.len];
                }
            }
            continue;
        }
        in_conf = false;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "Package")) {
            cur.name = val;
        } else if (std.ascii.eqlIgnoreCase(key, "Architecture")) {
            cur.arch = val;
        } else if (std.ascii.eqlIgnoreCase(key, "Version")) {
            cur.version = val;
        } else if (std.ascii.eqlIgnoreCase(key, "Conffiles")) {
            in_conf = true;
        } else if (std.ascii.eqlIgnoreCase(key, "Status")) {
            var it = std.mem.tokenizeAny(u8, val, " \t");
            _ = it.next();
            _ = it.next();
            cur.state = it.next() orelse "";
        }
    }
    if (cur.name.len > 0) try out.append(a, cur);
    return out.toOwnedSlice(a);
}

// ------------------------------------------------------------- versions

const Version = struct { epoch: u64, upstream: []const u8, revision: []const u8 };

fn split(v: []const u8) Version {
    var s = v;
    var epoch: u64 = 0;
    if (std.mem.indexOfScalar(u8, s, ':')) |c| {
        epoch = std.fmt.parseInt(u64, s[0..c], 10) catch 0;
        s = s[c + 1 ..];
    }
    if (std.mem.lastIndexOfScalar(u8, s, '-')) |d| return .{ .epoch = epoch, .upstream = s[0..d], .revision = s[d + 1 ..] };
    return .{ .epoch = epoch, .upstream = s, .revision = "" };
}

fn order(c: u8) i32 {
    if (std.ascii.isDigit(c)) return 0;
    if (std.ascii.isAlphabetic(c)) return c;
    if (c == '~') return -1;
    if (c != 0) return @as(i32, c) + 256;
    return 0;
}

fn at(s: []const u8, i: usize) u8 {
    return if (i < s.len) s[i] else 0;
}

fn verrevcmp(a: []const u8, b: []const u8) i32 {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        var first_diff: i32 = 0;
        while ((i < a.len and !std.ascii.isDigit(a[i])) or (j < b.len and !std.ascii.isDigit(b[j]))) {
            const ac = order(at(a, i));
            const bc = order(at(b, j));
            if (ac != bc) return ac - bc;
            i += 1;
            j += 1;
        }
        while (at(a, i) == '0') i += 1;
        while (at(b, j) == '0') j += 1;
        while (std.ascii.isDigit(at(a, i)) and std.ascii.isDigit(at(b, j))) {
            if (first_diff == 0) first_diff = @as(i32, a[i]) - @as(i32, b[j]);
            i += 1;
            j += 1;
        }
        if (std.ascii.isDigit(at(a, i))) return 1;
        if (std.ascii.isDigit(at(b, j))) return -1;
        if (first_diff != 0) return first_diff;
    }
    return 0;
}

/// Debian version order (`dpkg --compare-versions`).
pub fn compare(x: []const u8, y: []const u8) std.math.Order {
    const a = split(x);
    const b = split(y);
    if (a.epoch != b.epoch) return std.math.order(a.epoch, b.epoch);
    const u = verrevcmp(a.upstream, b.upstream);
    if (u != 0) return if (u < 0) .lt else .gt;
    const r = verrevcmp(a.revision, b.revision);
    if (r != 0) return if (r < 0) .lt else .gt;
    return .eq;
}

// ----------------------------------------------------------------- diff

pub const Kind = enum {
    installed,
    upgraded,
    downgraded,
    /// Removed, its conffiles kept (state config-files).
    removed,
    /// Gone from the database, or not-installed.
    purged,
    /// Same version, another state (e.g. unpacked -> installed, or a
    /// reinstall left half-configured).
    state,

    pub fn name(k: Kind) []const u8 {
        return @tagName(k);
    }
};

pub const Change = struct {
    kind: Kind,
    name: []const u8,
    arch: []const u8,
    /// null: not known to dpkg before (or not-installed).
    from: ?Pkg,
    to: ?Pkg,
};

/// The changes from `before` to `after`, sorted by package name, then arch.
/// A package is matched by name and architecture; an `all` package and a
/// package of one other architecture with the same name are the same
/// package (an upgrade that changed Architecture).
pub fn diff(a: std.mem.Allocator, before: []const Pkg, after: []const Pkg) error{OutOfMemory}![]Change {
    var out: std.ArrayList(Change) = .empty;
    const used_b = try a.alloc(bool, before.len);
    defer a.free(used_b);
    const used_a = try a.alloc(bool, after.len);
    defer a.free(used_a);
    @memset(used_b, false);
    @memset(used_a, false);
    // Exact name and arch first, then name alone where one side is `all`.
    for (0..2) |pass| {
        for (before, 0..) |p, i| {
            if (used_b[i]) continue;
            for (after, 0..) |q, k| {
                if (used_a[k] or !std.mem.eql(u8, p.name, q.name)) continue;
                const same_arch = std.mem.eql(u8, p.arch, q.arch);
                const via_all = std.mem.eql(u8, p.arch, "all") or std.mem.eql(u8, q.arch, "all");
                if (!(if (pass == 0) same_arch else via_all)) continue;
                used_b[i] = true;
                used_a[k] = true;
                if (changeOf(p, q)) |c| try out.append(a, c);
                break;
            }
        }
    }
    for (before, 0..) |p, i| if (!used_b[i] and p.present()) try out.append(a, .{ .kind = .purged, .name = p.name, .arch = p.arch, .from = p, .to = null });
    for (after, 0..) |q, k| if (!used_a[k] and q.present()) try out.append(a, .{ .kind = if (q.hasFiles()) .installed else .state, .name = q.name, .arch = q.arch, .from = null, .to = q });
    std.mem.sort(Change, out.items, {}, struct {
        fn lt(_: void, x: Change, y: Change) bool {
            return switch (std.mem.order(u8, x.name, y.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.order(u8, x.arch, y.arch) == .lt,
            };
        }
    }.lt);
    return out.toOwnedSlice(a);
}

fn changeOf(p: Pkg, q: Pkg) ?Change {
    const c: Change = .{ .kind = .state, .name = q.name, .arch = q.arch, .from = if (p.present()) p else null, .to = if (q.present()) q else null };
    var r = c;
    if (!p.present() and !q.present()) return null;
    if (!p.present()) {
        r.kind = if (q.hasFiles()) .installed else .state;
        return r;
    }
    if (!q.present()) {
        r.kind = .purged;
        return r;
    }
    if (p.hasFiles() and !q.hasFiles()) {
        r.kind = .removed;
        return r;
    }
    if (!p.hasFiles() and q.hasFiles()) {
        r.kind = .installed;
        return r;
    }
    if (!std.mem.eql(u8, p.version, q.version)) {
        r.kind = switch (compare(p.version, q.version)) {
            .lt => .upgraded,
            .gt => .downgraded,
            .eq => .state, // e.g. 1.0 and 1.00
        };
        return r;
    }
    if (std.mem.eql(u8, p.state, q.state)) return null;
    return r;
}

/// A package name as deb-control(5) allows it (lower case letters, digits,
/// `+-.`, at least two characters, starting alphanumeric): safe to put in
/// a shell command or a file name.
pub fn validName(s: []const u8) bool {
    if (s.len < 2 or !(std.ascii.isLower(s[0]) or std.ascii.isDigit(s[0]))) return false;
    for (s) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    return true;
}

/// A version as deb-version(7) allows it (alphanumerics and `.+-~:`).
pub fn validVersion(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return false;
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '+' or ch == '-' or ch == '~' or ch == ':')) return false;
    return true;
}

/// An architecture name (lower case letters, digits, `-`).
pub fn validArch(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    return true;
}

/// The file name apt gives a .deb in /var/cache/apt/archives:
/// `name_version_arch.deb`, the epoch's `:` written as `%3a`.
pub fn debName(a: std.mem.Allocator, p: Pkg) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}_", .{p.name});
    for (p.version) |ch| {
        if (ch == ':') try out.appendSlice(a, "%3a") else try out.append(a, ch);
    }
    try out.print(a, "_{s}.deb", .{p.arch});
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------- tests

test "compare: deb-version order" {
    const t = std.testing;
    const cases = [_]struct { []const u8, []const u8, std.math.Order }{
        .{ "1.0", "1.0", .eq },
        .{ "1.0", "2.0", .lt },
        .{ "1.0~rc1", "1.0", .lt },
        .{ "1.0", "1.0+b1", .lt },
        .{ "1:0.9", "2.0", .gt },
        .{ "2.4.58-1ubuntu8", "2.4.58-1ubuntu8.1", .lt },
        .{ "1.00", "1.0", .eq },
        .{ "1.0-1", "1.0-1~bpo1", .gt },
        .{ "1.2a", "1.2", .gt },
        .{ "1.2~", "1.2", .lt },
        .{ "1.2~~", "1.2~", .lt },
        .{ "10", "9", .gt },
        .{ "0:1.0", "1.0", .eq },
        .{ "1.0-", "1.0", .eq },
        .{ "2.36-9+deb12u4", "2.36-9+deb12u10", .lt },
    };
    for (cases) |c| try t.expectEqual(c[2], compare(c[0], c[1]));
}

const status_before =
    \\Package: apache2-bin
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 2.4.58-1
    \\Description: x
    \\ continued: not a field
    \\
    \\Package: gone
    \\Status: install ok installed
    \\Architecture: all
    \\Version: 1.0
    \\
    \\Package: conf-only
    \\Status: deinstall ok config-files
    \\Architecture: all
    \\Version: 3
    \\
    \\Package: keep
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 1:5
    \\
    \\Package: archswap
    \\Status: install ok installed
    \\Architecture: all
    \\Version: 1
    \\
    \\Package: half
    \\Status: install reinstreq half-configured
    \\Architecture: amd64
    \\Version: 7
;
const status_after =
    \\Package: apache2-bin
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 2.4.58-1ubuntu8.1
    \\
    \\Package: new
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 0.1
    \\
    \\Package: conf-only
    \\Status: purge ok not-installed
    \\Architecture: all
    \\Version: 3
    \\
    \\Package: keep
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 1:5
    \\
    \\Package: archswap
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 2
    \\
    \\Package: half
    \\Status: install ok installed
    \\Architecture: amd64
    \\Version: 7
    \\
;

test "parse and diff" {
    const t = std.testing;
    const a = t.allocator;
    const b = try parse(a, status_before);
    defer a.free(b);
    const af = try parse(a, status_after);
    defer a.free(af);
    try t.expectEqual(@as(usize, 6), b.len);
    try t.expectEqualStrings("half-configured", b[5].state);
    try t.expectEqualStrings("1:5", b[3].version);
    const d = try diff(a, b, af);
    defer a.free(d);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (d) |c| try out.print(a, "{s} {s}:{s} {s} -> {s}\n", .{ c.kind.name(), c.name, c.arch, if (c.from) |p| p.version else "-", if (c.to) |p| p.version else "-" });
    try t.expectEqualStrings(
        \\upgraded apache2-bin:amd64 2.4.58-1 -> 2.4.58-1ubuntu8.1
        \\upgraded archswap:amd64 1 -> 2
        \\purged conf-only:all 3 -> -
        \\purged gone:all 1.0 -> -
        \\state half:amd64 7 -> 7
        \\installed new:amd64 - -> 0.1
        \\
    , out.items);
}

test "names, versions and .deb file names" {
    const t = std.testing;
    try t.expect(validName("libc6"));
    try t.expect(validName("g++-14"));
    try t.expect(!validName("a"));
    try t.expect(!validName("Foo"));
    try t.expect(!validName("x;rm"));
    try t.expect(validVersion("1:2.4.58-1ubuntu8.1~bpo"));
    try t.expect(!validVersion("1.0 $(x)"));
    try t.expect(!validVersion("v1"));
    try t.expect(validArch("amd64") and validArch("all") and !validArch("a/b"));
    const n = try debName(t.allocator, .{ .name = "bash", .arch = "amd64", .version = "1:5.2-3", .state = "installed" });
    defer t.allocator.free(n);
    try t.expectEqualStrings("bash_1%3a5.2-3_amd64.deb", n);
}

test "conffiles of a stanza" {
    const t = std.testing;
    const txt = "Package: p\nStatus: install ok installed\nConffiles:\n /etc/p/a.conf 0123\n /etc/p/b.conf 4567 obsolete\nVersion: 1\n\nPackage: q\nVersion: 2\n";
    const ps = try parse(t.allocator, txt);
    defer t.allocator.free(ps);
    try t.expect(ps[0].isConffile("/etc/p/a.conf"));
    try t.expect(ps[0].isConffile("/etc/p/b.conf"));
    try t.expect(!ps[0].isConffile("/etc/p"));
    try t.expectEqualStrings("1", ps[0].version);
    try t.expect(!ps[1].isConffile("/etc/p/a.conf"));
}
