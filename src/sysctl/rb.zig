//! Rollback of kernel parameters (phase 2 step 12, docs/rollback.md ->
//! Sysctl): the plan of src/sysctl/plan.zig against the live host,
//! checked with the file steps (a conflict stops the rollback before any
//! change, as a file's does), run last, after the units: a service that
//! (re)starts may set parameters itself (systemd-sysctl applies every
//! file). Each write is logged first with the value it overwrites (D3)
//! and read back.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const sysctl = @import("sysctl.zig");
const planmod = @import("plan.zig");
const model = @import("../rollback/model.zig");
const exec = @import("../rollback/exec.zig");
const view = @import("../cmd/view.zig");
const json = @import("../events/json.zig");
const script = @import("../rollback/script.zig");
const Value = @import("../view/jsonread.zig").Value;

pub const Outcome = enum { done, already, conflict, forced, skipped, failed };

pub const Result = struct {
    x: planmod.Action,
    outcome: Outcome,
    detail: []const u8 = "",
};

pub const Prep = struct {
    a: std.mem.Allocator,
    plan: planmod.Plan = .{},
    /// Verdicts at the check, per action.
    verdicts: []planmod.Verdict = &.{},
    conflicts: usize = 0,
    /// Before the run (dry run, stop): live values, per action.
    results: std.ArrayList(Result) = .empty,
    left: std.ArrayList(planmod.Left) = .empty,
    ok: bool = true,
    same_boot: bool = true,
    /// After a reboot: what the plan would write in the session's boot
    /// (reported where the live value differs, never written). Empty at
    /// boot, where systemd-sysctl has yet to apply the files.
    rebooted: []const planmod.Action = &.{},
    /// Keys whose first event was not captured (the plan's notes report
    /// them as not covered).
    not_covered: std.ArrayList([2][]const u8) = .empty,

    pub fn any(pp: *const Prep) bool {
        return pp.plan.actions.len > 0 or pp.plan.left.len > 0 or pp.plan.why_not.len > 0 or pp.not_covered.items.len > 0;
    }

    /// Actions that can run whatever the conflicts of others.
    pub fn ready(pp: *const Prep) usize {
        var n: usize = 0;
        for (pp.verdicts) |v| if (v == .run) {
            n += 1;
        };
        return n;
    }

    /// Actions not already as wanted at the check.
    pub fn todo(pp: *const Prep) usize {
        var n: usize = 0;
        for (pp.verdicts) |v| if (v != .done) {
            n += 1;
        };
        return n;
    }
};

fn readSnap(a: std.mem.Allocator, txdir: []const u8, name: []const u8) ?sysctl.Snapshot {
    const p = std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, name }) catch return null;
    const t = view.readAll(a, p, 64 << 20) catch return null;
    return sysctl.parse(a, t) catch null;
}

fn cpSnap(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, seq: u64) ?sysctl.Snapshot {
    for (m.checkpoints.items) |c| if (c.seq == seq) {
        return readSnap(a, txdir, std.fmt.allocPrint(a, "sysctl-cp-{d}.txt", .{c.n}) catch return null);
    };
    return null;
}

/// rollback.sh's kernel parameters: the plan as if in the session's boot
/// (the script compares the boot itself).
pub fn scriptData(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8) script.Sysctl {
    var pp = Prep{ .a = a };
    const p = planOf(&pp, m, txdir, true, false);
    var acts: std.ArrayList(script.SysctlAct) = .empty;
    for (p.actions) |x| acts.append(a, .{ .rel = x.rel, .key = x.key, .want = x.want, .end = x.end, .external = x.external, .reason = x.reason }) catch {};
    var left: std.ArrayList(script.SysctlLeft) = .empty;
    for (p.left) |l| left.append(a, .{ .rel = l.rel, .key = l.key, .before = l.before, .why = l.why }) catch {};
    return .{ .acts = acts.items, .left = left.items };
}

/// `running`: what the session left running runs, and will be stopped.
fn planOf(pp: *Prep, m: *const model.Model, txdir: []const u8, same_boot: bool, running: bool) planmod.Plan {
    const a = pp.a;
    const start = if (m.range.after) |s| cpSnap(a, m, txdir, s) else readSnap(a, txdir, "sysctl-before.txt");
    // The end: the session end's, or the watcher's for a `try` whose
    // supervisor died (written through a temp name, never half).
    const after = if (m.range.until) |u| cpSnap(a, m, txdir, u) else readSnap(a, txdir, "sysctl-after.txt");
    // What nothing left running wrote after L: as it was then (null: no
    // snapshot at L, all as at the end).
    const at_l: ?sysctl.Snapshot = switch (m.base()) {
        .end => null,
        .start => start,
        .left => readSnap(a, txdir, "sysctl-left.txt"),
    };
    // A session that crashed has no value per key: the snapshot of the
    // rollback that emptied its cgroup, for what was left running wrote
    // (without L: for all of them).
    const at_stop: ?sysctl.Snapshot = if (!m.has_final and !running) blk: {
        const e = @import("../try/watch.zig").readEndSnaps(a, txdir) orelse break :blk null;
        break :blk if (e.after.len > 0) after else null;
    } else null;
    var written: std.ArrayList(planmod.Written) = .empty;
    for (m.sysctls.items) |x| {
        const rel = sysctl.relOf(x.path) orelse continue;
        const before = x.before orelse {
            pp.not_covered.append(a, .{ x.key, x.why orelse "not captured" }) catch {};
            continue;
        };
        const e: ?[]const u8 = if (putBack(a, m, txdir, rel, x.at)) |v|
            v
        else if (at_l != null and !x.reach and !x.end_of_rb)
            at_l.?.get(rel)
        else if (x.end_known) x.end else if (at_stop) |s| s.get(rel)
            // After an earlier `--to`: as at that checkpoint (a crashed
            // session has no `final` value).
        else if (m.range.until != null) (if (after) |s| s.get(rel) else null) else null;
        written.append(a, .{ .rel = rel, .before = before, .end = e, .later = running and e == null, .of = x.of, .step = x.step }) catch {};
    }
    // Keys the session did not write: a daemon that what was left running
    // started after L may have set them.
    const end = backAt(a, m, txdir, if (at_l != null and !m.daemon_left) at_l else after);
    return planmod.plan(a, .{
        .written = written.items,
        .start = start,
        .end = end,
        .daemon_steps = m.daemon_steps.items,
        .same_boot = same_boot,
    }) catch .{};
}

/// After rollbacks to checkpoints: key `rel`'s value now, if one of them
/// put it back (it is the value at that checkpoint); null: as the session
/// left it, or changed since. `at`: the values its events give.
fn putBack(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, rel: []const u8, at: []const ?[]const u8) ?[]const u8 {
    const f = if (m.from) |*x| x else return null;
    const live = sysctl.readRel(a, rel) orelse return null;
    for (f.cps, 0..) |c, i| {
        const v = (if (i < at.len) at[i] else null) orelse (if (cpSnap(a, m, txdir, c)) |s| s.get(rel) else null) orelse continue;
        if (sysctl.same(live, v)) return v;
    }
    return null;
}

/// The end snapshot, with the keys those rollbacks put back as they are.
fn backAt(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, end: ?sysctl.Snapshot) ?sysctl.Snapshot {
    const f = if (m.from) |*x| x else return end;
    const e = end orelse return end;
    const es = a.dupe(sysctl.Entry, e.entries) catch return end;
    for (f.cps) |c| {
        const s = cpSnap(a, m, txdir, c) orelse continue;
        for (es, e.entries) |*x, was| {
            if (x.value.ptr != was.value.ptr) continue; // a newer rollback's
            const v = s.get(x.rel) orelse continue;
            if (sysctl.same(v, was.value)) continue;
            if (sysctl.same(sysctl.readRel(a, x.rel) orelse continue, v)) x.value = v;
        }
    }
    return .{ .entries = es };
}

/// The sysctl plan of `m` (transaction dir `txdir`), judged live.
/// `running`: what the session left running runs, and will be stopped.
pub fn prepare(a: std.mem.Allocator, m: *const model.Model, txdir: []const u8, running: bool) Prep {
    var pp = Prep{ .a = a };
    var bb: [64]u8 = undefined;
    const sess_boot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
    const now_boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    pp.same_boot = sess_boot.len > 0 and std.mem.eql(u8, sess_boot, now_boot);
    pp.plan = planOf(&pp, m, txdir, true, running);
    // net.* are the network namespace's, and left as it is (src/net/rb.zig).
    if (pp.same_boot and @import("../net/end.zig").sameNetns(m.meta) == false) {
        var here: std.ArrayList(planmod.Action) = .empty;
        for (pp.plan.actions) |x| if (!isNet(x.key)) here.append(a, x) catch {};
        pp.ok = here.items.len == pp.plan.actions.len;
        if (!pp.ok) pp.plan.why_not = "net.*: this is not the network namespace the session ran in: left as they are";
        pp.plan.actions = here.items;
    }
    if (!pp.same_boot and pp.any()) {
        pp.rebooted = pp.plan.actions;
        pp.plan = .{ .why_not = not_applied };
    }
    pp.verdicts = a.alloc(planmod.Verdict, pp.plan.actions.len) catch &.{};
    for (pp.plan.actions, 0..) |x, i| {
        if (i >= pp.verdicts.len) break;
        pp.verdicts[i] = planmod.evaluate(a, x, sysctl.readRel(a, x.rel));
        // A key changed outside the tree that the session's own writes
        // already put back is judged again when it runs.
        if (pp.verdicts[i] == .conflict and !x.external) pp.conflicts += 1;
    }
    return pp;
}

const not_applied = "the host rebooted since the session: runtime values were reset and are not written back; the restored files apply at the next boot ('sysctl --system' applies them now)";

/// Another boot than the session's: what the report says about the
/// files. `applied`: this boot started after the rollback had put every
/// file back (its one reboot, R2) and no file changed since; only then
/// did the restored files apply at boot.
pub fn bootText(pp: *Prep, applied: bool) void {
    if (pp.same_boot or pp.plan.why_not.len == 0) return;
    pp.plan.why_not = if (applied)
        "the host rebooted since the session: runtime values were reset; this boot started after the rollback had put the files back, and they applied"
    else
        not_applied;
}

/// Plan lines for the plan text ("  sysctl: ...").
pub fn planText(pp: *const Prep, txt: *std.ArrayList(u8)) void {
    const a = pp.a;
    if (pp.plan.why_not.len > 0) txt.print(a, "  sysctl: {s}\n", .{pp.plan.why_not}) catch {};
    rebootedText(pp, txt, "  ");
    for (pp.plan.actions, 0..) |x, i| {
        const v = if (i < pp.verdicts.len) pp.verdicts[i] else planmod.Verdict.done;
        switch (v) {
            .done => {},
            .run => txt.print(a, "  sysctl: set {s} back to {s} ({s})\n", .{ x.key, planmod.show(a, x.want), x.reason }) catch {},
            .conflict => |why| txt.print(a, "  sysctl: {s}: {s} conflict: {s}\n", .{ x.key, if (x.external) "possible" else "a", why }) catch {},
            .later => txt.print(a, "  sysctl: {s}: judged after the stop: what the session left running may still write it\n", .{x.key}) catch {},
            .skipped => |why| txt.print(a, "  sysctl: {s}: skipped: {s}\n", .{ x.key, why }) catch {},
        }
    }
    for (pp.plan.left) |l| txt.print(a, "  sysctl: {s}: {s}, left as it is\n", .{ l.key, l.why }) catch {};
}

/// After a reboot: keys not as before the session, with both values.
fn rebootedText(pp: *const Prep, txt: *std.ArrayList(u8), indent: []const u8) void {
    const a = pp.a;
    for (pp.rebooted) |x| {
        const live = sysctl.readRel(a, x.rel) orelse continue;
        if (sysctl.same(live, x.want)) continue;
        txt.print(a, "{s}sysctl: {s}: now {s}, {s} before the session (not written back)\n", .{ indent, x.key, planmod.show(a, live), planmod.show(a, x.want) }) catch {};
    }
}

/// Write the plan's values back (after the files, packages and units).
/// `mode`: conflicts are skipped, or forced.
/// Which keys a run writes: net.* with the network (they can cut access
/// as a firewall can: ip_forward, disable_ipv6, rp_filter), the rest last.
pub const Part = enum { net, rest };

pub fn isNet(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "net.");
}

/// The conflicts that an unattended rollback skips: those of keys other
/// than net.* (D17 forces net.*, as it forces the network).
pub fn conflictsExceptNet(pp: *const Prep) usize {
    var n: usize = 0;
    for (pp.plan.actions, 0..) |x, i| {
        if (i >= pp.verdicts.len) break;
        if (pp.verdicts[i] == .conflict and !x.external and !isNet(x.key)) n += 1;
    }
    return n;
}

pub fn run(pp: *Prep, lg: ?*exec.Log, mode: exec.Mode, part: Part) void {
    const a = pp.a;
    for (pp.plan.actions) |x| {
        if (isNet(x.key) != (part == .net)) continue;
        const live = sysctl.readRel(a, x.rel);
        switch (planmod.evaluate(a, x, live)) {
            .done => pp.results.append(a, .{ .x = x, .outcome = .already }) catch {},
            .later => unreachable, // run after the stop only
            .skipped => |why| {
                pp.results.append(a, .{ .x = x, .outcome = .skipped, .detail = why }) catch {};
                pp.ok = false;
            },
            .conflict => |why| {
                if (mode != .force) {
                    pp.results.append(a, .{ .x = x, .outcome = .conflict, .detail = why }) catch {};
                    pp.ok = false;
                    continue;
                }
                write(pp, lg, x, live.?, .forced);
            },
            .run => write(pp, lg, x, live.?, .done),
        }
    }
    // Changes outside the tree that are not the session's: reported only
    // if still there (a side effect of a key put back is back too).
    if (part == .net) return;
    for (pp.plan.left) |l| {
        const live = sysctl.readRel(a, l.rel) orelse continue;
        if (!sysctl.same(live, l.before)) pp.left.append(a, l) catch {};
    }
}

/// At the end of the rollback: the net.* keys written with the network,
/// read again. A unit started or restarted after them may have set one
/// (exit 4, reported).
pub fn recheckNet(pp: *Prep) void {
    const a = pp.a;
    for (pp.results.items) |*r| {
        if (!isNet(r.x.key) or (r.outcome != .done and r.outcome != .forced)) continue;
        const live = sysctl.readRel(a, r.x.rel) orelse continue;
        if (sysctl.same(live, r.x.want)) continue;
        r.outcome = .failed;
        r.detail = std.fmt.allocPrint(a, "set back, then changed to {s} later in the rollback (a unit it started or restarted?)", .{planmod.show(a, live)}) catch "changed again later in the rollback";
        pp.ok = false;
    }
}

fn write(pp: *Prep, lg: ?*exec.Log, x: planmod.Action, live: []const u8, outcome: Outcome) void {
    const a = pp.a;
    const path = std.fmt.allocPrintSentinel(a, sysctl.root ++ "/{s}", .{x.rel}, 0) catch return;
    if (lg) |l| l.sysctl(path, x.key, live, x.want) catch {
        pp.results.append(a, .{ .x = x, .outcome = .failed, .detail = "cannot log it" }) catch {};
        pp.ok = false;
        return;
    };
    const fd = sys.open(path, sys.O_WRONLY | sys.O_CLOEXEC, 0) catch {
        pp.results.append(a, .{ .x = x, .outcome = .failed, .detail = std.fmt.allocPrint(a, "cannot open it (errno {d})", .{sys.last_errno}) catch "cannot open it" }) catch {};
        pp.ok = false;
        return;
    };
    defer sys.close(fd);
    sys.writeAll(fd, x.want) catch {
        pp.results.append(a, .{ .x = x, .outcome = .failed, .detail = std.fmt.allocPrint(a, "the kernel refused it (errno {d})", .{sys.last_errno}) catch "the kernel refused it" }) catch {};
        pp.ok = false;
        return;
    };
    const back = sysctl.readRel(a, x.rel) orelse "";
    if (!sysctl.same(back, x.want)) {
        pp.results.append(a, .{ .x = x, .outcome = .failed, .detail = std.fmt.allocPrint(a, "it reads {s} after the write", .{planmod.show(a, back)}) catch "another value after the write" }) catch {};
        pp.ok = false;
        return;
    }
    pp.results.append(a, .{ .x = x, .outcome = outcome }) catch {};
}

/// Report lines after the run.
pub fn resultText(pp: *const Prep, txt: *std.ArrayList(u8)) void {
    const a = pp.a;
    if (pp.plan.why_not.len > 0 and pp.any()) txt.print(a, "sysctl: {s}\n", .{pp.plan.why_not}) catch {};
    rebootedText(pp, txt, "");
    for (pp.results.items) |r| switch (r.outcome) {
        .done => txt.print(a, "sysctl: set {s} back to {s} ({s})\n", .{ r.x.key, planmod.show(a, r.x.want), r.x.reason }) catch {},
        .forced => txt.print(a, "sysctl: set {s} back to {s} (forced: it had changed after the session)\n", .{ r.x.key, planmod.show(a, r.x.want) }) catch {},
        .already => {},
        .conflict => txt.print(a, "sysctl: {s}: not set back: {s}\n", .{ r.x.key, r.detail }) catch {},
        .skipped => txt.print(a, "sysctl: {s}: not set back: {s}\n", .{ r.x.key, r.detail }) catch {},
        .failed => txt.print(a, "sysctl: {s}: setting it back failed: {s}\n", .{ r.x.key, r.detail }) catch {},
    };
    for (pp.left.items) |l| txt.print(a, "sysctl: {s}: {s}, left as it is\n", .{ l.key, l.why }) catch {};
}

/// `sysctl` in the rollback's JSON report and meta.json.
pub fn writeJson(pp: *const Prep, w: *json.W) !void {
    try w.beginObject();
    if (pp.plan.why_not.len > 0) try w.fieldStr("not_handled", pp.plan.why_not);
    try w.fieldBool("same_boot", pp.same_boot);
    try w.key("actions");
    try w.beginArray();
    if (pp.results.items.len > 0) {
        for (pp.results.items) |r| {
            try w.beginObject();
            try w.fieldStr("key", r.x.key);
            try w.fieldStr("value", r.x.want);
            try w.fieldStr("reason", r.x.reason);
            try w.fieldBool("external", r.x.external);
            try w.fieldStr("outcome", @tagName(r.outcome));
            if (r.detail.len > 0) try w.fieldStr("detail", r.detail);
            try w.endObject();
        }
    } else for (pp.plan.actions, 0..) |x, i| {
        try w.beginObject();
        try w.fieldStr("key", x.key);
        try w.fieldStr("value", x.want);
        try w.fieldStr("reason", x.reason);
        try w.fieldBool("external", x.external);
        const v = if (i < pp.verdicts.len) pp.verdicts[i] else planmod.Verdict.done;
        try w.fieldStr("outcome", switch (v) {
            .done => "already",
            .run => "todo",
            .conflict => "conflict",
            .later => "after_stop",
            .skipped => "skipped",
        });
        switch (v) {
            .conflict, .skipped => |why| try w.fieldStr("detail", why),
            else => {},
        }
        try w.endObject();
    }
    try w.endArray();
    try w.key("left");
    try w.beginArray();
    const left = if (pp.results.items.len > 0) pp.left.items else pp.plan.left;
    for (left) |l| {
        try w.beginObject();
        try w.fieldStr("key", l.key);
        try w.fieldStr("why", l.why);
        try w.endObject();
    }
    try w.endArray();
    try w.endObject();
}
