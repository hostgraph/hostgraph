//! Units in a rollback (docs/rollback.md -> Units): the unit plan from the
//! transaction's snapshots (src/units/systemd.zig) and its actions around
//! the file steps, in this order:
//!
//!   1. stop units the session started, or whose unit file goes;
//!   (network state: step 13; the file steps; the package reinstall)
//!   4. `daemon-reload` when the rollback changed unit files or systemd's
//!      configuration;
//!   5. `reset-failed` of units the session left failed (named by it, or
//!      its unit file goes), not failed in the state rolled back to, still
//!      failed now (same boot only); then the enablement back (`systemctl
//!      enable|disable|mask|unmask`) for what PID 1 did for the session's
//!      systemctl;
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
const unattended = @import("../rollback/unattended.zig");
const script = @import("../rollback/script.zig");
const view = @import("../cmd/view.zig");
const pathclass = @import("../pathclass.zig");
const txpkg = @import("../pkg/txpkg.zig");
const json = @import("../events/json.zig");
const Value = @import("../view/jsonread.zig").Value;
const bootsplit = @import("../rollback/bootsplit.zig");
const stats_mod = @import("../tx/stats.zig");

pub const Opts = struct {
    no_units: bool = false,
    /// For rollback.sh: plan against the session's end, not the live state
    /// (the script checks the live state itself).
    against_end: bool = false,
    /// The newest earlier finished rollback of the same range (its
    /// transaction directory): units it put back and that changed since
    /// are left as they are.
    prev_dir: ?[]const u8 = null,
    /// `recover --boot`, the boot split's early part: before
    /// sysinit.target. Nothing may wait for a job there (`--no-block`),
    /// no restart (the services start later, from the restored files);
    /// the unit calls come after the file plan (`earlyPhase`).
    at_boot: bool = false,
    /// `recover --late`, the late part: calls that wait, each with a limit
    /// (`call_limit_ms`); one that does not finish in it is "not
    /// finished", not failed. Restarts only of units that ran with the
    /// session's files in this boot (bootsplit.ranBeforeFilesBack).
    late: bool = false,
    /// The limit of one systemctl call (ms): 120 s, the early part's 5 s,
    /// the late part's 30 s; `daemon-reload` 10 s in both parts.
    call_limit_ms: u32 = 120_000,
    /// The early part's budget for all its systemd calls: no call starts
    /// after this CLOCK_MONOTONIC time (ns; 0: none).
    budget_end_ns: u64 = 0,
    /// The early part's mark of this boot (late part).
    files_done: ?bootsplit.FilesDone = null,
    boot_id: []const u8 = "",
    /// Unattended (D17): a stop that has not finished within this many ms
    /// is followed by `systemctl kill --signal=SIGKILL` and reported, so
    /// a hanging stop cannot hold the network back (0: no limit but
    /// systemctl's own 120 s).
    stop_limit_ms: u32 = 0,
    /// Unattended: run the ssh reload after a forced sshd or PAM file.
    unattended: bool = false,
};

pub const Outcome = enum {
    done,
    failed,
    not_needed,
    skipped,
    listed,
    /// The late part's call limit passed: the job goes on in systemd.
    unfinished,
};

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
    /// Restarted by this run (the late part's access units go first).
    restarted: std.StringHashMapUnmanaged(void) = .empty,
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

    /// The late part: did `unit` run with the session's files in this
    /// boot (left the inactive state before the early part had put them
    /// back; without the early part's mark of this boot: whenever it ran).
    pub fn ranBefore(pp: *Prep, unit: []const u8) bool {
        const r = systemctl(pp, null, &.{ "show", "-p", "InactiveExitTimestampMonotonic", "--value", unit }, false);
        if (!r.ok) return true;
        const us = std.fmt.parseInt(u64, r.out, 10) catch return true;
        return bootsplit.ranBeforeFilesBack(us, pp.o.files_done, pp.o.boot_id);
    }

    /// The late part's narrower forcing exception: a unit of the session
    /// (one the rollback stops or disables) ran with the session's state
    /// in this boot, so a change after the early part may be the
    /// session's doing.
    pub fn sessionUnitRan(pp: *Prep) bool {
        if (pp.why_not.len > 0 or pp.sc == null) return false;
        for ([_][]const systemd.Action{ pp.plan.stop, pp.plan.disable }) |xs| for (xs) |x| {
            if (pp.ranBefore(x.unit)) return true;
        };
        return false;
    }

    pub fn noteReinstalled(pp: *Prep, name: []const u8, arch: []const u8) void {
        pp.reinstalled.append(pp.a, .{ name, arch }) catch {};
    }

    fn add(pp: *Prep, r: Result) void {
        pp.results.append(pp.a, r) catch {};
        if (r.outcome == .failed or r.outcome == .skipped) pp.ok = false;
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
    // The early part at boot: no call to PID 1 for the plan (it must not
    // wait); the units of the session's end snapshot (active states are
    // not compared after a reboot), the links read from disk.
    const early_now: ?systemd.Snapshot = if (o.at_boot and !o.against_end) blk: {
        const ln = systemd.takeLinks(a) catch break :blk null;
        break :blk .{ .units = if (end) |e| e.units else before.units, .links = ln.links };
    } else null;
    const now = (if (o.against_end) end else null) orelse early_now orelse systemd.take(a) catch {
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
    for (pp.plan.reset_failed) |x| if (isFailed(@constCast(pp), x.unit)) txt.print(a, "{s}reset-failed {s} ({s})\n", .{ pre, x.unit, x.reason }) catch {};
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
        .unfinished => txt.print(a, "units: {s} {s}: {s}; systemd goes on with it ({s})\n", .{ r.verb, r.unit, r.detail, r.reason }) catch {},
        .not_needed => {},
    };
    for (pp.plan.left) |l| txt.print(a, "units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
    if (pp.plan.after_reboot) txt.appendSlice(a, "units: the host rebooted since the session: active states were not compared\n") catch {};
}

fn pastTense(v: []const u8) []const u8 {
    const m = [_][2][]const u8{
        .{ "stop", "stopped" },     .{ "start", "started" },   .{ "restart", "restarted" }, .{ "enable", "enabled" },
        .{ "disable", "disabled" }, .{ "mask", "masked" },     .{ "unmask", "unmasked" },   .{ "daemon-reload", "daemon-reload done" },
        .{ "reset-failed", "reset the failed state of" }, .{ "reload", "reloaded" },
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

const Ran = struct { ok: bool, out: []const u8, timed_out: bool = false, budget: bool = false };

/// Run systemctl ARGS (logged first, synced: a rollback of this rollback
/// knows the units it acted on), within the call limit.
fn systemctl(pp: *Prep, lg: ?*exec.Log, args: []const []const u8, log: bool) Ran {
    const reload = args.len > 0 and std.mem.eql(u8, args[0], "daemon-reload");
    const lim: u32 = if (reload and (pp.o.at_boot or pp.o.late)) 10_000 else pp.o.call_limit_ms;
    return systemctlT(pp, lg, args, log, lim);
}

/// A result's outcome: in the late part a call past its limit is not
/// finished (systemd goes on with the job), not failed.
fn outcomeOf(pp: *const Prep, r: Ran) Outcome {
    if (r.ok) return .done;
    if (r.budget) return .skipped;
    if (r.timed_out and pp.o.late) return .unfinished;
    return .failed;
}

fn systemctlT(pp: *Prep, lg: ?*exec.Log, args: []const []const u8, log: bool, timeout_ms: u64) Ran {
    const a = pp.a;
    const sc = pp.sc orelse return .{ .ok = false, .out = "no systemctl" };
    var limit = timeout_ms;
    if (pp.o.budget_end_ns != 0) {
        const now = stats_mod.monoNs();
        if (now >= pp.o.budget_end_ns) return .{ .ok = false, .out = "the early part's 30 s for calls to systemd ran out (the late part does it)", .budget = true };
        limit = @min(limit, (pp.o.budget_end_ns - now) / std.time.ns_per_ms + 1);
    }
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, std.mem.span(sc)) catch return .{ .ok = false, .out = "out of memory" };
    argv.appendSlice(a, args) catch return .{ .ok = false, .out = "out of memory" };
    if (log) if (lg) |l| l.command(std.mem.span(sc), argv.items) catch return .{ .ok = false, .out = "cannot write the rollback's log" };
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return .{ .ok = false, .out = "out of memory" };
    for (argv.items, 0..) |x, i| z[i] = (a.dupeSentinel(u8, x, 0) catch return .{ .ok = false, .out = "out of memory" }).ptr;
    const ob = a.alloc(u8, 1 << 20) catch return .{ .ok = false, .out = "out of memory" };
    const r = sys.runCapture(z, &env, null, ob, limit) catch return .{ .ok = false, .out = "systemctl could not be started" };
    const t = std.mem.trim(u8, r.out, "\n ");
    const last = if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| t[i + 1 ..] else t;
    const to_text = std.fmt.allocPrint(a, "not finished in {d} s", .{(limit + 999) / 1000}) catch "timed out";
    return .{ .ok = r.status == 0 and !r.timed_out, .out = if (r.timed_out) to_text else last, .timed_out = r.timed_out };
}

/// Stop a unit: `--no-block` at boot; unattended, within the stop limit,
/// then SIGKILL to what is left of it (the stop job then finishes).
fn stopUnit(pp: *Prep, lg: ?*exec.Log, unit: []const u8) Ran {
    if (pp.o.at_boot) return systemctl(pp, lg, &.{ "stop", "--no-block", unit }, true);
    if (pp.o.stop_limit_ms == 0) return systemctl(pp, lg, &.{ "stop", unit }, true);
    const r = systemctlT(pp, lg, &.{ "stop", unit }, true, pp.o.stop_limit_ms);
    if (!r.timed_out) return r;
    _ = systemctl(pp, lg, &.{ "kill", "--signal=SIGKILL", unit }, true);
    const w = systemctlT(pp, null, &.{ "stop", unit }, false, 10_000);
    const secs = pp.o.stop_limit_ms / 1000;
    return .{
        .ok = false,
        .out = std.fmt.allocPrint(pp.a, "not stopped within {d} s: killed (SIGKILL){s}", .{ secs, if (w.ok and !isActive(pp, unit)) ", now inactive" else ", still not stopped" }) catch "not stopped in time: killed",
    };
}

fn isFailed(pp: *Prep, unit: []const u8) bool {
    return systemctl(pp, null, &.{ "is-failed", "--quiet", unit }, false).ok;
}

fn isActive(pp: *Prep, unit: []const u8) bool {
    const r = systemctl(pp, null, &.{ "is-active", "--quiet", unit }, false);
    return r.ok;
}

/// systemd has no unit file for it (LoadState not-found): an inactive unit
/// then has no start job pending either, and `stop` fails ("not loaded").
fn notFound(pp: *Prep, unit: []const u8) bool {
    const r = systemctl(pp, null, &.{ "show", "-p", "LoadState", "--value", unit }, false);
    return r.ok and std.mem.eql(u8, r.out, "not-found");
}

fn liveLinks(pp: *Prep, unit: []const u8) []const systemd.Link {
    const now = systemd.takeLinks(pp.a) catch return &.{};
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
/// inactive one, an enablement the live links still need, a failed state
/// to reset.
pub fn pending(pp: *Prep) bool {
    if (pp.why_not.len > 0 or pp.o.no_units) return false;
    if (pp.plan.disable.len > 0 or pp.plan.enablement.len > 0) return true;
    for (pp.plan.stop) |x| if ((pp.same_boot or x.any_boot) and isActive(pp, x.unit)) return true;
    if (pp.same_boot) {
        for (pp.plan.start) |x| if (!isActive(pp, x.unit)) return true;
    }
    for (pp.plan.reset_failed) |x| if (isFailed(pp, x.unit)) return true;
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
        // At boot a start job the boot queued from the session's links
        // may be pending while the unit is inactive: the stop cancels it.
        if (!isActive(pp, x.unit) and (!pp.o.at_boot or notFound(pp, x.unit))) {
            pp.add(.{ .verb = "stop", .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
            continue;
        }
        const r = stopUnit(pp, lg, x.unit);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = x.reason, .outcome = outcomeOf(pp, r), .detail = r.out });
    }
}

/// The boot split's early part, after the file plan (the order checked
/// at a boot on systemd 255 and 259: docs/notes.md -> Dummy-unit check):
/// `stop --no-block` of each unit to stop that is still loaded (not
/// loaded: nothing to stop), the enablement with `--no-reload` (a unit
/// whose file is gone: its links removed as files, systemd 255 refuses
/// `disable` then), one `daemon-reload`, `start --no-block`. Every call
/// within its limit and the early part's 30 s; the late part does what
/// is left. No reset-failed (a failed state is per boot), no restart.
pub fn earlyPhase(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.sc == null) return;
    const a = pp.a;
    var reload = pp.plan.reload;
    if (pp.why_not.len == 0) {
        if (pp.o.no_units) {
            stopPhase(pp, lg);
            for (pp.plan.enablement) |x| enablement(pp, lg, x);
            for (pp.plan.start) |x| pp.add(.{ .verb = "start", .unit = x.unit, .reason = x.reason, .outcome = .listed });
            return;
        }
        var stops: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        var starts: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for (pp.plan.stop) |x| stops.put(a, x.unit, x.reason) catch {};
        for (pp.plan.start) |x| starts.put(a, x.unit, x.reason) catch {};
        // Another boot: a unit follows the enablement put back (in the
        // session's boot its active state is the plan's: stop, start).
        if (!pp.same_boot) for ([_][]const systemd.Action{ pp.plan.disable, pp.plan.enablement }) |xs| for (xs) |x| {
            const on = x.kind == .enable or (x.kind == .unmask and x.want.len > 0);
            const off = x.kind == .disable or x.kind == .mask;
            if (off and !stops.contains(x.unit)) stops.put(a, x.unit, "its enablement went back") catch {};
            if (on and !starts.contains(x.unit)) starts.put(a, x.unit, "its enablement went back") catch {};
        };
        // Before the reload: a unit whose file the plan removed is still
        // loaded until then (after it, `stop` fails: not loaded).
        var it = stops.iterator();
        while (it.next()) |e| {
            if (notFound(pp, e.key_ptr.*)) {
                pp.add(.{ .verb = "stop", .unit = e.key_ptr.*, .reason = e.value_ptr.*, .outcome = .not_needed, .detail = "not loaded" });
                continue;
            }
            const r = systemctl(pp, lg, &.{ "stop", "--no-block", e.key_ptr.* }, true);
            pp.add(.{ .verb = "stop", .unit = e.key_ptr.*, .reason = e.value_ptr.*, .outcome = outcomeOf(pp, r), .detail = r.out });
        }
        for ([_][]const systemd.Action{ pp.plan.disable, pp.plan.enablement }) |xs| for (xs) |x| {
            if (earlyEnablement(pp, lg, x)) reload = true;
        };
        if (reload) reloadOnce(pp, lg, "unit files changed");
        var si = starts.iterator();
        while (si.next()) |e| {
            if (isActive(pp, e.key_ptr.*)) {
                pp.add(.{ .verb = "start", .unit = e.key_ptr.*, .reason = e.value_ptr.*, .outcome = .not_needed });
                continue;
            }
            const r = systemctl(pp, lg, &.{ "start", "--no-block", e.key_ptr.* }, true);
            pp.started.put(a, e.key_ptr.*, {}) catch {};
            pp.add(.{ .verb = "start", .unit = e.key_ptr.*, .reason = e.value_ptr.*, .outcome = outcomeOf(pp, r), .detail = r.out });
        }
        return;
    }
    if (reload) reloadOnce(pp, lg, "unit files changed");
}

fn reloadOnce(pp: *Prep, lg: ?*exec.Log, why: []const u8) void {
    const r = systemctl(pp, lg, &.{"daemon-reload"}, false);
    pp.add(.{ .verb = "daemon-reload", .unit = "", .reason = why, .outcome = outcomeOf(pp, r), .detail = r.out });
}

/// A unit file named `unit` (or its template) in a unit directory, not
/// masked.
fn unitFileThere(a: std.mem.Allocator, unit: []const u8) bool {
    var names: [2][]const u8 = .{ unit, unit };
    if (std.mem.findScalar(u8, unit, '@')) |at| if (std.mem.lastIndexOfScalar(u8, unit, '.')) |dot| if (dot > at + 1) {
        names[1] = std.fmt.allocPrint(a, "{s}{s}", .{ unit[0 .. at + 1], unit[dot..] }) catch unit;
    };
    for (systemd.unit_dirs) |d| for (names) |n| {
        const pz = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ d, n }, 0) catch continue;
        var tb: [4096]u8 = undefined;
        if (sys.readlinkat(sys.AT_FDCWD, pz, &tb)) |t| {
            if (std.mem.eql(u8, t, "/dev/null")) continue;
        } else |_| {}
        var st: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, pz, 0, &st)) |_| return true else |_| {}
    };
    return false;
}

/// One enablement action of the early part; true if it changed links.
fn earlyEnablement(pp: *Prep, lg: ?*exec.Log, x: systemd.Action) bool {
    const a = pp.a;
    const verb = @tagName(x.kind);
    const live = liveLinks(pp, x.unit);
    if (sameLinks(live, x.want) and x.kind != .unmask) {
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
        return false;
    }
    if (x.kind == .disable and !unitFileThere(a, x.unit)) {
        // The file plan removed its unit file: `systemctl disable` fails
        // on systemd 255 then. Its links go as files, each logged (synced,
        // its target saved) before it goes: what `disable --no-reload`
        // would remove.
        const l = lg orelse return false;
        var n: usize = 0;
        for (live) |k| {
            var keep = false;
            for (x.want) |w| if (std.mem.eql(u8, w.path, k.path) and std.mem.eql(u8, w.target, k.target)) {
                keep = true;
            };
            if (keep) continue;
            l.linkRemoval(k.path) catch {
                pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .failed, .detail = "cannot write the rollback's log" });
                return n > 0;
            };
            const pz = a.dupeSentinel(u8, k.path, 0) catch continue;
            sys.unlinkat(sys.AT_FDCWD, pz, 0) catch if (sys.last_errno != sys.ENOENT) {
                pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .failed, .detail = std.fmt.allocPrint(a, "cannot remove {s} (errno {d})", .{ k.path, sys.last_errno }) catch "" });
                return n > 0;
            };
            n += 1;
        }
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .done, .detail = "its unit file is gone: its links were removed as files" });
        return n > 0;
    }
    var args: std.ArrayList([]const u8) = .empty;
    args.appendSlice(a, &.{ verb, "--no-reload" }) catch return false;
    if (x.runtime) args.append(a, "--runtime") catch return false;
    args.append(a, x.unit) catch return false;
    const r = systemctl(pp, lg, args.items, true);
    pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = outcomeOf(pp, r), .detail = if (r.ok) "" else r.out });
    return true;
}

/// Steps 4-7, after the file steps (and the package reinstall). `p`, `st`:
/// the file plan and its outcome (which paths went back).
/// Unattended (D17): after a forced sshd or PAM file, sshd reads its
/// configuration again, even when other unit steps were skipped. Under
/// socket activation (`ssh.socket`, whose port `sshd-socket-generator`
/// takes from `sshd_config`): `daemon-reload`, then a restart of the
/// socket only when its `Listen` changed, else `reload ssh.service` when
/// active. Without: `reload ssh.service` when active. Not when this run
/// already restarted or reloaded it, and never at boot (sshd starts
/// later, from the restored files).
pub fn sshReload(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.o.at_boot or pp.sc == null) return;
    const why = "a forced sshd or PAM file (unattended)";
    for (pp.results.items) |r| {
        if (r.outcome != .done) continue;
        const ssh = std.mem.eql(u8, r.unit, "ssh.service") or std.mem.eql(u8, r.unit, "ssh.socket") or std.mem.eql(u8, r.unit, "sshd.service");
        const verb = std.mem.eql(u8, r.verb, "restart") or std.mem.eql(u8, r.verb, "reload") or std.mem.eql(u8, r.verb, "start");
        if (ssh and verb) return;
    }
    const sock = isActive(pp, "ssh.socket");
    var changed = false;
    if (sock) {
        const before = systemctl(pp, null, &.{ "show", "-p", "Listen", "--value", "ssh.socket" }, false);
        const dr = systemctl(pp, lg, &.{"daemon-reload"}, true);
        pp.add(.{ .verb = "daemon-reload", .unit = "", .reason = why, .outcome = outcomeOf(pp, dr), .detail = dr.out });
        const after = systemctl(pp, null, &.{ "show", "-p", "Listen", "--value", "ssh.socket" }, false);
        changed = before.ok and after.ok and !std.mem.eql(u8, before.out, after.out);
    }
    switch (unattended.sshAction(.{ .socket_active = sock, .listen_changed = changed, .service_active = isActive(pp, "ssh.service") })) {
        .none => pp.add(.{ .verb = "reload", .unit = "ssh.service", .reason = why, .outcome = .not_needed, .detail = "not running" }),
        .restart_socket => {
            const r = systemctl(pp, lg, &.{ "restart", "ssh.socket" }, true);
            pp.add(.{ .verb = "restart", .unit = "ssh.socket", .reason = why, .outcome = outcomeOf(pp, r), .detail = r.out });
        },
        .reload_service => {
            const r = systemctl(pp, lg, &.{ "reload", "ssh.service" }, true);
            pp.add(.{ .verb = "reload", .unit = "ssh.service", .reason = why, .outcome = outcomeOf(pp, r), .detail = r.out });
        },
    }
}

pub fn afterPhase(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    if (pp.sc == null and pp.plan.reload) {
        // Not systemd: nothing to reload.
        return;
    }
    if (pp.plan.reload or pp.plan.enablement.len > 0 or pp.plan.disable.len > 0) {
        const r = systemctl(pp, lg, &.{"daemon-reload"}, false);
        pp.add(.{ .verb = "daemon-reload", .unit = "", .reason = "unit files changed", .outcome = outcomeOf(pp, r), .detail = r.out });
    }
    if (pp.why_not.len > 0) return;
    // A unit stopped before the files that runs again (a reinstall's
    // maintainer script started it).
    if (!pp.o.no_units) for (pp.plan.stop) |x| {
        if (!isActive(pp, x.unit)) continue;
        const r = stopUnit(pp, lg, x.unit);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = "active again after the files", .outcome = outcomeOf(pp, r), .detail = r.out });
    };
    if (!pp.o.no_units) reinstallStarted(pp, lg);
    for (pp.plan.reset_failed) |x| resetFailed(pp, lg, x);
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
        pp.add(.{ .verb = "start", .unit = x.unit, .reason = x.reason, .outcome = outcomeOf(pp, r), .detail = r.out });
    }
    if (!pp.o.at_boot) restarts(pp, lg, p, st, acted);
}

/// `systemctl reset-failed U` if U is still failed (the plan has only
/// the session's failures: systemd.plan).
fn resetFailed(pp: *Prep, lg: ?*exec.Log, x: systemd.Action) void {
    if (!isFailed(pp, x.unit)) {
        pp.add(.{ .verb = "reset-failed", .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
        return;
    }
    if (pp.o.no_units) {
        pp.add(.{ .verb = "reset-failed", .unit = x.unit, .reason = x.reason, .outcome = .listed });
        return;
    }
    const r = systemctl(pp, lg, &.{ "reset-failed", x.unit }, true);
    pp.add(.{ .verb = "reset-failed", .unit = x.unit, .reason = x.reason, .outcome = outcomeOf(pp, r), .detail = r.out });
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
    if (off and (active or (pp.o.at_boot and !notFound(pp, x.unit)))) {
        const s = stopUnit(pp, lg, x.unit);
        pp.add(.{ .verb = "stop", .unit = x.unit, .reason = "its enablement went back", .outcome = outcomeOf(pp, s), .detail = s.out });
    } else if (on and !active) {
        const s = if (pp.o.at_boot) systemctl(pp, lg, &.{ "start", "--no-block", x.unit }, true) else systemctl(pp, lg, &.{ "start", x.unit }, true);
        pp.started.put(pp.a, x.unit, {}) catch {};
        pp.add(.{ .verb = "start", .unit = x.unit, .reason = "its enablement went back", .outcome = outcomeOf(pp, s), .detail = s.out });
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
                const r = stopUnit(pp, lg, u);
                pp.add(.{ .verb = "stop", .unit = u, .reason = if (pp.at_checkpoint) "started by the reinstall, inactive at the checkpoint" else "started by the reinstall, inactive before the session", .outcome = outcomeOf(pp, r), .detail = r.out });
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
    restartsOf(pp, lg, p, st, acted, false);
}

/// The late part, before its other unit calls: access units (sshd) that
/// ran with the session's files in this boot (decided at the step 1
/// review: access first).
pub fn accessFirst(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    if (!pp.o.late or pp.why_not.len > 0 or pp.sc == null) return;
    restartsOf(pp, lg, p, st, acted, true);
}

fn isAccessUnit(u: []const u8) bool {
    return std.mem.eql(u8, u, "ssh.service") or std.mem.eql(u8, u, "ssh.socket") or std.mem.eql(u8, u, "sshd.service");
}

fn restartsOf(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool, access_only: bool) void {
    const a = pp.a;
    var restored: std.StringHashMapUnmanaged(void) = .empty;
    var by_early: std.StringHashMapUnmanaged(void) = .empty;
    for (p.steps, 0..) |s, i| {
        if (s.kind == .times) continue;
        // Put back by this run, or by an interrupted earlier one (its
        // restarts may not have happened).
        const by_earlier = acted.len > i and acted[i];
        if (pp.o.late and by_earlier) {
            // The late part: an earlier run put it back (in this boot's
            // early part, or before the boot); a service that started after
            // that has it (bootsplit.ranBeforeFilesBack decides). Found
            // done, such a step's tag is `ran` too.
            putPaths(a, &by_early, null, s);
        } else if (st[i].tag == .ran or st[i].tag == .forced or (by_earlier and st[i].tag == .done)) putPaths(a, &restored, null, s);
    }
    var cands: std.ArrayList(Candidate) = .empty;
    cands.appendSlice(a, restartCandidates(pp, &restored)) catch {};
    for (restartCandidates(pp, &by_early)) |c| {
        var dup = false;
        for (cands.items) |x| if (std.mem.eql(u8, x.unit, c.unit)) {
            dup = true;
        };
        if (dup or !pp.ranBefore(c.unit)) continue;
        cands.append(a, .{ .unit = c.unit, .why = std.fmt.allocPrint(a, "{s}; it ran with the session's files in this boot", .{c.why}) catch c.why }) catch {};
    }
    for (cands.items) |c| {
        if (access_only and !isAccessUnit(c.unit)) continue;
        if (pp.restarted.contains(c.unit)) continue;
        pp.restarted.put(a, c.unit, {}) catch {};
        if (pp.o.no_units) {
            pp.add(.{ .verb = "restart", .unit = c.unit, .reason = c.why, .outcome = .listed });
            continue;
        }
        const rr = systemctl(pp, lg, &.{ "restart", c.unit }, true);
        pp.add(.{ .verb = "restart", .unit = c.unit, .reason = c.why, .outcome = outcomeOf(pp, rr), .detail = rr.out });
    }
}

const Candidate = struct { unit: []const u8, why: []const u8 };

/// A step's paths (its path and where it moves from) into `all`.
fn putPaths(a: std.mem.Allocator, all: *std.StringHashMapUnmanaged(void), _: ?*std.StringHashMapUnmanaged(void), s: planmod.Step) void {
    for ([_]?[]const u8{ s.path, s.from }) |maybe| {
        const path = maybe orelse continue;
        all.put(a, path, {}) catch {};
    }
}

/// Active services (not started by this rollback) that the restored
/// paths affect, with why.
fn restartCandidates(pp: *Prep, restored: *const std.StringHashMapUnmanaged(void)) []const Candidate {
    const a = pp.a;
    var out: std.ArrayList(Candidate) = .empty;
    if (restored.count() == 0) return out.items;
    const now = systemd.take(a) catch return out.items;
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
    const ob = a.alloc(u8, 16 << 20) catch return out.items;
    const r = sys.runCapture(z, &env, null, ob, 60_000) catch return out.items;
    if (r.status != 0) return out.items;
    const show_out = r.out;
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
    for (blocks.items) |*b| {
        const id = b.get("Id") orelse continue;
        const why = (if (own.contains(id)) "its unit file or a drop-in changed" else null) orelse
            affected(a, b, restored, &pkg_files) orelse continue;
        out.append(a, .{ .unit = id, .why = why }) catch {};
    }
    return out.items;
}

/// rollback.sh's unit actions, decided when it is written (at session
/// end: against the session's end state); null: none, not even a reload.
pub fn scriptUnits(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, txdir: []const u8) ?script.Units {
    var pp = prepare(a, m, p, txdir, .{ .against_end = true });
    var acts: std.ArrayList(script.UnitAct) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    const boot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
    if (pp.why_not.len == 0) {
        for (pp.plan.stop) |x| acts.append(a, .{ .verb = "stop", .unit = x.unit, .reason = x.reason, .pre = true, .any_boot = x.any_boot }) catch {};
        for (pp.plan.disable) |x| acts.append(a, linkAct(a, x, true)) catch {};
        for (pp.plan.reset_failed) |x| acts.append(a, .{ .verb = "reset-failed", .unit = x.unit, .reason = x.reason, .pre = false }) catch {};
        for (pp.plan.enablement) |x| acts.append(a, linkAct(a, x, false)) catch {};
        for (pp.plan.start) |x| acts.append(a, .{ .verb = "start", .unit = x.unit, .reason = x.reason, .pre = false }) catch {};
        // Restarts only for configuration in /run (`runtime`): none after
        // a reboot, which discarded it (rollback.sh skips them then).
        for (scriptRestarts(&pp, m, p)) |c| acts.append(a, .{ .verb = "restart", .unit = c.unit, .reason = c.why, .pre = false, .runtime = c.rc_only }) catch {};
        for (pp.plan.left) |l| left.append(a, std.fmt.allocPrint(a, "units: {s}: {s}, {s}", .{ l.unit, l.what, l.why }) catch continue) catch {};
    }
    var ba: std.ArrayList([]const u8) = .empty;
    if (pp.base) |b| for (b.units) |u| if (systemd.actedType(u.name) and u.isActive()) ba.append(a, u.name) catch {};
    return .{ .boot_id = boot, .reload = pp.plan.reload, .acts = acts.items, .left = left.items, .base_active = ba.items };
}

const ScriptRestart = struct { unit: []const u8, why: []const u8, rc_only: bool };

/// rollback.sh's restart list, without `systemctl show` (it would cost
/// ~4 ms per active service at every session end, docs/notes.md ->
/// Units): services whose own unit file or drop-in the plan puts back,
/// and services a package ships whose files it puts back (a package the
/// session changed, or the owner of a restored conffile). Only those
/// active at the session's end; rollback.sh checks again when it runs.
/// The binary's check is wider (ExecStart*, EnvironmentFiles, *Directory).
fn scriptRestarts(pp: *Prep, m: *const model.Model, p: planmod.Plan) []const ScriptRestart {
    const a = pp.a;
    var out: std.ArrayList(ScriptRestart) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    const add = struct {
        fn f(al: std.mem.Allocator, o: *std.ArrayList(ScriptRestart), ix: *std.StringHashMapUnmanaged(usize), pq: *Prep, u: []const u8, why: []const u8, rc: bool) void {
            if (!std.mem.endsWith(u8, u, ".service") or std.mem.endsWith(u8, u, "@.service")) return;
            if (pq.now) |n| if (!n.active(u)) return;
            if (ix.get(u)) |k| {
                if (!rc) o.items[k].rc_only = false;
                return;
            }
            ix.put(al, u, o.items.len) catch return;
            o.append(al, .{ .unit = u, .why = why, .rc_only = rc }) catch {};
        }
    }.f;
    // Restored paths outside run-config (package files are never there).
    var restored: std.StringHashMapUnmanaged(void) = .empty;
    for (p.steps) |s| {
        if (s.kind == .times) continue;
        for ([_]?[]const u8{ s.path, s.from }) |maybe| {
            const path = maybe orelse continue;
            const rc = pathclass.classify(path) == .run_config;
            if (!rc) restored.put(a, path, {}) catch {};
            if (systemd.unitOfPath(path)) |u| add(a, &out, &index, pp, u, "its unit file or a drop-in changed", rc);
        }
    }
    if (restored.count() == 0) return out.items;
    // Packages: those the session changed, and owners of restored conffiles.
    var pkgs: std.ArrayList([3][]const u8) = .empty; // name, arch, why
    if (m.meta.get("packages")) |pk| for (txpkg.readChanges(a, pk) catch &.{}) |ch|
        pkgs.append(a, .{ ch.name, ch.arch, std.fmt.allocPrint(a, "its package {s} changed", .{ch.name}) catch continue }) catch {};
    conffileOwners(a, &restored, &pkgs);
    for (ucfRegistry(a)) |e| if (restored.contains(e[1]))
        pkgs.append(a, .{ e[0], "", std.fmt.allocPrint(a, "{s} of its package {s} put back", .{ e[1], e[0] }) catch continue }) catch {};
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (pkgs.items) |pk| {
        const key = std.fmt.allocPrint(a, "{s}:{s}", .{ pk[0], pk[1] }) catch continue;
        if ((seen.getOrPut(a, key) catch continue).found_existing) continue;
        if (!validPkg(pk[0]) or (pk[1].len > 0 and !validPkg(pk[1]))) continue;
        for ([_][]const u8{
            std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}.list", .{pk[0]}) catch continue,
            if (pk[1].len > 0) std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}:{s}.list", .{ pk[0], pk[1] }) catch continue else "",
        }) |lp| {
            if (lp.len == 0) continue;
            const text = view.readAll(a, lp, 256 << 20) catch continue;
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| if (topUnitFile(line)) |u| add(a, &out, &index, pp, u, pk[2], false);
        }
    }
    return out.items;
}

fn validPkg(x: []const u8) bool {
    if (x.len == 0) return false;
    for (x) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-')) return false;
    return true;
}

/// ucf's registry (`/var/lib/ucf/registry`, "PACKAGE PATH" per line):
/// configuration files a package manages through ucf, not dpkg.
fn ucfRegistry(a: std.mem.Allocator) []const [2][]const u8 {
    const text = view.readAll(a, "/var/lib/ucf/registry", 16 << 20) catch return &.{};
    return ucfParse(a, text);
}

fn ucfParse(a: std.mem.Allocator, text: []const u8) []const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const pkg = f.next() orelse continue;
        const path = f.rest();
        if (path.len == 0 or path[0] != '/') continue;
        out.append(a, .{ pkg, path }) catch {};
    }
    return out.items;
}

/// Packages (name, arch, why) whose conffiles (`/var/lib/dpkg/status`,
/// `Conffiles:`) are among `restored`.
fn conffileOwners(a: std.mem.Allocator, restored: *const std.StringHashMapUnmanaged(void), out: *std.ArrayList([3][]const u8)) void {
    const text = view.readAll(a, txpkg.status_path, 256 << 20) catch return;
    conffileOwnersIn(a, text, restored, out);
}

fn conffileOwnersIn(a: std.mem.Allocator, text: []const u8, restored: *const std.StringHashMapUnmanaged(void), out: *std.ArrayList([3][]const u8)) void {
    var name: []const u8 = "";
    var arch: []const u8 = "";
    var in_conf = false;
    var hits: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (true) {
        const line = it.next();
        if (line == null or line.?.len == 0) {
            // End of a stanza: its hits, now that its arch is known.
            for (hits.items) |h| out.append(a, .{ name, arch, std.fmt.allocPrint(a, "{s} of its package {s} put back", .{ h, name }) catch continue }) catch {};
            hits.clearRetainingCapacity();
            name = "";
            arch = "";
            in_conf = false;
            if (line == null) break;
            continue;
        }
        const l = line.?;
        if (l[0] == ' ') {
            if (!in_conf) continue;
            // " /etc/x md5[ obsolete]"
            const t = std.mem.trimStart(u8, l, " ");
            const sp = std.mem.lastIndexOfScalar(u8, t, ' ') orelse continue;
            var path = t[0..sp];
            if (std.mem.endsWith(u8, t, " obsolete") or std.mem.endsWith(u8, t, " remove-on-upgrade")) {
                const sp2 = std.mem.lastIndexOfScalar(u8, path, ' ') orelse continue;
                path = path[0..sp2];
            }
            if (restored.contains(path) and hits.items.len == 0) hits.append(a, path) catch {};
            continue;
        }
        in_conf = std.mem.startsWith(u8, l, "Conffiles:");
        if (std.mem.startsWith(u8, l, "Package: ")) name = l["Package: ".len..];
        if (std.mem.startsWith(u8, l, "Architecture: ")) arch = l["Architecture: ".len..];
    }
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

/// A restored path the package's file list names (its info/*.list), or
/// one ucf manages for it (its registry: configuration files such as
/// sshd_config that are no conffile).
fn packageHit(a: std.mem.Allocator, pkg: []const u8, restored: *const std.StringHashMapUnmanaged(void)) ?[]const u8 {
    const base = if (std.mem.findScalar(u8, pkg, ':')) |c| pkg[0..c] else pkg;
    for (ucfRegistry(a)) |e| if (std.mem.eql(u8, e[0], base) and restored.contains(e[1])) return e[1];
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

test "conffile owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status =
        \\Package: nginx-common
        \\Status: install ok installed
        \\Architecture: all
        \\Conffiles:
        \\ /etc/nginx/nginx.conf 0123456789abcdef0123456789abcdef
        \\ /etc/nginx/old.conf 0123456789abcdef0123456789abcdef obsolete
        \\Description: x
        \\ /etc/not-a-conffile 0123
        \\
        \\Package: other
        \\Architecture: amd64
        \\Conffiles:
        \\ /etc/other.conf 0123456789abcdef0123456789abcdef
        \\
    ;
    var restored: std.StringHashMapUnmanaged(void) = .empty;
    try restored.put(a, "/etc/nginx/old.conf", {});
    try restored.put(a, "/etc/not-a-conffile", {});
    var out: std.ArrayList([3][]const u8) = .empty;
    conffileOwnersIn(a, status, &restored, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("nginx-common", out.items[0][0]);
    try std.testing.expectEqualStrings("all", out.items[0][1]);
    try std.testing.expectEqualStrings("/etc/nginx/old.conf of its package nginx-common put back", out.items[0][2]);
}

test "ucf registry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = ucfParse(arena.allocator(), "openssh-server \t /etc/ssh/sshd_config\nbad\nx relative\n");
    try std.testing.expectEqual(@as(usize, 1), r.len);
    try std.testing.expectEqualStrings("openssh-server", r[0][0]);
    try std.testing.expectEqualStrings("/etc/ssh/sshd_config", r[0][1]);
}
