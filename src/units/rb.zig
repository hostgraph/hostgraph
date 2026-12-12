//! Units in a rollback (docs/rollback.md -> Units): the unit plan from the
//! transaction's snapshots (src/units/systemd.zig) and its actions around
//! the file steps, in this order:
//!
//!   1. stop units the session started, or whose unit file goes;
//!   (network state: step 13; the file steps; the package reinstall)
//!   4. `daemon-reload` when the rollback changed unit files or systemd's
//!      configuration;
//!   5. enablement back (`systemctl enable|disable|mask|unmask`) for what
//!      PID 1 did for the session's systemctl;
//!   6. start units that were active before the session;
//!   7. restart active services the rollback affected (unit file or
//!      drop-in, a file of their package, a path in ExecStart*,
//!      EnvironmentFile or *Directory=).
//!
//! Every action is conditional on the live state, so a rerun does what is
//! left. `--no-units` skips 1, 5, 6 and 7 and lists them. When the host
//! rebooted since the session, active states are not compared (the
//! snapshots are of another boot): only the enablement goes back, and a
//! unit whose enablement went back is started or stopped to match.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const systemd = @import("systemd.zig");
const model = @import("../rollback/model.zig");
const planmod = @import("../rollback/plan.zig");
const exec = @import("../rollback/exec.zig");
const script = @import("../rollback/script.zig");
const view = @import("../cmd/view.zig");
const pathclass = @import("../pathclass.zig");
const json = @import("../events/json.zig");
const Value = @import("../view/jsonread.zig").Value;

pub const Opts = struct {
    no_units: bool = false,
    /// For rollback.sh: plan against the session's end, not the live state
    /// (the script checks the live state itself).
    against_end: bool = false,
    /// The newest earlier finished rollback of the same range (its
    /// transaction directory): units it put back and that changed since
    /// are left as they are.
    prev_dir: ?[]const u8 = null,
    /// The scripts written at one session end share one `systemctl show`.
    show_cache: ?*ShowCache = null,
    /// `recover --boot`: early in boot, before sysinit.target. Nothing
    /// may wait for a job there (`--no-block`), and no restart (the
    /// services start later, from the restored files).
    at_boot: bool = false,
};

pub const ShowCache = struct {
    a: std.mem.Allocator,
    out: ?[]const u8 = null,
};

pub const Outcome = enum { done, failed, not_needed, skipped, listed };

pub const Result = struct {
    verb: []const u8,
    unit: []const u8,
    reason: []const u8,
    outcome: Outcome,
    detail: []const u8 = "",
};

pub const Prep = struct {
    a: std.mem.Allocator,
    o: Opts,
    sc: ?[*:0]const u8 = null,
    /// Why the unit plan is empty (no snapshots, not systemd); "" if not.
    why_not: []const u8 = "",
    plan: systemd.Plan = .{},
    same_boot: bool = true,
    covered: std.StringHashMapUnmanaged(void) = .empty,
    /// Units whose unit file or drop-in the rollback changes.
    files: std.StringHashMapUnmanaged(void) = .empty,
    results: std.ArrayList(Result) = .empty,
    started: std.StringHashMapUnmanaged(void) = .empty,
    ok: bool = true,
    /// The state the rollback goes back to (before the session, or the
    /// checkpoint's).
    base: ?systemd.Snapshot = null,
    at_checkpoint: bool = false,
    /// The snapshot the plan was judged against (the session's end for
    /// rollback.sh, else live).
    now: ?systemd.Snapshot = null,
    /// Packages the rollback reinstalled from a kept .deb (name, arch):
    /// their maintainer scripts may start units.
    reinstalled: std.ArrayList([2][]const u8) = .empty,

    pub fn noteReinstalled(pp: *Prep, name: []const u8, arch: []const u8) void {
        pp.reinstalled.append(pp.a, .{ name, arch }) catch {};
    }

    fn add(pp: *Prep, r: Result) void {
        pp.results.append(pp.a, r) catch {};
        if (r.outcome == .failed) pp.ok = false;
    }
};

fn readSnap(a: std.mem.Allocator, txdir: []const u8, name: []const u8) ?systemd.Snapshot {
    const p = std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, name }) catch return null;
    const t = view.readAll(a, p, 64 << 20) catch return null;
    return systemd.parse(a, t) catch null;
}

fn currentBoot(buf: []u8) []const u8 {
    return std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", buf) catch "", "\n");
}

/// The unit plan of rollback plan `p` of `m` (transaction dir `txdir`).
pub fn prepare(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, txdir: []const u8, o: Opts) Prep {
    var pp = Prep{ .a = a, .o = o };
    var removed: std.StringHashMapUnmanaged(void) = .empty;
    var reload = false;
    for (p.steps) |s| {
        for ([_]?[]const u8{ s.path, s.from }) |maybe| {
            const path = maybe orelse continue;
            if (systemd.needsReload(path)) reload = true;
            if (systemd.unitOfPath(path)) |u| pp.files.put(a, u, {}) catch {};
            pp.covered.put(a, path, {}) catch {};
        }
        if (s.kind == .remove) if (topUnitFile(s.path)) |u| removed.put(a, u, {}) catch {};
    }
    pp.plan.reload = reload;
    var bb: [64]u8 = undefined;
    const sess_boot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
    pp.same_boot = sess_boot.len > 0 and std.mem.eql(u8, sess_boot, currentBoot(&bb));
    if (!systemd.booted()) {
        pp.why_not = "PID 1 is not systemd";
        return pp;
    }
    pp.sc = systemd.systemctlPath() orelse {
        pp.why_not = "no systemctl";
        return pp;
    };
    const cp = script.checkpointOf(m);
    const bname = if (cp) |c| std.fmt.allocPrint(a, "systemd-cp-{d}.txt", .{c.n}) catch "" else "systemd-before.txt";
    const before = readSnap(a, txdir, bname) orelse {
        pp.why_not = "no unit snapshot in the transaction (taken from phase 2 step 11 on)";
        return pp;
    };
    pp.base = before;
    pp.at_checkpoint = cp != null;
    // The session's end; after an earlier rollback to a checkpoint, the
    // state it left is not in a snapshot here: judged from the live one.
    const end: ?systemd.Snapshot = if (m.range.until != null) null else readSnap(a, txdir, "systemd-after.txt");
    var named: std.StringHashMapUnmanaged(void) = .empty;
    for (m.systemctl.items) |argv| systemd.namedUnits(a, argv, &named) catch {};
    // rollback.sh is written against the session's end (the script checks
    // the live state itself): no live snapshot then.
    const now = (if (o.against_end) end else null) orelse systemd.take(a) catch {
        pp.why_not = "systemctl list-units failed";
        return pp;
    };
    if (o.against_end) pp.now = now;
    pp.plan = systemd.plan(a, .{
        .before = before,
        .end = end,
        .named = &named,
        .files = &pp.files,
        .removed = &removed,
        .covered = &pp.covered,
        .reload = reload,
        .same_boot = pp.same_boot,
        .checkpoint = cp != null,
        .prev = if (o.prev_dir) |d| readSnap(a, d, "systemd-after.txt") else null,
    }, now) catch {
        pp.why_not = "out of memory";
        return pp;
    };
    return pp;
}

/// A unit file directly in a unit directory (not a link in `*.wants`).
fn topUnitFile(p: []const u8) ?[]const u8 {
    for (systemd.unit_dirs) |d| {
        if (!std.mem.startsWith(u8, p, d) or p.len <= d.len + 1 or p[d.len] != '/') continue;
        const rel = p[d.len + 1 ..];
        if (std.mem.findScalar(u8, rel, '/') != null) return null;
        if (!systemd.actedType(rel)) return null;
        return rel;
    }
    return null;
}

// ------------------------------------------------------------ text

fn verbWord(k: systemd.Kind) []const u8 {
    return @tagName(k);
}

/// Lines for the header and the dry run: what the unit plan will do.
pub fn planText(pp: *const Prep, txt: *std.ArrayList(u8), dry: bool) void {
    const a = pp.a;
    if (pp.why_not.len > 0) {
        if (pp.sc != null) txt.print(a, "  units: not rolled back: {s}\n", .{pp.why_not}) catch {};
        if (pp.plan.reload) txt.appendSlice(a, "  units: daemon-reload after the files (unit files change)\n") catch {};
        return;
    }
    const pre = if (pp.o.no_units) "  units (not done: --no-units): " else "  units: ";
    groupLine(txt, a, pre, "stop", pp.plan.stop);
    for (pp.plan.disable) |x| txt.print(a, "{s}disable{s} {s} ({s})\n", .{ pre, if (x.runtime) " --runtime" else "", x.unit, x.reason }) catch {};
    if (pp.plan.reload) txt.print(a, "  units: daemon-reload after the files (unit files change)\n", .{}) catch {};
    for (pp.plan.enablement) |x| txt.print(a, "{s}{s}{s} {s} ({s})\n", .{ pre, verbWord(x.kind), if (x.runtime) " --runtime" else "", x.unit, x.reason }) catch {};
    groupLine(txt, a, pre, "start", pp.plan.start);
    if (dry and !pp.o.no_units and !pp.o.at_boot) txt.appendSlice(a, "  units: restart active services the restored files affect (decided after the files)\n") catch {};
    for (pp.plan.left) |l| txt.print(a, "  units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
    if (pp.plan.after_reboot) txt.appendSlice(a, "  units: the host rebooted since the session: active states are not compared; units follow the enablement put back\n") catch {};
}

/// "  units: stop a.service, b.service (started by the session)", one
/// line per reason.
fn groupLine(txt: *std.ArrayList(u8), a: std.mem.Allocator, pre: []const u8, verb: []const u8, xs: []const systemd.Action) void {
    var reasons: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty;
    for (xs) |x| {
        const g = reasons.getOrPut(a, x.reason) catch continue;
        if (!g.found_existing) g.value_ptr.* = .empty;
        if (g.value_ptr.items.len > 0) g.value_ptr.appendSlice(a, ", ") catch {};
        g.value_ptr.appendSlice(a, x.unit) catch {};
    }
    var it = reasons.iterator();
    while (it.next()) |e| txt.print(a, "{s}{s} {s} ({s})\n", .{ pre, verb, e.value_ptr.items, e.key_ptr.* }) catch {};
}

/// The report after the rollback.
pub fn resultText(pp: *const Prep, txt: *std.ArrayList(u8)) void {
    const a = pp.a;
    for (pp.results.items) |r| switch (r.outcome) {
        .done => if (r.unit.len == 0)
            txt.print(a, "units: {s} ({s})\n", .{ pastTense(r.verb), r.reason }) catch {}
        else
            txt.print(a, "units: {s} {s} ({s})\n", .{ pastTense(r.verb), r.unit, r.reason }) catch {},
        .failed => txt.print(a, "units: {s} {s} failed: {s}\n", .{ r.verb, r.unit, r.detail }) catch {},
        .skipped => txt.print(a, "units: {s} {s} not done: {s}\n", .{ r.verb, r.unit, r.detail }) catch {},
        .listed => txt.print(a, "units: not done (--no-units): {s} {s} ({s})\n", .{ r.verb, r.unit, r.reason }) catch {},
        .not_needed => {},
    };
    for (pp.plan.left) |l| txt.print(a, "units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
    if (pp.plan.after_reboot) txt.appendSlice(a, "units: the host rebooted since the session: active states were not compared\n") catch {};
}

fn pastTense(v: []const u8) []const u8 {
    const m = [_][2][]const u8{
        .{ "stop", "stopped" },     .{ "start", "started" },   .{ "restart", "restarted" }, .{ "enable", "enabled" },
        .{ "disable", "disabled" }, .{ "mask", "masked" },     .{ "unmask", "unmasked" },   .{ "daemon-reload", "daemon-reload done" },
    };
    for (m) |x| if (std.mem.eql(u8, x[0], v)) return x[1];
    return v;
}

pub fn writeJson(pp: *const Prep, w: *json.W) !void {
    try w.beginObject();
    if (pp.why_not.len > 0) try w.fieldStr("not_handled", pp.why_not);
    try w.fieldBool("same_boot", pp.same_boot);
    try w.key("actions");
    try w.beginArray();
    for (pp.results.items) |r| {
        try w.beginObject();
        try w.fieldStr("action", r.verb);
        try w.fieldStr("unit", r.unit);
        try w.fieldStr("reason", r.reason);
        try w.fieldStr("outcome", @tagName(r.outcome));
        if (r.detail.len > 0) try w.fieldStr("detail", r.detail);
        try w.endObject();
    }
    try w.endArray();
    try w.key("left");
    try w.beginArray();
    for (pp.plan.left) |l| {
        try w.beginObject();
        try w.fieldStr("unit", l.unit);
        try w.fieldStr("what", l.what);
        try w.fieldStr("why", l.why);
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
}

// ------------------------------------------------------------ actions

const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "SYSTEMD_COLORS=0", "SYSTEMD_PAGER=" };

const Ran = struct { ok: bool, out: []const u8 };

/// Run systemctl ARGS (logged first, synced: a rollback of this rollback
/// knows the units it acted on).
fn systemctl(pp: *Prep, lg: ?*exec.Log, args: []const []const u8, log: bool) Ran {
    const a = pp.a;
    const sc = pp.sc orelse return .{ .ok = false, .out = "no systemctl" };
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, std.mem.span(sc)) catch return .{ .ok = false, .out = "out of memory" };
    argv.appendSlice(a, args) catch return .{ .ok = false, .out = "out of memory" };
    if (log) if (lg) |l| l.command(std.mem.span(sc), argv.items) catch return .{ .ok = false, .out = "cannot write the rollback's log" };
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return .{ .ok = false, .out = "out of memory" };
    for (argv.items, 0..) |x, i| z[i] = (a.dupeSentinel(u8, x, 0) catch return .{ .ok = false, .out = "out of memory" }).ptr;
    const ob = a.alloc(u8, 1 << 20) catch return .{ .ok = false, .out = "out of memory" };
    const r = sys.runCapture(z, &env, null, ob, 120_000) catch return .{ .ok = false, .out = "systemctl could not be started" };
    const t = std.mem.trim(u8, r.out, "\n ");
    const last = if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| t[i + 1 ..] else t;
    return .{ .ok = r.status == 0 and !r.timed_out, .out = if (r.timed_out) "timed out" else last };
}

fn isActive(pp: *Prep, unit: []const u8) bool {
    const r = systemctl(pp, null, &.{ "is-active", "--quiet", unit }, false);
    return r.ok;
}

fn liveLinks(pp: *Prep, unit: []const u8) []const systemd.Link {
    const now = systemd.take(pp.a) catch return &.{};
    var out: std.ArrayList(systemd.Link) = .empty;
    for (now.links) |l| {
        if (pp.covered.contains(l.path)) continue;
        if (std.mem.eql(u8, systemd.linkUnit(l).unit, unit)) out.append(pp.a, l) catch {};
    }
    return out.items;
}

fn sameLinks(x: []const systemd.Link, y: []const systemd.Link) bool {
    if (x.len != y.len) return false;
    outer: for (x) |l| {
        for (y) |m| if (std.mem.eql(u8, l.path, m.path) and std.mem.eql(u8, l.target, m.target)) continue :outer;
        return false;
    }
    return true;
}

/// Whether a unit action is left to do now (a rerun with every file step
/// done goes on for these): a stop of an active unit, a start of an
/// inactive one, an enablement the live links still need.
pub fn pending(pp: *Prep) bool {
    if (pp.why_not.len > 0 or pp.o.no_units) return false;
    if (pp.plan.disable.len > 0 or pp.plan.enablement.len > 0) return true;
    if (pp.same_boot) {
        for (pp.plan.stop) |x| if (isActive(pp, x.unit)) return true;
        for (pp.plan.start) |x| if (!isActive(pp, x.unit)) return true;
    }
    return false;
}

/// Step 1, before the file steps (with the disables: see Plan.disable).
pub fn stopPhase(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.why_not.len > 0) return;
    defer for (pp.plan.disable) |x| enablement(pp, lg, x);
    for (pp.plan.stop) |x| {
        if (pp.o.no_units) {
            pp.add(.{ .verb = "stop", .unit = x.unit, .reason = x.reason, .outcome = .listed });
            continue;
        }
        if (!isActive(pp, x.unit)) {
            pp.add(.{ .verb = "stop", .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
            continue;
        }
        const r = if (pp.o.at_boot) systemctl(pp, lg, &.{ "stop", "--no-block", x.unit }, true) else systemctl(pp, lg, &.{ "stop", x.unit }, true);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = x.reason, .outcome = if (r.ok) .done else .failed, .detail = r.out });
    }
}

/// Steps 4-7, after the file steps (and the package reinstall). `p`, `st`:
/// the file plan and its outcome (which paths went back).
pub fn afterPhase(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    if (pp.sc == null and pp.plan.reload) {
        // Not systemd: nothing to reload.
        return;
    }
    if (pp.plan.reload or pp.plan.enablement.len > 0 or pp.plan.disable.len > 0) {
        const r = systemctl(pp, lg, &.{"daemon-reload"}, false);
        pp.add(.{ .verb = "daemon-reload", .unit = "", .reason = "unit files changed", .outcome = if (r.ok) .done else .failed, .detail = r.out });
    }
    if (pp.why_not.len > 0) return;
    // A unit stopped before the files that runs again (a reinstall's
    // maintainer script started it).
    if (!pp.o.no_units) for (pp.plan.stop) |x| {
        if (!isActive(pp, x.unit)) continue;
        const r = if (pp.o.at_boot) systemctl(pp, lg, &.{ "stop", "--no-block", x.unit }, true) else systemctl(pp, lg, &.{ "stop", x.unit }, true);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = "active again after the files", .outcome = if (r.ok) .done else .failed, .detail = r.out });
    };
    if (!pp.o.no_units) reinstallStarted(pp, lg);
    for (pp.plan.enablement) |x| enablement(pp, lg, x);
    for (pp.plan.start) |x| {
        if (pp.o.no_units) {
            pp.add(.{ .verb = "start", .unit = x.unit, .reason = x.reason, .outcome = .listed });
            continue;
        }
        if (isActive(pp, x.unit)) {
            pp.add(.{ .verb = "start", .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
            continue;
        }
        const r = systemctl(pp, lg, &.{ "start", x.unit }, true);
        pp.started.put(pp.a, x.unit, {}) catch {};
        pp.add(.{ .verb = "start", .unit = x.unit, .reason = x.reason, .outcome = if (r.ok) .done else .failed, .detail = r.out });
    }
    if (!pp.o.at_boot) restarts(pp, lg, p, st, acted);
}

fn enablement(pp: *Prep, lg: ?*exec.Log, x: systemd.Action) void {
    const verb = @tagName(x.kind);
    if (pp.o.no_units) {
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .listed });
        return;
    }
    const live = liveLinks(pp, x.unit);
    if (sameLinks(live, x.want) and x.kind != .unmask) {
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
        return;
    }
    var args: std.ArrayList([]const u8) = .empty;
    args.append(pp.a, verb) catch return;
    if (x.runtime) args.append(pp.a, "--runtime") catch return;
    args.append(pp.a, x.unit) catch return;
    const r = systemctl(pp, lg, args.items, true);
    if (!r.ok) {
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .failed, .detail = r.out });
        return;
    }
    pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .done });
    if (pp.same_boot) return;
    // Another boot: the unit follows the enablement put back.
    const on = x.kind == .enable or (x.kind == .unmask and x.want.len > 0);
    const off = x.kind == .disable or x.kind == .mask;
    const active = isActive(pp, x.unit);
    // At boot a unit the session enabled may have a start job queued by
    // the boot transaction (computed from the links then) while it is
    // still inactive: the stop cancels it.
    if (off and (active or pp.o.at_boot)) {
        const s = if (pp.o.at_boot) systemctl(pp, lg, &.{ "stop", "--no-block", x.unit }, true) else systemctl(pp, lg, &.{ "stop", x.unit }, true);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = "its enablement went back", .outcome = if (s.ok) .done else .failed, .detail = s.out });
    } else if (on and !active) {
        const s = if (pp.o.at_boot) systemctl(pp, lg, &.{ "start", "--no-block", x.unit }, true) else systemctl(pp, lg, &.{ "start", x.unit }, true);
        pp.started.put(pp.a, x.unit, {}) catch {};
        pp.add(.{ .verb = "start", .unit = x.unit, .reason = "its enablement went back", .outcome = if (s.ok) .done else .failed, .detail = s.out });
    }
}

/// Units of a reinstalled package that its maintainer scripts started,
/// inactive in the state the rollback goes back to: stopped.
fn reinstallStarted(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.reinstalled.items.len == 0 or !pp.same_boot) return;
    const base = pp.base orelse return;
    const a = pp.a;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (pp.plan.stop) |x| seen.put(a, x.unit, {}) catch {};
    for (pp.reinstalled.items) |pk| {
        for ([_][]const u8{
            std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}.list", .{pk[0]}) catch continue,
            std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}:{s}.list", .{ pk[0], pk[1] }) catch continue,
        }) |lp| {
            const text = view.readAll(a, lp, 256 << 20) catch continue;
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| {
                const u = topUnitFile(line) orelse continue;
                if (seen.contains(u) or pp.started.contains(u) or base.active(u)) continue;
                seen.put(a, u, {}) catch {};
                if (!isActive(pp, u)) continue;
                const r = if (pp.o.at_boot) systemctl(pp, lg, &.{ "stop", "--no-block", u }, true) else systemctl(pp, lg, &.{ "stop", u }, true);
                pp.add(.{ .verb = "stop", .unit = u, .reason = if (pp.at_checkpoint) "started by the reinstall, inactive at the checkpoint" else "started by the reinstall, inactive before the session", .outcome = if (r.ok) .done else .failed, .detail = r.out });
            }
        }
    }
}

// ------------------------------------------------------------ restarts

const dir_props = [_]struct { prop: []const u8, root: []const u8 }{
    .{ .prop = "StateDirectory", .root = "/var/lib" },
    .{ .prop = "CacheDirectory", .root = "/var/cache" },
    .{ .prop = "LogsDirectory", .root = "/var/log" },
    .{ .prop = "ConfigurationDirectory", .root = "/etc" },
    .{ .prop = "RuntimeDirectory", .root = "/run" },
};
const path_props = [_][]const u8{ "ExecStart", "ExecStartPre", "ExecStartPost", "ExecReload", "EnvironmentFiles", "WorkingDirectory", "RootDirectory" };

fn under(p: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or dir[0] != '/') return false;
    return std.mem.eql(u8, p, dir) or (std.mem.startsWith(u8, p, dir) and p.len > dir.len and (p[dir.len] == '/' or std.mem.endsWith(u8, dir, "/")));
}

/// A value's absolute paths: "{ path=/usr/sbin/x ; argv[]=/usr/sbin/x -k ; ...}",
/// "/etc/default/x (ignore_errors=yes)", "-/srv/app".
fn pathsIn(a: std.mem.Allocator, v: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " ;{}");
    while (it.next()) |tok0| {
        var tok = tok0;
        if (std.mem.startsWith(u8, tok, "path=")) tok = tok[5..];
        if (std.mem.startsWith(u8, tok, "argv[]=")) tok = tok[7..];
        while (tok.len > 0 and (tok[0] == '-' or tok[0] == '!' or tok[0] == '@' or tok[0] == ':' or tok[0] == '+')) tok = tok[1..];
        if (tok.len > 1 and tok[0] == '/') out.append(a, tok) catch {};
    }
    return out.items;
}

/// Why an active service is affected by the restored paths, or null.
fn affected(a: std.mem.Allocator, props: *const std.StringHashMapUnmanaged([]const u8), restored: *const std.StringHashMapUnmanaged(void), pkg_files: *const std.StringHashMapUnmanaged([]const u8)) ?[]const u8 {
    if (props.get("FragmentPath")) |f| {
        if (restored.contains(f)) return std.fmt.allocPrint(a, "{s} put back", .{f}) catch "its unit file was put back";
        if (pkg_files.get(f)) |why| return why;
    }
    if (props.get("DropInPaths")) |d| for (pathsIn(a, d)) |x| if (restored.contains(x)) return std.fmt.allocPrint(a, "{s} put back", .{x}) catch "a drop-in was put back";
    for (path_props) |pn| if (props.get(pn)) |v| for (pathsIn(a, v)) |x| {
        var it = restored.keyIterator();
        while (it.next()) |r| if (std.mem.eql(u8, r.*, x) or under(r.*, x)) return std.fmt.allocPrint(a, "{s} put back ({s})", .{ r.*, pn }) catch "a path it uses was put back";
    };
    for (dir_props) |dp| if (props.get(dp.prop)) |v| {
        var vi = std.mem.tokenizeScalar(u8, v, ' ');
        while (vi.next()) |name| {
            const d = std.fmt.allocPrint(a, "{s}/{s}", .{ dp.root, name }) catch continue;
            var it = restored.keyIterator();
            while (it.next()) |r| if (under(r.*, d)) return std.fmt.allocPrint(a, "{s} put back ({s})", .{ r.*, dp.prop }) catch "a directory it uses was put back";
        }
    };
    return null;
}

fn restarts(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    const a = pp.a;
    var restored: std.StringHashMapUnmanaged(void) = .empty;
    for (p.steps, 0..) |s, i| {
        if (s.kind == .times) continue;
        // Put back by this run, or by an interrupted earlier one (its
        // restarts may not have happened).
        const by_earlier = acted.len > i and acted[i];
        if (st[i].tag == .ran or st[i].tag == .forced or (by_earlier and st[i].tag == .done)) putPaths(a, &restored, null, s);
    }
    for (restartCandidates(pp, &restored, null)) |c| {
        if (pp.o.no_units) {
            pp.add(.{ .verb = "restart", .unit = c.unit, .reason = c.why, .outcome = .listed });
            continue;
        }
        const rr = systemctl(pp, lg, &.{ "restart", c.unit }, true);
        pp.add(.{ .verb = "restart", .unit = c.unit, .reason = c.why, .outcome = if (rr.ok) .done else .failed, .detail = rr.out });
    }
}

const Candidate = struct {
    unit: []const u8,
    why: []const u8,
    /// Only paths in run-config affect it (none of `outside`).
    rc_only: bool = false,
};

/// A step's paths (its path and where it moves from) into `all`, and
/// those outside run-config into `outside`.
fn putPaths(a: std.mem.Allocator, all: *std.StringHashMapUnmanaged(void), outside: ?*std.StringHashMapUnmanaged(void), s: planmod.Step) void {
    for ([_]?[]const u8{ s.path, s.from }) |maybe| {
        const path = maybe orelse continue;
        all.put(a, path, {}) catch {};
        if (outside) |o| if (pathclass.classify(path) != .run_config) o.put(a, path, {}) catch {};
    }
}

/// Active services (not started by this rollback) that the restored
/// paths affect, with why.
/// With `outside` (the restored paths outside run-config), each is also
/// marked when only run-config paths affect it.
fn restartCandidates(pp: *Prep, restored: *const std.StringHashMapUnmanaged(void), outside: ?*const std.StringHashMapUnmanaged(void)) []const Candidate {
    const a = pp.a;
    var out: std.ArrayList(Candidate) = .empty;
    if (restored.count() == 0) return out.items;
    const now = pp.now orelse systemd.take(a) catch return out.items;
    var services: std.ArrayList([]const u8) = .empty;
    for (now.units) |u| {
        if (!std.mem.endsWith(u8, u.name, ".service") or !u.isActive() or !std.mem.eql(u8, u.load, "loaded")) continue;
        if (pp.started.contains(u.name)) continue;
        services.append(a, u.name) catch {};
    }
    if (services.items.len == 0) return out.items;
    // Properties of the active services, one systemctl call.
    var args: std.ArrayList([]const u8) = .empty;
    args.appendSlice(a, &.{ "show", "-p", "Id", "-p", "FragmentPath", "-p", "DropInPaths" }) catch return out.items;
    for (path_props) |pn| args.appendSlice(a, &.{ "-p", pn }) catch return out.items;
    for (dir_props) |dp| args.appendSlice(a, &.{ "-p", dp.prop }) catch return out.items;
    args.append(a, "--") catch return out.items;
    args.appendSlice(a, services.items) catch return out.items;
    const sc = pp.sc orelse return out.items;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.append(a, sc) catch return out.items;
    for (args.items) |x| argv.append(a, (a.dupeSentinel(u8, x, 0) catch return out.items).ptr) catch return out.items;
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return out.items;
    @memcpy(z, argv.items);
    const cache = pp.o.show_cache;
    const shown: []const u8 = if (cache) |c| (c.out orelse "") else "";
    const show_out = if (shown.len > 0) shown else blk: {
        const ob = a.alloc(u8, 16 << 20) catch return out.items;
        const r = sys.runCapture(z, &env, null, ob, 60_000) catch return out.items;
        if (r.status != 0) return out.items;
        if (cache) |c| c.out = c.a.dupe(u8, r.out) catch null;
        break :blk r.out;
    };
    // Blocks separated by an empty line, in the order asked.
    var blocks: std.ArrayList(std.StringHashMapUnmanaged([]const u8)) = .empty;
    var cur: std.StringHashMapUnmanaged([]const u8) = .empty;
    var li = std.mem.splitScalar(u8, show_out, '\n');
    while (li.next()) |line| {
        if (line.len == 0) {
            if (cur.count() > 0) blocks.append(a, cur) catch {};
            cur = .empty;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        cur.put(a, line[0..eq], line[eq + 1 ..]) catch {};
    }
    if (cur.count() > 0) blocks.append(a, cur) catch {};
    const pkg_files = packageFiles(a, blocks.items, restored);
    // Units whose own files (unit file, drop-ins) were put back.
    const own = ownUnits(a, restored);
    const own_out = if (outside) |o| ownUnits(a, o) else own;
    for (blocks.items) |*b| {
        const id = b.get("Id") orelse continue;
        const why = (if (own.contains(id)) "its unit file or a drop-in changed" else null) orelse
            affected(a, b, restored, &pkg_files) orelse continue;
        // Paths in /run are no package's files: pkg_files serves both.
        const rc_only = if (outside) |o| !own_out.contains(id) and affected(a, b, o, &pkg_files) == null else false;
        out.append(a, .{ .unit = id, .why = why, .rc_only = rc_only }) catch {};
    }
    return out.items;
}

/// rollback.sh's unit actions, decided when it is written (at session
/// end: against the session's end state); null: none, not even a reload.
pub fn scriptUnits(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, txdir: []const u8, cache: ?*ShowCache) ?script.Units {
    var pp = prepare(a, m, p, txdir, .{ .against_end = true, .show_cache = cache });
    var acts: std.ArrayList(script.UnitAct) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    const boot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
    if (pp.why_not.len == 0) {
        for (pp.plan.stop) |x| acts.append(a, .{ .verb = "stop", .unit = x.unit, .reason = x.reason, .pre = true }) catch {};
        for (pp.plan.disable) |x| acts.append(a, linkAct(a, x, true)) catch {};
        for (pp.plan.enablement) |x| acts.append(a, linkAct(a, x, false)) catch {};
        for (pp.plan.start) |x| acts.append(a, .{ .verb = "start", .unit = x.unit, .reason = x.reason, .pre = false }) catch {};
        var restored: std.StringHashMapUnmanaged(void) = .empty;
        var outside_run: std.StringHashMapUnmanaged(void) = .empty;
        for (p.steps) |s| if (s.kind != .times) putPaths(a, &restored, &outside_run, s);
        // Restarts only for configuration in /run (`runtime`): none after
        // a reboot, which discarded it (rollback.sh skips them then).
        for (restartCandidates(&pp, &restored, &outside_run)) |c| acts.append(a, .{ .verb = "restart", .unit = c.unit, .reason = c.why, .pre = false, .runtime = c.rc_only }) catch {};
        for (pp.plan.left) |l| left.append(a, std.fmt.allocPrint(a, "units: {s}: {s}, {s}", .{ l.unit, l.what, l.why }) catch continue) catch {};
    }
    var ba: std.ArrayList([]const u8) = .empty;
    if (pp.base) |b| for (b.units) |u| if (systemd.actedType(u.name) and u.isActive()) ba.append(a, u.name) catch {};
    return .{ .boot_id = boot, .reload = pp.plan.reload, .acts = acts.items, .left = left.items, .base_active = ba.items };
}

fn linkAct(a: std.mem.Allocator, x: systemd.Action, pre: bool) script.UnitAct {
    return .{
        .verb = @tagName(x.kind),
        .unit = x.unit,
        .reason = x.reason,
        .runtime = x.runtime,
        .pre = pre,
        .had_only = linkLines(a, x.had, x.want),
        .want_only = linkLines(a, x.want, x.had),
    };
}

/// "PATH TARGET" of each link of `xs` not in `ys` (links with a space or
/// newline are left out: systemd escapes them in unit names).
fn linkLines(a: std.mem.Allocator, xs: []const systemd.Link, ys: []const systemd.Link) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    outer: for (xs) |l| {
        for (ys) |m| if (std.mem.eql(u8, l.path, m.path) and std.mem.eql(u8, l.target, m.target)) continue :outer;
        if (std.mem.findAny(u8, l.path, " \n") != null or std.mem.findAny(u8, l.target, "\n") != null) continue;
        out.append(a, std.fmt.allocPrint(a, "{s} {s}", .{ l.path, l.target }) catch continue) catch {};
    }
    return out.items;
}

/// Fragment path -> why, for active services whose package (the one that
/// ships their unit file) had a file put back.
fn packageFiles(a: std.mem.Allocator, blocks: []const std.StringHashMapUnmanaged([]const u8), restored: *const std.StringHashMapUnmanaged(void)) std.StringHashMapUnmanaged([]const u8) {
    var out: std.StringHashMapUnmanaged([]const u8) = .empty;
    var frags: std.ArrayList([]const u8) = .empty;
    for (blocks) |*b| if (b.get("FragmentPath")) |f| {
        if (std.mem.startsWith(u8, f, "/usr/lib/") or std.mem.startsWith(u8, f, "/lib/")) frags.append(a, f) catch {};
    };
    if (frags.items.len == 0) return out;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.appendSlice(a, &.{ "/usr/bin/dpkg-query", "-S" }) catch return out;
    for (frags.items) |f| argv.append(a, (a.dupeSentinel(u8, f, 0) catch return out).ptr) catch return out;
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return out;
    @memcpy(z, argv.items);
    const ob = a.alloc(u8, 4 << 20) catch return out;
    const r = sys.runCapture(z, &env, null, ob, 60_000) catch return out;
    // "pkg[:arch][, pkg2]: /path" (status 1 when one path has no package).
    var pkgs_of: std.StringHashMapUnmanaged([]const u8) = .empty;
    var li = std.mem.splitScalar(u8, r.out, '\n');
    while (li.next()) |line| {
        const sep = std.mem.indexOf(u8, line, ": /") orelse continue;
        const path = line[sep + 2 ..];
        if (std.mem.startsWith(u8, line, "diversion ")) continue;
        pkgs_of.put(a, path, line[0..sep]) catch {};
    }
    var lists: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    for (frags.items) |f| {
        const names = pkgs_of.get(f) orelse continue;
        var ni = std.mem.tokenizeAny(u8, names, ", ");
        while (ni.next()) |pk| {
            const g = lists.getOrPut(a, pk) catch continue;
            if (!g.found_existing) g.value_ptr.* = packageHit(a, pk, restored);
            if (g.value_ptr.*) |hit| {
                out.put(a, f, std.fmt.allocPrint(a, "{s} of its package {s} put back", .{ hit, pk }) catch "a file of its package was put back") catch {};
                break;
            }
        }
    }
    return out;
}

/// A restored path the package's file list names (its info/*.list).
fn packageHit(a: std.mem.Allocator, pkg: []const u8, restored: *const std.StringHashMapUnmanaged(void)) ?[]const u8 {
    for (pkg) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-' or c == ':')) return null;
    const lp = std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}.list", .{pkg}) catch return null;
    const text = view.readAll(a, lp, 256 << 20) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (line.len > 0 and restored.contains(line)) {
        // Directories are in every package's list: a file only.
        var st: sys.Statx = undefined;
        const z = a.dupeSentinel(u8, line, 0) catch continue;
        sys.statx(sys.AT_FDCWD, z, sys.AT_SYMLINK_NOFOLLOW, &st) catch continue;
        if ((st.mode & sys.S_IFMT) == sys.S_IFDIR) continue;
        return line;
    };
    return null;
}

// ------------------------------------------------------------ tests

const T = std.testing;

test "paths in property values" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ps = pathsIn(a, "{ path=/usr/sbin/apache2ctl ; argv[]=/usr/sbin/apachectl start ; ignore_errors=no ; start_time=[n/a] }");
    try T.expectEqualStrings("/usr/sbin/apache2ctl", ps[0]);
    try T.expectEqualStrings("/usr/sbin/apachectl", ps[1]);
    const e = pathsIn(a, "/etc/default/ssh (ignore_errors=yes)");
    try T.expectEqualStrings("/etc/default/ssh", e[0]);
    try T.expectEqualStrings("/srv/app", pathsIn(a, "-/srv/app")[0]);
}

test "top unit files" {
    try T.expectEqualStrings("x.service", topUnitFile("/usr/lib/systemd/system/x.service").?);
    try T.expect(topUnitFile("/etc/systemd/system/multi-user.target.wants/x.service") == null);
    try T.expect(topUnitFile("/etc/systemd/system/x.service.d") == null);
}

/// Units whose own files (unit file, drop-ins) are among `paths`.
fn ownUnits(a: std.mem.Allocator, paths: *const std.StringHashMapUnmanaged(void)) std.StringHashMapUnmanaged(void) {
    var own: std.StringHashMapUnmanaged(void) = .empty;
    var ri = paths.keyIterator();
    while (ri.next()) |k| if (systemd.unitOfPath(k.*)) |u| own.put(a, u, {}) catch {};
    return own;
}
