//! systemd units (phase 2 step 11, docs/rollback.md -> Units): snapshots
//! of the units' active state and of the unit file links (enablement) at
//! session start and end, and the unit plan of a rollback: which units to
//! stop before the file steps, and after them the daemon-reload, the
//! enablement, the starts and the restarts.
//!
//! A snapshot (`systemd-before.txt`, `systemd-after.txt` in the
//! transaction directory) is plain text:
//!
//!     hostgraph systemd snapshot 1
//!     unit NAME LOAD ACTIVE SUB          (systemctl list-units --all)
//!     link PATH<TAB>TARGET               (a symlink in a unit directory)
//!
//! Enablement is read from the links, not from `systemctl
//! list-unit-files` (0.3-0.6 s per call, PID 1 scans every unit
//! directory; docs/notes.md -> Units): `enable`, `disable`, `mask` and
//! `unmask` change exactly these links.
//!
//! D6: a change outside the session's tree (PID 1 started a unit, made a
//! link) is acted on only when the session's daemon clients named the
//! unit, or the session changed the unit's files; any other is reported.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const isDaemonClient = @import("../view/model.zig").isDaemonClient;
const isStartVerb = @import("../view/model.zig").isStartVerb;
const Value = @import("../view/jsonread.zig").Value;

pub const header = "hostgraph systemd snapshot 1";

/// Unit directories whose links are enablement (persistent and runtime).
pub const link_dirs = [_][]const u8{ "/etc/systemd/system", "/run/systemd/system" };

/// Directories with unit files and drop-ins (`daemon-reload` when the
/// rollback changes something there).
pub const unit_dirs = [_][]const u8{
    "/etc/systemd/system", "/run/systemd/system", "/usr/local/lib/systemd/system", "/usr/lib/systemd/system",
    "/lib/systemd/system",
    // `systemctl set-property` drop-ins (PID 1 writes them).
    "/etc/systemd/system.control", "/run/systemd/system.control",
};

/// A path where the unit snapshots see links (scanLinks): directly in a
/// link directory, or in its `*.wants`, `*.requires`, `*.upholds`
/// directories. A symlink there is enablement (or a mask, an alias): the
/// unit step rolls it back, not the file steps (phase 2 step 14).
pub fn isUnitLinkPath(p: []const u8) bool {
    for (link_dirs) |d| {
        if (!std.mem.startsWith(u8, p, d) or p.len <= d.len + 1 or p[d.len] != '/') continue;
        const rel = p[d.len + 1 ..];
        const slash = std.mem.findScalar(u8, rel, '/') orelse return true;
        const first = rel[0..slash];
        if (std.mem.findScalar(u8, rel[slash + 1 ..], '/') != null) return false;
        return std.mem.endsWith(u8, first, ".wants") or std.mem.endsWith(u8, first, ".requires") or std.mem.endsWith(u8, first, ".upholds");
    }
    return false;
}

/// Whether an `external` event is about a unit link: the unit part of a
/// report says what becomes of it, no list of changes outside the session.
/// `id`: the event's.
pub fn isUnitLink(path: ?[]const u8, id: ?Value) bool {
    return isUnitLinkPath(path orelse return false) and std.mem.eql(u8, Value.str((id orelse return false).get("kind")) orelse "", "symlink");
}

test isUnitLink {
    const link = Value{ .object = &.{.{ .key = "kind", .value = .{ .string = "symlink" } }} };
    const file = Value{ .object = &.{.{ .key = "kind", .value = .{ .string = "file" } }} };
    try std.testing.expect(isUnitLink("/etc/systemd/system/x.service", link));
    try std.testing.expect(!isUnitLink("/etc/systemd/system/x.service", file));
    try std.testing.expect(!isUnitLink("/etc/x", link));
    try std.testing.expect(!isUnitLink("/etc/systemd/system/x.service", null) and !isUnitLink(null, link));
}

test isUnitLinkPath {
    try std.testing.expect(isUnitLinkPath("/etc/systemd/system/multi-user.target.wants/x.service"));
    try std.testing.expect(isUnitLinkPath("/etc/systemd/system/x.service"));
    try std.testing.expect(!isUnitLinkPath("/etc/systemd/system/x.service.d/override.conf"));
    try std.testing.expect(!isUnitLinkPath("/etc/systemd/system.control/x.service.d/50-CPUWeight.conf"));
    try std.testing.expect(!isUnitLinkPath("/etc/systemd/system.conf"));
}

/// Unit types whose active state a rollback changes. Others (devices,
/// mounts, scopes, slices, targets) follow from these or from the host.
pub const acted_types = [_][]const u8{ ".service", ".socket", ".timer", ".path" };

pub const Unit = struct {
    name: []const u8,
    load: []const u8,
    active: []const u8,
    sub: []const u8,

    pub fn isFailed(u: Unit) bool {
        return std.mem.eql(u8, u.active, "failed");
    }

    /// Nothing of it runs and it is not on its way there or down
    /// (activating, deactivating).
    pub fn isDown(u: Unit) bool {
        return u.isFailed() or std.mem.eql(u8, u.active, "inactive");
    }

    pub fn isActive(u: Unit) bool {
        return std.mem.eql(u8, u.active, "active") or std.mem.eql(u8, u.active, "reloading") or
            std.mem.eql(u8, u.active, "activating") or std.mem.eql(u8, u.active, "refreshing");
    }
};

pub const Link = struct { path: []const u8, target: []const u8 };

pub const Snapshot = struct {
    units: []const Unit = &.{},
    links: []const Link = &.{},

    pub fn unit(s: Snapshot, name: []const u8) ?Unit {
        for (s.units) |u| if (std.mem.eql(u8, u.name, name)) return u;
        return null;
    }

    pub fn active(s: Snapshot, name: []const u8) bool {
        return if (s.unit(name)) |u| u.isActive() else false;
    }

    /// Running, not only on its way there (a job that has not ended).
    pub fn up(s: Snapshot, name: []const u8) bool {
        return s.active(name) and !std.mem.eql(u8, s.unit(name).?.active, "activating");
    }

    pub fn down(s: Snapshot, name: []const u8) bool {
        return if (s.unit(name)) |u| u.isDown() else true;
    }

    pub fn failed(s: Snapshot, name: []const u8) bool {
        return if (s.unit(name)) |u| u.isFailed() else false;
    }
};

pub fn actedType(name: []const u8) bool {
    for (acted_types) |t| if (std.mem.endsWith(u8, name, t) and name.len > t.len) return true;
    return false;
}

fn basename(p: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, p, '/')) |i| p[i + 1 ..] else p;
}

fn dirname(p: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, p, '/')) |i| (if (i == 0) "/" else p[0..i]) else "";
}

/// Whether PID 1 is systemd (sd_booted(3)).
pub fn booted() bool {
    var st: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, "/run/systemd/system", 0, &st) catch return false;
    return (st.mode & sys.S_IFMT) == sys.S_IFDIR;
}

// ------------------------------------------------------------ links

pub const LinkKind = enum { mask, enable, alias };

/// The unit a link's enablement belongs to: a mask (`U -> /dev/null`)
/// and a dependency link (`X.wants/U`) belong to their name, an alias or
/// a linked unit file (`A -> /lib/systemd/system/U`) to its target.
pub fn linkUnit(l: Link) struct { unit: []const u8, kind: LinkKind, runtime: bool } {
    const runtime = std.mem.startsWith(u8, l.path, "/run/");
    const name = basename(l.path);
    const dir = basename(dirname(l.path));
    const in_dep = std.mem.endsWith(u8, dir, ".wants") or std.mem.endsWith(u8, dir, ".requires") or std.mem.endsWith(u8, dir, ".upholds");
    if (in_dep) return .{ .unit = name, .kind = .enable, .runtime = runtime };
    if (std.mem.eql(u8, l.target, "/dev/null")) return .{ .unit = name, .kind = .mask, .runtime = runtime };
    const t = basename(l.target);
    return .{ .unit = if (t.len > 0) t else name, .kind = .alias, .runtime = runtime };
}

/// Template instance links (`getty@tty1.service`) belong to the template
/// for `systemctl enable` (it takes the instance name too).
fn sameUnit(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The units a session left: as in `left` (the snapshot at the end of
/// its command), but as in `after` (its end) for those that a process it
/// left running named after it (`late`), and those on their way to
/// another state then (a start it had asked for, not finished).
pub fn leftOf(a: std.mem.Allocator, left: Snapshot, after: Snapshot, late: *const std.StringHashMapUnmanaged(void)) !Snapshot {
    var units: std.ArrayList(Unit) = .empty;
    var moving: std.StringHashMapUnmanaged(void) = .empty;
    for (left.units) |u| {
        const mv = std.mem.eql(u8, u.active, "activating") or std.mem.eql(u8, u.active, "deactivating");
        if (mv) try moving.put(a, u.name, {});
        if (!mv and !late.contains(u.name)) try units.append(a, u);
    }
    for (after.units) |u| if (late.contains(u.name) or moving.contains(u.name)) try units.append(a, u);
    var links: std.ArrayList(Link) = .empty;
    for (left.links) |l| if (!late.contains(linkUnit(l).unit)) try links.append(a, l);
    for (after.links) |l| if (late.contains(linkUnit(l).unit)) try links.append(a, l);
    return .{ .units = units.items, .links = links.items };
}

/// `end` as earlier rollbacks to checkpoints left it (`cps`, their
/// snapshots, the newest rollback's first): a unit whose state, or whose
/// links, are now as at one of them, was put back there; the rest is as
/// the session left it.
pub fn putBack(a: std.mem.Allocator, end: Snapshot, cps: []const Snapshot, now: Snapshot) !Snapshot {
    var units: std.ArrayList(Unit) = .empty;
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (end.units) |u| try names.put(a, u.name, {});
    for (cps) |c| for (c.units) |u| try names.put(a, u.name, {});
    next: for (names.keys()) |n| {
        for (cps) |c| if (c.active(n) == now.active(n) and c.failed(n) == now.failed(n)) {
            if (c.unit(n)) |u| try units.append(a, u);
            continue :next;
        };
        if (end.unit(n)) |u| try units.append(a, u);
    }
    var links: std.ArrayList(Link) = .empty;
    var of: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (end.links) |l| try of.put(a, linkUnit(l).unit, {});
    for (cps) |c| for (c.links) |l| try of.put(a, linkUnit(l).unit, {});
    const none: std.StringHashMapUnmanaged(void) = .empty;
    for (of.keys()) |u| {
        const live = try linksOf(a, now, u, &none);
        const from = for (cps) |c| {
            const x = try linksOf(a, c, u, &none);
            if (sameLinks(x, live)) break x;
        } else try linksOf(a, end, u, &none);
        for (from) |l| try links.append(a, l);
    }
    return .{ .units = units.items, .links = links.items };
}

test putBack {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const on = Unit{ .name = "a.service", .load = "loaded", .active = "active", .sub = "x" };
    const b_on = Unit{ .name = "b.service", .load = "loaded", .active = "active", .sub = "x" };
    const w = "/etc/systemd/system/multi-user.target.wants/";
    const la = Link{ .path = w ++ "a.service", .target = "/x/a.service" };
    const lb = Link{ .path = w ++ "b.service", .target = "/x/b.service" };
    // The session started a and b and enabled both; put back to the
    // checkpoint (nothing on): a and b's link. b runs still, a is enabled.
    const e = try putBack(a, .{ .units = &.{ on, b_on }, .links = &.{ la, lb } }, &.{.{}}, .{ .units = &.{b_on}, .links = &.{la} });
    try t.expect(!e.active("a.service") and e.active("b.service"));
    try t.expectEqual(@as(usize, 1), e.links.len);
    try t.expectEqualStrings(la.path, e.links[0].path);
}

test leftOf {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = struct {
        fn f(n: []const u8, act: []const u8) Unit {
            return .{ .name = n, .load = "loaded", .active = act, .sub = "x" };
        }
    }.f;
    const wants = "/etc/systemd/system/multi-user.target.wants/";
    const l = Snapshot{ .units = &.{ u("a.service", "active"), u("b.service", "active"), u("c.service", "activating") } };
    const e = Snapshot{
        .units = &.{ u("a.service", "inactive"), u("b.service", "inactive"), u("c.service", "active"), u("d.service", "active") },
        .links = &.{ .{ .path = wants ++ "a.service", .target = "/x/a.service" }, .{ .path = wants ++ "b.service", .target = "/x/b.service" } },
    };
    var late: std.StringHashMapUnmanaged(void) = .empty;
    try late.put(a, "b.service", {});
    const s = try leftOf(a, l, e, &late);
    try t.expect(s.active("a.service") and !s.active("b.service") and s.active("c.service"));
    try t.expect(s.unit("d.service") == null);
    try t.expectEqual(@as(usize, 1), s.links.len);
    try t.expectEqualStrings(wants ++ "b.service", s.links[0].path);
}

// ------------------------------------------------------------ text

pub fn parse(a: std.mem.Allocator, text: []const u8) !Snapshot {
    if (!std.mem.startsWith(u8, text, header)) return error.BadSnapshot;
    var units: std.ArrayList(Unit) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    _ = it.next();
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "unit ")) {
            var f = std.mem.tokenizeScalar(u8, line[5..], ' ');
            const name = f.next() orelse continue;
            const load = f.next() orelse continue;
            const act = f.next() orelse continue;
            const sub = f.next() orelse continue;
            try units.append(a, .{ .name = name, .load = load, .active = act, .sub = sub });
        } else if (std.mem.startsWith(u8, line, "link ")) {
            const rest = line[5..];
            const tab = std.mem.findScalar(u8, rest, '\t') orelse continue;
            try links.append(a, .{ .path = rest[0..tab], .target = rest[tab + 1 ..] });
        }
    }
    return .{ .units = units.items, .links = links.items };
}

/// A unit line of `systemctl list-units --all --plain --no-legend --full`:
/// "NAME LOAD ACTIVE SUB DESCRIPTION...". Anything else (warnings) is not.
fn unitLine(line: []const u8) ?Unit {
    var f = std.mem.tokenizeScalar(u8, line, ' ');
    const name = f.next() orelse return null;
    const load = f.next() orelse return null;
    const act = f.next() orelse return null;
    const sub = f.next() orelse return null;
    if (std.mem.findScalar(u8, name, '.') == null) return null;
    for ([_][]const u8{ "loaded", "not-found", "bad-setting", "error", "masked", "merged", "stub" }) |l| {
        if (std.mem.eql(u8, load, l)) return .{ .name = name, .load = load, .active = act, .sub = sub };
    }
    return null;
}

pub fn write(a: std.mem.Allocator, s: Snapshot) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\n", .{header});
    for (s.units) |u| try out.print(a, "unit {s} {s} {s} {s}\n", .{ u.name, u.load, u.active, u.sub });
    for (s.links) |l| try out.print(a, "link {s}\t{s}\n", .{ l.path, l.target });
    return out.items;
}

// ------------------------------------------------------------ taking one

const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "SYSTEMD_COLORS=0", "SYSTEMD_PAGER=" };

pub fn systemctlPath() ?[*:0]const u8 {
    for ([_][*:0]const u8{ "/usr/bin/systemctl", "/bin/systemctl" }) |p| {
        var st: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, p, 0, &st)) |_| return p else |_| {}
    }
    return null;
}

/// Whether `jobs` (`list-jobs`: "ID UNIT TYPE STATE") has a start of `u`.
fn startQueued(jobs: []const u8, u: []const u8) bool {
    var it = std.mem.splitScalar(u8, jobs, '\n');
    while (it.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        _ = f.next();
        if (!std.mem.eql(u8, f.next() orelse continue, u)) continue;
        const job = f.next() orelse continue;
        return std.mem.eql(u8, job, "start") or std.mem.eql(u8, job, "restart");
    }
    return false;
}

/// The live state. Error when PID 1 is not systemd or systemctl fails
/// (the caller records that and goes on). A unit that is down with its start
/// queued is on its way up (jobs first: one that starts in between is active).
pub fn take(a: std.mem.Allocator) !Snapshot {
    if (!booted()) return error.NotSystemd;
    const sc = systemctlPath() orelse return error.NoSystemctl;
    var out: [2][]const u8 = undefined;
    for ([_][*:0]const u8{ "list-jobs", "list-units" }, &out) |what, *o| {
        const argv = [_:null]?[*:0]const u8{ sc, what, "--all", "--plain", "--no-legend", "--no-pager", "--full" };
        const r = try sys.runCaptureMax(a, &argv, &env, null, 8 << 20, 20_000);
        if (r.status != 0 or r.timed_out) return error.SystemctlFailed;
        o.* = r.out;
    }
    var units: std.ArrayList(Unit) = .empty;
    var it = std.mem.splitScalar(u8, out[1], '\n');
    while (it.next()) |line| if (unitLine(line)) |u| {
        try units.append(a, u);
        if (u.isDown() and startQueued(out[0], u.name)) units.items[units.items.len - 1].active = "activating";
    };
    var links: std.ArrayList(Link) = .empty;
    for (link_dirs) |d| try scanLinks(a, d, true, &links);
    return .{ .units = units.items, .links = links.items };
}

/// The enablement links only, read from disk (no call to PID 1: the
/// early part of a boot-time rollback).
pub fn takeLinks(a: std.mem.Allocator) !Snapshot {
    var links: std.ArrayList(Link) = .empty;
    for (link_dirs) |d| try scanLinks(a, d, true, &links);
    return .{ .links = links.items };
}

/// Symlinks in `dir` and, at the top, in its `*.wants`, `*.requires` and
/// `*.upholds` directories. Names with a tab or newline are skipped (the
/// format is line based; systemd never makes them).
fn scanLinks(a: std.mem.Allocator, dir: []const u8, top: bool, out: *std.ArrayList(Link)) !void {
    const dz = try a.dupeSentinel(u8, dir, 0);
    const fd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(fd);
    const buf = try a.alloc(u8, 32 << 10);
    var di = sys.DirIter{ .buf = buf, .fd = fd };
    var names: std.ArrayList(struct { name: []const u8, kind: u8 }) = .empty;
    while (di.next() catch null) |e| try names.append(a, .{ .name = try a.dupe(u8, e.name), .kind = e.kind });
    std.mem.sort(@TypeOf(names.items[0]), names.items, {}, struct {
        fn lt(_: void, x: @TypeOf(names.items[0]), y: @TypeOf(names.items[0])) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    for (names.items) |e| {
        if (std.mem.findAny(u8, e.name, "\t\n") != null) continue;
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.name });
        const DT_DIR = 4;
        const DT_LNK = 10;
        if (e.kind == DT_LNK) {
            var tb: [4096]u8 = undefined;
            const pz = try a.dupeSentinel(u8, p, 0);
            const t = sys.readlinkat(sys.AT_FDCWD, pz, &tb) catch continue;
            if (std.mem.findAny(u8, t, "\t\n") != null) continue;
            try out.append(a, .{ .path = p, .target = try a.dupe(u8, t) });
        } else if (e.kind == DT_DIR and top) {
            if (std.mem.endsWith(u8, e.name, ".wants") or std.mem.endsWith(u8, e.name, ".requires") or std.mem.endsWith(u8, e.name, ".upholds"))
                try scanLinks(a, p, false, out);
        }
    }
}

/// Take a snapshot and save it as `name` in the transaction directory
/// `dirfd`, synced (the start snapshot must be durable before the session
/// changes anything). Returns null, or why there is none.
pub fn save(gpa: std.mem.Allocator, dirfd: sys.fd_t, name: [*:0]const u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = take(a) catch |e| return switch (e) {
        error.NotSystemd => "PID 1 is not systemd",
        error.NoSystemctl => "no systemctl",
        else => "systemctl list-units failed",
    };
    const text = write(a, s) catch return "out of memory";
    // Through a temp name: a supervisor killed while it writes (an
    // unattended rollback's bound, B) or a crash never leaves half a
    // snapshot under its name (the end state rollback trusts).
    const tmp = std.fmt.allocPrintSentinel(a, ".{s}.{d}.tmp", .{ std.mem.span(name), sys.getpid() }, 0) catch return "out of memory";
    {
        const fd = sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return "cannot write the snapshot";
        defer sys.close(fd);
        sys.writeAll(fd, text) catch return "cannot write the snapshot";
        sys.fsync(fd) catch return "cannot sync the snapshot";
    }
    sys.renameat(dirfd, tmp, dirfd, name) catch return "cannot write the snapshot";
    sys.fsync(dirfd) catch return "cannot sync the snapshot";
    return null;
}

// ------------------------------------------------------------ plan

pub const Kind = enum { stop, mask, unmask, enable, disable, start, restart, reset_failed };

pub const Action = struct {
    kind: Kind,
    unit: []const u8,
    /// Shown with the unit: why it is done.
    reason: []const u8,
    /// `--runtime` (links in /run).
    runtime: bool = false,
    /// stop: also after a reboot (the unit's file goes: the unit did not
    /// exist before the session, so it cannot have been active then).
    any_boot: bool = false,
    /// reset_failed: then started (active in the state rolled back to).
    start: bool = false,
    /// enable/disable/mask/unmask: the unit's links the snapshot before
    /// the session had and the session left (both minus links the file
    /// steps put back): the action runs only while the live links are the
    /// session's, and is verified against `want`.
    want: []const Link = &.{},
    had: []const Link = &.{},
};

/// A unit change the rollback does not act on (D6, or changed after the
/// session), reported.
pub const Left = struct { unit: []const u8, what: []const u8, why: []const u8 };
pub const not_named = "the session did not name it";
pub const up_again = "active again now: left as it is";

pub const Inputs = struct {
    before: Snapshot,
    /// The session's end; null: it crashed (judged from the live state).
    end: ?Snapshot,
    /// Units the session's daemon clients named (`systemctl start x`).
    named: *const std.StringHashMapUnmanaged(void),
    /// Units whose unit file or drop-in the rollback changes, and those it
    /// leaves without a unit file (rb.zig, hasFile).
    files: *const std.StringHashMapUnmanaged(void),
    removed: *const std.StringHashMapUnmanaged(void),
    /// Link paths the file steps put back (the session made them itself).
    covered: *const std.StringHashMapUnmanaged(void),
    /// Whether the rollback changes anything in a unit directory or
    /// /etc/systemd/*.conf (`daemon-reload` after the files).
    reload: bool,
    /// The host has not rebooted since the session: active states are
    /// comparable.
    same_boot: bool,
    /// The base is a checkpoint (`--to`), not the state before the session.
    checkpoint: bool = false,
    /// The state the newest finished rollback of the session left, whatever
    /// its target (its `systemd-after.txt`): a unit it put back that differs now was
    /// changed after it, and is left as it is.
    prev: ?Snapshot = null,
    /// For rollback.sh: also an instance started after it was written (`P@*.service`).
    script: bool = false,
};

pub const Plan = struct {
    /// Before the file steps; what starts others first.
    stop: []const Action = &.{},
    /// Also before the file steps: `systemctl disable` needs the unit file
    /// on systemd 255, and the file steps may remove it (a unit the
    /// session installed and enabled; docs/notes.md -> Units).
    disable: []const Action = &.{},
    reload: bool = false,
    /// After the file steps and the reload, in order.
    enablement: []const Action = &.{},
    /// After the enablement (a masked unit cannot start): units the session
    /// named or whose unit file goes, not failed in the state rolled back
    /// to; each is reset only if failed when its turn comes, in any boot.
    reset_failed: []const Action = &.{},
    start: []const Action = &.{},
    /// Candidates for a restart are decided live (`affected`).
    left: []const Left = &.{},
    /// Active-state changes not acted on because the host rebooted.
    after_reboot: bool = false,

    pub fn empty(p: Plan) bool {
        return p.stop.len == 0 and p.disable.len == 0 and !p.reload and p.enablement.len == 0 and p.start.len == 0 and p.reset_failed.len == 0;
    }
};

/// The template of an instance (`P@.TYPE` of `P@I.TYPE`), null for others.
pub fn templateOf(b: []u8, u: []const u8) ?[]const u8 {
    const at = (std.mem.findScalar(u8, u, '@') orelse return null) + 1;
    const dot = std.mem.findScalarLast(u8, u, '.') orelse return null;
    return if (dot > at) std.fmt.bufPrint(b, "{s}{s}", .{ u[0..at], u[dot..] }) catch null else null;
}

/// Which files are a unit's: its own and its template's (`files`: unitOfPath).
pub fn owns(files: *const std.StringHashMapUnmanaged(void), u: []const u8) bool {
    var b: [512]u8 = undefined;
    return files.contains(u) or files.contains(templateOf(&b, u) orelse return false);
}

/// Is `P@I.service` a connection: `P.socket`, unless `sockets` says that it
/// takes none (rb.zig, askSockets). The rollback may run over it.
pub fn connectionOf(sockets: *const std.StringHashMapUnmanaged(bool), u: []const u8) ?[]const u8 {
    var b: [512]u8 = undefined;
    const e = sockets.getEntry(socketOf(&b, u) orelse return null) orelse return null;
    return if (e.value_ptr.*) e.key_ptr.* else null;
}

pub fn socketOf(b: []u8, u: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, u, ".service")) return null;
    return std.fmt.bufPrint(b, "{s}.socket", .{u[0 .. std.mem.findScalar(u8, u, '@') orelse return null]}) catch null;
}

/// Sockets, timers and paths are stopped before the services they start.
fn stopsFirst(_: void, x: Action, y: Action) bool {
    return !std.mem.endsWith(u8, x.unit, ".service") and std.mem.endsWith(u8, y.unit, ".service");
}

fn attributed(in: Inputs, u: []const u8) bool {
    return in.named.contains(u) or in.files.contains(u);
}

pub fn linksOf(a: std.mem.Allocator, s: Snapshot, u: []const u8, covered: *const std.StringHashMapUnmanaged(void)) ![]const Link {
    var out: std.ArrayList(Link) = .empty;
    for (s.links) |l| {
        if (covered.contains(l.path)) continue;
        if (sameUnit(linkUnit(l).unit, u)) try out.append(a, l);
    }
    return out.items;
}

pub fn sameLinks(x: []const Link, y: []const Link) bool {
    if (x.len != y.len) return false;
    outer: for (x) |l| {
        for (y) |m| if (std.mem.eql(u8, l.path, m.path) and std.mem.eql(u8, l.target, m.target)) continue :outer;
        return false;
    }
    return true;
}

fn hasKind(ls: []const Link, k: LinkKind) bool {
    for (ls) |l| if (linkUnit(l).kind == k) return true;
    return false;
}

fn anyRuntime(ls: []const Link) bool {
    for (ls) |l| if (linkUnit(l).runtime) return true;
    return false;
}

/// The unit plan. `now` is the live state at the rollback's start.
pub fn plan(a: std.mem.Allocator, in: Inputs, now: Snapshot) !Plan {
    var p = Plan{ .reload = in.reload };
    const end = in.end orelse now;
    var stop: std.ArrayList(Action) = .empty;
    var start: std.ArrayList(Action) = .empty;
    var en: std.ArrayList(Action) = .empty;
    var left: std.ArrayList(Left) = .empty;

    // Units by name over before, end and now.
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_]Snapshot{ in.before, end, now }) |s| for (s.units) |u| try names.put(a, u.name, {});
    var rm = in.removed.keyIterator();
    while (rm.next()) |k| try names.put(a, k.*, {});

    for (names.keys()) |u| {
        if (!actedType(u)) continue;
        const b = in.before.active(u);
        const e = end.active(u);
        const n = now.active(u);
        const gone = in.removed.contains(u);
        // Inactive before, failed or stopping at the end: the session
        // started it (it did not stay up); something may start it again.
        const ef = !b and !e and (end.failed(u) or !end.down(u));
        if (b == e and !ef and !gone) continue;
        // Its unit file goes: stopped in any boot (it may have started it from
        // the session's links); its state is asked at its turn. No template runs.
        if (gone) {
            const tpl = std.mem.indexOf(u8, u, "@.");
            const name = if (tpl) |i| try std.fmt.allocPrint(a, "{s}@*{s}", .{ u[0..i], u[i + 1 ..] }) else u;
            if (tpl == null or in.script) try stop.append(a, .{ .kind = .stop, .unit = name, .reason = "its unit file goes", .any_boot = true });
            continue;
        }
        if (!in.same_boot) {
            if (b != e) p.after_reboot = true;
            continue;
        }
        // Stops are planned whatever the live state: each is checked when
        // it runs, and again after the files (something may start it).
        // An earlier rollback had it as wanted: changed after that one.
        if (in.prev) |pv| if (pv.active(u) == b and n != b and !now.failed(u)) {
            try left.append(a, .{ .unit = u, .what = if (n) "started after an earlier rollback of the session" else "stopped after an earlier rollback of the session", .why = "left as it is" });
            continue;
        };
        if (!attributed(in, u)) {
            if (ef) continue;
            try left.append(a, .{ .unit = u, .what = if (e) "started during the session" else "stopped during the session", .why = not_named });
            continue;
        }
        if (!b and (e or ef)) {
            try stop.append(a, .{ .kind = .stop, .unit = u, .reason = "started by the session" });
        } else if (b and !e) {
            if (n) {
                try left.append(a, .{ .unit = u, .what = "stopped by the session", .why = up_again });
            } else try start.append(a, .{ .kind = .start, .unit = u, .reason = if (in.checkpoint) "active at the checkpoint" else "active before the session" });
        }
    }

    // Enablement: links PID 1 made or removed for the session's systemctl.
    var lunits: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_]Snapshot{ in.before, end }) |s| for (s.links) |l| {
        if (in.covered.contains(l.path)) continue;
        try lunits.put(a, linkUnit(l).unit, {});
    };
    for (lunits.keys()) |u| {
        const had = try linksOf(a, in.before, u, in.covered);
        const got = try linksOf(a, end, u, in.covered);
        if (sameLinks(had, got)) continue;
        if (!attributed(in, u)) {
            try left.append(a, .{ .unit = u, .what = "enablement changed during the session", .why = not_named });
            continue;
        }
        const live = try linksOf(a, now, u, in.covered);
        if (sameLinks(live, had)) continue; // already back
        if (in.prev) |pv| if (sameLinks(try linksOf(a, pv, u, in.covered), had)) {
            try left.append(a, .{ .unit = u, .what = "enablement", .why = "changed after an earlier rollback of the session: left as it is" });
            continue;
        };
        if (!sameLinks(live, got)) {
            try left.append(a, .{ .unit = u, .what = "enablement", .why = "changed after the session: left as it is" });
            continue;
        }
        const rt = anyRuntime(had) or anyRuntime(got);
        const mask_b = hasKind(had, .mask);
        const mask_e = hasKind(got, .mask);
        if (mask_e and !mask_b) try en.append(a, .{ .kind = .unmask, .unit = u, .reason = "masked by the session", .runtime = rt, .want = had, .had = got });
        if (mask_b and !mask_e) {
            try en.append(a, .{ .kind = .mask, .unit = u, .reason = "unmasked by the session", .runtime = rt, .want = had, .had = got });
            continue;
        }
        const on_b = hasKind(had, .enable) or hasKind(had, .alias);
        const on_e = hasKind(got, .enable) or hasKind(got, .alias);
        if (on_b and !on_e) {
            try en.append(a, .{ .kind = .enable, .unit = u, .reason = "disabled by the session", .runtime = rt, .want = had, .had = got });
        } else if (!on_b and on_e) {
            try en.append(a, .{ .kind = .disable, .unit = u, .reason = "enabled by the session", .runtime = rt, .want = had, .had = got });
        } else if (on_b and on_e) {
            try en.append(a, .{ .kind = .enable, .unit = u, .reason = "its links changed in the session", .runtime = rt, .want = had, .had = got });
        }
        // The last action of a unit carries the full expectation.
        if (en.items.len > 0 and std.mem.eql(u8, en.items[en.items.len - 1].unit, u)) {
            en.items[en.items.len - 1].want = had;
            en.items[en.items.len - 1].had = got;
        }
    }
    // Failed units: judged by what they ran with, not by when they failed.
    // A file that goes leaves its unit `not-found failed`; those only a
    // restored file affects are found live (rb.zig, restartCandidates).
    var nit = in.named.keyIterator();
    while (nit.next()) |k| try names.put(a, k.*, {});
    var rf: std.ArrayList(Action) = .empty;
    for (names.keys()) |u| {
        const gone = in.removed.contains(u);
        if (!actedType(u) or std.mem.indexOf(u8, u, "@.") != null or in.before.failed(u) or !(gone or in.named.contains(u))) continue;
        try rf.append(a, .{
            .kind = .reset_failed,
            .unit = u,
            .reason = if (end.failed(u)) "failed during the session" else if (gone) "its unit file goes" else "named by the session, failed after it",
            // (Down at the end, in this boot: `start` has it.)
            .start = !gone and in.before.active(u) and (end.active(u) or !in.same_boot),
        });
    }
    p.reset_failed = rf.items;
    std.mem.sort(Action, stop.items, {}, stopsFirst);
    p.stop = stop.items;
    p.start = start.items;
    var dis: std.ArrayList(Action) = .empty;
    var rest: std.ArrayList(Action) = .empty;
    for (en.items) |x| try (if (x.kind == .disable) &dis else &rest).append(a, x);
    p.disable = dis.items;
    p.enablement = rest.items;
    p.left = left.items;
    return p;
}

/// The units a path belongs to: a unit file or a drop-in in a unit
/// directory (`/etc/systemd/system/x.service`, `.../x.service.d/y.conf`),
/// or a dependency link (`.../multi-user.target.wants/x.service`).
pub fn unitOfPath(p: []const u8) ?[]const u8 {
    for (unit_dirs) |d| {
        if (!std.mem.startsWith(u8, p, d) or p.len <= d.len + 1 or p[d.len] != '/') continue;
        const rel = p[d.len + 1 ..];
        const slash = std.mem.findScalar(u8, rel, '/');
        const first = rel[0 .. slash orelse rel.len];
        if (slash == null) return if (std.mem.findScalar(u8, first, '.') != null) first else null;
        if (std.mem.endsWith(u8, first, ".d")) return first[0 .. first.len - 2];
        const rest = rel[slash.? + 1 ..];
        if (std.mem.findScalar(u8, rest, '/') == null and (std.mem.endsWith(u8, first, ".wants") or std.mem.endsWith(u8, first, ".requires") or std.mem.endsWith(u8, first, ".upholds")))
            return rest;
        return null;
    }
    return null;
}

/// Whether a change at `p` needs a `daemon-reload`: unit directories and
/// systemd's own configuration (`/etc/systemd/*.conf`, `*.conf.d`).
pub fn needsReload(p: []const u8) bool {
    for (unit_dirs) |d| if (std.mem.startsWith(u8, p, d) and p.len > d.len and p[d.len] == '/') return true;
    if (std.mem.startsWith(u8, p, "/etc/systemd/") and std.mem.findScalar(u8, p["/etc/systemd/".len..], '/') == null and std.mem.endsWith(u8, p, ".conf")) return true;
    if (std.mem.startsWith(u8, p, "/etc/systemd/") and std.mem.indexOf(u8, p, ".conf.d/") != null) return true;
    return false;
}

/// Units a daemon client's argv names: `systemctl [opts] VERB UNIT...`
/// (also through deb-systemd-invoke and service(8), which run systemctl),
/// as typed (`meant` says which units these are). A name without a type is
/// a service; a path is its file's name (a mount point's: no unit here); a
/// pattern gets no type, and counts only with a verb that acts.
pub fn namedUnits(a: std.mem.Allocator, argv: []const []const u8, out: *std.StringHashMapUnmanaged(void)) !void {
    if (argv.len < 2) return;
    if (!std.mem.eql(u8, basename(argv[0]), "systemctl")) return;
    var verb_seen = false;
    for (argv[1..]) |x| {
        if (x.len == 0 or x[0] == '-') continue;
        if (!verb_seen) {
            verb_seen = true;
            continue;
        }
        const n = basename(x);
        var typed = isPattern(n);
        if (typed and !isDaemonClient(argv)) continue;
        for ([_][]const u8{ ".service", ".socket", ".timer", ".path", ".target", ".mount", ".automount", ".swap", ".slice", ".scope", ".device" }) |t| {
            if (std.mem.endsWith(u8, n, t)) typed = true;
        }
        if (typed or n.len == x.len) try out.put(a, if (typed) n else try std.fmt.allocPrint(a, "{s}.service", .{n}), {});
    }
}

pub const Names = std.StringHashMapUnmanaged(void);

fn isPattern(w: []const u8) bool {
    return std.mem.findAny(u8, w, "*?[") != null;
}

/// fnmatch(3) as systemctl uses it.
fn matches(p: []const u8, s: []const u8) bool {
    if (p.len == 0) return s.len == 0;
    if (p[0] == '*') return matches(p[1..], s) or s.len > 0 and matches(p, s[1..]);
    if (s.len == 0) return false;
    if (p[0] == '[') if (std.mem.findScalarPos(u8, p, 2, ']')) |end| {
        const not = p[1] == '!' or p[1] == '^';
        var i: usize = 1 + @as(usize, @intFromBool(not));
        var hit = false;
        while (i < end) : (i += 1) {
            const lo = p[i];
            if (i + 2 < end and p[i + 1] == '-') i += 2;
            hit = hit or lo <= s[0] and s[0] <= p[i];
        }
        return hit != not and matches(p[end + 1 ..], s[1..]);
    };
    return (p[0] == '?' or p[0] == s[0]) and matches(p[1..], s[1..]);
}

fn inUnitDir(p: []const u8) bool {
    for (unit_dirs) |d| if (std.mem.eql(u8, dirname(p), d)) return true;
    return false;
}

/// The unit that link `l` makes `w` a second name of, if it does: it lies
/// directly in a unit directory, and so does its target, under another
/// name. A template's link holds for each instance.
fn aliasOf(a: std.mem.Allocator, l: Link, w: []const u8) ?[]const u8 {
    var b: [512]u8 = undefined;
    const tpl = templateOf(&b, w);
    if (!std.mem.eql(u8, basename(l.path), w) and !std.mem.eql(u8, basename(l.path), tpl orelse w)) return null;
    const to = std.fs.path.resolveAlloc(a, &.{ dirname(l.path), l.target }) catch return null;
    if (!inUnitDir(l.path) or !inUnitDir(to)) return null;
    var u = basename(to);
    if (tpl != null) if (std.mem.indexOf(u8, u, "@.")) |i| {
        u = std.mem.concat(a, u8, &.{ u[0..i], w[std.mem.findScalar(u8, w, '@').?..] }) catch return null;
    };
    return if (std.mem.eql(u8, u, w)) null else u;
}

/// What the first unit directory that has `w` (or else its template) says.
fn onDisk(a: std.mem.Allocator, w: []const u8) union(enum) { absent, own, alias: []const u8 } {
    var b: [512]u8 = undefined;
    var lb: [4096]u8 = undefined;
    for ([_][]const u8{ w, templateOf(&b, w) orelse w }) |n| for (unit_dirs) |d| {
        const p = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ d, n }, 0) catch return .own;
        const t = sys.readlinkat(sys.AT_FDCWD, p, &lb) catch if (sys.last_errno == sys.ENOENT) continue else return .own;
        return if (aliasOf(a, .{ .path = p, .target = t }, w)) |u| .{ .alias = u } else .own;
    };
    return .absent;
}

/// Is `w` only a second name? `link`: what was there, if the disk has nothing.
pub fn isAlias(a: std.mem.Allocator, w: []const u8, link: ?Link) bool {
    const d = onDisk(a, w);
    return d == .alias or d == .absent and link != null and aliasOf(a, link.?, w) != null;
}

/// The units that typed names mean, asked only here: a pattern is every unit
/// of `snaps` that it matches; an alias is its unit, in its own place, by the
/// link on disk now and by those of `snaps` (what a plan puts back among them).
/// The other way, a name that a link gives to one of these units is a unit of
/// its own if `snaps` have one of that name (dbus.service, dbus-broker enabled).
pub fn meant(a: std.mem.Allocator, words: *const Names, snaps: []const Snapshot) !Names {
    var out: Names = .empty;
    var it = words.keyIterator();
    while (it.next()) |w| if (isPattern(w.*)) {
        for (snaps) |s| for (s.units) |u| if (matches(w.*, u.name)) try out.put(a, u.name, {});
    } else try unitsOf(a, w.*, snaps, &out, 0);
    for (snaps) |s| for (s.links) |l| if (aliasOf(a, l, basename(l.path))) |u| if (out.contains(u)) for (snaps) |x|
        if (x.unit(basename(l.path))) |d| if (!std.mem.eql(u8, d.load, "not-found")) try out.put(a, d.name, {});
    return out;
}

fn unitsOf(a: std.mem.Allocator, w: []const u8, snaps: []const Snapshot, out: *Names, depth: u8) !void {
    var of: Names = .empty;
    const d = onDisk(a, w);
    if (d == .alias) try of.put(a, d.alias, {});
    for (snaps) |s| for (s.links) |l| if (aliasOf(a, l, w)) |u| try of.put(a, u, {});
    if (of.count() == 0 or depth == 8) return out.put(a, w, {});
    var it = of.keyIterator();
    while (it.next()) |u| try unitsOf(a, u.*, snaps, out, depth + 1);
}

/// Units a daemon client starts or restarts: `systemctl start`, the
/// restart verbs, `enable --now` (namedUnits for the rest). What such a
/// unit does after the client returns may still be the session's (capture,
/// rule (b) of a new entry in a directory the session created).
pub fn startedUnits(a: std.mem.Allocator, argv: []const []const u8, out: *std.StringHashMapUnmanaged(void)) !void {
    if (argv.len < 2 or !std.mem.eql(u8, basename(argv[0]), "systemctl")) return;
    var verb: []const u8 = "";
    var now = false;
    for (argv[1..]) |x| {
        if (std.mem.eql(u8, x, "--now")) now = true;
        if (verb.len == 0 and x.len > 0 and x[0] != '-') verb = x;
    }
    // Not a reload: the unit ran before, and what it writes is its own.
    var yes = isStartVerb(verb) and !std.mem.eql(u8, verb, "reload");
    if (now and (std.mem.eql(u8, verb, "enable") or std.mem.eql(u8, verb, "reenable"))) yes = true;
    if (yes) try namedUnits(a, argv, out);
}

/// The unit file of `unit` as a package ships it: the paths to look for in
/// dpkg's file lists (`/usr/lib` and `/lib`, merged /usr or not).
pub fn packagedUnitPaths(a: std.mem.Allocator, unit: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "/usr/lib/systemd/system", "/lib/systemd/system" }) |d|
        try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ d, unit }));
    return out.items;
}

// ------------------------------------------------------------ tests

const T = std.testing;

test "parse and write round trip" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = Snapshot{
        .units = &.{.{ .name = "x.service", .load = "loaded", .active = "active", .sub = "running" }},
        .links = &.{.{ .path = "/etc/systemd/system/multi-user.target.wants/x.service", .target = "/usr/lib/systemd/system/x.service" }},
    };
    const t = try write(a, s);
    const p = try parse(a, t);
    try T.expectEqual(@as(usize, 1), p.units.len);
    try T.expectEqualStrings("running", p.units[0].sub);
    try T.expectEqualStrings("/usr/lib/systemd/system/x.service", p.links[0].target);
}

test "unit lines" {
    try T.expect(unitLine("ssh.service    loaded    active   running   OpenBSD Secure Shell server") != null);
    try T.expect(unitLine("boot.automount   not-found inactive dead      boot.automount") != null);
    try T.expect(unitLine("Warning: something") == null);
    try T.expect(unitLine("") == null);
}

test startQueued {
    const jobs = " 12 a.service start waiting\n123 b.service stop waiting\n124 c.service restart waiting\nNo jobs running.\n";
    for ([_][]const u8{ "a.service", "b.service", "c.service", "d.service", "jobs" }, [_]bool{ true, false, true, false, false }) |u, w|
        try T.expectEqual(w, startQueued(jobs, u));
}

test "link units" {
    const w = linkUnit(.{ .path = "/etc/systemd/system/multi-user.target.wants/x.service", .target = "/usr/lib/systemd/system/x.service" });
    try T.expectEqualStrings("x.service", w.unit);
    try T.expect(w.kind == .enable and !w.runtime);
    const m = linkUnit(.{ .path = "/etc/systemd/system/y.service", .target = "/dev/null" });
    try T.expect(m.kind == .mask);
    const al = linkUnit(.{ .path = "/etc/systemd/system/sshd.service", .target = "/usr/lib/systemd/system/ssh.service" });
    try T.expectEqualStrings("ssh.service", al.unit);
    try T.expect(al.kind == .alias);
    try T.expect(linkUnit(.{ .path = "/run/systemd/system/z.service", .target = "/dev/null" }).runtime);
}

test "unit of a path, reload" {
    try T.expectEqualStrings("x.service", unitOfPath("/etc/systemd/system/x.service").?);
    try T.expectEqualStrings("x.service", unitOfPath("/etc/systemd/system/x.service.d/override.conf").?);
    try T.expectEqualStrings("x.service", unitOfPath("/etc/systemd/system/multi-user.target.wants/x.service").?);
    try T.expectEqualStrings("x.service", unitOfPath("/usr/lib/systemd/system/x.service").?);
    try T.expect(unitOfPath("/etc/systemd/system.conf") == null);
    try T.expect(unitOfPath("/etc/nginx/nginx.conf") == null);
    try T.expect(needsReload("/etc/systemd/system/x.service"));
    try T.expect(needsReload("/etc/systemd/system.conf"));
    try T.expect(needsReload("/etc/systemd/journald.conf.d/x.conf"));
    try T.expect(!needsReload("/etc/systemd/network/x.network"));
    try T.expect(!needsReload("/etc/nginx/nginx.conf"));
}

test "named units" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: std.StringHashMapUnmanaged(void) = .empty;
    try namedUnits(a, &.{ "/usr/bin/systemctl", "--no-block", "restart", "nginx", "x.socket" }, &m);
    try namedUnits(a, &.{ "systemctl", "--system", "daemon-reload" }, &m);
    try T.expect(m.contains("nginx.service") and m.contains("x.socket"));
    try T.expectEqual(@as(usize, 2), m.count());
}

test "named units: a path, a pattern" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: Names = .empty;
    try namedUnits(a, &.{ "systemctl", "enable", "--now", "/root/x.service", "./y.timer" }, &m);
    try namedUnits(a, &.{ "systemctl", "stop", "/srv/data", "php*", "foo.bar" }, &m);
    try namedUnits(a, &.{ "systemctl", "list-units", "ssh*" }, &m); // only reads
    for ([_][]const u8{ "x.service", "y.timer", "php*", "foo.bar.service" }) |w| try T.expect(m.contains(w));
    try T.expectEqual(@as(usize, 4), m.count());
}

test matches {
    for ([_][2][]const u8{ .{ "php*", "php8.3-fpm.service" }, .{ "*", "x" }, .{ "a?.s*e", "a1.service" }, .{ "[a-c]x", "bx" }, .{ "[!a]x", "bx" }, .{ "[]a]x", "]x" } }) |x| try T.expect(matches(x[0], x[1]));
    for ([_][2][]const u8{ .{ "php*", "xphp" }, .{ "a?", "a" }, .{ "[!a-c]x", "bx" }, .{ "[ab", "a" }, .{ "", "a" } }) |x| try T.expect(!matches(x[0], x[1]));
}

test "meant: an alias is its unit, in its place; a pattern the units it matches" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = "/etc/systemd/system/";
    const s = Snapshot{
        .units = &.{ .{ .name = "hgt-p1.service", .load = "loaded", .active = "active", .sub = "x" }, .{ .name = "hgt-p2.socket", .load = "loaded", .active = "active", .sub = "x" } },
        .links = &.{
            .{ .path = e ++ "hgt-a.service", .target = "/usr/lib/systemd/system/hgt-u.service" },
            .{ .path = e ++ "hgt-aa.service", .target = "hgt-a.service" }, // relative, of an alias
            .{ .path = "/usr/lib/systemd/system/hgt-y@.service", .target = "hgt-x@.service" },
            .{ .path = e ++ "hgt-l.service", .target = "/root/hgt-l.service" }, // a linked unit file
            .{ .path = e ++ "hgt-m.service", .target = "/dev/null" },
            .{ .path = e ++ "x.wants/hgt-w.service", .target = "../hgt-u.service" },
            .{ .path = e ++ "hgt-c.service", .target = "hgt-d.service" }, // two names, at two times
            .{ .path = e ++ "hgt-d.service", .target = "hgt-c.service" },
        },
    };
    for ([_][2][]const u8{
        .{ "hgt-a.service", "hgt-u.service" },     .{ "hgt-aa.service", "hgt-u.service" }, .{ "hgt-y@1.service", "hgt-x@1.service" },
        .{ "hgt-l.service", "hgt-l.service" },     .{ "hgt-m.service", "hgt-m.service" },  .{ "hgt-w.service", "hgt-w.service" },
        .{ "hgt-x@1.service", "hgt-x@1.service" }, .{ "hgt-c.service", "hgt-c.service" },
    }) |x| {
        var w: Names = .empty;
        try w.put(a, x[0], {});
        const m = try meant(a, &w, &.{s});
        try T.expect(m.count() == 1 and m.contains(x[1]));
    }
    var w: Names = .empty;
    try w.put(a, "hgt-p*", {});
    try T.expectEqual(@as(usize, 2), (try meant(a, &w, &.{ s, s })).count());
}

test "meant: a name that a link gives to a unit is a unit of its own if it was one" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = "/etc/systemd/system/";
    // hgt-b enabled with Alias=hgt-d, hgt-n and hgt-z: hgt-d ran before, hgt-n
    // was only referred to, hgt-z never was one.
    const before = Snapshot{ .units = &.{ .{ .name = "hgt-d.service", .load = "loaded", .active = "active", .sub = "x" }, .{ .name = "hgt-n.service", .load = "not-found", .active = "inactive", .sub = "x" } } };
    const after = Snapshot{
        .units = &.{.{ .name = "hgt-b.service", .load = "loaded", .active = "active", .sub = "x" }},
        .links = &.{
            .{ .path = e ++ "hgt-d.service", .target = "/usr/lib/systemd/system/hgt-b.service" },
            .{ .path = e ++ "hgt-n.service", .target = "/usr/lib/systemd/system/hgt-b.service" },
            .{ .path = e ++ "hgt-z.service", .target = "/usr/lib/systemd/system/hgt-b.service" },
        },
    };
    for ([_][]const u8{ "hgt-b.service", "hgt-d.service", "hgt-z.service" }) |x| {
        var w: Names = .empty;
        try w.put(a, x, {});
        const m = try meant(a, &w, &.{ before, after });
        try T.expect(m.count() == 2 and m.contains("hgt-b.service") and m.contains("hgt-d.service"));
    }
    var w: Names = .empty;
    try w.put(a, "hgt-other.service", {});
    try T.expectEqual(@as(usize, 1), (try meant(a, &w, &.{ before, after })).count());
}

test "up: a job that has not ended is not" {
    const s = Snapshot{ .units = &.{ .{ .name = "a", .load = "loaded", .active = "active", .sub = "exited" }, .{ .name = "b", .load = "loaded", .active = "activating", .sub = "start" } } };
    try T.expect(s.up("a") and !s.up("b") and s.active("b") and !s.up("c"));
}

test "started units" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: std.StringHashMapUnmanaged(void) = .empty;
    try startedUnits(a, &.{ "systemctl", "--quiet", "--system", "start", "nginx.service" }, &m);
    try startedUnits(a, &.{ "systemctl", "restart", "x" }, &m);
    try startedUnits(a, &.{ "systemctl", "enable", "--now", "y.socket" }, &m);
    try startedUnits(a, &.{ "systemctl", "enable", "z" }, &m);
    try startedUnits(a, &.{ "systemctl", "stop", "w" }, &m);
    try startedUnits(a, &.{ "systemctl", "reload", "r" }, &m);
    try startedUnits(a, &.{ "systemctl", "is-active", "v" }, &m);
    try T.expect(m.contains("nginx.service") and m.contains("x.service") and m.contains("y.socket"));
    try T.expectEqual(@as(usize, 3), m.count());
}

fn set(a: std.mem.Allocator, xs: []const []const u8) !std.StringHashMapUnmanaged(void) {
    var m: std.StringHashMapUnmanaged(void) = .empty;
    for (xs) |x| try m.put(a, x, {});
    return m;
}

test "plan: stop what the session started, start what it stopped, D6" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = struct {
        fn mk(n: []const u8, act: []const u8) Unit {
            return .{ .name = n, .load = "loaded", .active = act, .sub = "x" };
        }
    };
    const before = Snapshot{ .units = &.{ u.mk("a.service", "inactive"), u.mk("b.service", "active"), u.mk("c.service", "inactive"), u.mk("d.service", "inactive") } };
    const end = Snapshot{ .units = &.{ u.mk("a.service", "active"), u.mk("b.service", "inactive"), u.mk("c.service", "active"), u.mk("d.service", "active"), u.mk("new.service", "active") } };
    const named = try set(a, &.{ "a.service", "b.service" });
    const files = try set(a, &.{});
    const removed = try set(a, &.{"new.service"});
    const covered = try set(a, &.{});
    const in = Inputs{ .before = before, .end = end, .named = &named, .files = &files, .removed = &removed, .covered = &covered, .reload = true, .same_boot = true };
    const p = try plan(a, in, end);
    try T.expectEqual(@as(usize, 2), p.stop.len); // a (started), new (file goes)
    try T.expectEqual(@as(usize, 1), p.start.len);
    try T.expectEqualStrings("b.service", p.start[0].unit);
    try T.expectEqual(@as(usize, 2), p.left.len); // c, d: not by the session
    const p2 = try plan(a, .{ .before = before, .end = end, .named = &named, .files = &files, .removed = &removed, .covered = &covered, .reload = false, .same_boot = false }, end);
    // After a reboot: only the unit whose file goes is stopped.
    try T.expect(p2.stop.len == 1 and p2.start.len == 0 and p2.after_reboot);
    try T.expectEqualStrings("new.service", p2.stop[0].unit);
    try T.expect(p2.stop[0].any_boot);
    // Inactive before, failed at the end: started by the session, it did
    // not stay up (stopped again if it is active after the files); not named: no
    // report.
    const end3 = Snapshot{ .units = &.{ u.mk("a.service", "failed"), u.mk("c.service", "failed") } };
    const p3 = try plan(a, .{ .before = before, .end = end3, .named = &named, .files = &files, .removed = &files, .covered = &covered, .reload = false, .same_boot = true }, end3);
    try T.expectEqual(@as(usize, 1), p3.stop.len);
    try T.expectEqualStrings("a.service", p3.stop[0].unit);
    try T.expectEqual(@as(usize, 1), p3.start.len); // b
    try T.expectEqual(@as(usize, 0), p3.left.len);
}

test "templates, whose files, connections" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: [512]u8 = undefined;
    try T.expectEqualStrings("x@.service", templateOf(&b, "x@1.service").?);
    try T.expectEqualStrings("x@.socket", templateOf(&b, "x@a@b.c.socket").?);
    for ([_][]const u8{ "x.service", "x@.service", "x@" }) |u| try T.expect(templateOf(&b, u) == null);
    const files = try set(a, &.{ "x@.service", "y.service" });
    for ([_][]const u8{ "x@.service", "x@1.service", "y.service" }) |u| try T.expect(owns(&files, u));
    for ([_][]const u8{ "x@1.socket", "x.service", "y@1.service" }) |u| try T.expect(!owns(&files, u));
    var socks: std.StringHashMapUnmanaged(bool) = .empty;
    try socks.put(a, "c.socket", true);
    try socks.put(a, "systemd-journald.socket", false);
    for ([_][]const u8{ "c@7-1:2.service", "c@.service" }) |u| try T.expectEqualStrings("c.socket", connectionOf(&socks, u).?);
    for ([_][]const u8{ "c.service", "c@1.timer", "d@1.service", "systemd-journald@ns.service" }) |u| try T.expect(connectionOf(&socks, u) == null);
}

test "plan: an instance whose template goes, and only what is down is left" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = struct {
        fn mk(n: []const u8, act: []const u8) Unit {
            return .{ .name = n, .load = "loaded", .active = act, .sub = "x" };
        }
    };
    const none = try set(a, &.{});
    // (c@7 is a connection: not among them.)
    const removed = try set(a, &.{ "x@.service", "x@1.service", "x@2.service", "x@3.service", "one.service", "off.service", "off.socket" });
    const now = Snapshot{ .units = &.{ u.mk("x@1.service", "active"), u.mk("x@2.service", "deactivating"), u.mk("x@3.service", "failed"), u.mk("y@1.service", "active"), u.mk("c@7.service", "active"), u.mk("one.service", "activating"), u.mk("off.service", "inactive") } };
    const sock = Snapshot{ .units = &.{u.mk("c.socket", "active")} };
    for ([_]bool{ true, false }) |same| {
        const p = try plan(a, .{ .before = .{}, .end = sock, .named = &none, .files = &none, .removed = &removed, .covered = &none, .reload = true, .same_boot = same }, now);
        var got: std.StringHashMapUnmanaged(void) = .empty;
        for (p.stop) |s| {
            try T.expect(s.any_boot);
            try got.put(a, s.unit, {});
        }
        for ([_][]const u8{ "x@1.service", "x@2.service", "one.service" }) |n| try T.expect(got.contains(n));
        for ([_][]const u8{ "y@1.service", "c@7.service", "x@.service", "c@.service" }) |n| try T.expect(!got.contains(n));
        // Each stop is planned and checked live, in the same boot too; what
        // starts others comes first.
        try T.expectEqual(@as(usize, 6), got.count());
        try T.expectEqualStrings("off.socket", p.stop[0].unit);
        // rollback.sh: instances started after it was written, too.
        const q = try plan(a, .{ .before = .{}, .end = sock, .named = &none, .files = &none, .removed = &removed, .covered = &none, .reload = true, .same_boot = same, .script = true }, now);
        try T.expectEqual(@as(usize, 7), q.stop.len);
        var all: usize = 0;
        for (q.stop) |s| if (std.mem.eql(u8, s.unit, "x@*.service")) {
            all += 1;
        };
        try T.expectEqual(@as(usize, 1), all);
    }
}

test "plan: reset the failed state of what the session named or whose file goes" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = struct {
        fn mk(n: []const u8, act: []const u8) Unit {
            return .{ .name = n, .load = "loaded", .active = act, .sub = "x" };
        }
    };
    // a: named, failed at the end; b: named, failed before too; c: failed
    // at the end, not named; d: named, fine at the end (failed later), and
    // up: the same, active before; new: its unit file goes; old: failed
    // before, its file goes; gone: active before, failed at the end.
    const before = Snapshot{ .units = &.{ u.mk("a.service", "inactive"), u.mk("b.service", "failed"), u.mk("c.service", "inactive"), u.mk("d.service", "inactive"), u.mk("up.service", "active"), u.mk("gone.service", "active"), u.mk("old.service", "failed") } };
    const end = Snapshot{ .units = &.{ u.mk("a.service", "failed"), u.mk("b.service", "failed"), u.mk("c.service", "failed"), u.mk("d.service", "active"), u.mk("up.service", "active"), u.mk("gone.service", "failed"), u.mk("new.service", "active") } };
    const now = Snapshot{ .units = &.{ u.mk("a.service", "failed"), u.mk("b.service", "failed"), u.mk("c.service", "failed"), u.mk("d.service", "failed"), u.mk("up.service", "failed"), u.mk("gone.service", "failed"), u.mk("new.service", "failed") } };
    const named = try set(a, &.{ "a.service", "b.service", "d.service", "up.service", "gone.service", "unloaded.timer" });
    const files = try set(a, &.{});
    const removed = try set(a, &.{ "new.service", "old.service" });
    const covered = try set(a, &.{});
    const in = Inputs{ .before = before, .end = end, .named = &named, .files = &files, .removed = &removed, .covered = &covered, .reload = true, .same_boot = true };
    const p = try plan(a, in, now);
    var got: std.ArrayList(u8) = .empty;
    for (p.reset_failed) |x| {
        try T.expect(x.kind == .reset_failed);
        try got.print(a, "{s}{s} ", .{ x.unit, if (x.start) "+start" else "" });
    }
    // (gone's start is in `start`: down at the end, in this boot.)
    const all = "a.service d.service up.service+start gone.service new.service unloaded.timer ";
    try T.expectEqualStrings(all, got.items);
    try T.expectEqualStrings("failed during the session", p.reset_failed[0].reason);
    try T.expectEqualStrings("named by the session, failed after it", p.reset_failed[2].reason);
    try T.expectEqual(@as(usize, 1), p.start.len);
    try T.expectEqualStrings("gone.service", p.start[0].unit);
    // Another boot: the same, and no other start.
    var in3 = in;
    in3.same_boot = false;
    const p3 = try plan(a, in3, now);
    got.clearRetainingCapacity();
    for (p3.reset_failed) |x| try got.print(a, "{s}{s} ", .{ x.unit, if (x.start) "+start" else "" });
    try T.expectEqualStrings("a.service d.service up.service+start gone.service+start new.service unloaded.timer ", got.items);
    try T.expectEqual(@as(usize, 0), p3.start.len);
    // Failed after an earlier rollback put it back: not somebody's stop.
    var in4 = in;
    in4.prev = before;
    try T.expectEqual(@as(usize, 1), (try plan(a, in4, now)).start.len);
}

test "plan: enablement from links" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wl = Link{ .path = "/etc/systemd/system/multi-user.target.wants/x.service", .target = "/usr/lib/systemd/system/x.service" };
    const ml = Link{ .path = "/etc/systemd/system/y.service", .target = "/dev/null" };
    const zl = Link{ .path = "/etc/systemd/system/multi-user.target.wants/z.service", .target = "/usr/lib/systemd/system/z.service" };
    const before = Snapshot{ .links = &.{zl} };
    const end = Snapshot{ .links = &.{ wl, ml } };
    const named = try set(a, &.{ "x.service", "y.service", "z.service" });
    const e0 = try set(a, &.{});
    const in = Inputs{ .before = before, .end = end, .named = &named, .files = &e0, .removed = &e0, .covered = &e0, .reload = false, .same_boot = true };
    const p = try plan(a, in, end);
    try T.expectEqual(@as(usize, 2), p.enablement.len);
    try T.expectEqual(@as(usize, 1), p.disable.len);
    try T.expectEqualStrings("x.service", p.disable[0].unit);
    for (p.enablement) |x| {
        if (std.mem.eql(u8, x.unit, "x.service")) try T.expect(x.kind == .disable);
        if (std.mem.eql(u8, x.unit, "y.service")) try T.expect(x.kind == .unmask);
        if (std.mem.eql(u8, x.unit, "z.service")) try T.expect(x.kind == .enable);
    }
    // Links the file steps put back are not PID 1's: nothing to do.
    const cov = try set(a, &.{ wl.path, ml.path, zl.path });
    const q = try plan(a, .{ .before = before, .end = end, .named = &named, .files = &e0, .removed = &e0, .covered = &cov, .reload = false, .same_boot = true }, end);
    try T.expectEqual(@as(usize, 0), q.enablement.len + q.disable.len);
    // Changed again after the session: left.
    const r = try plan(a, in, before);
    try T.expectEqual(@as(usize, 0), r.enablement.len + r.disable.len);
}
