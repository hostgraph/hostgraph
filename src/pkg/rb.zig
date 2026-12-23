//! Package rollback beyond files (docs/rollback.md -> Packages): dpkg's
//! locks while the package database is put back, the paths the changed
//! packages own (one unit with the database), the checks after it
//! (`dpkg-query -W` against the saved status, `dpkg --audit`, `dpkg
//! --verify`), package files neither saved nor in a kept .deb (D24: the
//! repair command), and what the report names: maintainer scripts
//! that wrote to app-data, processes still using replaced files.
const std = @import("std");
const pathclass = @import("../pathclass.zig");
const sys = @import("../linux/sys.zig");
const dpkg = @import("dpkg.zig");
const txpkg = @import("txpkg.zig");
const debs = @import("debs.zig");
const member = @import("member.zig");
const model = @import("../rollback/model.zig");
const planmod = @import("../rollback/plan.zig");
const exec = @import("../rollback/exec.zig");
const view = @import("../cmd/view.zig");
const jsonread = @import("../view/jsonread.zig");
const Value = jsonread.Value;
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

pub const Paths = std.StringHashMapUnmanaged(void);

/// The paths of a plan's steps: what is asked of `ownedPaths`. A large
/// upgrade's packages own many times as many.
pub fn stepPaths(a: std.mem.Allocator, p: planmod.Plan) !Paths {
    var out: Paths = .empty;
    for (p.steps) |s| {
        try out.put(a, s.path, {});
        if (s.from) |f| try out.put(a, f, {});
    }
    return out;
}

/// A list file's lines, each also as capture names it (`maps`: aliased
/// directories, diversions before the session and now).
/// `only`: of those, the ones among its keys (whose memory the set uses).
fn readList(set_a: std.mem.Allocator, path: []const u8, set: *std.StringHashMapUnmanaged(void), maps: []const member.Map, pkg: []const u8, only: ?*const Paths) void {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = if (only != null) tmp.allocator() else set_a;
    const put = struct {
        fn f(sa: std.mem.Allocator, s: *std.StringHashMapUnmanaged(void), o: ?*const Paths, p: []const u8) !void {
            try s.put(sa, if (o) |x| x.getKey(p) orelse return else p, {});
        }
    }.f;
    const text = view.readAll(a, path, 256 << 20) catch return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (line.len > 0) {
        put(set_a, set, only, line) catch return;
        for (maps) |mp| put(set_a, set, only, mp.liveOf(a, line, pkg) catch return) catch return;
    };
}

/// The live path <-> list line mappings (D24): merged-/usr aliases with
/// the diversions now, and with the diversions before the session (its
/// saved original of `/var/lib/dpkg/diversions`).
fn listMaps(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8) []const member.Map {
    const aliases = member.liveAliases(a) catch &.{};
    var maps: std.ArrayList(member.Map) = .empty;
    if (view.readAll(a, "/var/lib/dpkg/diversions", 64 << 20)) |t| {
        maps.append(a, .{ .aliases = aliases, .diversions = member.parseDiversions(a, t) catch &.{} }) catch {};
    } else |_| maps.append(a, .{ .aliases = aliases }) catch {};
    for (m.objs.items) |*o| {
        if (o.origin != .pre or !std.mem.eql(u8, o.original_path, "/var/lib/dpkg/diversions")) continue;
        const orig = o.original orelse continue;
        const sha = Value.str(orig.get("sha256")) orelse continue;
        if (sha.len < 3) continue;
        const t = view.readAll(a, std.fmt.allocPrint(a, "{s}/undo/{s}/{s}", .{ txdir, sha[0..2], sha }) catch continue, 64 << 20) catch continue;
        maps.append(a, .{ .aliases = aliases, .diversions = member.parseDiversions(a, t) catch &.{} }) catch {};
    }
    return maps.items;
}

/// The paths package NAME:ARCH owned before the session (its saved
/// info/*.list) or owns now (the live one), as written and as capture
/// names them.
fn ownedOne(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, maps: []const member.Map, name: []const u8, arch: []const u8, set: *std.StringHashMapUnmanaged(void), only: *const Paths) void {
    if (!dpkg.validName(name) or !dpkg.validArch(arch)) return;
    for ([_][]const u8{
        std.fmt.allocPrint(a, "{s}{s}.list", .{ info_dir, name }) catch return,
        std.fmt.allocPrint(a, "{s}{s}:{s}.list", .{ info_dir, name, arch }) catch return,
    }) |lp| {
        readList(a, lp, set, maps, name, only);
        for (m.objs.items) |*o| {
            if (o.origin != .pre or !std.mem.eql(u8, o.original_path, lp)) continue;
            const orig = o.original orelse continue;
            const sha = Value.str(orig.get("sha256")) orelse continue;
            if (sha.len < 3) continue;
            readList(a, std.fmt.allocPrint(a, "{s}/undo/{s}/{s}", .{ txdir, sha[0..2], sha }) catch continue, set, maps, name, only);
        }
    }
}

/// Every path of `only` that a changed package owned before the session or
/// owns now: rollback treats them and the package database as one unit.
pub fn ownedPaths(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, changes: []const dpkg.Change, only: *const Paths) std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    const maps = listMaps(a, m, txdir);
    for (changes) |c| ownedOne(a, m, txdir, maps, c.name, c.arch, &set, only);
    return set;
}

/// The same per package (rollback.sh's skipped files, by package).
pub const Owned = struct { name: []const u8, arch: []const u8, set: std.StringHashMapUnmanaged(void) };
pub fn ownedEach(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, changes: []const dpkg.Change, only: *const Paths) []const Owned {
    var out: std.ArrayList(Owned) = .empty;
    const maps = listMaps(a, m, txdir);
    for (changes) |c| {
        var o = Owned{ .name = c.name, .arch = c.arch, .set = .empty };
        ownedOne(a, m, txdir, maps, c.name, c.arch, &o.set, only);
        out.append(a, o) catch {};
    }
    return out.items;
}

// --------------------------------------------------------------- checks

fn run(a: std.mem.Allocator, argv: []const ?[*:0]const u8, timeout_ms: u64) ?sys.RunResult {
    const z = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return null;
    @memcpy(z, argv);
    return sys.runCaptureMax(a, z, &env, null, 4 << 20, timeout_ms) catch null;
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

// ------------------------------------------------------- unsaved files

pub const Item = struct {
    pkg: dpkg.Pkg,
    path: []const u8,
    /// Every path of it whose original was not saved (meta.json
    /// `packages.debs[].paths`; `path` alone in older records).
    paths: []const []const u8 = &.{},
    /// Session end recorded the members of its .deb (D24).
    has_members: bool = false,
    /// Absolute path of the kept .deb, and its recorded hash.
    deb: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
};

/// Package files whose original was not saved and for which the plan
/// has no step taking them from a kept .deb (D24): left as they are; the
/// report names them with the command that repairs them. A step that
/// could not take one (skipped) is reported with the skipped files.
pub const NotSaved = struct {
    item: Item,
    paths: []const []const u8,
    detail: []const u8 = "",

    pub fn command(r: NotSaved, a: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(a, "apt-get install --reinstall {s}={s}", .{ r.item.pkg.name, r.item.pkg.version }) catch "";
    }

    /// "/a/b" or "/a/b, +2".
    pub fn pathsText(r: NotSaved, a: std.mem.Allocator) []const u8 {
        if (r.paths.len <= 1) return if (r.paths.len == 1) r.paths[0] else "";
        return std.fmt.allocPrint(a, "{s}, +{d}", .{ r.paths[0], r.paths.len - 1 }) catch r.paths[0];
    }
};

/// Per package, its unsaved paths no step of `p` takes from a kept .deb.
/// None for a rollback to a checkpoint (`--to`: such a path is a
/// conflict there).
pub fn notSaved(a: std.mem.Allocator, its: []const Item, p: planmod.Plan, to_checkpoint: bool) []NotSaved {
    var out: std.ArrayList(NotSaved) = .empty;
    if (to_checkpoint) return out.items;
    var covered: std.StringHashMapUnmanaged(void) = .empty;
    for (p.steps) |s| if (s.ext != null) covered.put(a, s.path, {}) catch {};
    for (its) |it| {
        var left: std.ArrayList([]const u8) = .empty;
        for (it.paths) |x| if (!covered.contains(x)) left.append(a, x) catch {};
        if (left.items.len == 0) continue;
        const detail: []const u8 = if (it.deb == null) "no .deb kept" else if (!it.has_members) "the session recorded no members of its .deb" else "";
        out.append(a, .{ .item = it, .paths = left.items, .detail = detail }) catch {};
    }
    return out.items;
}

/// The items of meta.json `packages.debs` (session end), else of the
/// analysis (a .deb found in apt's archive cache now, or none).
pub fn items(a: std.mem.Allocator, txdir: []const u8, meta: Value, need: []const txpkg.Need) []Item {
    var out: std.ArrayList(Item) = .empty;
    if (meta.get("packages")) |pk| if (pk.get("debs")) |ds| if (ds.isArray()) {
        for (ds.array) |d| {
            const p = dpkg.Pkg{
                .name = Value.str(d.get("name")) orelse continue,
                .arch = Value.str(d.get("arch")) orelse continue,
                .version = Value.str(d.get("version")) orelse continue,
                .state = "installed",
            };
            if (!dpkg.validName(p.name) or !dpkg.validVersion(p.version) or !dpkg.validArch(p.arch)) continue;
            var it = Item{ .pkg = p, .path = Value.str(d.get("path")) orelse "", .has_members = d.get("members") != null };
            var ps: std.ArrayList([]const u8) = .empty;
            if (d.get("paths")) |pv| if (pv.isArray()) for (pv.array) |x| if (Value.str(x)) |y| ps.append(a, y) catch {};
            if (ps.items.len == 0) ps.append(a, it.path) catch {};
            it.paths = ps.items;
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
        var it = Item{ .pkg = n.pkg, .path = n.path, .paths = &.{} };
        {
            const ps = a.alloc([]const u8, @max(n.paths.len, 1)) catch continue;
            if (n.paths.len == 0) ps[0] = n.path else for (n.paths, ps) |x, *y| y.* = x.path;
            it.paths = ps;
        }
        if (dpkg.debName(a, n.pkg)) |f| {
            const p = std.fmt.allocPrint(a, "{s}/{s}", .{ debs.archives, f }) catch "";
            if (p.len > 0 and debs.verify(a, p, n.pkg)) it.deb = p;
        } else |_| {}
        out.append(a, it) catch {};
    }
    return out.items;
}

/// The path of a `dpkg --verify` line ("??5??????   /usr/bin/x",
/// "??5?????? c /etc/x.conf", "missing     /usr/share/x").
fn verifyPath(line: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, line, " /") orelse return null;
    return line[i + 1 ..];
}

/// The last line of a tool's output that is not one of Hostgraph's own
/// ("hostgraph: ..."); else the last line.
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
    // The live list as the rollback put it back, through the mapping
    // (aliases, the diversions it put back).
    const dv = view.readAll(a, "/var/lib/dpkg/diversions", 64 << 20) catch "";
    const maps = [_]member.Map{.{ .aliases = member.liveAliases(a) catch &.{}, .diversions = member.parseDiversions(a, dv) catch &.{} }};
    for (changes) |c| {
        const p = c.from orelse continue;
        if (!p.hasFiles() or !dpkg.validName(p.name) or !dpkg.validArch(p.arch) or !dpkg.validVersion(p.version)) continue;
        var set: std.StringHashMapUnmanaged(void) = .empty;
        readList(a, std.fmt.allocPrint(a, "{s}{s}.list", .{ info_dir, p.name }) catch continue, &set, &maps, p.name, null);
        readList(a, std.fmt.allocPrint(a, "{s}{s}:{s}.list", .{ info_dir, p.name, p.arch }) catch continue, &set, &maps, p.name, null);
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
    if (!c.isArray()) return null;
    var it = jsonread.Fields.of(c);
    while (it.next()) |x| {
        const s = Value.str(x.value) orelse continue;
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
