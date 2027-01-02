//! Rollback of network state (phase 2 step 13, docs/rollback.md ->
//! Network): the plan of src/net/plan.zig against a live snapshot,
//! checked with the file steps (a conflict stops the rollback before any
//! change, as a file's does), run after the units are stopped and before
//! the files: a firewall or route the session changed can cut access, so
//! it goes back first. Each action is logged (synced) before it runs, its
//! input kept in the rollback's net/, and the rollback's own snapshots
//! (net/before.txt, net/after.txt) record what it changed.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const snapshot = @import("snapshot.zig");
const diff = @import("diff.zig");
const attr = @import("attr.zig");
const planmod = @import("plan.zig");
const tools = @import("tools.zig");
const nfdel = @import("nfdel.zig");
const model = @import("../rollback/model.zig");
const netend = @import("end.zig");
const exec = @import("../rollback/exec.zig");
const json = @import("../events/json.zig");
const J = @import("../view/jsonread.zig");
const Value = J.Value;
const render = @import("../view/render.zig");

pub const Outcome = enum { done, failed };

pub const Result = struct {
    action: planmod.Action,
    outcome: Outcome,
    detail: []const u8 = "",
};

pub const Prep = struct {
    a: std.mem.Allocator,
    /// Why the network is not rolled back (reboot, no end snapshot).
    why_not: []const u8 = "",
    /// `why_not` leaves the host other than before the session: an
    /// exception (exit 4), as in rollback.sh.
    not_put_back: bool = false,
    /// The comparison got to its end: what is not in `plan` is not to do. Until then
    /// nothing is known, and that is an exception (as what is in no part read now).
    compared: bool = false,
    same_boot: bool = true,
    plan: planmod.Plan = .{},
    start: diff.Objects = .{},
    /// Parts not compared (missing in a snapshot or the live state).
    dropped: []const []const u8 = &.{},
    /// Objects that what the session left running may have changed after
    /// its command ended, not as at the start: what it left is not known
    /// (`running`: judged after the stop).
    unknown: []const []const u8 = &.{},
    running: bool = false,
    /// How many nf_tables commits the session's log lacks (attr.zig).
    missing: ?u32 = 0,
    /// Objects an earlier run of this rollback acted on (resume): its own
    /// half-done work is not a conflict.
    earlier: std.StringHashMapUnmanaged(void) = .empty,
    results: std.ArrayList(Result) = .empty,
    /// After the run: acted-on objects not as before the session.
    mismatches: std.ArrayList([]const u8) = .empty,
    ran: bool = false,
    ok: bool = true,

    pub fn any(pp: *const Prep) bool {
        return pp.plan.items.len > 0 or pp.why_not.len > 0 or pp.unknown.len > 0 or !pp.compared;
    }

    pub fn todo(pp: *const Prep) usize {
        return pp.plan.todo();
    }

    pub fn conflicts(pp: *const Prep) usize {
        return pp.plan.conflicts();
    }
};

/// The keys of objects an earlier run (its log `events`) acted on.
pub fn earlierKeys(pp: *Prep, events: []const u8) void {
    var it = std.mem.splitScalar(u8, events, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"objects\"") == null) continue;
        const v = J.parse(pp.a, line) catch continue;
        if (!std.mem.eql(u8, J.Value.str(v.get("op")) orelse "", "exec")) continue;
        const objs = v.get("objects") orelse continue;
        if (!objs.isArray()) continue;
        for (objs.array) |o| if (o == .string) pp.earlier.put(pp.a, o.string, {}) catch {};
    }
}

fn takeLive(a: std.mem.Allocator) ?snapshot.Snap {
    const t = snapshot.take(a) catch return null;
    return snapshot.parse(a, t.text) catch null;
}

const rebooted = "the host rebooted since the session: the boot set the network up again from the files it found; nothing is put back";

/// The network plan of `m` (transaction dir `txdir`, its log `events`),
/// judged against the live state. `earlier_events`: the log of the
/// interrupted run this one resumes, in `earlier_dir`.
/// `at_boot`: a boot part (R1, R3): no live snapshot (no program runs),
/// nothing compared or put back. `running`: what the session left running
/// runs, and will be stopped.
pub fn prepare(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, events: []const u8, mode: exec.Mode, earlier_events: []const u8, earlier_dir: ?[]const u8, at_boot: bool, running: bool) Prep {
    var pp = Prep{ .a = a };
    pp.same_boot = m.sameBoot();

    // A rollback's own network actions: not rolled back yet (its net/
    // snapshots and logged actions are there for a human).
    if (std.mem.eql(u8, Value.str(m.meta.get("kind")) orelse "", "rollback")) {
        if (netend.readTx(a, txdir, "before.txt") != null)
            pp.why_not = "network changes of a rollback are not rolled back (its net/before.txt has the state before it)";
        pp.compared = true;
        return pp;
    }
    // No end snapshot (its supervisor died, or could not save one): the
    // live state stands for it, in the session's boot and network
    // namespace; for a run that goes on, the state its first run found.
    const here = if (pp.same_boot) netend.sameNetns(m.meta) else null;
    var loaded = netend.load(a, m, txdir, events, null) catch return pp;
    var now: ?snapshot.Snap = null;
    if (switch (loaded) {
        .none => false,
        .no_end => true,
        .ends => |x| x.open,
    } and !at_boot and !running and here == true) {
        now = takeLive(a);
        const first: ?snapshot.Snap = if (earlier_dir) |d| (if (netend.readTx(a, d, "before.txt")) |t| snapshot.parse(a, t) catch null else null) else null;
        loaded = netend.load(a, m, txdir, events, first orelse now) catch return pp;
    }
    const x = switch (loaded) {
        .none => {
            pp.compared = true;
            return pp;
        },
        .no_end => {
            pp.compared = true; // (`not_put_back` says it)
            // Said only when the session may have changed the network.
            pp.why_not = if (!pp.same_boot)
                rebooted
            else if (running)
                "judged after the stop: what the session left running may still change it"
            else if (here == true)
                "the live network state cannot be read"
            else if (here == false)
                other_netns
            else
                "the session has no end snapshot of the network, and its record does not say in which network namespace it ran: nothing is put back (net/before.txt has the state before it)";
            pp.not_put_back = pp.same_boot and !running;
            return pp;
        },
        .ends => |x| x,
    };
    var dropped = x.dropped;
    const log = x.log;
    // Nothing of the session's, at its end or at a checkpoint that a rollback
    // went back to: no live snapshot needed.
    const cps = netend.atCheckpoints(a, m, txdir) catch return pp;
    var mine = x.unknown.len > 0;
    for (0..cps.len + 1) |i| {
        const at_i = if (i < cps.len) inParts(a, &cps[i], &x.s) catch return pp else x.eo;
        for (planmod.items(a, diff.diff(a, &x.so, &at_i) catch return pp, &log, &x.so, &at_i) catch return pp) |_| mine = true;
    }
    if (!mine) {
        pp.compared = true;
        return pp;
    }
    if (!pp.same_boot) {
        // Compared anyway, for the report; never acted on. The boot set
        // the network up from the files it found (the session's, if it
        // started before the rollback put them back).
        pp.why_not = rebooted;
        if (at_boot) return pp;
    }
    const l = now orelse (if (here == false) null else takeLive(a)) orelse {
        pp.why_not = if (here == false) other_netns else "the live network state cannot be read";
        pp.compared = true;
        pp.not_put_back = pp.same_boot;
        return pp;
    };
    // Every part of the end is one of the start (netend.load): what the live
    // state lacks goes from all three.
    const c2 = snapshot.common(a, &x.s, &l, &dropped) catch return pp;
    var uniq: std.ArrayList([]const u8) = .empty;
    for (dropped.items) |d| if (!attr.among(d, uniq.items)) uniq.append(a, d) catch {};
    pp.dropped = uniq.items;
    pp.start = diff.objects(a, &c2.s) catch return pp;
    const lo = diff.objects(a, &c2.e) catch return pp;
    const eo = putBack(a, inParts(a, &x.eo, &c2.s) catch return pp, cps, &c2.s, &lo) catch return pp;
    // What a process left running changed, with no snapshot at its end.
    var known: std.ArrayList([]const u8) = .empty;
    for (x.unknown) |k| if (!planmod.eqOpt(textOf(&pp.start, k), textOf(&lo, k))) known.append(a, k) catch {};
    pp.unknown = known.items;
    pp.running = running;
    const changes = diff.diff(a, &pp.start, &eo) catch return pp;
    var kept: std.ArrayList(planmod.Item) = .empty;
    for (planmod.items(a, changes, &log, &lo, &eo) catch return pp) |it| if (!attr.among(it.change.key, x.unknown)) kept.append(a, it) catch return pp;
    // What the session changed in a part that cannot be read now.
    for (planmod.items(a, diff.diff(a, &x.so, &x.eo) catch return pp, &log, &x.eo, &x.eo) catch return pp) |it| if (c2.s.sections.get(partOf(it.change.source, it.change.key)) == null) {
        var y = it;
        y.cannot = "its live state cannot be read";
        kept.append(a, y) catch return pp;
    };
    const its = kept.items;
    pp.missing = log.missing;
    // The live state stands for the end: only the generation says that
    // nobody changed nf_tables since (nothing says it of the rest), and an
    // object still as at L, or as a rollback to a checkpoint put it back,
    // is known.
    if (x.open and now != null) for (its) |*it| {
        const nf = it.change.source == .nft or it.change.source == .iptables_nft;
        if (it.verdict != .todo or nf and log.missing == 0) continue;
        it.not_known = if (x.known) |*k| !planmod.eqOpt(textOf(k, it.change.key), it.live) else true;
        for (cps) |*c| if (planmod.eqOpt(textOf(c, it.change.key), it.live)) {
            it.not_known = false;
        };
        if (it.not_known) it.verdict = .conflict;
    };
    earlierKeys(&pp, earlier_events);
    for (its) |*it| if (it.verdict == .conflict and pp.earlier.contains(it.change.key)) {
        it.verdict = .todo;
    };
    if (!pp.same_boot) {
        pp.plan = .{ .items = its };
        for (its) |*it| it.blocked = "not after a reboot";
        pp.compared = true;
        return pp;
    }
    pp.plan = planmod.plan(a, its, &pp.start, mode == .force) catch return pp;
    pp.compared = true;
    return pp;
}

const other_netns = "this is not the network namespace the session ran in: nothing is compared or put back (run the rollback there)";

fn textOf(o: *const diff.Objects, key: []const u8) ?[]const u8 {
    return if (o.get(key)) |x| x.text else null;
}

/// Run the plan's actions. `dirfd`: the rollback transaction's directory.
pub fn run(pp: *Prep, gpa: std.mem.Allocator, lg: *exec.Log, dirfd: sys.fd_t, crash: ?exec.Crash) void {
    const a = pp.a;
    if (pp.plan.actions.len == 0) return;
    pp.ran = true;
    // The rollback's own start, durable before its first action (kept
    // from the first run when resuming).
    if (sys.openat(dirfd, "net/before.txt", sys.O_RDONLY | sys.O_CLOEXEC, 0)) |fd| sys.close(fd) else |_| {
        const r = snapshot.save(gpa, dirfd, "before");
        if (r.err) |why| {
            pp.ok = false;
            pp.results.append(a, .{ .action = pp.plan.actions[0], .outcome = .failed, .detail = std.fmt.allocPrint(a, "cannot save the network state before acting ({s}): nothing done", .{why}) catch "" }) catch {};
            return;
        }
    }
    var ob: [64 << 10]u8 = undefined;
    for (pp.plan.actions, 0..) |x, i| {
        if (i == 1) if (crash) |c| if (c.point == .after_net_action) c.now();
        var keys: std.ArrayList([]const u8) = .empty;
        for (x.items) |k| keys.append(a, pp.plan.items[k].change.key) catch {};
        if (x.backend == .netlink) {
            const what = if (x.chain.len > 0)
                std.fmt.allocPrint(a, "nf_tables: delete chain {s} {s} {s}", .{ x.family, x.table, x.chain }) catch ""
            else
                std.fmt.allocPrint(a, "nf_tables: delete table {s} {s}", .{ x.family, x.table }) catch "";
            lg.netCommand("netlink", &.{what}, keys.items) catch {
                fail(pp, x, "cannot log it");
                continue;
            };
            var errno: u32 = 0;
            nfdel.delete(x.family, x.table, if (x.chain.len > 0) x.chain else null, &errno) catch |e| {
                if (e == error.Kernel and errno == sys.ENOENT) {
                    pp.results.append(a, .{ .action = x, .outcome = .done, .detail = "already gone" }) catch {};
                    continue;
                }
                fail(pp, x, if (e == error.Kernel)
                    std.fmt.allocPrint(a, "the kernel refused it (errno {d}{s})", .{ errno, if (errno == 16) ": not empty or in use" else "" }) catch ""
                else
                    @errorName(e));
                continue;
            };
            pp.results.append(a, .{ .action = x, .outcome = .done }) catch {};
            continue;
        }
        const tool = x.backend.tool();
        const exe = tools.find(a, tool) orelse {
            fail(pp, x, std.fmt.allocPrint(a, "{s} is not installed", .{tool}) catch "");
            continue;
        };
        // The input, kept with the rollback (what it ran, for a human).
        var in_fd: ?sys.fd_t = null;
        if (x.input.len > 0) {
            const name = std.fmt.allocPrintSentinel(a, "net/action-{d}.txt", .{i}, 0) catch continue;
            const fd = sys.openat(dirfd, name, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch {
                fail(pp, x, "cannot write its input");
                continue;
            };
            in_fd = fd;
            // Never a run with a part of it.
            sys.writeAll(fd, x.input) catch {
                fail(pp, x, "cannot write its input");
                sys.close(fd);
                continue;
            };
            _ = sys.lseek(fd, 0, 0) catch {};
        }
        defer if (in_fd) |fd| sys.close(fd);
        var argv: std.ArrayList([]const u8) = .empty;
        argv.append(a, tool) catch {};
        argv.appendSlice(a, x.args) catch {};
        if (x.input.len > 0) argv.append(a, std.fmt.allocPrint(a, "<net/action-{d}.txt", .{i}) catch "") catch {};
        lg.netCommand(exe, argv.items, keys.items) catch {
            fail(pp, x, "cannot log it");
            continue;
        };
        const r = tools.runIn(a, tool, x.args, &ob, true, in_fd, 30_000) catch {
            fail(pp, x, std.fmt.allocPrint(a, "{s} could not be started", .{tool}) catch "");
            continue;
        };
        if (r.timed_out) {
            fail(pp, x, std.fmt.allocPrint(a, "{s} did not finish in 30 s", .{tool}) catch "");
        } else if (r.status != 0) {
            fail(pp, x, std.fmt.allocPrint(a, "{s} failed (exit {d}): {s}", .{ tool, r.status, firstLine(r.out) }) catch "");
        } else pp.results.append(a, .{ .action = x, .outcome = .done }) catch {};
    }
    // What the network is now: the rollback's own end, and the check that
    // every object acted on is as before the session.
    const after = snapshot.save(gpa, dirfd, "after");
    _ = after;
    verify(pp);
}

fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \n\r\t");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

fn fail(pp: *Prep, x: planmod.Action, why: []const u8) void {
    pp.ok = false;
    pp.results.append(pp.a, .{ .action = x, .outcome = .failed, .detail = why }) catch {};
}

fn verify(pp: *Prep) void {
    const a = pp.a;
    const l = takeLive(a) orelse snapshot.Snap{};
    const lo = diff.objects(a, &l) catch diff.Objects{};
    for (pp.plan.actions) |x| for (x.items) |k| {
        const it = pp.plan.items[k];
        // (Not read: not verified, whatever was there before the session.)
        if (!snapshot.usable(l.status(partOf(it.change.source, it.change.key))) or !planmod.eqOpt(textOf(&lo, it.change.key), it.change.before)) {
            pp.mismatches.append(a, it.change.key) catch {};
            pp.ok = false;
        }
    };
}

fn labelA(a: std.mem.Allocator, it: planmod.Item) []const u8 {
    return render.netLabel(a, @tagName(it.change.source), it.change.key);
}

fn whyNot(pp: *const Prep) ?[]const u8 {
    if (pp.why_not.len > 0) return pp.why_not;
    return if (pp.compared) null else "could not be compared with the live state: nothing is put back";
}

/// Plan lines ("  network: ...").
pub fn planText(pp: *const Prep, txt: *std.ArrayList(u8)) void {
    const a = pp.a;
    if (whyNot(pp)) |w| txt.print(a, "  network: {s}\n", .{w}) catch {};
    for (pp.plan.items) |it| {
        const what = switch (it.change.what) {
            .added => "remove",
            .removed => "put back",
            .changed => "restore",
        };
        if (it.cannot) |why| {
            if (it.verdict != .done) txt.print(a, "  network: {s}: cannot be put back: {s}\n", .{ labelA(a, it), why }) catch {};
        } else if (it.blocked) |why| {
            if (it.verdict != .done) txt.print(a, "  network: {s}: left: {s}\n", .{ labelA(a, it), why }) catch {};
        } else switch (it.verdict) {
            .done => {},
            .todo => txt.print(a, "  network: {s} {s}\n", .{ what, labelA(a, it) }) catch {},
            .conflict => txt.print(a, "  network: {s}: a conflict: {s}\n", .{ labelA(a, it), it.conflictWhy() }) catch {},
        }
    }
    missingText(pp, txt, "  ");
    unknownText(pp, txt, "  ");
    for (pp.dropped) |d| txt.print(a, "  network: {s} not compared\n", .{d}) catch {};
}

/// The commits the log lacks, and the objects that no commit of the
/// session in it explains.
fn missingText(pp: *const Prep, txt: *std.ArrayList(u8), indent: []const u8) void {
    var said = false;
    for (pp.plan.items) |it| {
        if (it.attribution.by != .process and !it.attribution.unexplained) continue;
        if (!said) if (pp.missing) |n| if (n > 0) txt.print(pp.a, "{s}network: the log lacks {d} nf_tables commit{s}: the session's last one, or somebody's since\n", .{ indent, n, if (n == 1) "" else "s" }) catch {};
        said = true;
        const who = render.safe(pp.a, std.mem.join(pp.a, ", ", it.attribution.outside) catch "") catch "";
        if (!it.attribution.unexplained) {
            // It goes back although somebody else changed it too.
            if (who.len > 0 and it.verdict != .done and inActions(pp, it)) txt.print(pp.a, "{s}network: {s}: " ++ script.ALSO ++ "\n", .{ indent, labelA(pp.a, it), who }) catch {};
            continue;
        }
        txt.print(pp.a, "{s}network: {s}: {s}{s}\n", .{ indent, labelA(pp.a, it), who, if (who.len > 0) " changed it too; the last change may be the session's" else "no commit in the log explains it" }) catch {};
    }
}

fn unknownText(pp: *const Prep, txt: *std.ArrayList(u8), indent: []const u8) void {
    for (pp.unknown) |k| txt.print(pp.a, "{s}network: {s}: {s}\n", .{ indent, k, if (pp.running) "judged after the stop: what the session left running may still change it" else "left: what the session left running changed it, and its state at the session's end is not known" }) catch {};
}

/// The end `eo` as rollbacks to checkpoints left it: an object that is now
/// as at one of them (`cps`, the newest rollback's first) was put back
/// there; the rest is as the session left it.
fn putBack(a: std.mem.Allocator, eo: diff.Objects, cps: []const diff.Objects, s: *const snapshot.Snap, lo: *const diff.Objects) !diff.Objects {
    if (cps.len == 0) return eo;
    var o = diff.Objects{};
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const at = try a.alloc(diff.Objects, cps.len);
    for (cps, at) |*c, *x| x.* = try inParts(a, c, s);
    const all = try a.alloc(*const diff.Objects, cps.len + 1);
    all[0] = &eo;
    for (at, all[1..]) |*x, *y| y.* = x;
    for (all) |l| for (l.list.items) |x| {
        if ((try seen.getOrPut(a, x.key)).found_existing) continue;
        const now: ?[]const u8 = if (lo.get(x.key)) |q| q.text else null;
        const from = for (at) |*c| {
            const v: ?[]const u8 = if (c.get(x.key)) |q| q.text else null;
            if (if (v == null) now == null else now != null and std.mem.eql(u8, v.?, now.?)) break v;
        } else if (eo.get(x.key)) |q| q.text else null;
        if (from) |v| try o.add(a, x.source, x.key, v);
    };
    return o;
}

/// Of `eo`, the objects of the parts `s` has.
fn inParts(a: std.mem.Allocator, eo: *const diff.Objects, s: *const snapshot.Snap) !diff.Objects {
    var o = diff.Objects{};
    for (eo.list.items) |x| {
        if (s.sections.get(partOf(x.source, x.key)) != null) try o.add(a, x.source, x.key, x.text);
    }
    return o;
}

/// The snapshot's part that has the object.
fn partOf(source: diff.Source, key: []const u8) []const u8 {
    const legacy = source == .legacy;
    const v6 = std.mem.indexOf(u8, key, " ip6 ") != null;
    return switch (source) {
        .nft => "nft.txt",
        .iptables_nft, .legacy => if (v6) (if (legacy) "ip6tables-legacy.txt" else "ip6tables-nft.txt") else (if (legacy) "iptables-legacy.txt" else "iptables-nft.txt"),
        .ipset => "ipset.txt",
        .link => "link.json",
        .addr => "addr.json",
        .route => if (std.mem.startsWith(u8, key, "route6")) "route6.json" else "route4.json",
        .rule => if (std.mem.startsWith(u8, key, "rule6")) "rule6.json" else "rule4.json",
    };
}

/// Report lines after the run.
pub fn resultText(pp: *const Prep, txt: *std.ArrayList(u8)) void {
    const a = pp.a;
    if (whyNot(pp)) |w| txt.print(a, "network: {s}\n", .{w}) catch {};
    unknownText(pp, txt, "");
    for (pp.results.items) |r| switch (r.outcome) {
        .done => {
            if (r.action.backend == .ip) {
                const it = pp.plan.items[r.action.items[0]];
                const verb: []const u8 = switch (it.change.what) {
                    .added => "removed",
                    .removed => "put back",
                    .changed => "restored",
                };
                // A removed link: `link add`, then `link set`; one line.
                if (it.change.source == .link and it.change.what == .removed and r.action.args.len > 1 and std.mem.eql(u8, r.action.args[1], "add")) continue;
                txt.print(a, "network: {s} {s}\n", .{ verb, labelA(a, it) }) catch {};
            } else if (r.action.items.len > 0) {
                txt.print(a, "network: {s}: {d} object{s} as before the session{s}\n", .{ r.action.label, r.action.items.len, if (r.action.items.len == 1) "" else "s", if (r.detail.len > 0) std.fmt.allocPrint(a, " ({s})", .{r.detail}) catch "" else "" }) catch {};
            }
        },
        .failed => txt.print(a, "network: {s}: failed: {s}\n", .{ r.action.label, r.detail }) catch {},
    };
    for (pp.plan.items) |it| {
        if (leftWhy(pp, it)) |why| {
            txt.print(a, "network: {s}: not put back: {s}\n", .{ labelA(a, it), why }) catch {};
        } else if (it.verdict == .conflict and pp.ran) txt.print(a, "network: {s}: forced: {s}\n", .{ labelA(a, it), it.conflictWhy() }) catch {};
    }
    for (pp.plan.items) |it| if (attr.among(it.change.key, pp.mismatches.items)) {
        txt.print(a, "network: {s}: not as before the session after the rollback\n", .{labelA(a, it)}) catch {};
    };
    missingText(pp, txt, "");
}

fn inActions(pp: *const Prep, it: planmod.Item) bool {
    for (pp.plan.actions) |x| for (x.items) |k| if (std.mem.eql(u8, pp.plan.items[k].change.key, it.change.key)) return true;
    return false;
}

/// Why an object is left as it is, or null.
fn leftWhy(pp: *const Prep, it: planmod.Item) ?[]const u8 {
    if (it.verdict == .done) return null;
    return it.cannot orelse it.blocked orelse if (it.verdict == .conflict and !inActions(pp, it)) it.conflictWhy() else null;
}

/// Exceptions after the run (items not put back, failures). After a
/// reboot nothing of the session's runtime state is left to undo: what
/// differs is reported, and is no exception (as for kernel parameters and
/// configuration in /run; docs/rollback.md -> After a reboot).
pub fn exceptions(pp: *const Prep) bool {
    if (!pp.ok or pp.not_put_back) return true;
    if (!pp.same_boot) return false;
    if (pp.unknown.len > 0 and !pp.running or !pp.compared) return true;
    for (pp.plan.items) |it| if (leftWhy(pp, it) != null) return true;
    return false;
}

/// `network` in the rollback's JSON report and meta.json.
pub fn writeJson(pp: *const Prep, w: *json.W) !void {
    try w.beginObject();
    if (whyNot(pp)) |why| try w.fieldStr("not_handled", why);
    try w.fieldBool("same_boot", pp.same_boot);
    try w.key("objects");
    try w.beginArray();
    for (pp.plan.items) |it| {
        try w.beginObject();
        try w.fieldStr("object", it.change.key);
        try w.fieldStr("source", @tagName(it.change.source));
        try w.fieldStr("change", @tagName(it.change.what));
        const state: []const u8 = if (it.verdict == .done) "already" else if (it.cannot != null) "cannot" else if (it.blocked != null) "left" else if (it.verdict == .conflict and !inActions(pp, it)) "conflict" else if (pp.ran) (if (attr.among(it.change.key, pp.mismatches.items)) "failed" else "done") else "todo";
        try w.fieldStr("outcome", state);
        if (it.verdict == .conflict and it.cannot == null and it.blocked == null and inActions(pp, it)) try w.fieldBool("forced", true);
        if (it.attribution.unexplained) try w.fieldBool("unexplained", true);
        if (it.cannot orelse it.blocked) |why| try w.fieldStr("detail", why);
        try w.endObject();
    }
    try w.endArray();
    if (pp.unknown.len > 0) {
        // Left: changed by what the session left running, its state at the
        // session's end not known.
        try w.fieldStrs("unknown", pp.unknown);
    }
    try w.key("actions");
    try w.beginArray();
    for (pp.results.items) |r| {
        try w.beginObject();
        try w.fieldStr("backend", @tagName(r.action.backend));
        try w.fieldStr("label", r.action.label);
        try w.fieldStr("outcome", @tagName(r.outcome));
        if (r.detail.len > 0) try w.fieldStr("detail", r.detail);
        try w.endObject();
    }
    try w.endArray();
    try w.fieldStrs("not_compared", pp.dropped);
    try w.endObject();
}

// ------------------------------------------------------------ rollback.sh

const script = @import("../rollback/script.zig");

/// rollback.sh's network data: the plan as if the live state were the
/// session's end (every object to do), with one group per object the
/// script can read back from the same tools: a firewall chain (or nft
/// set or other block), an ipset element, a whole table or set only when
/// the session created or removed it, a link, an address, a route, a rule
/// (docs/rollback.md -> Network -> rollback.sh).
pub fn scriptData(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, events: []const u8) script.Net {
    return scriptDataE(a, m, txdir, events) catch .{};
}

fn scriptDataE(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, events: []const u8) !script.Net {
    if (std.mem.eql(u8, Value.str(m.meta.get("kind")) orelse "", "rollback")) return .{};
    const ends = switch (try netend.load(a, m, txdir, events, null)) {
        .none => return .{},
        .no_end => return .{ .why_not = "the session has no end snapshot of the network (it did not end normally): its network changes are not known, nothing is put back" },
        .ends => |x| x,
    };
    const so = ends.so;
    const eo = ends.eo;
    const changes = try diff.diff(a, &so, &eo);
    var known: std.ArrayList(planmod.Item) = .empty;
    for (try planmod.items(a, changes, &ends.log, &eo, &eo)) |it| if (!attr.among(it.change.key, ends.unknown)) try known.append(a, it);
    const its = known.items;
    if (its.len == 0) return .{ .unknown = ends.unknown };
    const p = try planmod.plan(a, its, &so, true);

    var gs = Groups{ .a = a, .s = &ends.s, .x = &ends, .so = &so, .eo = &eo, .its = p.items };
    // Link groups first: addresses and routes name theirs.
    for (p.items, 0..) |it, i| if (it.change.source == .link) {
        _ = try gs.item(i);
    };
    for (p.items, 0..) |it, i| {
        // A conflict here is one because the log lacks a commit: never `e`.
        if (it.verdict == .conflict) gs.list.items[try gs.item(i)].e = "?";
        if (it.attribution.outside.len > 0 and !it.attribution.unexplained) gs.list.items[try gs.item(i)].also = try render.safe(a, try std.mem.join(a, ", ", it.attribution.outside));
        const why = it.cannot orelse it.blocked orelse continue;
        const g = try gs.item(i);
        if (gs.list.items[g].cannot.len == 0) gs.list.items[g].cannot = why;
    }
    var acts: std.ArrayList(script.NetAct) = .empty;
    for (p.actions) |x| {
        var groups: std.ArrayList(usize) = .empty;
        for (x.items) |i| {
            const g = try gs.item(i);
            if (std.mem.indexOfScalar(usize, groups.items, g) == null) try groups.append(a, g);
        }
        switch (x.backend) {
            .netlink => {
                if (x.chain.len > 0) {
                    try acts.append(a, .{ .groups = groups.items, .label = x.label, .tool = "nft", .args = try a.dupe([]const u8, &.{ "delete", "chain", x.family, x.table, x.chain }), .needs = "nft", .limit = try std.fmt.allocPrint(a, "without nft rollback.sh cannot delete chain {s} of table {s} {s} (iptables added it; the binary deletes it): it is left, empty", .{ x.chain, x.family, x.table }) });
                    continue;
                }
                // Without nft: its chains emptied (the table stays).
                var in: std.ArrayList(u8) = .empty;
                try in.print(a, "*{s}\n", .{x.table});
                var chains: std.ArrayList([]const u8) = .empty;
                const pre = try std.fmt.allocPrint(a, "chain {s} {s} ", .{ x.family, x.table });
                for (eo.list.items) |o| if (o.source == .iptables_nft and std.mem.startsWith(u8, o.key, pre)) try chains.append(a, o.key[pre.len..]);
                for (chains.items) |ch| if (planmod.isBuiltin(ch)) try in.print(a, ":{s} ACCEPT [0:0]\n", .{ch});
                for (chains.items) |ch| try in.print(a, "-F {s}\n", .{ch});
                for (chains.items) |ch| if (!planmod.isBuiltin(ch)) try in.print(a, "-X {s}\n", .{ch});
                try in.appendSlice(a, "COMMIT\n");
                const fb = acts.items.len + 1;
                try acts.append(a, .{ .groups = groups.items, .label = x.label, .tool = "nft", .args = try a.dupe([]const u8, &.{ "delete", "table", x.family, x.table }), .needs = "nft", .fallback = fb, .limit = try std.fmt.allocPrint(a, "without nft rollback.sh cannot delete table {s} {s} (iptables created it; the binary deletes it): its chains are emptied, the table is left", .{ x.family, x.table }) });
                try acts.append(a, .{ .groups = groups.items, .label = x.label, .tool = if (std.mem.eql(u8, x.family, "ip6")) "ip6tables-nft-restore" else "iptables-nft-restore", .args = try a.dupe([]const u8, &.{"--noflush"}), .input = in.items, .only_fallback = true });
            },
            else => try acts.append(a, .{ .groups = groups.items, .label = x.label, .tool = x.backend.tool(), .args = x.args, .input = x.input }),
        }
    }
    return .{ .groups = gs.list.items, .acts = acts.items, .unknown = ends.unknown };
}

fn words(a: std.mem.Allocator, key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, key, ' ');
    while (it.next()) |w| try out.append(a, w);
    return out.items;
}

const Groups = struct {
    a: std.mem.Allocator,
    s: *const snapshot.Snap,
    x: *const netend.Ends,
    so: *const diff.Objects,
    eo: *const diff.Objects,
    its: []const planmod.Item,
    list: std.ArrayList(script.NetGroup) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,
    /// Item index -> group.
    items: std.AutoHashMapUnmanaged(usize, usize) = .empty,

    fn add(gs: *Groups, key: []const u8, g: script.NetGroup) !usize {
        if (gs.index.get(key)) |i| return i;
        try gs.list.append(gs.a, g);
        try gs.index.put(gs.a, key, gs.list.items.len - 1);
        return gs.list.items.len - 1;
    }

    /// Whether the session created or removed table `f t` of `source`.
    fn tableComesOrGoes(gs: *Groups, source: diff.Source, f: []const u8, t: []const u8) bool {
        for (gs.its) |it| {
            if (it.change.source != source) continue;
            const w = words(gs.a, it.change.key) catch return true;
            const off: usize = if (source == .legacy) 1 else 0;
            if (w.len == 3 + off and std.mem.eql(u8, w[off], "table") and std.mem.eql(u8, w[off + 1], f) and std.mem.eql(u8, w[off + 2], t))
                return it.change.before == null or it.change.after == null;
        }
        return false;
    }

    /// The group of plan item `i`.
    fn item(gs: *Groups, i: usize) !usize {
        if (gs.items.get(i)) |g| return g;
        const g = try gs.itemNew(i);
        try gs.items.put(gs.a, i, g);
        return g;
    }

    fn itemNew(gs: *Groups, i: usize) !usize {
        const a = gs.a;
        const c = gs.its[i].change;
        const w = try words(a, c.key);
        switch (c.source) {
            .nft => {
                // table F T | chain F T C | set F T S [element E] | KIND F T N
                const f = w[1];
                const t = w[2];
                const st = try nftBlock(a, gs.s.get("nft.txt") orelse "", f, t);
                const et = try nftBlock(a, gs.x.text(c.key, w.len < 4 or gs.tableComesOrGoes(.nft, f, t)).get("nft.txt") orelse "", f, t);
                if (w.len < 4 or gs.tableComesOrGoes(.nft, f, t))
                    return gs.add(try std.fmt.allocPrint(a, "nft {s} {s}", .{ f, t }), .{
                        .kind = "nft",
                        .label = try std.fmt.allocPrint(a, "firewall {s} {s}", .{ f, t }),
                        .args = try a.dupe([]const u8, &.{ f, t }),
                        .s = st,
                        .e = et,
                    });
                // Keys spell `ct helper` as `ct-helper`.
                const kw = if (std.mem.startsWith(u8, w[0], "ct-")) try std.fmt.allocPrint(a, "ct {s}", .{w[0][3..]}) else w[0];
                const name = w[3];
                return gs.add(try std.fmt.allocPrint(a, "nftb {s} {s} {s} {s}", .{ f, t, kw, name }), .{
                    .kind = "nftb",
                    .label = try std.fmt.allocPrint(a, "firewall {s} {s}: {s} {s}", .{ f, t, kw, name }),
                    .args = try a.dupe([]const u8, &.{ f, t, kw, name }),
                    .s = try subBlock(a, st, kw, name),
                    .e = try subBlock(a, et, kw, name),
                });
            },
            .iptables_nft, .legacy => {
                const legacy = c.source == .legacy;
                const off: usize = if (legacy) 1 else 0;
                const f = w[off + 1];
                const t = w[off + 2];
                const v6 = std.mem.eql(u8, f, "ip6");
                const kind: []const u8 = if (legacy) (if (v6) "leg6" else "leg4") else (if (v6) "ipt6" else "ipt4");
                const file = try std.fmt.allocPrint(a, "{s}tables-{s}.txt", .{ f, if (legacy) "legacy" else "nft" });
                const st = try saveBlock(a, gs.s.get(file) orelse "", t, legacy);
                const et = try saveBlock(a, gs.x.text(c.key, w.len < off + 4 or gs.tableComesOrGoes(c.source, f, t)).get(file) orelse "", t, legacy);
                const lg: []const u8 = if (legacy) "legacy " else "";
                if (w.len < off + 4 or gs.tableComesOrGoes(c.source, f, t))
                    return gs.add(try std.fmt.allocPrint(a, "{s} {s}", .{ kind, t }), .{
                        .kind = kind,
                        .label = try std.fmt.allocPrint(a, "firewall {s}{s} {s}", .{ lg, f, t }),
                        .args = try a.dupe([]const u8, &.{t}),
                        .s = st,
                        .e = et,
                    });
                const ch = w[off + 3];
                return gs.add(try std.fmt.allocPrint(a, "{s}c {s} {s}", .{ kind, t, ch }), .{
                    .kind = try std.fmt.allocPrint(a, "{s}c", .{kind}),
                    .label = try std.fmt.allocPrint(a, "firewall {s}{s} {s}: chain {s}", .{ lg, f, t, ch }),
                    .args = try a.dupe([]const u8, &.{ t, ch }),
                    .s = try chainLines(a, st, ch),
                    .e = try chainLines(a, et, ch),
                });
            },
            .ipset => {
                // ipset S | ipset S element E
                const name = w[1];
                const st = try ipsetText(a, gs.s.get("ipset.txt") orelse "", name);
                const et = try ipsetText(a, gs.x.text(c.key, false).get("ipset.txt") orelse "", name);
                if (w.len < 4 or st.len == 0 or et.len == 0)
                    return gs.add(try std.fmt.allocPrint(a, "ipset {s}", .{name}), .{
                        .kind = "ipset",
                        .label = try std.fmt.allocPrint(a, "ipset {s}", .{name}),
                        .args = try a.dupe([]const u8, &.{name}),
                        .s = st,
                        .e = et,
                    });
                const el = w[3];
                return gs.add(try std.fmt.allocPrint(a, "ipsete {s} {s}", .{ name, el }), .{
                    .kind = "ipsete",
                    .label = try std.fmt.allocPrint(a, "ipset {s}: element {s}", .{ name, el }),
                    .args = try a.dupe([]const u8, &.{ name, el }),
                    .s = try elementLine(a, st, name, el),
                    .e = try elementLine(a, et, name, el),
                });
            },
            .link, .addr, .route, .rule => return gs.routing(c),
        }
    }

    fn routing(gs: *Groups, c: diff.Change) !usize {
        const a = gs.a;
        const present = struct {
            fn f(o: *const diff.Objects, k: []const u8) []const u8 {
                return if (o.get(k) != null) "1" else "";
            }
        }.f;
        var g: script.NetGroup = .{ .kind = "", .label = render.netLabel(a, @tagName(c.source), c.key), .s = present(gs.so, c.key), .e = present(gs.eo, c.key) };
        switch (c.source) {
            .link => {
                g.kind = "link";
                g.args = try a.dupe([]const u8, &.{c.key["link ".len..]});
                g.s = try linkSummary(a, gs.so.get(c.key));
                g.e = try linkSummary(a, gs.eo.get(c.key));
            },
            .addr => {
                const k = c.key["addr ".len..];
                const sp = std.mem.indexOfScalar(u8, k, ' ') orelse 0;
                g.kind = "addr";
                g.args = try a.dupe([]const u8, &.{ k[0..sp], k[sp + 1 ..] });
                g.dep = gs.linkGroup(k[0..sp]);
            },
            .route => {
                // "route4 TABLE TYPE DST metric M"
                const w = try words(a, c.key);
                if (w.len < 6) return error.BadKey;
                g.kind = if (std.mem.eql(u8, w[0], "route6")) "route6" else "route4";
                g.args = try a.dupe([]const u8, &.{ w[1], w[3], w[2], w[5] });
                const t = c.before orelse c.after orelse "";
                if (planmod.devOfText(t)) |d| g.dep = gs.linkGroup(d);
            },
            .rule => {
                const head = c.key[0..5];
                const js = J.parse(a, c.key[6..]) catch Value.null;
                const pref: []const u8 = if (js.get("priority")) |x| (if (x == .number) x.number else "") else "";
                const table = Value.str(js.get("table")) orelse "";
                g.kind = if (std.mem.eql(u8, head, "rule6")) "rule6" else "rule4";
                g.args = try a.dupe([]const u8, &.{ pref, table });
            },
            else => unreachable,
        }
        try gs.list.append(a, g);
        return gs.list.items.len - 1;
    }

    fn linkGroup(gs: *Groups, name: []const u8) ?usize {
        for (gs.list.items, 0..) |g, i|
            if (std.mem.eql(u8, g.kind, "link") and std.mem.eql(u8, g.args[0], name)) return i;
        return null;
    }
};

/// "MTU up|down MASTER|-" of a link's object text, "" when absent (the
/// script reads the same from `ip -o link show`).
fn linkSummary(a: std.mem.Allocator, o: ?diff.Obj) ![]const u8 {
    const t = (o orelse return "").text;
    const end = std.mem.indexOf(u8, t, "} flags") orelse return "";
    const v = J.parse(a, t[0 .. end + 1]) catch return "";
    const mtu: []const u8 = if (v.get("mtu")) |x| (if (x == .number) x.number else "?") else "?";
    var up = false;
    var rest = t[end + "} flags".len ..];
    if (std.mem.indexOf(u8, rest, " linkinfo ")) |j| rest = rest[0..j];
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, "UP")) {
        up = true;
    };
    return std.fmt.allocPrint(a, "{s} {s} {s}", .{ mtu, if (up) "up" else "down", Value.str(v.get("master")) orelse "-" });
}

/// Table `f t` of `nft -s list ruleset`, as `nft -s list table f t`
/// prints it (no trailing newline); "" when absent.
fn nftBlock(a: std.mem.Allocator, text: []const u8, f: []const u8, t: []const u8) ![]const u8 {
    const head = try std.fmt.allocPrint(a, "table {s} {s} {{", .{ f, t });
    var out: std.ArrayList(u8) = .empty;
    var in = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (!in) {
            if (std.mem.eql(u8, l, head)) in = true else continue;
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
        if (std.mem.eql(u8, l, "}")) break;
    }
    return out.items;
}

/// Block `\tKW NAME {` ... `\t}` of a table block (a set's block may be a
/// map: KW "set" matches both), as the script cuts it; "" when absent.
fn subBlock(a: std.mem.Allocator, table: []const u8, kw: []const u8, name: []const u8) ![]const u8 {
    const h1 = try std.fmt.allocPrint(a, "\t{s} {s} {{", .{ kw, name });
    const h2 = try std.fmt.allocPrint(a, "\tmap {s} {{", .{name});
    var out: std.ArrayList(u8) = .empty;
    var in = false;
    var it = std.mem.splitScalar(u8, table, '\n');
    while (it.next()) |l| {
        if (!in) {
            if (std.mem.eql(u8, l, h1) or (std.mem.eql(u8, kw, "set") and std.mem.eql(u8, l, h2))) in = true else continue;
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
        if (std.mem.eql(u8, l, "\t}")) break;
    }
    return out.items;
}

/// Table `t` of an *tables-save output, as the script normalizes it: no
/// comments, no counters; a legacy table that is empty and accepts is "".
fn saveBlock(a: std.mem.Allocator, text: []const u8, t: []const u8, legacy: bool) ![]const u8 {
    const head = try std.fmt.allocPrint(a, "*{s}", .{t});
    var out: std.ArrayList(u8) = .empty;
    var in = false;
    var rules = false;
    var all_accept = true;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (raw.len > 0 and raw[0] == '#') continue;
        if (!in) {
            if (std.mem.eql(u8, raw, head)) in = true else continue;
        }
        var l = raw;
        // " [p:b]" at the end of a line.
        if (std.mem.endsWith(u8, l, "]")) if (std.mem.lastIndexOf(u8, l, " [")) |k| {
            const inner = l[k + 2 .. l.len - 1];
            if (inner.len > 0 and std.mem.indexOfNone(u8, inner, "0123456789:") == null) l = l[0..k];
        };
        if (std.mem.startsWith(u8, l, "-A ")) rules = true;
        if (l.len > 0 and l[0] == ':' and !std.mem.endsWith(u8, l, " ACCEPT")) all_accept = false;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
        if (std.mem.eql(u8, l, "COMMIT")) break;
    }
    if (legacy and !rules and all_accept) return "";
    return out.items;
}

/// Chain `ch` of a normalized save block: its `:CH` line and its `-A CH`
/// lines, in order (first words compared, as the script does).
fn chainLines(a: std.mem.Allocator, block: []const u8, ch: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, block, '\n');
    while (it.next()) |l| {
        var w = std.mem.tokenizeAny(u8, l, " \t");
        const w1 = w.next() orelse continue;
        const mine = if (w1.len > 1 and w1[0] == ':') std.mem.eql(u8, w1[1..], ch) else std.mem.eql(u8, w1, "-A") and std.mem.eql(u8, w.next() orelse "", ch);
        if (!mine) continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
    }
    return out.items;
}

/// The lines of set `name` in `ipset save`, as the script normalizes them:
/// no timeouts, counters or initval, sorted.
fn ipsetText(a: std.mem.Allocator, text: []const u8, name: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        const verb = w.next() orelse continue;
        const n = w.next() orelse continue;
        if (!std.mem.eql(u8, n, name) or !(std.mem.eql(u8, verb, "create") or std.mem.eql(u8, verb, "add"))) continue;
        var b: std.ArrayList(u8) = .empty;
        try b.print(a, "{s} {s}", .{ verb, n });
        while (w.next()) |x| {
            if (std.mem.eql(u8, x, "timeout") or std.mem.eql(u8, x, "initval") or
                std.mem.eql(u8, x, "packets") or std.mem.eql(u8, x, "bytes"))
            {
                _ = w.next();
                continue;
            }
            try b.print(a, " {s}", .{x});
        }
        try lines.append(a, b.items);
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return std.mem.join(a, "\n", lines.items);
}

/// The `add NAME EL ...` line of a normalized set, "" when absent.
fn elementLine(a: std.mem.Allocator, set: []const u8, name: []const u8, el: []const u8) ![]const u8 {
    _ = a;
    var it = std.mem.splitScalar(u8, set, '\n');
    while (it.next()) |l| {
        var w = std.mem.tokenizeScalar(u8, l, ' ');
        if (!std.mem.eql(u8, w.next() orelse "", "add")) continue;
        if (!std.mem.eql(u8, w.next() orelse "", name)) continue;
        if (std.mem.eql(u8, w.next() orelse "", el)) return l;
    }
    return "";
}

test "script normalizations" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blk = try saveBlock(a, "# Generated\n*nat\n:X ACCEPT [0:0]\nCOMMIT\n*filter\n:INPUT DROP [4:96]\n:HGT - [0:0]\n-A INPUT -j HGT\n-A HGT -j DROP\nCOMMIT\n# Completed\n", "filter", false);
    try t.expectEqualStrings("*filter\n:INPUT DROP\n:HGT -\n-A INPUT -j HGT\n-A HGT -j DROP\nCOMMIT", blk);
    try t.expectEqualStrings(":HGT -\n-A HGT -j DROP", try chainLines(a, blk, "HGT"));
    try t.expectEqualStrings("", try chainLines(a, blk, "HG"));
    try t.expectEqualStrings("", try saveBlock(a, "*filter\n:INPUT ACCEPT [0:0]\n:OUTPUT ACCEPT [0:0]\nCOMMIT\n", "filter", true));
    const set = try ipsetText(a, "create s hash:ip family inet hashsize 1024 maxelem 65536 timeout 0 bucketsize 12 initval 0x1f\nadd s 10.0.0.2 timeout 0 comment \"x\"\nadd s 10.0.0.1 timeout 0 packets 3 bytes 9\ncreate other hash:ip\n", "s");
    try t.expectEqualStrings("add s 10.0.0.1\nadd s 10.0.0.2 comment \"x\"\ncreate s hash:ip family inet hashsize 1024 maxelem 65536 bucketsize 12", set);
    try t.expectEqualStrings("add s 10.0.0.2 comment \"x\"", try elementLine(a, set, "s", "10.0.0.2"));
    try t.expectEqualStrings("", try elementLine(a, set, "s", "10.0.0.3"));
    const tb = try nftBlock(a, "table inet a {\n}\ntable inet x {\n\tset s {\n\t\ttype ipv4_addr\n\t}\n\tchain c {\n\t\taccept\n\t}\n}\ntable ip z {\n}\n", "inet", "x");
    try t.expectEqualStrings("table inet x {\n\tset s {\n\t\ttype ipv4_addr\n\t}\n\tchain c {\n\t\taccept\n\t}\n}", tb);
    try t.expectEqualStrings("\tchain c {\n\t\taccept\n\t}", try subBlock(a, tb, "chain", "c"));
    try t.expectEqualStrings("\tset s {\n\t\ttype ipv4_addr\n\t}", try subBlock(a, tb, "set", "s"));
    try t.expectEqualStrings("", try subBlock(a, tb, "chain", "d"));
    const lk = diff.Obj{ .source = .link, .key = "link hgt0", .text = "{\"link_type\":\"ether\",\"mtu\":1400,\"master\":\"br0\"} flags BROADCAST UP linkinfo {\"info_kind\":\"dummy\"}" };
    try t.expectEqualStrings("1400 up br0", try linkSummary(a, lk));
}
