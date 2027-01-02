//! Units in a rollback (docs/rollback.md -> Units): the unit plan from the
//! transaction's snapshots (src/units/systemd.zig) and its actions around
//! the file steps, in this order:
//!
//!   1. stop units the session started, or whose unit file goes;
//!   (network state: step 13; the file steps)
//!   4. `daemon-reload` when the rollback changed unit files or systemd's
//!      configuration;
//!   5. the enablement back (`systemctl enable|mask|unmask`) for what PID 1
//!      did for the session's systemctl; then `reset-failed` of failed units
//!      it named or whose unit file goes;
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
const livemod = @import("../rollback/live.zig");
const unattended = @import("../rollback/unattended.zig");
const script = @import("../rollback/script.zig");
const view = @import("../cmd/view.zig");
const pathclass = @import("../pathclass.zig");
const txpkg = @import("../pkg/txpkg.zig");
const json = @import("../events/json.zig");
const Value = @import("../view/jsonread.zig").Value;

pub const Opts = struct {
    no_units: bool = false,
    /// For rollback.sh: plan against the session's end, not the live state
    /// (the script checks the live state itself).
    against_end: bool = false,
    /// The newest finished rollback of the session, whatever its target
    /// (its transaction directory): units it put back and that changed
    /// since are left as they are.
    prev_dir: ?[]const u8 = null,
    /// A boot part (`recover --boot`, `recover --late`, R1-R3): the plan
    /// from the links on disk (no call to PID 1); the enablement goes
    /// back as files (`linkFiles`), the boot after the reboot applies it.
    /// No other unit call at boot.
    at_boot: bool = false,
    /// Unattended (D17): a stop that has not finished within this many ms
    /// is followed by `systemctl kill --signal=SIGKILL` and reported, so
    /// a hanging stop cannot hold the network back (0: no limit but
    /// systemctl's own 120 s).
    stop_limit_ms: u32 = 0,
};

pub const Outcome = enum {
    done,
    failed,
    not_needed,
    skipped,
    listed,
    /// A restart not done: the unit is a per-connection instance of a
    /// socket with Accept=yes (`detail`); new connections use the
    /// restored file.
    per_connection,
};

pub const Result = struct {
    verb: []const u8,
    unit: []const u8,
    reason: []const u8,
    outcome: Outcome,
    detail: []const u8 = "",
    /// Done as link files at boot (linkFiles), not by systemctl.
    as_files: bool = false,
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
    /// `P.socket` -> whether `P@I.service` is a connection (askSockets).
    sockets: std.StringHashMapUnmanaged(bool) = .empty,
    /// Restarted by this run.
    restarted: std.StringHashMapUnmanaged(void) = .empty,
    /// Active sockets that listen elsewhere since the daemon-reload.
    moved: []const []const u8 = &.{},
    ok: bool = true,
    /// The state the rollback goes back to (before the session, or the
    /// checkpoint's).
    base: ?systemd.Snapshot = null,
    at_checkpoint: bool = false,
    /// The snapshot the plan was judged against (the session's end for
    /// rollback.sh, else live, as this run found it).
    now: ?systemd.Snapshot = null,
    /// The last known state before that: what the newest finished rollback
    /// left, else the session's end (null: it crashed).
    last: ?systemd.Snapshot = null,
    /// The session's end, whatever a rollback left (null: it crashed).
    end: ?systemd.Snapshot = null,
    m: *const model.Model,
    /// A dry run: what the run, started now, would restart (`preview`).
    would: ?Candidates = null,
    /// ... and start with them (`takenAlong`).
    along: []const systemd.Action = &.{},
    dry: bool = false,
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

/// The unit plan of rollback plan `p` of `m` (transaction dir `txdir`).
pub fn prepare(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, txdir: []const u8, o: Opts) Prep {
    var pp = Prep{ .a = a, .o = o, .m = m };
    var touched: std.StringHashMapUnmanaged(void) = .empty;
    var left: std.StringHashMapUnmanaged(?u32) = .empty;
    var links: std.ArrayList(systemd.Link) = .empty; // put back, or left by the session where they go
    var reload = false;
    var host: ?livemod.Host = livemod.Host.init(a, 0) catch null;
    for (p.steps) |s| {
        const rec = if (s.kind == .remove or s.kind == .unlink) m.obj(s.obj).final else m.obj(s.obj).original;
        const target = if (rec) |r| Value.str(r.get("link")) else null;
        for ([_]?[]const u8{ s.path, s.from }) |maybe| {
            const path = maybe orelse continue;
            if (systemd.needsReload(path)) reload = true;
            if (systemd.unitOfPath(path)) |u| pp.files.put(a, u, {}) catch {};
            if (!remade(&host, m, s, path)) pp.covered.put(a, path, {}) catch {};
            const link: ?systemd.Link = if (target) |t| .{ .path = path, .target = t } else null;
            if (link) |l| links.append(a, l) catch {};
            // (An alias is only a name of another unit: nothing goes with it.)
            if (topUnitFile(path)) |u| if (!systemd.isAlias(a, u, link)) touched.put(a, u, {}) catch {};
        }
        if (s.refused != null or s.kind == .times or s.kind == .unflag or s.kind == .flag) continue;
        if (s.from) |f| left.put(a, f, s.other) catch {};
        left.put(a, s.path, if (s.kind == .remove or s.kind == .unlink) null else s.obj) catch {};
    }
    pp.plan.reload = reload;
    pp.same_boot = m.sameBoot();
    const booted = systemd.booted();
    pp.sc = if (booted) systemd.systemctlPath() else null;
    const cp = script.checkpointOf(m);
    const bname = if (cp) |c| std.fmt.allocPrint(a, "systemd-cp-{d}.txt", .{c.n}) catch "" else "systemd-before.txt";
    const before = readSnap(a, txdir, bname) orelse {
        pp.why_not = if (!booted) "PID 1 is not systemd" else if (pp.sc == null) "no systemctl" else "no unit snapshot in the transaction (taken from phase 2 step 11 on)";
        return pp;
    };
    if (pp.sc == null) return notCompared(&pp, if (booted) "no systemctl" else "PID 1 is not systemd");
    pp.base = before;
    pp.at_checkpoint = cp != null;
    // The session's end.
    const after: ?systemd.Snapshot = readSnap(a, txdir, "systemd-after.txt");
    // What nothing the session left running named after L (docs/rollback.md
    // -> The session's end, row 12): as it was at L.
    const at_l: ?systemd.Snapshot = switch (m.base()) {
        .end => null,
        .start => before,
        .left => readSnap(a, txdir, "systemd-left.txt"),
    };
    // rollback.sh is written against the session's end (the script checks
    // the live state itself): no live snapshot then.
    // The early part at boot: no call to PID 1 for the plan (it must not
    // wait); the units of the session's end snapshot (active states are
    // not compared after a reboot), the links read from disk.
    const early_now: ?systemd.Snapshot = if (o.at_boot and !o.against_end) blk: {
        const ln = systemd.takeLinks(a) catch break :blk null;
        break :blk .{ .units = if (after orelse at_l) |e| e.units else before.units, .links = ln.links };
    } else null;
    const live = (if (o.against_end) after else null) orelse early_now orelse systemd.take(a) catch {
        return notCompared(&pp, "systemctl list-units failed");
    };
    const known = [_]systemd.Snapshot{ before, at_l orelse before, after orelse live, live, .{ .links = links.items } };
    var typed = [2]systemd.Names{ .empty, .empty };
    for (m.systemctl_left.items) |argv| systemd.namedUnits(a, argv, &typed[0]) catch {};
    for (m.systemctl.items) |argv| systemd.namedUnits(a, argv, &typed[1]) catch {};
    const late = systemd.meant(a, &typed[0], &known) catch typed[0];
    const named = systemd.meant(a, &typed[1], &known) catch typed[1];
    var end: ?systemd.Snapshot = if (at_l) |l| systemd.leftOf(a, l, after orelse live, &late) catch after else after;
    if (m.from) |f| if (end) |e| {
        // What earlier rollbacks to checkpoints put back is as it was then.
        const now_live = (if (o.against_end) null else live) orelse systemd.take(a) catch live;
        var cps: std.ArrayList(systemd.Snapshot) = .empty;
        for (f.cps) |seq| for (m.checkpoints.items) |c| if (c.seq == seq) {
            if (readSnap(a, txdir, std.fmt.allocPrint(a, "systemd-cp-{d}.txt", .{c.n}) catch continue)) |x| cps.append(a, x) catch {};
        };
        end = systemd.putBack(a, e, cps.items, now_live) catch e;
    };
    const now = if (o.against_end) end orelse live else live;
    const prev = if (o.prev_dir) |d| readSnap(a, d, "systemd-after.txt") else null;
    pp.now = now;
    pp.last = prev orelse end;
    pp.end = end;
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    var it = touched.keyIterator();
    while (it.next()) |u| names.put(a, u.*, {}) catch {};
    const snaps = [_]systemd.Snapshot{ before, end orelse now, now };
    for (snaps) |s| for (s.units) |u| names.put(a, u.name, {}) catch {};
    askSockets(&pp, names.keys(), &snaps);
    var removed: std.StringHashMapUnmanaged(void) = .empty;
    for (names.keys()) |u| if (systemd.owns(&touched, u) and systemd.connectionOf(&pp.sockets, u) == null and !hasFile(&pp, &left, u)) {
        // (Loaded in the state rolled back to: a generator made its file, from
        // /etc/init.d/x say, and makes it again once the session's is gone.)
        if (if (before.unit(u)) |x| !std.mem.eql(u8, x.load, "loaded") else true) removed.put(a, u, {}) catch {};
    };
    // (No `P@*` in rollback.sh where an instance keeps a file of its own.)
    var tb: [512]u8 = undefined;
    for (names.keys()) |u| _ = !removed.contains(u) and removed.remove(systemd.templateOf(&tb, u) orelse "");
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
        .script = o.against_end,
        .prev = prev,
    }, now) catch {
        return notCompared(&pp, "out of memory");
    };
    return pp;
}

/// The live units could not be looked at: those the session named, and those whose files
/// the rollback changes, are left as they are, each named, and that is an exception.
fn notCompared(pp: *Prep, why: []const u8) Prep {
    pp.why_not = why;
    var us = pp.files.clone(pp.a) catch pp.files;
    for (pp.m.systemctl.items) |argv| systemd.namedUnits(pp.a, argv, &us) catch {};
    var out: std.ArrayList(systemd.Left) = .empty;
    var it = us.keyIterator();
    while (it.next()) |u| out.append(pp.a, .{ .unit = u.*, .what = "left as it is", .why = why }) catch {};
    pp.plan.left = out.items;
    pp.ok = us.count() == 0 or pp.o.no_units;
    return pp.*;
}

/// The step removes a unit link that the log saw made (by deb-systemd-helper), but the
/// file there is another one: PID 1 took the link away and made it again, and no event says
/// so (`systemctl disable`, `enable`; for a rollback too). The step does not know that
/// file; the snapshots judge the link, as one that PID 1 alone made.
fn remade(host: *?livemod.Host, m: *const model.Model, s: planmod.Step, path: []const u8) bool {
    if (s.kind != .remove and s.kind != .unlink or !systemd.isUnitLinkPath(path)) return false;
    const h = if (host.*) |*x| x else return false;
    const st = (h.lookup(path, false) catch return false) orelse return false;
    const w = livemod.Want.fromKey(m.obj(s.obj).id orelse return false, m.meta.get("filesystems") orelse .null) orelse return false;
    return !h.holds(&st, path, w);
}

/// The unit links in the log that the plan does not judge: there is none, or
/// their unit is the same at the start and at the end (changed after it).
pub fn leftLinks(pp: *Prep) void {
    for (pp.m.notes.items) |n| if (n.kind == .unit_link) {
        const u = for ([_]?systemd.Snapshot{ pp.base, pp.end orelse pp.now }) |s| {
            const l = for (if (s) |x| x.links else continue) |l| (if (std.mem.eql(u8, l.path, n.path.?)) break l) else continue;
            break systemd.linkUnit(l).unit;
        } else systemd.unitOfPath(n.path.?) orelse n.path.?;
        if (pp.why_not.len == 0) if (!systemd.sameLinks(systemd.linksOf(pp.a, pp.base.?, u, &pp.covered) catch continue, systemd.linksOf(pp.a, pp.end orelse pp.now.?, u, &pp.covered) catch continue)) continue;
        for (pp.plan.left) |l| {
            if (std.mem.eql(u8, l.unit, u)) break;
        } else pp.plan.left = std.mem.concat(pp.a, systemd.Left, &.{ pp.plan.left, &.{.{ .unit = u, .what = "left as it is", .why = if (pp.why_not.len > 0) pp.why_not else n.text }} }) catch continue;
    };
}

/// Has `u` a unit file once the plan is done: its own or its template's, a
/// regular file or a link to one (a mask is none)? `left`: what the steps
/// leave at the paths they touch; elsewhere, what is on disk.
fn hasFile(pp: *Prep, left: *const std.StringHashMapUnmanaged(?u32), u: []const u8) bool {
    var b: [512]u8 = undefined;
    for ([_][]const u8{ u, systemd.templateOf(&b, u) orelse u }) |n| for (systemd.unit_dirs) |d| {
        var p = std.fmt.allocPrintSentinel(pp.a, "{s}/{s}", .{ d, n }, 0) catch continue;
        if (left.get(p)) |i| {
            const o = pp.m.obj(i orelse continue);
            if (std.mem.eql(u8, o.kind, "file")) return true;
            const to = Value.str((o.original orelse continue).get("link")) orelse continue;
            p = pp.a.dupeSentinel(u8, std.fs.path.resolveAlloc(pp.a, &.{ d, to }) catch continue, 0) catch continue;
        } else if (std.mem.startsWith(u8, d, "/lib/")) continue; // (is /usr/lib)
        var st: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, p, 0, &st) catch continue;
        if ((st.mode & sys.S_IFMT) == sys.S_IFREG) return true;
    };
    return false;
}

/// Which `P.socket` of the instances in `names` takes connections: each in
/// `snaps`, unless it is loaded and says Accept=no. Asked once.
fn askSockets(pp: *Prep, names: []const []const u8, snaps: []const systemd.Snapshot) void {
    var ask: std.ArrayList([]const u8) = .empty;
    var b: [512]u8 = undefined;
    for (names) |u| if (systemd.socketOf(&b, u)) |k| for (snaps) |s| if (s.unit(k)) |x| if (!pp.sockets.contains(k)) {
        ask.append(pp.a, x.name) catch {};
        pp.sockets.put(pp.a, x.name, true) catch {};
    };
    if (ask.items.len == 0 or pp.o.at_boot) return;
    var why: []const u8 = "";
    for (show(pp, "Id,LoadState,Accept", ask.items, &why) orelse return) |*x|
        if (std.mem.eql(u8, x.get("LoadState") orelse "", "loaded") and std.mem.eql(u8, x.get("Accept") orelse "", "no"))
            pp.sockets.put(pp.a, x.get("Id") orelse continue, false) catch {};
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

/// Lines for the header and the dry run: what the unit plan will do. (What is
/// left, a run (`runs`) knows after its starts: resultText.)
pub fn planText(pp: *const Prep, txt: *std.ArrayList(u8), runs: bool) void {
    const a = pp.a;
    const pre = if (pp.o.no_units) "  units (not done: --no-units): " else "  units: ";
    if (pp.why_not.len > 0) {
        if (pp.sc != null or pp.plan.left.len > 0) txt.print(a, "  units: not rolled back: {s}{s}\n", .{ pp.why_not, if (pp.o.at_boot or pp.sc == null) "" else "; services the restored files affect are restarted all the same" }) catch {};
        if (pp.plan.reload) txt.appendSlice(a, "  units: daemon-reload after the files (unit files change)\n") catch {};
        restartText(pp, txt, pre);
        if (!runs) for (pp.plan.left) |l| txt.print(a, "  units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
        return;
    }
    if (pp.o.at_boot) {
        // R1, R3: at boot only the enablement links, as files; no call to
        // PID 1. A runtime link in /run is the reboot's to discard.
        for (pp.plan.disable) |x| if (!x.runtime) txt.print(a, "{s}{s} {s} as files ({s})\n", .{ pre, "disable", x.unit, x.reason }) catch {};
        for (pp.plan.enablement) |x| if (!x.runtime) txt.print(a, "{s}{s} {s} as files ({s})\n", .{ pre, @tagName(x.kind), x.unit, x.reason }) catch {};
        for (pp.plan.left) |l| txt.print(a, "  units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
        if (pp.plan.stop.len > 0 or pp.plan.start.len > 0 or pp.plan.reload or pp.plan.reset_failed.len > 0)
            txt.appendSlice(a, "  units: at boot no unit is stopped, started or reloaded: the boot after the files are back applies them\n") catch {};
        return;
    }
    var stop: std.ArrayList(systemd.Action) = .empty;
    for (pp.plan.stop) |x| if (!isDown(@constCast(pp), x.unit)) stop.append(a, x) catch {};
    groupLine(txt, a, pre, "stop", stop.items);
    for (pp.plan.disable) |x| txt.print(a, "{s}disable{s} {s} ({s})\n", .{ pre, if (x.runtime) " --runtime" else "", x.unit, x.reason }) catch {};
    if (pp.plan.reload) txt.print(a, "  units: daemon-reload after the files (unit files change)\n", .{}) catch {};
    for (pp.plan.enablement) |x| txt.print(a, "{s}{s}{s} {s} ({s})\n", .{ pre, @tagName(x.kind), if (x.runtime) " --runtime" else "", x.unit, x.reason }) catch {};
    for (pp.plan.reset_failed) |x| if (isFailed(@constCast(pp), x.unit)) {
        txt.print(a, "{s}reset-failed {s} ({s})\n", .{ pre, x.unit, x.reason }) catch {};
        if (x.start) txt.print(a, "{s}start {s} ({s})\n", .{ pre, x.unit, was_up }) catch {};
    };
    groupLine(txt, a, pre, "start", pp.plan.start);
    restartText(pp, txt, pre);
    groupLine(txt, a, pre, "start", pp.along);
    if (!runs) for (pp.plan.left) |l| txt.print(a, "  units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
    if (pp.plan.after_reboot) txt.appendSlice(a, "  units: the host rebooted since the session: active states are not compared; units follow the enablement put back\n") catch {};
}

/// The restarts of a dry run.
fn restartText(pp: *const Prep, txt: *std.ArrayList(u8), pre: []const u8) void {
    const w = pp.would orelse return;
    if (w.err) |e| txt.print(pp.a, "  units: which services the restored files affect is not known, so not which are restarted: {s}\n", .{e}) catch {};
    for (w.list) |c| if (c.per_connection) |s|
        txt.print(pp.a, "  units: {s}: " ++ per_connection_text, .{ c.unit, s, c.why }) catch {}
    else {
        if (c.failed) txt.print(pp.a, "{s}reset-failed {s} ({s})\n", .{ pre, c.unit, c.why }) catch {};
        if (c.up) txt.print(pp.a, "{s}restart {s} ({s})\n", .{ pre, c.unit, c.why }) catch {};
    };
}

const was_up = "active before it failed";

const per_connection_text = "not restarted (per-connection, spawned by {s} with Accept=yes; new connections use the restored file; {s})\n";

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
        else if (r.as_files)
            txt.print(a, "units: {s} {s} as files ({s}): {s}\n", .{ pastTense(r.verb), r.unit, r.reason, r.detail }) catch {}
        else
            txt.print(a, "units: {s} {s} ({s})\n", .{ pastTense(r.verb), r.unit, r.reason }) catch {},
        .failed => txt.print(a, "units: {s} {s} failed: {s}\n", .{ r.verb, r.unit, r.detail }) catch {},
        .skipped => txt.print(a, "units: {s} {s} not done: {s}\n", .{ r.verb, r.unit, r.detail }) catch {},
        .listed => txt.print(a, "units: not done (--no-units): {s} {s} ({s})\n", .{ r.verb, r.unit, r.reason }) catch {},
        .per_connection => txt.print(a, "units: {s}: " ++ per_connection_text, .{ r.unit, r.detail, r.reason }) catch {},
        .not_needed => {},
    };
    for (pp.plan.left) |l| txt.print(a, "units: {s}: {s}, {s}\n", .{ l.unit, l.what, l.why }) catch {};
    if (pp.plan.after_reboot and !pp.o.at_boot) txt.appendSlice(a, "units: the host rebooted since the session: active states were not compared\n") catch {};
}

fn pastTense(v: []const u8) []const u8 {
    const m = [_][2][]const u8{
        .{ "stop", "stopped" },                           .{ "start", "started" },   .{ "restart", "restarted" }, .{ "enable", "enabled" },
        .{ "disable", "disabled" },                       .{ "mask", "masked" },     .{ "unmask", "unmasked" },   .{ "daemon-reload", "daemon-reload done" },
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

const env = systemd.env;

const Ran = struct { ok: bool, out: []const u8, timed_out: bool = false };

/// Run systemctl ARGS (logged first, synced: a rollback of this rollback
/// knows the units it acted on), within 120 s.
fn systemctl(pp: *Prep, lg: ?*exec.Log, args: []const []const u8, log: bool) Ran {
    return systemctlT(pp, lg, args, log, 120_000);
}

fn systemctlT(pp: *Prep, lg: ?*exec.Log, args: []const []const u8, log: bool, limit: u64) Ran {
    const a = pp.a;
    const sc = pp.sc orelse return .{ .ok = false, .out = "no systemctl" };
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, std.mem.span(sc)) catch return .{ .ok = false, .out = "out of memory" };
    argv.appendSlice(a, args) catch return .{ .ok = false, .out = "out of memory" };
    if (log) if (lg) |l| l.command(std.mem.span(sc), argv.items) catch return .{ .ok = false, .out = "cannot write the rollback's log" };
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return .{ .ok = false, .out = "out of memory" };
    for (argv.items, 0..) |x, i| z[i] = (a.dupeSentinel(u8, x, 0) catch return .{ .ok = false, .out = "out of memory" }).ptr;
    const r = sys.runCaptureMax(a, z, &env, null, 1 << 20, limit) catch return .{ .ok = false, .out = "systemctl could not be started" };
    const t = std.mem.trim(u8, r.out, "\n ");
    const last = if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| t[i + 1 ..] else t;
    const to_text = std.fmt.allocPrint(a, "not finished in {d} s", .{(limit + 999) / 1000}) catch "timed out";
    return .{ .ok = r.status == 0 and !r.timed_out, .out = if (r.timed_out) to_text else last, .timed_out = r.timed_out };
}

/// Stop a unit; unattended, within the stop limit,
/// then SIGKILL to what is left of it (the stop job then finishes).
fn stopUnit(pp: *Prep, lg: ?*exec.Log, unit: []const u8) Ran {
    if (pp.o.stop_limit_ms == 0) return systemctl(pp, lg, &.{ "stop", unit }, true);
    const r = systemctlT(pp, lg, &.{ "stop", unit }, true, pp.o.stop_limit_ms);
    if (!r.timed_out) return r;
    _ = systemctl(pp, lg, &.{ "kill", "--signal=SIGKILL", unit }, true);
    const w = systemctlT(pp, null, &.{ "stop", unit }, false, 10_000);
    const secs = pp.o.stop_limit_ms / 1000;
    return .{
        .ok = false,
        .out = std.fmt.allocPrint(pp.a, "not stopped within {d} s: killed (SIGKILL){s}", .{ secs, if (w.ok and isDown(pp, unit)) ", now inactive" else ", still not stopped" }) catch "not stopped in time: killed",
    };
}

fn isFailed(pp: *Prep, unit: []const u8) bool {
    return systemctl(pp, null, &.{ "is-failed", "--quiet", unit }, false).ok;
}

fn isActive(pp: *Prep, unit: []const u8) bool {
    const r = systemctl(pp, null, &.{ "is-active", "--quiet", unit }, false);
    return r.ok;
}

/// Nothing of the unit runs, it is not on its way there or down, and it has
/// no job (a start that waits for another unit; its number is on the last
/// line): what the file steps wait for.
fn isDown(pp: *Prep, unit: []const u8) bool {
    const s = systemctl(pp, null, &.{ "show", "--value", "-p", "ActiveState", "-p", "Job", unit }, false).out;
    return std.mem.eql(u8, s, "inactive") or std.mem.eql(u8, s, "failed");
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

/// Whether a unit action is left to do now (a rerun with every file step
/// done goes on for these): a stop of an active unit, a start of an
/// inactive one, an enablement the live links still need, a failed state
/// to reset, what went down with a unit that is up again.
pub fn pending(pp: *Prep) bool {
    if (pp.why_not.len > 0 or pp.o.no_units) return false;
    if (pp.plan.disable.len > 0 or pp.plan.enablement.len > 0) return true;
    // At boot no call to PID 1 (R1, R3): only the links count.
    if (pp.o.at_boot) return false;
    for (pp.plan.stop) |x| if ((pp.same_boot or x.any_boot) and !isDown(pp, x.unit)) return true;
    if (pp.same_boot) {
        for (pp.plan.start) |x| if (!isActive(pp, x.unit)) return true;
    }
    for (pp.plan.reset_failed) |x| if (isFailed(pp, x.unit)) return true;
    return takenAlong(pp).len > 0;
}

/// Step 1, before the file steps (with the disables: see Plan.disable).
pub fn stopPhase(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.why_not.len > 0) return;
    defer for (pp.plan.disable) |x| enablement(pp, lg, x);
    for (pp.plan.stop) |x| act(pp, lg, "stop", x.unit, x.reason, !isDown(pp, x.unit));
    // Another unit's stop may start it (OnSuccess=, Upholds=). (One that failed hangs again.)
    if (pp.ok and !pp.o.no_units) for (pp.plan.stop) |x|
        if (!isDown(pp, x.unit)) act(pp, lg, "stop", x.unit, "started again by another unit", true);
}

fn inRun(p: []const u8) bool {
    return std.mem.startsWith(u8, p, "/run/");
}

fn hasLink(ls: []const systemd.Link, l: systemd.Link) bool {
    for (ls) |m| if (std.mem.eql(u8, l.path, m.path) and std.mem.eql(u8, l.target, m.target)) return true;
    return false;
}

fn linkAt(ls: []const systemd.Link, path: []const u8) ?systemd.Link {
    for (ls) |m| if (std.mem.eql(u8, m.path, path)) return m;
    return null;
}

/// R1 (phase 3 step 5): at boot the enablement the session changed goes
/// back as files; the boot after the reboot reads it (no call to PID 1).
/// Per unit of the plan's enablement actions: a link the session left
/// that the state rolled back to did not have is removed (logged, its
/// target saved, synced first), a link it had that is missing is made
/// (its `.wants` directory first; logged and synced first, its identity
/// after). Each only while the live link is the session's (removal) or
/// the name is free (creation): else left and reported. Links in /run
/// are left: the reboot discards them. Returns how many links changed.
pub fn linkFiles(pp: *Prep, lg: *exec.Log) usize {
    if (pp.why_not.len > 0) return 0;
    const a = pp.a;
    var n_all: usize = 0;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const systemd.Action{ pp.plan.disable, pp.plan.enablement }) |xs| for (xs) |x| {
        if (seen.contains(x.unit)) continue;
        seen.put(a, x.unit, {}) catch {};
        const verb = @tagName(x.kind);
        const r = putLinks(pp, lg, x, true);
        n_all += r.removed + r.made;
        if (r.failed) |f| {
            pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .failed, .detail = f });
        } else if (r.left.len > 0) {
            pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .skipped, .detail = r.left });
        } else if (r.removed + r.made == 0) {
            pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .not_needed });
        } else {
            pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .done, .as_files = true, .detail = std.fmt.allocPrint(a, "{d} link{s} removed, {d} made; the next boot applies them", .{ r.removed, if (r.removed == 1) "" else "s", r.made }) catch "" });
        }
    };
    return n_all;
}

const Put = struct { removed: usize, made: usize, left: []const u8, failed: ?[]const u8 };

/// One unit's links as in `x.want`, those of `x.had` beyond it removed
/// (`boot`: none in /run).
fn putLinks(pp: *Prep, lg: *exec.Log, x: systemd.Action, boot: bool) Put {
    const a = pp.a;
    const live = liveLinks(pp, x.unit);
    var removed: usize = 0;
    var made: usize = 0;
    var left: std.ArrayList(u8) = .empty;
    var failed: ?[]const u8 = null;
    // Removals: links the session left, not in the state rolled back to.
    for (x.had) |h| {
        // A link the file plan restores (deb-systemd-helper's) is its.
        if ((boot and inRun(h.path)) or hasLink(x.want, h) or pp.covered.contains(h.path)) continue;
        const l = linkAt(live, h.path) orelse continue;
        if (!std.mem.eql(u8, l.target, h.target)) {
            left.print(a, "{s}{s} points to {s} (changed after the session)", .{ if (left.items.len > 0) "; " else "", h.path, l.target }) catch {};
            continue;
        }
        lg.linkRemoval(h.path) catch {
            failed = "cannot write the rollback's log";
            break;
        };
        const pz = a.dupeSentinel(u8, h.path, 0) catch continue;
        sys.unlinkat(sys.AT_FDCWD, pz, 0) catch if (sys.last_errno != sys.ENOENT) {
            failed = std.fmt.allocPrint(a, "cannot remove {s} (errno {d})", .{ h.path, sys.last_errno }) catch "cannot remove a link";
            break;
        };
        removed += 1;
    }
    // Creations: links of the state rolled back to that are missing.
    if (failed == null) for (x.want) |w| {
        if ((boot and inRun(w.path)) or pp.covered.contains(w.path)) continue;
        if (linkAt(live, w.path)) |l| {
            if (!std.mem.eql(u8, l.target, w.target) and !hasLink(x.had, l))
                left.print(a, "{s}{s} points to {s} (changed after the session)", .{ if (left.items.len > 0) "; " else "", w.path, l.target }) catch {};
            if (std.mem.eql(u8, l.target, w.target) or !hasLink(x.had, l)) continue;
        }
        const dir = std.fs.path.dirname(w.path) orelse continue;
        const dz = a.dupeSentinel(u8, dir, 0) catch continue;
        var st: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, dz, sys.AT_SYMLINK_NOFOLLOW, &st)) |_| {} else |_| {
            const seq = lg.dirCreate(dir) catch {
                failed = "cannot write the rollback's log";
                break;
            };
            sys.mkdirat(sys.AT_FDCWD, dz, 0o755) catch if (sys.last_errno != sys.EEXIST) {
                failed = std.fmt.allocPrint(a, "cannot create {s} (errno {d})", .{ dir, sys.last_errno }) catch "cannot create a directory";
                break;
            };
            lg.createdIdentity(dir, seq) catch {};
        }
        const seq = lg.linkCreate(w.path, w.target) catch {
            failed = "cannot write the rollback's log";
            break;
        };
        const pz = a.dupeSentinel(u8, w.path, 0) catch continue;
        const tz = a.dupeSentinel(u8, w.target, 0) catch continue;
        sys.symlinkat(tz, sys.AT_FDCWD, pz) catch {
            // Already there as wanted (made since the links were read).
            var lb: [4096]u8 = undefined;
            if (sys.last_errno == sys.EEXIST) {
                if (sys.readlinkat(sys.AT_FDCWD, pz, &lb)) |t| {
                    if (std.mem.eql(u8, t, w.target)) continue;
                } else |_| {}
            }
            failed = std.fmt.allocPrint(a, "cannot make {s} (errno {d})", .{ w.path, sys.last_errno }) catch "cannot make a link";
            break;
        };
        lg.createdIdentity(w.path, seq) catch {};
        made += 1;
    };
    return .{ .removed = removed, .made = made, .left = left.items, .failed = failed };
}

/// Unattended (D17): after a forced sshd or PAM file, sshd reads its
/// configuration again (`reload ssh.service` when active), even when
/// other unit steps were skipped. Not when this run already restarted or
/// reloaded it or its socket (afterPhase: the port of `ssh.socket` comes
/// from `sshd_config`), and never at boot (sshd starts later, from the
/// restored files).
pub fn sshReload(pp: *Prep, lg: ?*exec.Log) void {
    if (pp.o.at_boot or pp.sc == null) return;
    const why = "a forced sshd or PAM file (unattended)";
    for (pp.results.items) |r| {
        if (r.outcome != .done) continue;
        const ssh = pathclass.isSshUnit(r.unit);
        const verb = std.mem.eql(u8, r.verb, "restart") or std.mem.eql(u8, r.verb, "reload") or std.mem.eql(u8, r.verb, "start");
        if (ssh and verb) return;
    }
    if (!isActive(pp, pathclass.sshService())) return pp.add(.{ .verb = "reload", .unit = pathclass.sshService(), .reason = why, .outcome = .not_needed, .detail = "not running" });
    const r = systemctl(pp, lg, &.{ "reload", pathclass.sshService() }, true);
    pp.add(.{ .verb = "reload", .unit = pathclass.sshService(), .reason = why, .outcome = if (r.ok) .done else .failed, .detail = r.out });
}

/// The rest of the line of `b` that begins with `k`.
fn lineOf(b: []const u8, k: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, b, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, k)) return l[k.len..];
    return null;
}

/// What the active sockets listen on: Id -> its `systemctl show`. null: not known.
fn listening(pp: *Prep) ?std.StringArrayHashMapUnmanaged([]const u8) {
    var out: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var why: []const u8 = "";
    var it = std.mem.splitSequence(u8, showText(pp, "Id,ActiveState,Listen", &.{"*.socket"}, &why) orelse return null, "\n\n");
    while (it.next()) |b| {
        const id = lineOf(b, "Id=") orelse continue;
        if (std.mem.eql(u8, lineOf(b, "ActiveState=") orelse "", "active")) out.put(pp.a, id, std.mem.trim(u8, b, "\n")) catch return null;
    }
    return out;
}

/// daemon-reload; after a file step in /etc also for the generators, which
/// read files there: a socket's addresses may come from one
/// (`ssh.socket`'s port from `sshd_config`).
fn reloadUnits(pp: *Prep, lg: ?*exec.Log, restored: *const Restored) void {
    const unit_files = pp.plan.reload or pp.plan.enablement.len > 0 or pp.plan.disable.len > 0;
    var it = restored.keyIterator();
    const etc = !pp.o.no_units and while (it.next()) |k| {
        if (under(k.*, "/etc")) break true;
    } else false;
    if (!unit_files and !etc) return;
    const was = if (etc) listening(pp) else null;
    const r = systemctl(pp, lg, &.{"daemon-reload"}, false);
    if (unit_files or !r.ok) pp.add(.{ .verb = "daemon-reload", .unit = "", .reason = "unit files changed", .outcome = if (r.ok) .done else .failed, .detail = r.out });
    if (!etc) return;
    const now = listening(pp);
    if (was == null or now == null) return pp.add(.{ .verb = "restart", .unit = "(the sockets whose addresses changed)", .reason = "", .outcome = .failed, .detail = "systemctl show failed" });
    var out: std.ArrayList([]const u8) = .empty;
    for (was.?.keys(), was.?.values()) |id, b| if (now.?.get(id)) |x| if (!std.mem.eql(u8, b, x)) out.append(pp.a, id) catch {};
    pp.moved = out.items;
}

/// Steps 4-7, after the file steps. `p`, `st`:
/// the file plan and its outcome (which paths went back).
pub fn afterPhase(pp: *Prep, lg: ?*exec.Log, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    if (pp.sc == null) return; // not systemd
    const restored = restoredBy(pp, p, st, acted);
    reloadUnits(pp, lg, &restored);
    // Restarts need no snapshot: the live units and the restored paths
    // (a session whose unit snapshot failed at its start still gets
    // sshd restarted for /etc/default/ssh put back).
    if (pp.why_not.len > 0) return restarts(pp, lg, candidates(pp, &restored));
    // A unit stopped before the files that runs again (something
    // started it while the files went back).
    if (!pp.o.no_units) for (pp.plan.stop) |x|
        if (!isDown(pp, x.unit)) act(pp, lg, "stop", x.unit, "active again after the files", true);
    for (pp.plan.enablement) |x| enablement(pp, lg, x);
    for (pp.plan.reset_failed) |x| if (isFailed(pp, x.unit)) {
        act(pp, lg, "reset-failed", x.unit, x.reason, true);
        if (x.start) act(pp, lg, "start", x.unit, was_up, true);
    };
    // Before the starts: what they start (or pull in) reads the files that
    // are back.
    const cands = candidates(pp, &restored);
    for (pp.plan.start) |x| act(pp, lg, "start", x.unit, x.reason, !isActive(pp, x.unit));
    restarts(pp, lg, cands);
    for (takenAlong(pp)) |x| act(pp, lg, "start", x.unit, x.reason, true);
}

/// What went down with a unit that this run started or restarted (a dry run:
/// would), or that the session stopped and is up again, in any boot: up in the
/// state rolled back to, down now, and with one of those in a property that
/// takes it along; until nothing is added. Not what somebody stopped: up in
/// `last`, down in `now`, the other up there. None is left as not named.
fn takenAlong(pp: *Prep) []const systemd.Action {
    const a = pp.a;
    var up: systemd.Names = .empty;
    for (pp.results.items) |r| if ((r.outcome == .done or r.outcome == .listed) and (std.mem.eql(u8, r.verb, "start") or std.mem.eql(u8, r.verb, "restart"))) up.put(a, r.unit, {}) catch {};
    if (pp.dry) {
        for (pp.plan.start) |x| up.put(a, x.unit, {}) catch {};
        for (pp.plan.reset_failed) |x| if (x.start and isFailed(pp, x.unit)) up.put(a, x.unit, {}) catch {};
        if (pp.would) |w| for (w.list) |c| if (c.up and c.per_connection == null) up.put(a, c.unit, {}) catch {};
    }
    for (pp.plan.left) |l| if (std.mem.eql(u8, l.why, systemd.up_again)) up.put(a, l.unit, {}) catch {};
    const base = pp.base orelse return &.{};
    const began = pp.now orelse return &.{};
    if (up.count() == 0) return &.{};
    var out: std.ArrayList(systemd.Action) = .empty;
    var why: []const u8 = "systemctl list-units failed";
    const all: ?[]const Props = if (systemd.take(a) catch null) |now| blk: {
        var down: std.ArrayList([]const u8) = .empty;
        for (base.units) |u| if (base.up(u.name) and systemd.actedType(u.name) and now.down(u.name) and !up.contains(u.name) and systemd.connectionOf(&pp.sockets, u.name) == null) down.append(a, u.name) catch {};
        break :blk if (down.items.len == 0) &.{} else show(pp, "Id," ++ along_props, down.items, &why);
    } else null;
    if (all == null) pp.add(.{ .verb = "start", .unit = "(what went down with the units started)", .reason = "", .outcome = .failed, .detail = why });
    var n: usize = 0;
    while (n != up.count()) {
        n = up.count();
        for (all orelse &.{}) |*x| if (x.get("Id")) |id| if (!up.contains(id)) {
            const stopped = (pp.last orelse systemd.Snapshot{}).up(id) and !began.active(id);
            var it = std.mem.tokenizeScalar(u8, along_props, ',');
            const with = find: while (it.next()) |k| {
                var deps = std.mem.tokenizeScalar(u8, x.get(k) orelse "", ' ');
                while (deps.next()) |d| if (up.contains(d) and !(stopped and began.active(d))) break :find d;
            } else continue;
            up.put(a, id, {}) catch return out.items;
            out.append(a, .{ .kind = .start, .unit = id, .reason = std.fmt.allocPrint(a, "went down with {s}", .{with}) catch "went down with it" }) catch {};
        };
    }
    var left: std.ArrayList(systemd.Left) = .empty;
    for (pp.plan.left) |l| if (!has(out.items, l.unit) or std.mem.startsWith(u8, l.what, "enablement")) left.append(a, l) catch {};
    pp.plan.left = left.items;
    return out.items;
}
const along_props = "Requires,Requisite,BindsTo,PartOf,StopPropagatedFrom";

/// `systemctl VERB UNIT` if `needed`, reported (with --no-units: listed).
fn act(pp: *Prep, lg: ?*exec.Log, verb: []const u8, unit: []const u8, reason: []const u8, needed: bool) void {
    if (pp.o.no_units or !needed) return pp.add(.{ .verb = verb, .unit = unit, .reason = reason, .outcome = if (needed or (pp.o.no_units and !std.mem.eql(u8, verb, "stop"))) .listed else .not_needed });
    const r = if (std.mem.eql(u8, verb, "stop")) stopUnit(pp, lg, unit) else systemctl(pp, lg, &.{ verb, unit }, true);
    if (std.mem.eql(u8, verb, "start")) pp.started.put(pp.a, unit, {}) catch {};
    pp.add(.{ .verb = verb, .unit = unit, .reason = reason, .outcome = if (r.ok) .done else .failed, .detail = r.out });
}

fn enablement(pp: *Prep, lg: ?*exec.Log, x: systemd.Action) void {
    const verb = @tagName(x.kind);
    if (pp.o.no_units) {
        pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .listed });
        return;
    }
    const live = liveLinks(pp, x.unit);
    if (systemd.sameLinks(live, x.want)) {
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
    // Compared, not believed: systemctl goes by [Install], which need not
    // name the links the unit had (add-wants, an [Install] since edited).
    const got = liveLinks(pp, x.unit);
    if (!systemd.sameLinks(got, x.want)) {
        var y = x;
        y.had = got;
        if (lg) |l| _ = putLinks(pp, l, y, false);
        _ = systemctl(pp, lg, &.{"daemon-reload"}, false);
        if (!systemd.sameLinks(liveLinks(pp, x.unit), x.want))
            return pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .failed, .detail = "its links are not as they were" });
    }
    pp.add(.{ .verb = verb, .unit = x.unit, .reason = x.reason, .outcome = .done });
    if (pp.same_boot) return;
    // Another boot: the unit follows the enablement put back.
    const on = x.kind == .enable or (x.kind == .unmask and x.want.len > 0);
    const off = x.kind == .disable or x.kind == .mask;
    if (off and !isDown(pp, x.unit)) {
        act(pp, lg, "stop", x.unit, "its enablement went back", true);
    } else if (on and !isActive(pp, x.unit)) {
        act(pp, lg, "start", x.unit, "its enablement went back", true);
    }
}

// ------------------------------------------------------------ restarts

/// Not RuntimeDirectory=: systemd makes that directory itself at the
/// unit's start, so putting it back is all a restart would do for it.
const dir_props = [_]struct { prop: []const u8, root: []const u8 }{
    .{ .prop = "StateDirectory", .root = "/var/lib" },
    .{ .prop = "CacheDirectory", .root = "/var/cache" },
    .{ .prop = "LogsDirectory", .root = "/var/log" },
    .{ .prop = "ConfigurationDirectory", .root = "/etc" },
};
const Props = std.StringHashMapUnmanaged([]const u8);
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
fn affected(a: std.mem.Allocator, props: *const Props, restored: *const Restored, pkg_files: *const std.StringHashMapUnmanaged([]const u8)) ?[]const u8 {
    if (props.get("FragmentPath")) |f| {
        if ((restored.get(f) orelse .gone) != .gone) return std.fmt.allocPrint(a, "{s} put back", .{f}) catch "its unit file was put back";
        if (pkg_files.get(f)) |why| return why;
    }
    if (props.get("DropInPaths")) |d| for (pathsIn(a, d)) |x| if ((restored.get(x) orelse .gone) != .gone) return std.fmt.allocPrint(a, "{s} put back", .{x}) catch "a drop-in was put back";
    for (path_props) |pn| if (props.get(pn)) |v| for (pathsIn(a, v)) |x| {
        var it = restored.keyIterator();
        while (it.next()) |r| if (under(r.*, x)) return std.fmt.allocPrint(a, "{s} put back ({s})", .{ r.*, pn }) catch "a path it uses was put back";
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

/// What is at a path once its steps are done.
const At = enum { file, dir, gone };
const Restored = std.StringHashMapUnmanaged(At);

/// What the restored paths affect: paths put back by this run (in a dry
/// run: to do), or by an interrupted earlier one (its restarts may not
/// have happened).
fn restoredBy(pp: *Prep, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) Restored {
    var restored: Restored = .empty;
    for (p.steps, 0..) |s, i| {
        if (s.kind == .times) continue;
        const by_earlier = acted.len > i and acted[i];
        if (!(st[i].tag == .ran or pp.dry and st[i].tag == .todo or st[i].tag == .forced or (by_earlier and st[i].tag == .done))) continue;
        const at: At = if (s.kind == .remove or s.kind == .unlink) .gone else if (std.mem.eql(u8, pp.m.obj(s.obj).kind, "dir")) .dir else .file;
        if (s.from) |f| restored.put(pp.a, f, if (s.kind == .exchange) at else .gone) catch {};
        restored.put(pp.a, s.path, at) catch {};
    }
    return restored;
}

fn candidates(pp: *Prep, restored: *const Restored) Candidates {
    const now = systemd.take(pp.a) catch return .{ .list = &.{}, .err = if (restored.count() > 0) "systemctl list-units failed" else null };
    const c = restartCandidates(pp, restored, now);
    if (c.err != null) return c;
    // The report: failed, was active, and nothing here is known to help.
    const what = std.fmt.allocPrint(pp.a, "failed, was active {s}; nothing the rollback put back is known to affect it", .{if (pp.at_checkpoint) "at the checkpoint" else "before the session"}) catch return c;
    for (now.units) |u| if (u.isFailed() and systemd.actedType(u.name) and (pp.base orelse break).active(u.name) and !has(pp.plan.reset_failed, u.name) and !has(c.list, u.name)) {
        pp.plan.left = std.mem.concat(pp.a, systemd.Left, &.{ pp.plan.left, &.{.{ .unit = u.name, .what = what, .why = "left as it is" }} }) catch return c;
    };
    return c;
}

fn has(xs: anytype, unit: []const u8) bool {
    for (xs) |x| if (std.mem.eql(u8, x.unit, unit)) return true;
    return false;
}

/// A dry run: which units the run, started now, would restart.
pub fn preview(pp: *Prep, p: planmod.Plan, st: []const planmod.Status, acted: []const bool) void {
    pp.dry = true;
    if (pp.sc == null or pp.o.at_boot) return;
    pp.would = candidates(pp, &restoredBy(pp, p, st, acted));
    pp.along = takenAlong(pp);
}

/// Does this rollback stop `unit` (after a reboot: with its enablement)?
/// (A run that acts has: asked where nothing was stopped.)
fn stops(pp: *const Prep, unit: []const u8) bool {
    if (has(pp.plan.stop, unit)) return true;
    if (!pp.same_boot) for ([_][]const systemd.Action{ pp.plan.disable, pp.plan.enablement }) |xs| for (xs) |x|
        if ((x.kind == .disable or x.kind == .mask) and std.mem.eql(u8, x.unit, unit)) return true;
    return false;
}

/// Restarts of active services a restored path affects (and sockets
/// whose own file went back).
fn restarts(pp: *Prep, lg: ?*exec.Log, cands: Candidates) void {
    const a = pp.a;
    if (cands.err) |e| {
        // Not decided is not "none affected": a failed action (exit 4).
        pp.add(.{ .verb = "restart", .unit = "(the services the restored files affect)", .reason = "", .outcome = .failed, .detail = e });
    }
    for (cands.list) |c| {
        if (pp.restarted.contains(c.unit)) continue;
        pp.restarted.put(a, c.unit, {}) catch {};
        if (c.per_connection) |sock| {
            pp.add(.{ .verb = "restart", .unit = c.unit, .reason = c.why, .outcome = .per_connection, .detail = sock });
            continue;
        }
        // (systemd refuses a unit that hit its start limit.)
        if (c.failed) act(pp, lg, "reset-failed", c.unit, c.why, true);
        if (c.up) act(pp, lg, "restart", c.unit, c.why, true);
    }
    for (pp.moved) |u| if (!pp.restarted.contains(u) and !pp.started.contains(u)) act(pp, lg, "restart", u, "it listens elsewhere since the files are back", true);
}

const Candidate = struct {
    unit: []const u8,
    why: []const u8,
    /// A per-connection instance: the socket with Accept=yes that spawned
    /// it. Never restarted for a file it read (the restart would cut its
    /// connection); the next connection reads the restored file.
    per_connection: ?[]const u8 = null,
    /// Reset first; restarted only if `up` (in the state rolled back to).
    failed: bool = false,
    up: bool = true,
};
/// `err`: the services could not be read (`list` is then the sockets only).
const Candidates = struct { list: []const Candidate, err: ?[]const u8 = null };

/// Active services (not stopped or started by this rollback), and failed
/// ones that were not in the state rolled back to, that the restored paths
/// affect, with why; and such sockets whose own unit file or
/// drop-in went back (a socket reads its `Listen*` only when it starts:
/// `ssh.socket` with the session's port would keep it).
fn restartCandidates(pp: *Prep, restored: *const Restored, now: systemd.Snapshot) Candidates {
    const a = pp.a;
    var out: std.ArrayList(Candidate) = .empty;
    if (restored.count() == 0) return .{ .list = out.items };
    // Units whose own files (unit file, drop-ins) were put back.
    const own = ownUnits(a, restored);
    var services: std.ArrayList([]const u8) = .empty;
    for (now.units) |u| {
        // (A dry run: systemd reads the unit's file again once it is back.)
        const failed = u.isFailed() and !(pp.base orelse now).failed(u.name) and !has(pp.plan.reset_failed, u.name);
        if (!(u.isActive() or failed) or !(std.mem.eql(u8, u.load, "loaded") or pp.dry and systemd.owns(&own, u.name))) continue;
        if (pp.started.contains(u.name) or (pp.dry or pp.o.no_units) and stops(pp, u.name)) continue;
        if (std.mem.endsWith(u8, u.name, ".socket")) {
            if (systemd.owns(&own, u.name)) out.append(a, .{ .unit = u.name, .why = own_why, .failed = failed, .up = !failed or pp.base.?.active(u.name) }) catch {};
            continue;
        }
        if (!std.mem.endsWith(u8, u.name, ".service")) continue;
        services.append(a, u.name) catch {};
    }
    if (services.items.len == 0) return .{ .list = out.items };
    // Properties of the active services, one systemctl call.
    const names = comptime blk: {
        var n: [:0]const u8 = "Id,FragmentPath,DropInPaths";
        for (path_props) |x| n = n ++ "," ++ x;
        for (dir_props) |x| n = n ++ "," ++ x.prop;
        break :blk n;
    };
    var why_not: []const u8 = "";
    const blocks = show(pp, names, services.items, &why_not) orelse return .{ .list = out.items, .err = why_not };
    const pkg_files = packageFiles(a, blocks, restored);
    askSockets(pp, services.items, &.{now});
    for (blocks) |*b| {
        const id = b.get("Id") orelse continue;
        const why = (if (systemd.owns(&own, id)) own_why else null) orelse
            affected(a, b, restored, &pkg_files) orelse continue;
        const failed = now.failed(id);
        out.append(a, .{ .unit = id, .why = why, .failed = failed, .up = !failed or pp.base.?.active(id), .per_connection = systemd.connectionOf(&pp.sockets, id) }) catch {};
    }
    return .{ .list = out.items };
}

/// `systemctl show` of `units` (or patterns), the properties `names`. null:
/// not known (`why`).
fn showText(pp: *Prep, names: [*:0]const u8, units: []const []const u8, why: *[]const u8) ?[]const u8 {
    const a = pp.a;
    why.* = "systemctl show could not run";
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    argv.appendSlice(a, &.{ pp.sc orelse return null, "show", "-p", names, "--" }) catch return null;
    for (units) |x| argv.append(a, (a.dupeSentinel(u8, x, 0) catch return null).ptr) catch return null;
    const z = a.allocSentinel(?[*:0]const u8, argv.items.len, null) catch return null;
    @memcpy(z, argv.items);
    const r = sys.runCaptureMax(a, z, &env, null, 16 << 20, 60_000) catch return null;
    if (r.status != 0) {
        why.* = std.fmt.allocPrint(a, "systemctl show failed (exit {d})", .{r.status}) catch "systemctl show failed";
        return null;
    }
    return r.out;
}

/// As showText, per unit its properties.
fn show(pp: *Prep, names: [*:0]const u8, units: []const []const u8, why: *[]const u8) ?[]const Props {
    const a = pp.a;
    // Blocks separated by an empty line, in the order asked.
    var blocks: std.ArrayList(Props) = .empty;
    var it = std.mem.splitSequence(u8, showText(pp, names, units, why) orelse return null, "\n\n");
    while (it.next()) |b| {
        var cur: Props = .empty;
        var li = std.mem.splitScalar(u8, b, '\n');
        while (li.next()) |line| {
            const eq = std.mem.findScalar(u8, line, '=') orelse continue;
            cur.put(a, line[0..eq], line[eq + 1 ..]) catch {};
        }
        blocks.append(a, cur) catch return null;
    }
    return blocks.items;
}

/// rollback.sh's unit actions, decided when it is written (at session
/// end: against the session's end state); null: none, not even a reload.
pub fn scriptUnits(a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, txdir: []const u8) ?script.Units {
    var pp = prepare(a, m, p, txdir, .{ .against_end = true });
    var acts: std.ArrayList(script.UnitAct) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    const boot = m.bootId();
    if (pp.why_not.len == 0) {
        for (pp.plan.stop) |x| acts.append(a, .{ .verb = "stop", .unit = x.unit, .reason = x.reason, .pre = true, .any_boot = x.any_boot }) catch {};
        for (pp.plan.disable) |x| acts.append(a, linkAct(a, x, true)) catch {};
        for (pp.plan.enablement) |x| acts.append(a, linkAct(a, x, false)) catch {};
        for (pp.plan.reset_failed) |x| acts.append(a, .{ .verb = "reset-failed", .unit = x.unit, .reason = x.reason, .pre = false, .was_up = x.start }) catch {};
        for (pp.plan.start) |x| acts.append(a, .{ .verb = "start", .unit = x.unit, .reason = x.reason, .pre = false }) catch {};
        for (pp.plan.left) |l| left.append(a, std.fmt.allocPrint(a, "units: {s}: {s}, {s}", .{ l.unit, l.what, l.why }) catch continue) catch {};
    }
    // The restarts need no unit snapshot (rollback.sh checks that each
    // unit is active), as in afterPhase. Only for configuration in /run
    // (`runtime`): none after a reboot, which discarded it.
    if (pp.why_not.len == 0 or pp.sc != null)
        for (scriptRestarts(&pp, m, p)) |c| acts.append(a, .{ .verb = "restart", .unit = c.unit, .reason = c.why, .pre = false, .runtime = c.rc_only, .was_up = c.was_up }) catch {};
    return .{ .boot_id = boot, .reload = pp.plan.reload, .acts = acts.items, .left = left.items };
}

const own_why = "its unit file or a drop-in changed";

const ScriptRestart = struct {
    unit: []const u8,
    why: []const u8,
    rc_only: bool,
    was_up: bool,
};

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
            // Services; sockets only for their own unit file or drop-in.
            const own = std.mem.eql(u8, why, own_why);
            const sock = std.mem.endsWith(u8, u, ".socket") and !std.mem.endsWith(u8, u, "@.socket");
            if (!(sock and own) and (!std.mem.endsWith(u8, u, ".service") or std.mem.endsWith(u8, u, "@.service"))) return;
            if (systemd.connectionOf(&pq.sockets, u) != null) return;
            const up = if (pq.base) |b| b.active(u) else false;
            if (pq.now) |n| if (!n.active(u) and !(up and n.failed(u))) return;
            const k = ix.get(u) orelse blk: {
                ix.put(al, u, o.items.len) catch return;
                o.append(al, .{ .unit = u, .why = why, .rc_only = rc, .was_up = up }) catch return;
                break :blk o.items.len - 1;
            };
            if (!rc) o.items[k].rc_only = false;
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
            const u = systemd.unitOfPath(path) orelse continue;
            add(a, &out, &index, pp, u, own_why, rc);
            var one: std.StringHashMapUnmanaged(void) = .empty;
            one.put(a, u, {}) catch {};
            if (pp.now) |n| for (n.units) |x| if (systemd.owns(&one, x.name)) add(a, &out, &index, pp, x.name, own_why, rc);
        }
    }
    if (restored.count() == 0) return out.items;
    // Packages: those the session changed, and owners of restored conffiles.
    var pkgs: std.ArrayList([3][]const u8) = .empty; // name, arch, why
    if (m.meta.get("packages")) |pk| for (txpkg.readChanges(a, pk) catch &.{}) |ch|
        pkgs.append(a, .{ ch.name, ch.arch, std.fmt.allocPrint(a, "its package {s} changed", .{ch.name}) catch continue }) catch {};
    conffileOwners(a, &restored, &pkgs);
    // Files a package manages through ucf.
    for (ucfRegistry(a)) |e| if (restored.contains(e[1])) {
        pkgs.append(a, .{ e[0], "", std.fmt.allocPrint(a, "{s} of its package {s} put back", .{ e[1], e[0] }) catch continue }) catch {};
    };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (pkgs.items) |pk| {
        const key = std.fmt.allocPrint(a, "{s}:{s}", .{ pk[0], pk[1] }) catch continue;
        if ((seen.getOrPut(a, key) catch continue).found_existing) continue;
        if (!validPkg(pk[0]) or (pk[1].len > 0 and !validPkg(pk[1]))) continue;
        // The package's units (its file list as the session left it).
        var units: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{
            std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}.list", .{pk[0]}) catch continue,
            if (pk[1].len > 0) std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}:{s}.list", .{ pk[0], pk[1] }) catch continue else "",
        }) |lp| {
            if (lp.len == 0) continue;
            const text = view.readAll(a, lp, 256 << 20) catch continue;
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| {
                if (topUnitFile(line)) |u| units.append(a, u) catch {};
            }
        }
        for (units.items) |u| add(a, &out, &index, pp, u, pk[2], false);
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
        .want = linkLines(a, x.want, &.{}),
        .want_only = linkLines(a, x.want, x.had),
    };
}

/// "PATH TARGET" of each link of `xs` not in `ys` (links with a space or
/// newline are left out: systemd escapes them in unit names).
fn linkLines(a: std.mem.Allocator, xs: []const systemd.Link, ys: []const systemd.Link) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (xs) |l| {
        if (hasLink(ys, l)) continue;
        if (std.mem.findAny(u8, l.path, " \n") != null or std.mem.findAny(u8, l.target, "\n") != null) continue;
        out.append(a, std.fmt.allocPrint(a, "{s} {s}", .{ l.path, l.target }) catch continue) catch {};
    }
    return out.items;
}

/// Fragment path -> why, for active services whose package (the one that
/// ships their unit file) had a file put back.
fn packageFiles(a: std.mem.Allocator, blocks: []const Props, restored: *const Restored) std.StringHashMapUnmanaged([]const u8) {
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
    const r = sys.runCaptureMax(a, z, &env, null, 4 << 20, 60_000) catch return out;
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
fn packageHit(a: std.mem.Allocator, pkg: []const u8, restored: *const Restored) ?[]const u8 {
    const base = if (std.mem.findScalar(u8, pkg, ':')) |c| pkg[0..c] else pkg;
    for (ucfRegistry(a)) |e| if (std.mem.eql(u8, e[0], base) and restored.contains(e[1])) return e[1];
    for (pkg) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-' or c == ':')) return null;
    const lp = std.fmt.allocPrint(a, "/var/lib/dpkg/info/{s}.list", .{pkg}) catch return null;
    const text = view.readAll(a, lp, 256 << 20) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    // Directories are in every package's list: a file only.
    while (it.next()) |line| if (restored.get(line) == .file) return line;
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

test "affected: a runtime directory put back affects no unit" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: std.StringHashMapUnmanaged([]const u8) = .empty;
    // Debian 13's ssh.service, with a state directory added.
    var props: std.StringHashMapUnmanaged([]const u8) = .empty;
    try props.put(a, "FragmentPath", "/usr/lib/systemd/system/ssh.service");
    try props.put(a, "ExecStart", "{ path=/usr/sbin/sshd ; argv[]=/usr/sbin/sshd -D $SSHD_OPTS ; ignore_errors=no }");
    try props.put(a, "EnvironmentFiles", "/etc/default/ssh (ignore_errors=yes)");
    try props.put(a, "RuntimeDirectory", "sshd");
    try props.put(a, "StateDirectory", "hgt-state");
    var run: Restored = .empty;
    try run.put(a, "/run/sshd", .dir);
    try run.put(a, "/run/sshd/x", .file);
    try T.expect(affected(a, &props, &run, &none) == null);
    // What systemd does not make again: a file under StateDirectory=.
    var state: Restored = .empty;
    try state.put(a, "/var/lib/hgt-state/db", .file);
    try T.expectEqualStrings("/var/lib/hgt-state/db put back (StateDirectory)", affected(a, &props, &state, &none).?);
    // Nor is the property asked for or judged at all.
    for (dir_props) |dp| try T.expect(!std.mem.eql(u8, dp.prop, "RuntimeDirectory"));
}

test "affected: a drop-in that goes, one that is put back" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: std.StringHashMapUnmanaged([]const u8) = .empty;
    var props: Props = .empty;
    try props.put(a, "Id", "a@1.service");
    try props.put(a, "DropInPaths", "/etc/systemd/system/a@.service.d/x.conf /etc/systemd/system/a@.service.d/y.conf");
    var r: Restored = .empty;
    // Its drop-in goes: systemd names it only until it reads the files again.
    try r.put(a, "/etc/systemd/system/a@.service.d/x.conf", .gone);
    try T.expect(affected(a, &props, &r, &none) == null);
    try r.put(a, "/etc/systemd/system/a@.service.d/y.conf", .file);
    try T.expectEqualStrings("/etc/systemd/system/a@.service.d/y.conf put back", affected(a, &props, &r, &none).?);
}

test "hasFile: what the steps leave, else what is on disk; a mask is none" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: model.Model = undefined; // (its objects only)
    m.objs = .empty;
    try m.objs.append(a, .{ .origin = .pre });
    var pp = Prep{ .a = a, .o = .{}, .m = &m };
    var left: std.StringHashMapUnmanaged(?u32) = .empty;
    try T.expect(!hasFile(&pp, &left, "hgt-none.service"));
    try left.put(a, "/etc/systemd/system/hgt-none.service", null);
    try T.expect(!hasFile(&pp, &left, "hgt-none.service"));
    try left.put(a, "/usr/lib/systemd/system/hgt-none.service", 0);
    try T.expect(hasFile(&pp, &left, "hgt-none.service"));
    try left.put(a, "/usr/lib/systemd/system/hgt-t@.service", 0);
    try T.expect(hasFile(&pp, &left, "hgt-t@1.service") and !hasFile(&pp, &left, "hgt-t.service"));
}

test "top unit files" {
    try T.expectEqualStrings("x.service", topUnitFile("/usr/lib/systemd/system/x.service").?);
    try T.expect(topUnitFile("/etc/systemd/system/multi-user.target.wants/x.service") == null);
    try T.expect(topUnitFile("/etc/systemd/system/x.service.d") == null);
}

/// Units whose own files (unit file, drop-ins) are among `paths`.
fn ownUnits(a: std.mem.Allocator, paths: *const Restored) std.StringHashMapUnmanaged(void) {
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
