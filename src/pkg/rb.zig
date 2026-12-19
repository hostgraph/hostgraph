//! Package rollback beyond files (docs/rollback.md -> Packages): dpkg's
//! locks while the package database is put back, the paths the changed
//! packages own (one unit with the database), the checks after it
//! (`dpkg-query -W` against the saved status, `dpkg --audit`, `dpkg
//! --verify`), the reinstall from the .deb cache of a package whose files
//! could not all be saved, and what the report names: maintainer scripts
//! that wrote to app-data, processes still using replaced files.
const std = @import("std");
const pathclass = @import("../pathclass.zig");
const sys = @import("../linux/sys.zig");
const dpkg = @import("dpkg.zig");
const txpkg = @import("txpkg.zig");
const debs = @import("debs.zig");
const model = @import("../rollback/model.zig");
const planmod = @import("../rollback/plan.zig");
const exec = @import("../rollback/exec.zig");
const view = @import("../cmd/view.zig");
const Value = @import("../view/jsonread.zig").Value;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const lock_frontend = "/var/lib/dpkg/lock-frontend";
pub const lock_db = "/var/lib/dpkg/lock";
const info_dir = "/var/lib/dpkg/info/";

const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C" };

// ---------------------------------------------------------------- locks

/// struct flock (x86_64).
const Flock = extern struct { l_type: i16, l_whence: i16, l_start: i64, l_len: i64, l_pid: i32, _pad: i32 = 0 };
const F_GETLK = 5;
const F_SETLK = 6;
const F_WRLCK: i16 = 1;

/// dpkg's locks, held as apt holds them (fcntl write locks on the whole
/// file, the frontend lock first). Closing a lock's fd releases it.
pub const Locks = struct {
    frontend: ?sys.fd_t = null,
    db: ?sys.fd_t = null,

    /// Before running dpkg ourselves: it takes `lock` again
    /// (DPKG_FRONTEND_LOCKED=1 tells it the frontend lock is ours).
    pub fn releaseDb(l: *Locks) void {
        if (l.db) |fd| sys.close(fd);
        l.db = null;
    }

    pub fn deinit(l: *Locks) void {
        l.releaseDb();
        if (l.frontend) |fd| sys.close(fd);
        l.frontend = null;
    }
};

pub const LockResult = union(enum) {
    ok: Locks,
    /// Held by another process (dpkg, apt, unattended-upgrades): pid 0
    /// when the kernel did not say.
    held: struct { path: []const u8, pid: i32 },
    failed: []const u8,
};

pub fn lock() LockResult {
    var l = Locks{};
    for ([_][:0]const u8{ lock_frontend, lock_db }) |p| {
        const fd = sys.open(p, sys.O_RDWR | sys.O_CREAT | sys.O_CLOEXEC, 0o640) catch {
            l.deinit();
            return .{ .failed = p };
        };
        var fl = Flock{ .l_type = F_WRLCK, .l_whence = 0, .l_start = 0, .l_len = 0, .l_pid = 0 };
        _ = sys.fcntl(fd, F_SETLK, @intFromPtr(&fl)) catch {
            var q = Flock{ .l_type = F_WRLCK, .l_whence = 0, .l_start = 0, .l_len = 0, .l_pid = 0 };
            const pid: i32 = if (sys.fcntl(fd, F_GETLK, @intFromPtr(&q))) |_| q.l_pid else |_| 0;
            sys.close(fd);
            l.deinit();
            return .{ .held = .{ .path = p, .pid = pid } };
        };
        if (l.frontend == null) l.frontend = fd else l.db = fd;
    }
    return .{ .ok = l };
}

// ---------------------------------------------------------- owned paths

fn readList(a: std.mem.Allocator, path: []const u8, set: *std.StringHashMapUnmanaged(void)) void {
    const text = view.readAll(a, path, 256 << 20) catch return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (line.len > 0) set.put(a, line, {}) catch return;
}

/// Every path a changed package owned before the session (its saved
/// info/*.list) or owns now (the live one): rollback treats them and the
/// package database as one unit.
pub fn ownedPaths(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, changes: []const dpkg.Change) std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    for (changes) |c| {
        if (!dpkg.validName(c.name) or !dpkg.validArch(c.arch)) continue;
        for ([_][]const u8{
            std.fmt.allocPrint(a, "{s}{s}.list", .{ info_dir, c.name }) catch continue,
            std.fmt.allocPrint(a, "{s}{s}:{s}.list", .{ info_dir, c.name, c.arch }) catch continue,
        }) |lp| {
            readList(a, lp, &set);
            for (m.objs.items) |*o| {
                if (o.origin != .pre or !std.mem.eql(u8, o.original_path, lp)) continue;
                const orig = o.original orelse continue;
                const sha = Value.str(orig.get("sha256")) orelse continue;
                if (sha.len < 3) continue;
                readList(a, std.fmt.allocPrint(a, "{s}/undo/{s}/{s}", .{ txdir, sha[0..2], sha }) catch continue, &set);
            }
        }
    }
    return set;
}

// --------------------------------------------------------------- checks

fn run(a: std.mem.Allocator, argv: []const ?[*:0]const u8, timeout_ms: u64) ?sys.RunResult {
    const z = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return null;
    @memcpy(z, argv);
    const ob = a.alloc(u8, 4 << 20) catch return null;
    return sys.runCapture(z, &env, null, ob, timeout_ms) catch null;
}

pub const Check = struct {
    /// Lines "+ name arch version state" / "- ..." where `dpkg-query -W`
    /// differs from the saved status (empty: equal); null: not run.
    query: ?[]const u8 = null,
    /// `dpkg --audit` output (empty: clean); null: not run.
    audit: ?[]const u8 = null,
    /// `dpkg --verify` of the changed packages: lines on paths rollback
    /// did not put back (problems), and how many others it reported (as
    /// before the session: rollback put those paths back as they were).
    verify_problems: []const []const u8 = &.{},
    verify_as_before: usize = 0,
};

/// After a package rollback. `not_back`: paths whose original rollback
/// did not put back (left, skipped, failed).
pub fn check(a: std.mem.Allocator, before: ?[]const dpkg.Pkg, changes: []const dpkg.Change, not_back: *const std.StringHashMapUnmanaged(void)) Check {
    var c = Check{};
    if (before) |b| if (run(a, &.{ "/usr/bin/dpkg-query", "-W", "-f", "${Package} ${Architecture} ${Version} ${db:Status-Status}\\n" }, 120_000)) |r| {
        if (r.status == 0) c.query = queryDiff(a, b, r.out) catch null;
    };
    if (run(a, &.{ "/usr/bin/dpkg", "--audit" }, 120_000)) |r| c.audit = std.mem.trim(u8, r.out, "\n ");
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.appendSlice(a, &.{ "/usr/bin/dpkg", "--verify" }) catch return c;
    var any = false;
    for (changes) |ch| {
        const to = ch.from orelse continue; // after rollback: the old version
        if (!to.hasFiles() or !dpkg.validName(ch.name) or !dpkg.validArch(ch.arch)) continue;
        argv.append(a, (std.fmt.allocPrintSentinel(a, "{s}:{s}", .{ ch.name, ch.arch }, 0) catch continue).ptr) catch continue;
        any = true;
    }
    if (!any) return c;
    const r = run(a, argv.items, 300_000) orelse return c;
    var probs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, r.out, '\n');
    while (it.next()) |line| {
        const path = verifyPath(line) orelse continue;
        if (not_back.contains(path)) probs.append(a, line) catch {} else c.verify_as_before += 1;
    }
    c.verify_problems = probs.items;
    return c;
}

fn queryDiff(a: std.mem.Allocator, before: []const dpkg.Pkg, live: []const u8) ![]const u8 {
    var want: std.StringHashMapUnmanaged(void) = .empty;
    for (before) |p| if (p.present()) try want.put(a, try std.fmt.allocPrint(a, "{s} {s} {s} {s}", .{ p.name, p.arch, p.version, p.state }), {});
    var have: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, live, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or std.mem.endsWith(u8, line, " not-installed")) continue;
        try have.put(a, line, {});
    }
    var out: std.ArrayList(u8) = .empty;
    var wi = want.keyIterator();
    while (wi.next()) |k| if (!have.contains(k.*)) try out.print(a, "  missing: {s}\n", .{k.*});
    var hi = have.keyIterator();
    while (hi.next()) |k| if (!want.contains(k.*)) try out.print(a, "  extra:   {s}\n", .{k.*});
    return out.items;
}

// ------------------------------------------------------------ reinstall

pub const Item = struct {
    pkg: dpkg.Pkg,
    path: []const u8,
    /// Absolute path of the kept .deb, and its recorded hash.
    deb: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};

pub const Outcome = enum { reinstalled, not_needed, failed, no_deb, at_boot };

pub const Reinstall = struct {
    item: Item,
    outcome: Outcome,
    detail: []const u8 = "",
    /// The supervised transaction the reinstall ran in (`trace
    /// --part-of`), once it started; set by the caller.
    part: ?[]const u8 = null,

    /// The command that repairs it by hand.
    pub fn command(r: Reinstall, a: std.mem.Allocator) []const u8 {
        if (r.item.deb) |d| return std.fmt.allocPrint(a, "dpkg -i --force-confold {s}", .{d}) catch "";
        return std.fmt.allocPrint(a, "apt-get install --reinstall {s}={s}", .{ r.item.pkg.name, r.item.pkg.version }) catch "";
    }
};

/// The items of meta.json `packages.debs` (session end), else of the
/// analysis (a .deb found in apt's archive cache now, or none).
pub fn items(a: std.mem.Allocator, txdir: []const u8, meta: Value, need: []const txpkg.Need) []Item {
    var out: std.ArrayList(Item) = .empty;
    if (meta.get("packages")) |pk| if (pk.get("debs")) |ds| if (ds == .array) {
        for (ds.array) |d| {
            const p = dpkg.Pkg{
                .name = Value.str(d.get("name")) orelse continue,
                .arch = Value.str(d.get("arch")) orelse continue,
                .version = Value.str(d.get("version")) orelse continue,
                .state = "installed",
            };
            if (!dpkg.validName(p.name) or !dpkg.validVersion(p.version) or !dpkg.validArch(p.arch)) continue;
            var it = Item{ .pkg = p, .path = Value.str(d.get("path")) orelse "" };
            if (Value.str(d.get("deb"))) |rel| if (std.mem.startsWith(u8, rel, "debs/") and std.mem.indexOf(u8, rel, "/..") == null) {
                it.deb = std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, rel }) catch null;
                it.sha256 = Value.str(d.get("sha256"));
            };
            out.append(a, it) catch {};
        }
        return out.items;
    };
    for (need) |n| {
        if (!dpkg.validName(n.pkg.name) or !dpkg.validVersion(n.pkg.version) or !dpkg.validArch(n.pkg.arch)) continue;
        var it = Item{ .pkg = n.pkg, .path = n.path };
        if (dpkg.debName(a, n.pkg)) |f| {
            const p = std.fmt.allocPrint(a, "{s}/{s}", .{ debs.archives, f }) catch "";
            if (p.len > 0 and debs.verify(a, p, n.pkg)) it.deb = p;
        } else |_| {}
        out.append(a, it) catch {};
    }
    return out.items;
}

fn hashFile(a: std.mem.Allocator, path: []const u8) ?[64]u8 {
    const z = a.dupeSentinel(u8, path, 0) catch return null;
    const fd = sys.open(z, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    const buf = a.alloc(u8, 1 << 20) catch return null;
    var h = Sha256.init(.{});
    while (true) {
        const n = sys.read(fd, buf) catch return null;
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// The package is installed at the item's version and `dpkg --verify`
/// reports the item's path: its files are not what the package ships.
fn needsReinstall(a: std.mem.Allocator, it: Item) ?bool {
    const spec = std.fmt.allocPrintSentinel(a, "{s}:{s}", .{ it.pkg.name, it.pkg.arch }, 0) catch return null;
    const q = run(a, &.{ "/usr/bin/dpkg-query", "-W", "-f", "${Version} ${db:Status-Status}", spec.ptr }, 60_000) orelse return null;
    const want = std.fmt.allocPrint(a, "{s} installed", .{it.pkg.version}) catch return null;
    if (q.status != 0 or !std.mem.eql(u8, std.mem.trim(u8, q.out, "\n "), want)) return false;
    const v = run(a, &.{ "/usr/bin/dpkg", "--verify", spec.ptr }, 300_000) orelse return null;
    var lines = std.mem.splitScalar(u8, v.out, '\n');
    while (lines.next()) |line| if (verifyPath(line)) |p| if (std.mem.eql(u8, p, it.path)) return true;
    return false;
}

/// The path of a `dpkg --verify` line ("??5??????   /usr/bin/x",
/// "??5?????? c /etc/x.conf", "missing     /usr/share/x").
fn verifyPath(line: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, line, " /") orelse return null;
    return line[i + 1 ..];
}

/// How the reinstall is supervised: `EXE trace --state-dir DIR --part-of
/// RID -- dpkg -i ...`, a transaction of its own that belongs to the
/// rollback RID, so a rollback of that rollback undoes what dpkg and the
/// maintainer scripts did (D3).
pub const Supervise = struct {
    /// This binary: /proc/self/exe (works while the file is replaced).
    exe: [:0]const u8 = "/proc/self/exe",
    state_dir: []const u8,
    rid: []const u8,
    /// Called right before a reinstall runs (the boot split's `stepped`
    /// mark: a reinstall changes files, R2).
    before_run: ?*const fn (?*anyopaque) void = null,
    ctx: ?*anyopaque = null,
};

/// The argv that runs `dpkg -i --force-confold --force-confdef DEB` as a
/// part of the rollback.
pub fn reinstallArgv(a: std.mem.Allocator, sv: Supervise, deb: []const u8) ![]?[*:0]const u8 {
    const v = [_][]const u8{ "trace", "--state-dir", sv.state_dir, "--part-of", sv.rid, "--", "/usr/bin/dpkg", "-i", "--force-confold", "--force-confdef", deb };
    const argv = try a.alloc(?[*:0]const u8, v.len + 2);
    argv[0] = sv.exe.ptr;
    for (v, 1..) |x, i| argv[i] = (try a.dupeSentinel(u8, x, 0)).ptr;
    argv[v.len + 1] = null;
    return argv;
}

/// Reinstall each item's package from its .deb where its files are not
/// what it ships (idempotent: a rerun finds it reinstalled), supervised
/// (`sv`). `boot`: not run, the report gives the command (the boot split's
/// early part: maintainer scripts expect a running system; the late part
/// runs them, after basic.target).
pub fn reinstall(a: std.mem.Allocator, its: []const Item, locks: *Locks, boot: bool, sv: Supervise) []Reinstall {
    var out: std.ArrayList(Reinstall) = .empty;
    for (its) |it| {
        var r = Reinstall{ .item = it, .outcome = .failed };
        defer out.append(a, r) catch {};
        const needed = needsReinstall(a, it) orelse {
            r.detail = "dpkg-query or dpkg --verify could not be run";
            continue;
        };
        if (!needed) {
            r.outcome = .not_needed;
            continue;
        }
        const deb = it.deb orelse {
            r.outcome = .no_deb;
            continue;
        };
        if (it.sha256) |want| {
            const got = hashFile(a, deb) orelse {
                r.outcome = .no_deb;
                r.detail = "the kept .deb cannot be read";
                continue;
            };
            if (!std.mem.eql(u8, &got, want)) {
                r.outcome = .no_deb;
                r.detail = "the kept .deb changed since the session (hash differs)";
                continue;
            }
        }
        if (boot) {
            r.outcome = .at_boot;
            continue;
        }
        locks.releaseDb();
        const argv = reinstallArgv(a, sv, deb) catch continue;
        if (sv.before_run) |f| f(sv.ctx);
        const e2 = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "DEBIAN_FRONTEND=noninteractive", "DPKG_FRONTEND_LOCKED=1" };
        const ob = a.alloc(u8, 1 << 20) catch continue;
        const res = sys.runCapture(@ptrCast(argv.ptr), &e2, null, ob, 600_000) catch {
            r.detail = "the supervised dpkg could not be started";
            continue;
        };
        if (res.status != 0) {
            r.detail = lastToolLine(res.out);
            continue;
        }
        r.outcome = if (needsReinstall(a, it) orelse true) .failed else .reinstalled;
        if (r.outcome == .failed) r.detail = "dpkg --verify still reports it";
    }
    return out.items;
}

/// The last line of the supervised dpkg's output that `trace` did not
/// print (its own lines start with "hostgraph: "); else the last line
/// (`trace` refused to start).
pub fn lastToolLine(out: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, out, "\n ");
    var last: ?[]const u8 = null;
    var it = std.mem.splitBackwardsScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (last == null) last = l;
        if (l.len > 0 and !std.mem.startsWith(u8, l, "hostgraph: ")) return l;
    }
    return last orelse "";
}

test lastToolLine {
    try std.testing.expectEqualStrings("dpkg: error processing x", lastToolLine("a\ndpkg: error processing x\nhostgraph: session 1 ended\nhostgraph: see 'hostgraph show 1 --tree'.\n"));
    try std.testing.expectEqualStrings("hostgraph: missing: cgroup v2", lastToolLine("hostgraph: missing: cgroup v2\n"));
}

/// Package files a rollback skipped (conflicts left as they are, as
/// `--skip-conflicts` means): the package they belong to before the
/// session, by its info/*.list as the rollback put it back, and the
/// command that repairs them.
pub const Skipped = struct {
    pkg: dpkg.Pkg,
    paths: []const []const u8,

    pub fn command(s: Skipped, a: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(a, "apt-get install --reinstall {s}={s}", .{ s.pkg.name, s.pkg.version }) catch "";
    }
};

pub fn skippedFiles(a: std.mem.Allocator, changes: []const dpkg.Change, skipped: []const []const u8) []Skipped {
    var out: std.ArrayList(Skipped) = .empty;
    if (skipped.len == 0) return out.items;
    for (changes) |c| {
        const p = c.from orelse continue;
        if (!p.hasFiles() or !dpkg.validName(p.name) or !dpkg.validArch(p.arch) or !dpkg.validVersion(p.version)) continue;
        var set: std.StringHashMapUnmanaged(void) = .empty;
        readList(a, std.fmt.allocPrint(a, "{s}{s}.list", .{ info_dir, p.name }) catch continue, &set);
        readList(a, std.fmt.allocPrint(a, "{s}{s}:{s}.list", .{ info_dir, p.name, p.arch }) catch continue, &set);
        var paths: std.ArrayList([]const u8) = .empty;
        for (skipped) |path| if (set.contains(path)) paths.append(a, path) catch {};
        if (paths.items.len > 0) out.append(a, .{ .pkg = p, .paths = paths.items }) catch {};
    }
    return out.items;
}

// -------------------------------------------------------------- reports

/// Maintainer scripts the session ran that wrote to app-data (never
/// restored): "package P wrote N paths under DIR (app-data), not restored".
pub fn appDataWrites(a: std.mem.Allocator, m: *const model.Model) []const []const u8 {
    const Key = struct { pkg: []const u8, dir: []const u8 };
    var counts: std.ArrayList(struct { k: Key, n: usize }) = .empty;
    for (m.events) |*e| {
        if (!std.mem.eql(u8, e.str("record_only") orelse "", "app-data")) continue;
        const path = e.path orelse continue;
        const pkg = scriptPackage(e.raw.get("chain")) orelse continue;
        const dir = topDir(path);
        for (counts.items) |*c| {
            if (std.mem.eql(u8, c.k.pkg, pkg) and std.mem.eql(u8, c.k.dir, dir)) {
                c.n += 1;
                break;
            }
        } else counts.append(a, .{ .k = .{ .pkg = pkg, .dir = dir }, .n = 1 }) catch {};
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (counts.items) |c| out.append(a, std.fmt.allocPrint(a, "{s} wrote {d} path{s} under {s} (app-data), not restored", .{
        if (c.k.pkg.len > 0) std.fmt.allocPrint(a, "package {s}", .{c.k.pkg}) catch "a maintainer script" else "a maintainer script",
        c.n,
        if (c.n == 1) "" else "s",
        c.k.dir,
    }) catch continue) catch {};
    return out.items;
}

/// The package of a maintainer script in a process chain: "P.postinst"
/// (info dir) gives P; "postinst" (dpkg's tmp.ci, a new package) gives "".
fn scriptPackage(chain: ?Value) ?[]const u8 {
    const c = chain orelse return null;
    if (c != .array) return null;
    for (c.array) |x| {
        const s = Value.str(x) orelse continue;
        for ([_][]const u8{ "preinst", "postinst", "prerm", "postrm" }) |k| {
            if (std.mem.eql(u8, s, k)) return "";
            if (s.len > k.len + 1 and std.mem.endsWith(u8, s, k) and s[s.len - k.len - 1] == '.') return s[0 .. s.len - k.len - 1];
        }
    }
    return null;
}

/// The first three components: /var/lib/postgresql/16/main -> /var/lib/postgresql.
/// The app-data directory (pathclass.app_data_dirs) a path is in.
fn topDir(p: []const u8) []const u8 {
    for (pathclass.app_data_dirs) |d| {
        if (std.mem.startsWith(u8, p, d) and (p.len == d.len or p[d.len] == '/')) return d;
    }
    return p;
}

/// Processes that map or hold open a file rollback replaced or removed
/// (its old inode, " (deleted)" in /proc): "pid N (comm): PATH". At most
/// `max` lines, then a count.
/// Processes that map (`/proc/<pid>/maps`) or hold open (`/proc/<pid>/fd`)
/// a file the rollback removed or replaced (by identity: dev and inode),
/// as needrestart finds them: "pid 812 (apache2): /usr/sbin/apache2".
pub fn processesUsing(a: std.mem.Allocator, gone: []const exec.Gone, max: usize) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (gone.len == 0) return out.items;
    const dfd = sys.open("/proc", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return out.items;
    defer sys.close(dfd);
    var db: [8192]u8 = undefined;
    var it = sys.DirIter{ .fd = dfd, .buf = &db };
    const self = sys.getpid();
    var more: usize = 0;
    while (it.next() catch null) |ent| {
        const pid = std.fmt.parseInt(i32, ent.name, 10) catch continue;
        if (pid == self) continue;
        const hit = usesGone(a, pid, gone) orelse continue;
        if (out.items.len >= max) {
            more += 1;
            continue;
        }
        var cb: [64]u8 = undefined;
        const comm = std.mem.trimEnd(u8, sys.readFile(sys.bufPrintZ(&cb, "/proc/{d}/comm", .{pid}), cb[32..]) catch "?", "\n");
        out.append(a, std.fmt.allocPrint(a, "pid {d} ({s}): {s}", .{ pid, comm, hit }) catch continue) catch {};
    }
    if (more > 0) out.append(a, std.fmt.allocPrint(a, "and {d} more process{s}", .{ more, if (more == 1) "" else "es" }) catch "") catch {};
    return out.items;
}

fn goneAt(gone: []const exec.Gone, major: u32, minor: u32, ino: u64) ?[]const u8 {
    for (gone) |g| if (g.ino == ino and g.major == major and g.minor == minor) return g.path;
    return null;
}

/// A /proc file to its end (stat gives them size 0), at most `max` bytes.
fn readProc(a: std.mem.Allocator, path: [*:0]const u8, max: usize) ![]const u8 {
    const fd = try sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (out.items.len < max) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

/// A maps line: "addr perms offset MAJ:MIN inode path (deleted)".
fn mapsHit(line: []const u8, gone: []const exec.Gone) ?[]const u8 {
    if (!std.mem.endsWith(u8, line, " (deleted)")) return null;
    var f = std.mem.tokenizeScalar(u8, line, ' ');
    _ = f.next() orelse return null;
    _ = f.next() orelse return null;
    _ = f.next() orelse return null;
    const dev = f.next() orelse return null;
    const ino = std.fmt.parseInt(u64, f.next() orelse return null, 10) catch return null;
    const colon = std.mem.indexOfScalar(u8, dev, ':') orelse return null;
    const major = std.fmt.parseInt(u32, dev[0..colon], 16) catch return null;
    const minor = std.fmt.parseInt(u32, dev[colon + 1 ..], 16) catch return null;
    return goneAt(gone, major, minor, ino);
}

fn usesGone(a: std.mem.Allocator, pid: i32, gone: []const exec.Gone) ?[]const u8 {
    var pb: [64]u8 = undefined;
    if (readProc(a, sys.bufPrintZ(&pb, "/proc/{d}/maps", .{pid}), 64 << 20)) |maps| {
        var lines = std.mem.splitScalar(u8, maps, '\n');
        while (lines.next()) |line| if (mapsHit(line, gone)) |p| return p;
    } else |_| {}
    const fdd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd", .{pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fdd);
    var db: [4096]u8 = undefined;
    var it = sys.DirIter{ .fd = fdd, .buf = &db };
    var lb: [4096]u8 = undefined;
    while (it.next() catch null) |ent| {
        const z = a.dupeSentinel(u8, ent.name, 0) catch continue;
        const l = sys.readlinkat(fdd, z, &lb) catch continue;
        if (!std.mem.endsWith(u8, l, " (deleted)")) continue;
        // The link resolves to the open file itself, deleted or not.
        var st: sys.Statx = undefined;
        sys.statx(fdd, z, 0, &st) catch continue;
        if (goneAt(gone, st.dev_major, st.dev_minor, st.ino)) |p| return p;
    }
    return null;
}

test reinstallArgv {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try reinstallArgv(arena.allocator(), .{ .state_dir = "/var/lib/hostgraph", .rid = "R1" }, "/x/a.deb");
    try std.testing.expectEqualStrings("/proc/self/exe", std.mem.span(v[0].?));
    try std.testing.expectEqualStrings("--part-of", std.mem.span(v[4].?));
    try std.testing.expectEqualStrings("R1", std.mem.span(v[5].?));
    try std.testing.expectEqualStrings("/usr/bin/dpkg", std.mem.span(v[7].?));
    try std.testing.expectEqualStrings("/x/a.deb", std.mem.span(v[11].?));
    try std.testing.expect(v[12] == null);
}

test "maps line of a deleted file" {
    const t = std.testing;
    const g = [_]exec.Gone{.{ .major = 0xfd, .minor = 1, .ino = 1234, .path = "/usr/sbin/apache2" }};
    try t.expectEqualStrings("/usr/sbin/apache2", mapsHit("5d1e0000-5d1f0000 r-xp 00000000 fd:01 1234                       /usr/sbin/apache2.dpkg-new (deleted)", &g).?);
    try t.expect(mapsHit("5d1e0000-5d1f0000 r-xp 00000000 fd:01 1235 /usr/sbin/x (deleted)", &g) == null);
    try t.expect(mapsHit("5d1e0000-5d1f0000 r-xp 00000000 fd:01 1234 /usr/sbin/apache2", &g) == null);
}

test "maintainer script package and top dir" {
    const t = std.testing;
    var items_: [3]Value = .{ .{ .string = "apt-get" }, .{ .string = "dpkg" }, .{ .string = "postgresql-16.postinst" } };
    try t.expectEqualStrings("postgresql-16", scriptPackage(.{ .array = &items_ }).?);
    var tmp: [2]Value = .{ .{ .string = "dpkg" }, .{ .string = "postinst" } };
    try t.expectEqualStrings("", scriptPackage(.{ .array = &tmp }).?);
    var none: [1]Value = .{.{ .string = "bash" }};
    try t.expect(scriptPackage(.{ .array = &none }) == null);
    try t.expectEqualStrings("/var/lib/postgresql", topDir("/var/lib/postgresql/16/main/PG_VERSION"));
    try t.expectEqualStrings("/var/mail", topDir("/var/mail/root"));
    try t.expectEqualStrings("/var/lib/libvirt/images", topDir("/var/lib/libvirt/images/a.qcow2"));
    try t.expectEqualStrings("/var/lib/x", topDir("/var/lib/x"));
}
