//! A package's members and the live paths dpkg unpacks them to (D24): one
//! mapping, used when session end decides which .deb to keep and records
//! its members, and when a rollback takes a member out of it.
//!
//! - `info/P.list` names a package's members as they are in its archive
//!   (`./usr/lib/x` is the list line `/usr/lib/x`).
//! - A diversion (`/var/lib/dpkg/diversions`: from, to, the diverting
//!   package or `:` for a local one) makes dpkg unpack member `from` of
//!   any package but the diverter to `to`.
//! - On a merged-/usr system the top-level `/bin`, `/sbin`, `/lib*` are
//!   symlinks into `/usr`: a member `./lib/x` is live at `/usr/lib/x`, the
//!   path capture records (it resolves symlinks).
//! - Hard links in the archive (tar type `1`) carry no data: their bytes
//!   are their target's.
//!
//! Also a reader for the archive's tar stream (`dpkg-deb --fsys-tarfile`
//! through a pipe: ustar, GNU long names, pax), and the one pass over it
//! that hashes members and stages wanted ones as content-addressed blobs.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Top-level directories a merged-/usr system links into /usr.
pub const merged_dirs = [_][]const u8{ "bin", "sbin", "lib", "lib32", "lib64", "libx32" };

pub const Diversion = struct { from: []const u8, to: []const u8, by: []const u8 };

pub const Map = struct {
    /// "/lib" -> "/usr/lib": top-level symlinks into /usr.
    aliases: []const [2][]const u8 = &.{},
    diversions: []const Diversion = &.{},

    /// Where dpkg unpacks list line `line` of package `pkg`, as capture
    /// names it.
    pub fn liveOf(m: Map, a: std.mem.Allocator, line: []const u8, pkg: []const u8) error{OutOfMemory}![]const u8 {
        var p = line;
        for (m.diversions) |d| {
            if (std.mem.eql(u8, d.from, line) and !std.mem.eql(u8, d.by, pkg)) {
                p = d.to;
                break;
            }
        }
        return m.canonical(a, p);
    }

    /// `p` with a leading alias replaced (`/lib/x` -> `/usr/lib/x`).
    pub fn canonical(m: Map, a: std.mem.Allocator, p: []const u8) error{OutOfMemory}![]const u8 {
        for (m.aliases) |al| {
            if (std.mem.eql(u8, p, al[0])) return al[1];
            if (std.mem.startsWith(u8, p, al[0]) and p.len > al[0].len and p[al[0].len] == '/')
                return std.mem.concat(a, u8, &.{ al[1], p[al[0].len..] });
        }
        return p;
    }

    /// Package `pkg`'s list text (`info/P.list`) as live path -> list line.
    pub fn owned(m: Map, a: std.mem.Allocator, list_text: []const u8, pkg: []const u8) error{OutOfMemory}!std.StringHashMapUnmanaged([]const u8) {
        var out: std.StringHashMapUnmanaged([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, list_text, '\n');
        while (it.next()) |line| {
            if (line.len == 0 or line[0] != '/') continue;
            try out.put(a, try m.liveOf(a, line, pkg), line);
        }
        return out;
    }
};

/// `/var/lib/dpkg/diversions`: groups of three lines (from, to, package).
pub fn parseDiversions(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const Diversion {
    var out: std.ArrayList(Diversion) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |from| {
        if (from.len == 0) continue;
        const to = it.next() orelse break;
        const by = it.next() orelse break;
        try out.append(a, .{ .from = from, .to = to, .by = by });
    }
    return out.items;
}

/// The live system's merged-/usr aliases (`/lib` a symlink to `usr/lib`).
pub fn liveAliases(a: std.mem.Allocator) error{OutOfMemory}![]const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    for (merged_dirs) |d| {
        var pb: [32]u8 = undefined;
        var lb: [256]u8 = undefined;
        const t = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/{s}", .{d}), &lb) catch continue;
        const want_rel = try std.fmt.allocPrint(a, "usr/{s}", .{d});
        const want_abs = try std.fmt.allocPrint(a, "/usr/{s}", .{d});
        if (std.mem.eql(u8, t, want_rel) or std.mem.eql(u8, t, want_abs))
            try out.append(a, .{ try std.fmt.allocPrint(a, "/{s}", .{d}), want_abs });
    }
    return out.items;
}

/// The archive member name of list line `line` (`/usr/x` -> `./usr/x`).
pub fn memberName(a: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(a, u8, &.{ ".", line });
}

// ------------------------------------------------------------------ tar

pub const Entry = struct {
    /// As in the archive (`./usr/x`), without a trailing slash.
    name: []const u8,
    /// A hard link's target (type `1`) or a symlink's (type `2`).
    link: []const u8 = "",
    size: u64 = 0,
    mtime_s: i64 = 0,
    mtime_ns: u32 = 0,
    /// tar type: '0' file, '1' hard link, '2' symlink, '5' directory, ...
    typ: u8 = '0',

    pub fn isFile(e: Entry) bool {
        return e.typ == '0' or e.typ == 0 or e.typ == '7';
    }
};

pub const TarError = error{ ReadFailed, Truncated, BadHeader, OutOfMemory };

/// A tar stream read from an fd (a pipe).
pub const Tar = struct {
    fd: sys.fd_t,
    buf: []u8,
    lo: usize = 0,
    hi: usize = 0,
    /// The current entry's data not read yet, and its padding.
    left: u64 = 0,
    pad: u64 = 0,
    /// errno of a failed read.
    errno: u32 = 0,
    /// No data for so long is a failed read (0: no limit).
    stall_ms: i32 = 0,

    fn fill(t: *Tar) TarError!bool {
        if (t.lo > 0) {
            std.mem.copyForwards(u8, t.buf[0 .. t.hi - t.lo], t.buf[t.lo..t.hi]);
            t.hi -= t.lo;
            t.lo = 0;
        }
        if (t.stall_ms > 0) {
            var pf = [1]sys.pollfd{.{ .fd = t.fd, .events = sys.POLLIN, .revents = 0 }};
            if ((sys.poll(&pf, t.stall_ms) catch 1) == 0) {
                t.errno = sys.ETIMEDOUT;
                return error.ReadFailed;
            }
        }
        const n = sys.read(t.fd, t.buf[t.hi..]) catch {
            t.errno = sys.last_errno;
            return error.ReadFailed;
        };
        t.hi += n;
        return n > 0;
    }

    fn readExact(t: *Tar, dst: []u8) TarError!void {
        var got: usize = 0;
        while (got < dst.len) {
            if (t.lo == t.hi and !try t.fill()) return error.Truncated;
            const k = @min(dst.len - got, t.hi - t.lo);
            @memcpy(dst[got .. got + k], t.buf[t.lo .. t.lo + k]);
            t.lo += k;
            got += k;
        }
    }

    fn skip(t: *Tar, n0: u64) TarError!void {
        var n = n0;
        while (n > 0) {
            if (t.lo == t.hi and !try t.fill()) return error.Truncated;
            const k: usize = @intCast(@min(n, t.hi - t.lo));
            t.lo += k;
            n -= k;
        }
    }

    /// Up to `dst.len` bytes of the current entry's data (0: all read).
    pub fn data(t: *Tar, dst: []u8) TarError!usize {
        if (t.left == 0) return 0;
        if (t.lo == t.hi and !try t.fill()) return error.Truncated;
        const k: usize = @intCast(@min(@min(t.left, dst.len), t.hi - t.lo));
        @memcpy(dst[0..k], t.buf[t.lo .. t.lo + k]);
        t.lo += k;
        t.left -= k;
        return k;
    }

    /// The next entry (names allocated in `a`); null at the end.
    pub fn next(t: *Tar, a: std.mem.Allocator) TarError!?Entry {
        try t.skip(t.left + t.pad);
        t.left = 0;
        t.pad = 0;
        var long_name: ?[]const u8 = null;
        var long_link: ?[]const u8 = null;
        var pax_path: ?[]const u8 = null;
        var pax_link: ?[]const u8 = null;
        var pax_size: ?u64 = null;
        var pax_mtime: ?[2]i64 = null;
        while (true) {
            var h: [512]u8 = undefined;
            if (t.lo == t.hi and !try t.fill()) return null; // no end blocks: tolerated
            try t.readExact(&h);
            if (std.mem.allEqual(u8, &h, 0)) return null;
            if (!checksumOk(&h)) return error.BadHeader;
            const size = num(h[124..136]) orelse return error.BadHeader;
            const typ = h[156];
            const padded = (size + 511) / 512 * 512;
            switch (typ) {
                'L', 'K', 'x', 'g' => {
                    if (size > 1 << 20) return error.BadHeader;
                    const body = try a.alloc(u8, @intCast(size));
                    try t.readExact(body);
                    try t.skip(padded - size);
                    switch (typ) {
                        'L' => long_name = std.mem.sliceTo(body, 0),
                        'K' => long_link = std.mem.sliceTo(body, 0),
                        'x' => {
                            var it = PaxIter{ .s = body };
                            while (it.next()) |kv| {
                                if (std.mem.eql(u8, kv[0], "path")) pax_path = kv[1] else if (std.mem.eql(u8, kv[0], "linkpath")) pax_link = kv[1] else if (std.mem.eql(u8, kv[0], "size")) {
                                    pax_size = std.fmt.parseInt(u64, kv[1], 10) catch return error.BadHeader;
                                } else if (std.mem.eql(u8, kv[0], "mtime")) pax_mtime = parseMtime(kv[1]) orelse return error.BadHeader;
                            }
                        },
                        else => {}, // global pax header: nothing we use
                    }
                    continue;
                },
                else => {},
            }
            var e = Entry{ .name = "", .typ = typ };
            if (long_name orelse pax_path) |n| {
                e.name = try a.dupe(u8, n);
            } else {
                const nm = std.mem.sliceTo(h[0..100], 0);
                const prefix = if (std.mem.eql(u8, h[257..262], "ustar")) std.mem.sliceTo(h[345..500], 0) else "";
                e.name = if (prefix.len > 0) try std.mem.concat(a, u8, &.{ prefix, "/", nm }) else try a.dupe(u8, nm);
            }
            while (e.name.len > 1 and e.name[e.name.len - 1] == '/') e.name = e.name[0 .. e.name.len - 1];
            e.link = try a.dupe(u8, long_link orelse pax_link orelse std.mem.sliceTo(h[157..257], 0));
            e.size = pax_size orelse size;
            if (pax_mtime) |m| {
                e.mtime_s = m[0];
                e.mtime_ns = @intCast(m[1]);
            } else e.mtime_s = @bitCast(num(h[136..148]) orelse return error.BadHeader); // before 1970: base 256, two's complement
            // Only regular files carry data (a hard link's size is 0).
            t.left = if (e.isFile()) e.size else 0;
            const data_size = if (e.isFile()) e.size else size;
            t.pad = (data_size + 511) / 512 * 512 - data_size;
            if (!e.isFile()) t.pad = (size + 511) / 512 * 512; // skip whatever it carries
            return e;
        }
    }
};

const PaxIter = struct {
    s: []const u8,
    fn next(it: *PaxIter) ?[2][]const u8 {
        while (it.s.len > 0) {
            const sp = std.mem.indexOfScalar(u8, it.s, ' ') orelse return null;
            const len = std.fmt.parseInt(usize, it.s[0..sp], 10) catch return null;
            if (len <= sp + 1 or len > it.s.len) return null;
            const rec = it.s[sp + 1 .. len - 1]; // without the newline
            it.s = it.s[len..];
            const eq = std.mem.indexOfScalar(u8, rec, '=') orelse continue;
            return .{ rec[0..eq], rec[eq + 1 ..] };
        }
        return null;
    }
};

/// "123", "123.5" -> seconds and nanoseconds.
fn parseMtime(v: []const u8) ?[2]i64 {
    const dot = std.mem.indexOfScalar(u8, v, '.') orelse return .{ std.fmt.parseInt(i64, v, 10) catch return null, 0 };
    const s = std.fmt.parseInt(i64, v[0..dot], 10) catch return null;
    var ns: i64 = 0;
    var mul: i64 = 100_000_000;
    for (v[dot + 1 ..]) |c| {
        if (c < '0' or c > '9') return null;
        ns += (c - '0') * mul;
        mul = @divTrunc(mul, 10);
    }
    return .{ s, ns };
}

/// An octal field, or base-256 (GNU, high bit set).
fn num(f: []const u8) ?u64 {
    if (f[0] & 0x80 != 0) {
        var v: u64 = f[0] & 0x7f;
        for (f[1..]) |c| v = (v << 8) | c;
        return v;
    }
    var v: u64 = 0;
    var any = false;
    for (f) |c| {
        if (c == 0 or c == ' ') {
            if (any) break;
            continue;
        }
        if (c < '0' or c > '7') return null;
        v = v * 8 + (c - '0');
        any = true;
    }
    return v;
}

fn checksumOk(h: *const [512]u8) bool {
    const want = num(h[148..156]) orelse return false;
    var sum: u64 = 0;
    for (h, 0..) |c, i| sum += if (i >= 148 and i < 156) ' ' else c;
    return sum == want;
}

// --------------------------------------------------------------- a pass

pub const Info = struct {
    sha256: ?[64]u8 = null,
    size: u64,
    mtime_s: i64,
    mtime_ns: u32,
    typ: u8,
    link: []const u8,
};

pub const Pass = struct {
    /// Every member by name (regular files hashed when asked).
    entries: std.StringHashMapUnmanaged(Info) = .empty,
    /// Staged blobs, by sha256, and the wanted ones whose bytes did not
    /// have their hash (name -> the hash they had).
    staged: std.StringHashMapUnmanaged(void) = .empty,
    mismatch: std.StringHashMapUnmanaged([64]u8) = .empty,
    /// dpkg-deb's exit status and stderr; why the pass failed (null: it
    /// did not). `write_errno`: writing a staged blob failed (the
    /// machine's error, not the material's).
    status: u8 = 0,
    stderr: []const u8 = "",
    err: ?[]const u8 = null,
    write_errno: u32 = 0,
};

pub const Stage = struct {
    /// Where blobs go (`<sha256>`, through `.tmp-<sha256>`, fsynced).
    dirfd: sys.fd_t,
    /// Data member name -> the sha256 its bytes must have.
    want: *const std.StringHashMapUnmanaged([64]u8),
};

const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C" };

/// One pass over `deb`'s data (`dpkg-deb --fsys-tarfile`): every
/// member's size and mtime, the sha256 of the regular members named in
/// `hash`; with `stage`, the wanted members written as blobs when their
/// bytes have the wanted hash. Stops after `timeout_ms`, or when `cancel`
/// says so (checked per entry and per 1 MiB read).
pub fn pass(a: std.mem.Allocator, deb: []const u8, hash: ?*const std.StringHashMapUnmanaged(void), stage: ?Stage, timeout_ms: u64, cancel: ?sys.Cancel) error{OutOfMemory}!Pass {
    var r: Pass = .{};
    const dz = try a.dupeSentinel(u8, deb, 0);
    const errfd = sys.memfdCreate("dpkg-deb-stderr") catch null;
    defer if (errfd) |f| sys.close(f);
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/dpkg-deb", "--fsys-tarfile", dz };
    const sp = sys.spawnPipe(&argv, &env, errfd) catch {
        r.err = "dpkg-deb could not be started";
        return r;
    };
    var t = Tar{ .stall_ms = 60_000, .fd = sp.fd, .buf = try a.alloc(u8, 1 << 20) };
    const dbuf = try a.alloc(u8, 1 << 20);
    const t0 = sys.clockMonotonic();
    const walk_err: ?[]const u8 = walk: {
        while (true) {
            const maybe = t.next(a) catch |x| break :walk switch (x) {
                error.ReadFailed => try std.fmt.allocPrint(a, "reading dpkg-deb's output failed (errno {d})", .{t.errno}),
                error.Truncated => "the archive ends early",
                error.BadHeader => "the archive has a damaged tar header",
                error.OutOfMemory => return error.OutOfMemory,
            };
            const e = maybe orelse break :walk null;
            if (stopWhy(t0, timeout_ms, cancel)) |why| break :walk why;
            var info = Info{ .size = e.size, .mtime_s = e.mtime_s, .mtime_ns = e.mtime_ns, .typ = e.typ, .link = e.link };
            const want: ?[64]u8 = if (stage) |s| s.want.get(e.name) else null;
            const hashed = if (hash) |hs| hs.contains(e.name) else false;
            if (e.isFile() and (hashed or want != null)) {
                var h = Sha256.init(.{});
                var tmp: ?[:0]u8 = null;
                var out: ?sys.fd_t = null;
                if (want) |w| if (!r.staged.contains(&w)) {
                    tmp = try std.fmt.allocPrintSentinel(a, ".tmp-{s}", .{&w}, 0);
                    sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                    out = sys.openat(stage.?.dirfd, tmp.?, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch {
                        r.write_errno = sys.last_errno;
                        break :walk try std.fmt.allocPrint(a, "cannot create a staging file (errno {d})", .{sys.last_errno});
                    };
                };
                while (true) {
                    const n = t.data(dbuf) catch |x| {
                        if (out) |o| {
                            sys.close(o);
                            sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                        }
                        break :walk switch (x) {
                            error.ReadFailed => try std.fmt.allocPrint(a, "reading dpkg-deb's output failed (errno {d})", .{t.errno}),
                            else => "the archive ends early",
                        };
                    };
                    if (n == 0) break;
                    if (stopWhy(t0, timeout_ms, cancel)) |why| {
                        if (out) |o| {
                            sys.close(o);
                            sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                        }
                        break :walk why;
                    }
                    h.update(dbuf[0..n]);
                    if (out) |o| sys.writeAll(o, dbuf[0..n]) catch {
                        r.write_errno = sys.last_errno;
                        sys.close(o);
                        sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                        break :walk try std.fmt.allocPrint(a, "writing a staging file failed (errno {d})", .{r.write_errno});
                    };
                }
                var d: [32]u8 = undefined;
                h.final(&d);
                const hex = std.fmt.bytesToHex(d, .lower);
                info.sha256 = hex;
                if (out) |o| {
                    const ok = std.mem.eql(u8, &hex, &want.?);
                    if (ok) {
                        sys.fsync(o) catch {
                            r.write_errno = sys.last_errno;
                        };
                    }
                    sys.close(o);
                    if (r.write_errno != 0) {
                        sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                        break :walk try std.fmt.allocPrint(a, "fsync of a staging file failed (errno {d})", .{r.write_errno});
                    }
                    if (ok) {
                        const name = try a.dupeSentinel(u8, &hex, 0);
                        sys.renameat(stage.?.dirfd, tmp.?, stage.?.dirfd, name) catch {
                            r.write_errno = sys.last_errno;
                            sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                            break :walk try std.fmt.allocPrint(a, "renaming a staging file failed (errno {d})", .{r.write_errno});
                        };
                        try r.staged.put(a, try a.dupe(u8, &hex), {});
                    } else {
                        sys.unlinkat(stage.?.dirfd, tmp.?, 0) catch {};
                        try r.mismatch.put(a, e.name, hex);
                    }
                } else if (want) |w| {
                    if (!std.mem.eql(u8, &hex, &w)) try r.mismatch.put(a, e.name, hex);
                }
            }
            try r.entries.put(a, e.name, info);
        }
    };
    if (stage) |s| if (r.staged.count() > 0) sys.fsync(s.dirfd) catch {
        r.write_errno = sys.last_errno;
    };
    // The rest unread: dpkg-deb gets SIGPIPE, never blocks.
    sys.close(sp.fd);
    if (walk_err != null) {
        sys.kill(-sp.pid, sys.SIGKILL) catch {};
    }
    r.status = (sys.waitEnd(sp.pid, 10_000) catch sys.End{ .status = 255 }).status;
    if (errfd) |f| {
        const eb = try a.alloc(u8, 4096);
        _ = sys.lseek(f, 0, 0) catch 0;
        const n = sys.read(f, eb) catch 0;
        r.stderr = std.mem.trim(u8, eb[0..n], "\n ");
    }
    r.err = walk_err;
    if (r.err == null and r.status != 0) r.err = if (r.status == 127) "dpkg-deb is missing" else try std.fmt.allocPrint(a, "dpkg-deb failed (exit {d})", .{r.status});
    return r;
}

fn stopWhy(t0: sys.timespec, timeout_ms: u64, cancel: ?sys.Cancel) ?[]const u8 {
    if (cancel) |c| if (c.f(c.ctx)) return "stopped: out of time (a rollback was waiting, or the limit for all .debs)";
    if (timeout_ms > 0) {
        const now = sys.clockMonotonic();
        const ms = @as(i64, now.sec - t0.sec) * 1000 + @divTrunc(@as(i64, now.nsec) - @as(i64, t0.nsec), 1_000_000);
        if (ms > timeout_ms) return "dpkg-deb took too long";
    }
    return null;
}

/// The sha256 of file `path` by our own read: null when it does not
/// exist; error.ReadFailed (errno in sys.last_errno) when reading failed.
pub fn hashFile(path: []const u8, buf: []u8) error{ReadFailed}!?[64]u8 {
    var pb: [4200]u8 = undefined;
    const fd = sys.open(sys.bufPrintZ(&pb, "{s}", .{path}), sys.O_RDONLY | sys.O_CLOEXEC, 0) catch {
        if (sys.last_errno == sys.ENOENT) return null;
        return error.ReadFailed;
    };
    defer sys.close(fd);
    var h = Sha256.init(.{});
    while (true) {
        const n = sys.read(fd, buf) catch return error.ReadFailed;
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

// ---------------------------------------------------------------- tests

test "liveOf: aliases and diversions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const div = try parseDiversions(a, "/usr/share/vim/vim91/doc/help.txt\n/usr/share/vim/vim91/doc/help.txt.vim-tiny\nvim-runtime\n/usr/share/p/one.txt\n/usr/share/p/one.txt.local\n:\n");
    const m = Map{ .aliases = &.{ .{ "/lib", "/usr/lib" }, .{ "/bin", "/usr/bin" } }, .diversions = div };
    try t.expectEqualStrings("/usr/lib/modules/x.ko", try m.liveOf(a, "/lib/modules/x.ko", "linux-modules"));
    try t.expectEqualStrings("/usr/bin", try m.liveOf(a, "/bin", "coreutils"));
    try t.expectEqualStrings("/library/x", try m.liveOf(a, "/library/x", "p"));
    try t.expectEqualStrings("/usr/share/vim/vim91/doc/help.txt.vim-tiny", try m.liveOf(a, "/usr/share/vim/vim91/doc/help.txt", "vim-tiny"));
    // The diverter's own file stays at its name.
    try t.expectEqualStrings("/usr/share/vim/vim91/doc/help.txt", try m.liveOf(a, "/usr/share/vim/vim91/doc/help.txt", "vim-runtime"));
    // A local diversion applies to every package.
    try t.expectEqualStrings("/usr/share/p/one.txt.local", try m.liveOf(a, "/usr/share/p/one.txt", "p"));
    const own = try m.owned(a, "/.\n/lib\n/lib/x.so\n/usr/share/p/one.txt\n", "p");
    try t.expectEqualStrings("/lib/x.so", own.get("/usr/lib/x.so").?);
    try t.expectEqualStrings("/usr/share/p/one.txt", own.get("/usr/share/p/one.txt.local").?);
    try t.expect(own.get("/usr/share/p/one.txt") == null);
}

fn testHeader(buf: *[512]u8, name: []const u8, size: u64, typ: u8, link: []const u8, mtime: u64) void {
    @memset(buf, 0);
    @memcpy(buf[0..name.len], name);
    _ = std.fmt.bufPrint(buf[100..108], "0000644\x00", .{}) catch unreachable;
    _ = std.fmt.bufPrint(buf[124..136], "{o:0>11}\x00", .{size}) catch unreachable;
    _ = std.fmt.bufPrint(buf[136..148], "{o:0>11}\x00", .{mtime}) catch unreachable;
    buf[156] = typ;
    @memcpy(buf[157 .. 157 + link.len], link);
    @memcpy(buf[257..263], "ustar ");
    @memset(buf[148..156], ' ');
    var sum: u64 = 0;
    for (buf) |c| sum += c;
    _ = std.fmt.bufPrint(buf[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
}

test "tar: files, a hard link, a GNU long name, pax path and mtime" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: std.ArrayList(u8) = .empty;
    var h: [512]u8 = undefined;
    testHeader(&h, "./usr/bin/perl", 5, '0', "", 100);
    try s.appendSlice(a, &h);
    try s.appendSlice(a, "hello");
    try s.appendNTimes(a, 0, 507);
    testHeader(&h, "./usr/bin/perl5.40", 0, '1', "./usr/bin/perl", 100);
    try s.appendSlice(a, &h);
    const xs = try a.alloc(u8, 120);
    @memset(xs, 'x');
    const long = try std.mem.concat(a, u8, &.{ "./usr/share/", xs });
    testHeader(&h, "././@LongLink", long.len + 1, 'L', "", 0);
    try s.appendSlice(a, &h);
    try s.appendSlice(a, long);
    try s.append(a, 0);
    try s.appendNTimes(a, 0, 512 - (long.len + 1));
    testHeader(&h, "./usr/share/xxx", 3, '0', "", 7);
    try s.appendSlice(a, &h);
    try s.appendSlice(a, "abc");
    try s.appendNTimes(a, 0, 509);
    const pax = "29 path=./usr/lib/paxname.so\n" ++ "30 mtime=1797771466.250000000\n";
    testHeader(&h, "./PaxHeaders/x", pax.len, 'x', "", 0);
    try s.appendSlice(a, &h);
    try s.appendSlice(a, pax);
    try s.appendNTimes(a, 0, 512 - pax.len);
    testHeader(&h, "./usr/lib/short", 0, '0', "", 9);
    try s.appendSlice(a, &h);
    testHeader(&h, "./usr/lib/", 0, '5', "", 9);
    try s.appendSlice(a, &h);
    try s.appendNTimes(a, 0, 1024);

    var p: [2]sys.fd_t = undefined;
    _ = std.os.linux.syscall2(.pipe2, @intFromPtr(&p), sys.O_CLOEXEC);
    // Small enough for the pipe's buffer.
    try sys.writeAll(p[1], s.items);
    sys.close(p[1]);
    defer sys.close(p[0]);
    var tr = Tar{ .fd = p[0], .buf = try a.alloc(u8, 700) };
    const e1 = (try tr.next(a)).?;
    try t.expectEqualStrings("./usr/bin/perl", e1.name);
    try t.expectEqual(@as(u64, 5), e1.size);
    try t.expectEqual(@as(i64, 100), e1.mtime_s);
    var d: [16]u8 = undefined;
    try t.expectEqual(@as(usize, 5), try tr.data(&d));
    try t.expectEqualStrings("hello", d[0..5]);
    const e2 = (try tr.next(a)).?;
    try t.expectEqual(@as(u8, '1'), e2.typ);
    try t.expectEqualStrings("./usr/bin/perl", e2.link);
    const e3 = (try tr.next(a)).?;
    try t.expectEqualStrings(long, e3.name);
    try t.expectEqual(@as(u64, 3), e3.size);
    // Its data left unread: next skips it.
    const e4 = (try tr.next(a)).?;
    try t.expectEqualStrings("./usr/lib/paxname.so", e4.name);
    try t.expectEqual(@as(i64, 1797771466), e4.mtime_s);
    try t.expectEqual(@as(u32, 250000000), e4.mtime_ns);
    const e5 = (try tr.next(a)).?;
    try t.expectEqualStrings("./usr/lib", e5.name);
    try t.expectEqual(@as(u8, '5'), e5.typ);
    try t.expect((try tr.next(a)) == null);
}

test {
    std.testing.refAllDecls(@This());
}
