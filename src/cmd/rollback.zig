//! `hostgraph rollback TX [--dry-run] [--skip-conflicts | --force] [--json]`
//! (docs/phases/phase-2.md, step 3): refusals, the rollback lock, earlier
//! runs of the same rollback, the rollback transaction's meta.json, output
//! and exit status. Planning is src/rollback/plan.zig, checking and running
//! src/rollback/exec.zig.
//!
//! Exit status: 0 done and verified (or nothing to do); 1 error, the
//! rollback stays pending (run it again to resume); 2 usage or refused;
//! 3 conflicts, nothing changed; 4 finished with skipped steps or a failed
//! verification.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const json = @import("../events/json.zig");
const writer_mod = @import("../events/writer.zig");
const stats_mod = @import("../tx/stats.zig");
const txmod = @import("../tx/tx.zig");
const fsmap = @import("../tx/fsmap.zig");
const undo = @import("../capture/undo.zig");
const control = @import("../supervisor/control.zig");
const session = @import("../supervisor/session.zig");
const view = @import("view.zig");
const userinfo = @import("../userinfo.zig");
const model = @import("../rollback/model.zig");
const planmod = @import("../rollback/plan.zig");
const exec = @import("../rollback/exec.zig");
const live = @import("../rollback/live.zig");
const Value = model.Value;

pub const usage_rollback =
    \\  hostgraph rollback TX [--dry-run] [-v] [--skip-conflicts | --force] [--json]
    \\                                 undo a transaction (TX: id, short id, prefix);
    \\                                 -v and --dry-run print every step
    \\
;

const EXIT_OK = 0;
const EXIT_ERROR = 1;
const EXIT_USAGE = 2;
const EXIT_CONFLICTS = 3;
const EXIT_INCOMPLETE = 4;

const Opts = struct {
    state_dir: []const u8 = "/var/lib/hostgraph",
    tx: ?[]const u8 = null,
    dry_run: bool = false,
    mode: exec.Mode = .stop,
    json: bool = false,
    verbose: bool = false,
    to: ?[]const u8 = null,
};

fn out(s: []const u8) void {
    // Ignore errors: the terminal may be gone (lost SSH is the core case).
    _ = sys.writeAll(1, s) catch {};
}

fn refuse(comptime fmt: []const u8, args: anytype) u8 {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    return EXIT_USAGE;
}

fn parse(args: []const [*:0]const u8) ?Opts {
    var o = Opts{};
    var i: usize = 0;
    var modes: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--dry-run")) {
            o.dry_run = true;
        } else if (std.mem.eql(u8, a, "--skip-conflicts")) {
            o.mode = .skip_conflicts;
            modes += 1;
        } else if (std.mem.eql(u8, a, "--force")) {
            o.mode = .force;
            modes += 1;
        } else if (std.mem.eql(u8, a, "--json")) {
            o.json = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            o.verbose = true;
        } else if (std.mem.eql(u8, a, "--to")) {
            i += 1;
            if (i >= args.len) return null;
            o.to = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--state-dir")) {
            i += 1;
            if (i >= args.len) return null;
            o.state_dir = std.mem.span(args[i]);
        } else if (o.tx == null and !std.mem.startsWith(u8, a, "-")) {
            o.tx = a;
        } else return null;
    }
    if (modes > 1 or o.tx == null) return null;
    if (o.state_dir.len == 0 or o.state_dir[0] != '/') return null;
    while (o.state_dir.len > 1 and o.state_dir[o.state_dir.len - 1] == '/') o.state_dir = o.state_dir[0 .. o.state_dir.len - 1];
    return o;
}

/// The state dir as the kernel names it: the transaction dir's link in
/// /proc/self/fd without its last two components (`tx/<txid>`).
fn canonicalStateDir(a: std.mem.Allocator, rtx: anytype) ?[]const u8 {
    var pb: [48]u8 = undefined;
    const buf = a.alloc(u8, 4096) catch return null;
    const l = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{rtx.dirfd}), buf) catch return null;
    const x = std.mem.findScalarLast(u8, l, '/') orelse return null;
    const y = std.mem.findScalarLast(u8, l[0..x], '/') orelse return null;
    return if (y == 0) "/" else l[0..y];
}

/// The process `pid` from a meta.json runs a hostgraph binary.
fn hostgraphAlive(pid: i64) bool {
    if (pid <= 0) return false;
    var pb: [64]u8 = undefined;
    var lb: [4096]u8 = undefined;
    const target = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/exe", .{pid}), &lb) catch return false;
    return std.mem.startsWith(u8, std.fs.path.basename(target), "hostgraph");
}

fn runningPid(meta: Value) ?i64 {
    if (!std.mem.eql(u8, Value.str(meta.get("status")) orelse "", "running")) return null;
    const sup = meta.get("supervisor") orelse return null;
    const pid = Value.int(sup.get("pid")) orelse return null;
    return if (hostgraphAlive(pid)) pid else null;
}

fn readMeta(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?Value {
    const p = std.fmt.allocPrint(a, "{s}/tx/{s}/meta.json", .{ state_dir, id }) catch return null;
    const b = view.readAll(a, p, 64 << 20) catch return null;
    const v = @import("../view/jsonread.zig").parse(a, b) catch return null;
    return if (v == .object) v else null;
}

pub fn main(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const o = parse(args) orelse {
        sys.stderrPrint("usage:\n{s}", .{usage_rollback});
        return EXIT_USAGE;
    };
    if (o.to != null) return refuse("rollback --to is not available yet (phase 2, step 7); only a full rollback is", .{});
    var cb: [512]u8 = undefined;
    if (control.sessionOf(0, &cb)) |t| return refuse("inside session {s}: rollback must run outside any session", .{control.shortId(t)});

    const ids = view.txids(a, o.state_dir) catch return refuse("cannot read {s}/tx", .{o.state_dir});
    const id = switch (view.resolve(a, ids, o.tx.?) catch return EXIT_ERROR) {
        .one => |x| x,
        .none => return refuse("no transaction {s} in {s}", .{ o.tx.?, o.state_dir }),
        .many => |xs| return refuse("{s} is ambiguous ({d} transactions match)", .{ o.tx.?, xs.len }),
    };
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, id }) catch return EXIT_ERROR;
    const meta_bytes = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return EXIT_ERROR, 64 << 20) catch
        return refuse("cannot read {s}/meta.json", .{txdir});
    const ev_bytes = view.readAll(a, std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch return EXIT_ERROR, 16 << 30) catch
        return refuse("cannot read {s}/events.jsonl", .{txdir});
    const m = model.load(gpa, meta_bytes, ev_bytes) catch |e| return switch (e) {
        error.NoRollbackData => refuse("{s} was recorded by a Hostgraph without rollback data (before phase 2); it cannot be rolled back", .{id}),
        error.UnknownRollbackData => refuse("{s} has rollback data of a newer Hostgraph; use that version to roll it back", .{id}),
        error.BadMeta => refuse("{s}/meta.json is damaged", .{txdir}),
        error.OutOfMemory => EXIT_ERROR,
    };
    defer m.deinit();
    if (runningPid(m.meta)) |pid| return refuse("{s} is still running (pid {d}); end it first", .{ id, pid });

    const p = planmod.plan(m, .{}) catch return EXIT_ERROR;
    if (p.refused) |why| {
        if (o.json) {
            emitJson(a, m, p, null, id, null, 0, null, &.{}, EXIT_USAGE);
        } else sys.stderrPrint("hostgraph: rollback of {s} refused: {s}\n", .{ id, why });
        return EXIT_USAGE;
    }
    const max_hash: u64 = if (m.meta.get("supervisor")) |s| @intCast(@max(0, Value.int(s.get("max_copy_size")) orelse 256 << 20)) else 256 << 20;
    var r = exec.Run.init(a, m, p, txdir, o.mode, max_hash) catch return EXIT_ERROR;
    r.zone = view.loadZone(a, envp);
    loadEarlierRuns(a, &r, o.state_dir, ids, id);
    loadSuccessors(a, &r, o.state_dir, ids, id);

    const conflicts = r.check() catch |e| {
        sys.stderrPrint("hostgraph: checking the plan failed: {s}\n", .{@errorName(e)});
        return EXIT_ERROR;
    };
    if (conflicts > 0) nameLaterTransactions(a, &r, o.state_dir, ids, id);
    var todo: usize = 0;
    for (r.status) |s| if (s.tag == .todo or s.tag == .forced) {
        todo += 1;
    };
    if (o.dry_run or todo == 0 or (conflicts > 0 and o.mode == .stop)) {
        const code: u8 = if (conflicts > 0) EXIT_CONFLICTS else EXIT_OK;
        if (o.json) {
            emitJson(a, m, p, r.status, id, null, conflicts, null, &.{}, code);
            return code;
        }
        var txt: std.ArrayList(u8) = .empty;
        header(&txt, a, m, p, id, r.zone, o.dry_run) catch return EXIT_ERROR;
        if (o.dry_run or o.verbose) {
            planmod.body(&txt, a, m, p, r.status, r.zone) catch return EXIT_ERROR;
        } else planmod.problems(&txt, a, m, p, r.status, r.zone) catch return EXIT_ERROR;
        const done = p.steps.len - todo - conflicts;
        var forceable: usize = 0;
        for (r.status) |st| if (st.tag == .conflict and !st.unforceable) {
            forceable += 1;
        };
        const can = if (conflicts == 0) "" else if (forceable == conflicts)
            (if (conflicts == 1) ", it can be forced" else ", all can be forced")
        else if (forceable == 0)
            (if (conflicts == 1) ", it cannot be forced" else ", none can be forced")
        else
            std.fmt.allocPrint(a, ", {d} can be forced", .{forceable}) catch "";
        if (conflicts > 0 and !o.dry_run) {
            txt.print(a, "stopped before changing anything: {d} conflict{s}{s}.\n", .{ conflicts, plural(conflicts), can }) catch {};
            txt.appendSlice(a, "  --skip-conflicts runs every step that does not depend on a conflict") catch {};
            if (forceable > 0) txt.print(a, "; --force also overwrites {s}", .{if (forceable == 1) "the one that can be forced" else "those that can be forced"}) catch {};
            txt.append(a, '\n') catch {};
        } else if (todo == 0 and !o.dry_run) {
            txt.print(a, "nothing to do: {s}\n", .{if (done == p.steps.len) "every step is already done" else "no step can run"}) catch {};
        } else {
            txt.print(a, "dry run: {d} to do, {d} already done, {d} conflict{s}{s}; nothing changed\n", .{ todo, done, conflicts, plural(conflicts), can }) catch {};
        }
        out(txt.items);
        return code;
    }
    return execute(gpa, a, o, m, p, &r, id, conflicts);
}

/// "rolling back bbbf5b (shell, root, started 2026-12-09 17:10 CET): 7 actions"
fn header(txt: *std.ArrayList(u8), a: std.mem.Allocator, m: *model.Model, p: planmod.Plan, id: []const u8, zone: anytype, dry: bool) !void {
    const kind = Value.str(m.meta.get("kind")) orelse "session";
    const user = if (m.meta.get("user")) |u| Value.str(u.get("name")) orelse "?" else "?";
    var tb: [64]u8 = undefined;
    const started = if (Value.str(m.meta.get("start"))) |st| planmod.localTs(&tb, zone, st) else "?";
    try txt.print(a, "{s} {s} ({s}, {s}, started {s}): {d} action{s}\n", .{
        if (dry) "rollback plan for" else "rolling back", control.shortId(id), kind, user, started, p.steps.len, plural(p.steps.len),
    });
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// Identities of objects an earlier run of this rollback created (its
/// `identity` events with `rb_obj`), so this run recognises them.
fn loadEarlierRuns(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, ids: []const []const u8, id: []const u8) void {
    var i = ids.len; // ids are newest first: apply oldest first
    while (i > 0) {
        i -= 1;
        const rid = ids[i];
        if (std.mem.eql(u8, rid, id)) continue;
        const rm = readMeta(a, state_dir, rid) orelse continue;
        if (!std.mem.eql(u8, Value.str(rm.get("kind")) orelse "", "rollback")) continue;
        if (!std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", id)) continue;
        const fs = rm.get("filesystems") orelse continue;
        const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, rid }) catch continue;
        const evs = view.readAll(a, evp, 4 << 30) catch continue;
        var it = std.mem.splitScalar(u8, evs, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"rb_obj\"") == null) continue;
            const v = @import("../view/jsonread.zig").parse(a, line) catch continue;
            const ob = Value.int(v.get("rb_obj")) orelse continue;
            if (ob < 0 or ob >= r.want.len) continue;
            const key = (model.idKey(a, v.get("id")) catch null) orelse continue;
            r.want[@intCast(ob)] = live.Want.fromKey(key, fs);
            r.earlier_runs = true;
        }
    }
}

/// Later rollbacks of other transactions restored files by replacing
/// them (`rename` of a temp file over the name, `to_id` the object
/// replaced, `id` the new one). An object of this transaction they replaced
/// is now that new object.
fn loadSuccessors(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, ids: []const []const u8, id: []const u8) void {
    const J = @import("../view/jsonread.zig");
    var i = ids.len; // oldest first, so chains of replacements resolve
    while (i > 0) {
        i -= 1;
        const rid = ids[i];
        if (std.mem.order(u8, rid, id) != .gt) continue;
        const rm = readMeta(a, state_dir, rid) orelse continue;
        if (!std.mem.eql(u8, Value.str(rm.get("kind")) orelse "", "rollback")) continue;
        if (std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", id)) continue;
        const fs = rm.get("filesystems") orelse continue;
        const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, rid }) catch continue;
        const evs = view.readAll(a, evp, 4 << 30) catch continue;
        var it = std.mem.splitScalar(u8, evs, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"to_id\"") == null or std.mem.indexOf(u8, line, "\"op\":\"rename\"") == null) continue;
            const v = J.parse(a, line) catch continue;
            if (Value.boolean(v.get("exchange"))) continue;
            const old_key = (model.idKey(a, v.get("to_id")) catch null) orelse continue;
            const new_key = (model.idKey(a, v.get("id")) catch null) orelse continue;
            const old = live.Want.fromKey(old_key, fs) orelse continue;
            const new = live.Want.fromKey(new_key, fs) orelse continue;
            for (0..r.m.objs.items.len) |o| {
                if (r.isObject(@intCast(o), old)) r.successors.append(a, .{ .o = @intCast(o), .w = new }) catch {};
            }
        }
    }
}

/// For each conflict, the newest later Hostgraph transaction (not a
/// rollback of this one) that changed its path: that one has to be rolled
/// back first.
fn nameLaterTransactions(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, ids: []const []const u8, id: []const u8) void {
    const J = @import("../view/jsonread.zig");
    for (r.p.steps, r.status) |s, *st| {
        if (st.tag != .conflict and st.tag != .forced) continue;
        const later: ?[]const u8 = for (ids) |x| { // newest first
            if (std.mem.order(u8, x, id) != .gt) break null;
            const xm = readMeta(a, state_dir, x) orelse continue;
            if (std.mem.eql(u8, Value.str(xm.get("kind")) orelse "", "rollback")) continue;
            const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, x }) catch continue;
            const evs = view.readAll(a, evp, 4 << 30) catch continue;
            var hit = false;
            var it = std.mem.splitScalar(u8, evs, '\n');
            while (it.next()) |line| {
                if (std.mem.indexOf(u8, line, s.path) == null) continue;
                const v = J.parse(a, line) catch continue;
                const op = Value.str(v.get("op")) orelse continue;
                if (std.mem.eql(u8, op, "exec") or std.mem.eql(u8, op, "final") or std.mem.eql(u8, op, "identity") or
                    std.mem.eql(u8, op, "denied") or std.mem.eql(u8, op, "held") or std.mem.startsWith(u8, op, "rb_")) continue;
                const p1 = Value.str(v.get("path")) orelse "";
                const p2 = Value.str(v.get("to")) orelse "";
                if (std.mem.eql(u8, p1, s.path) or std.mem.eql(u8, p2, s.path)) {
                    hit = true;
                    break;
                }
            }
            if (hit) break x;
        } else null;
        if (later) |x| st.why = std.fmt.allocPrint(a, "{s}; changed by later transaction {s}: roll that back first", .{ st.why, control.shortId(x) }) catch st.why;
    }
}

const MetaW = struct {
    a: std.mem.Allocator,
    rtx: *txmod.Tx,
    rolls_back: []const u8,
    mode: exec.Mode,
    state_dir: []const u8,
    start: sys.timespec,
    end: ?sys.timespec = null,
    status: []const u8 = "running",
    exit_code: ?u8 = null,
    lg: ?*exec.Log = null,
    summary: ?Summary = null,
    hostname: []const u8 = "",
    os: []const u8 = "",
    kernel: []const u8 = "",
    state_canon: []const u8 = "",
    boot_id: []const u8 = "",
    user_name: ?[]const u8 = null,

    const Summary = struct { steps: usize, ran: usize, done: usize, skipped: usize, failed: usize, verified: usize, mismatches: usize };

    fn write(mw: *MetaW) void {
        mw.writeInner() catch sys.stderrPrint("hostgraph: writing {s}/meta.json failed\n", .{mw.rtx.dir});
    }

    fn writeInner(mw: *MetaW) !void {
        var buf: std.ArrayList(u8) = .empty;
        var w = json.W{ .buf = &buf, .gpa = mw.a };
        var tb: [24]u8 = undefined;
        try w.beginObject();
        try w.fieldInt("v", 1);
        try w.fieldStr("txid", mw.rtx.id);
        try w.fieldStr("mode", "rollback");
        try w.fieldInt("rollback_data", model.ROLLBACK_DATA);
        try w.fieldStr("kind", "rollback");
        try w.fieldStr("rolls_back", mw.rolls_back);
        try w.key("command");
        try w.beginArray();
        try w.str("hostgraph");
        try w.str("rollback");
        try w.str(mw.rolls_back);
        switch (mw.mode) {
            .stop => {},
            .skip_conflicts => try w.str("--skip-conflicts"),
            .force => try w.str("--force"),
        }
        try w.endArray();
        try w.fieldNull("to_checkpoint");
        try w.fieldStr("conflicts", @tagName(mw.mode));
        try w.fieldStr("status", mw.status);
        try w.fieldStr("start", json.formatTs(&tb, mw.start.sec, mw.start.nsec));
        if (mw.end) |e| try w.fieldStr("end", json.formatTs(&tb, e.sec, e.nsec)) else try w.fieldNull("end");
        if (mw.exit_code) |c| try w.fieldInt("exit_code", c) else try w.fieldNull("exit_code");
        try w.key("user");
        try w.beginObject();
        try w.fieldInt("uid", sys.geteuid());
        try w.fieldOptStr("name", mw.user_name);
        try w.endObject();
        try w.key("host");
        try w.beginObject();
        try w.fieldStr("hostname", mw.hostname);
        try w.fieldStr("os", mw.os);
        try w.fieldStr("kernel", mw.kernel);
        try w.fieldStr("boot_id", mw.boot_id);
        try w.endObject();
        try w.key("supervisor");
        try w.beginObject();
        try w.fieldStr("version", session.VERSION);
        try w.fieldInt("pid", sys.getpid());
        try w.fieldStr("state_dir", mw.state_dir);
        try w.fieldStr("state_dir_canonical", mw.state_canon);
        try w.endObject();
        if (mw.summary) |s| {
            try w.key("summary");
            try w.beginObject();
            inline for (comptime std.meta.fieldNames(Summary)) |f| try w.fieldInt(f, @field(s, f));
            try w.endObject();
        }
        var devs: std.ArrayList(fsmap.Dev) = .empty;
        if (mw.lg) |lg| {
            var it = lg.devs.iterator();
            while (it.next()) |kv| try devs.append(mw.a, .{ .dev = kv.key_ptr.*, .path = kv.value_ptr.* });
        }
        try fsmap.write(&w, mw.a, devs.items);
        try w.endObject();
        try buf.append(mw.a, '\n');
        try mw.rtx.writeMeta(buf.items);
    }
};

fn onNewDev(lg: *exec.Log) void {
    const mw: *MetaW = @ptrCast(@alignCast(lg.ctx.?));
    mw.write();
}

fn cstr(b: []const u8) []const u8 {
    return b[0 .. std.mem.findScalar(u8, b, 0) orelse b.len];
}

fn execute(gpa: std.mem.Allocator, a: std.mem.Allocator, o: Opts, m: *model.Model, p: planmod.Plan, r: *exec.Run, id: []const u8, conflicts_before: usize) u8 {
    _ = conflicts_before;
    txmod.mkdirP(o.state_dir, 0o700) catch return refuse("cannot create {s}", .{o.state_dir});
    const lockp = std.fmt.allocPrintSentinel(a, "{s}/rollback.lock", .{o.state_dir}, 0) catch return EXIT_ERROR;
    const lockfd = sys.open(lockp, sys.O_RDWR | sys.O_CREAT | sys.O_CLOEXEC, 0o600) catch return refuse("cannot open {s}", .{lockp});
    defer sys.close(lockfd);
    sys.flock(lockfd, sys.LOCK_EX | sys.LOCK_NB) catch return refuse("another rollback is running on this host", .{});

    // No session may change the host while it is rolled back.
    const ids = view.txids(a, o.state_dir) catch &.{};
    var running: std.ArrayList(u8) = .empty;
    for (ids) |x| {
        const mm = readMeta(a, o.state_dir, x) orelse continue;
        if (runningPid(mm)) |pid| running.print(a, "\n  {s} (pid {d})", .{ x, pid }) catch {};
    }
    if (running.items.len > 0) return refuse("sessions are running; end them before a rollback:{s}", .{running.items});

    var rtx = txmod.Tx{};
    rtx.create(o.state_dir) catch return refuse("cannot create a transaction in {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    // From here on the rollback must finish or be resumable: a lost
    // terminal must not stop it.
    for ([_]u32{ sys.SIGHUP, sys.SIGINT, sys.SIGQUIT, sys.SIGTSTP, sys.SIGTTIN, sys.SIGTTOU, sys.SIGPIPE }) |sg| sys.setSignal(sg, sys.SIG_IGN) catch {};
    if (!o.json) {
        var hl: std.ArrayList(u8) = .empty;
        header(&hl, a, m, p, id, r.zone, false) catch {};
        out(hl.items);
    }

    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var bb: [64]u8 = undefined;
    const boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    var mw = MetaW{
        .a = a,
        .rtx = &rtx,
        .rolls_back = id,
        .mode = o.mode,
        .state_dir = o.state_dir,
        .start = sys.clockRealtime(),
        .hostname = a.dupe(u8, cstr(&uts.nodename)) catch "",
        .kernel = a.dupe(u8, cstr(&uts.release)) catch "",
        .boot_id = a.dupe(u8, boot) catch "",
        .os = session.readOsName(a.alloc(u8, 256) catch &.{}),
        .state_canon = canonicalStateDir(a, &rtx) orelse o.state_dir,
    };
    if (a.alloc(u8, 1 << 20)) |pw| {
        if (sys.readFile("/etc/passwd", pw)) |b| mw.user_name = userinfo.nameForUid(b, sys.geteuid()) else |_| {}
    } else |_| {}
    mw.write();

    var stats = stats_mod.Stats{};
    var w = writer_mod.Writer{ .fd = rtx.eventsfd, .gpa = gpa, .stats = &stats };
    defer w.buf.deinit(gpa);
    const copybuf = a.alloc(u8, 1 << 20) catch return EXIT_ERROR;
    var store = undo.Store{ .gpa = gpa, .dirfd = rtx.undofd, .max_copy_size = r.host.max_hash, .stats = &stats, .buf = copybuf };
    defer store.durable.deinit(gpa);
    var lg = exec.Log{ .a = a, .w = &w, .store = &store, .host = &r.host, .pid = sys.getpid(), .on_new_dev = onNewDev, .ctx = &mw };
    mw.lg = &lg;

    var code: u8 = EXIT_OK;
    r.run(&lg) catch |e| {
        sys.stderrPrint("hostgraph: rollback stopped: {s}\n", .{@errorName(e)});
        code = EXIT_ERROR;
    };
    if (r.failure != null) code = EXIT_ERROR;
    lg.finals() catch {};

    var mism: std.ArrayList(exec.Run.Mismatch) = .empty;
    const verified = if (code == EXIT_OK) (r.verify(&mism) catch 0) else 0;
    var sum = MetaW.Summary{ .steps = p.steps.len, .ran = 0, .done = 0, .skipped = 0, .failed = 0, .verified = verified, .mismatches = mism.items.len };
    for (r.status) |s| switch (s.tag) {
        .ran, .forced => sum.ran += 1,
        .done => sum.done += 1,
        .skipped, .conflict => sum.skipped += 1,
        .failed => sum.failed += 1,
        .todo => {},
    };
    if (code == EXIT_OK and (sum.skipped > 0 or mism.items.len > 0)) code = EXIT_INCOMPLETE;
    mw.summary = sum;
    mw.end = sys.clockRealtime();
    mw.exit_code = code;
    mw.status = switch (code) {
        EXIT_OK => "finished",
        EXIT_INCOMPLETE => "incomplete",
        else => "interrupted",
    };
    mw.write();

    if (o.json) {
        emitJson(a, m, p, r.status, id, rtx.id, 0, verified, mism.items, code);
        return code;
    }
    var txt: std.ArrayList(u8) = .empty;
    if (o.verbose) {
        planmod.body(&txt, a, m, p, r.status, r.zone) catch {};
    } else planmod.problems(&txt, a, m, p, r.status, r.zone) catch {};
    out(txt.items);
    for (mism.items) |x| out(std.fmt.allocPrint(a, "verify: {s}: {s}\n", .{ x.path, x.why }) catch "");
    const word = switch (code) {
        EXIT_OK => "rolled back",
        EXIT_INCOMPLETE => "rolled back with exceptions",
        else => "rollback interrupted:",
    };
    out(std.fmt.allocPrint(a, "{s} {s}: {d} step{s} done, {d} already done, {d} skipped, {d} failed; {d} path{s} verified{s}\n" ++
        "rollback transaction {s} (hostgraph show {s})\n", .{
        word,                                                                                                                                            control.shortId(id), sum.ran,                 plural(sum.ran), sum.done, sum.skipped, sum.failed, verified, plural(verified),
        if (mism.items.len > 0) std.fmt.allocPrint(a, ", {d} mismatch{s}", .{ mism.items.len, if (mism.items.len == 1) "" else "es" }) catch "" else "", rtx.id,              control.shortId(rtx.id),
    }) catch "");
    if (code == EXIT_ERROR) {
        out(std.fmt.allocPrint(a, "{s}\nrun 'hostgraph rollback {s}' again to resume\n", .{ r.failure orelse "", control.shortId(id) }) catch "");
    }
    return code;
}

fn emitJson(a: std.mem.Allocator, m: *model.Model, p: planmod.Plan, status: ?[]const planmod.Status, id: []const u8, rid: ?[]const u8, conflicts: usize, verified: ?usize, mism: []const exec.Run.Mismatch, code: u8) void {
    var buf: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &buf, .gpa = a };
    jsonInner(&w, m, p, status, id, rid, conflicts, verified, mism, code) catch return;
    buf.append(a, '\n') catch return;
    out(buf.items);
}

fn jsonInner(w: *json.W, m: *model.Model, p: planmod.Plan, status: ?[]const planmod.Status, id: []const u8, rid: ?[]const u8, conflicts: usize, verified: ?usize, mism: []const exec.Run.Mismatch, code: u8) !void {
    try w.beginObject();
    try w.fieldStr("txid", id);
    try w.fieldOptStr("rollback_txid", rid);
    try w.fieldOptStr("refused", p.refused);
    try w.key("steps");
    try w.beginArray();
    for (p.steps, 0..) |s, i| {
        try w.beginObject();
        try w.fieldInt("n", i);
        try w.fieldStr("kind", @tagName(s.kind));
        try w.fieldStr("path", s.path);
        try w.fieldOptStr("from", s.from);
        try w.fieldInt("session_step", s.step);
        try w.fieldInt("of", s.of);
        if (s.kind == .unflag or s.kind == .flag) try w.fieldStr("flags", planmod.flagLetters(s.flags));
        if (status) |st| {
            try w.fieldStr("status", @tagName(st[i].tag));
            if (st[i].why.len > 0) try w.fieldStr("why", st[i].why) else try w.fieldNull("why");
            try w.fieldBool("forceable", !st[i].unforceable);
        }
        try w.endObject();
    }
    try w.endArray();
    try w.key("left");
    try w.beginArray();
    for (p.left) |l| {
        try w.beginObject();
        try w.fieldStr("path", l.path);
        try w.fieldInt("session_step", l.step);
        try w.fieldStr("why", @tagName(l.why));
        try w.fieldStr("detail", l.detail);
        try w.endObject();
    }
    try w.endArray();
    try w.key("not_covered");
    try w.beginArray();
    for (m.notes.items) |n| if (n.kind == .not_covered) {
        try w.beginObject();
        try w.fieldInt("session_step", n.step);
        try w.fieldOptStr("path", n.path);
        try w.fieldStr("text", n.text);
        try w.endObject();
    };
    try w.endArray();
    try w.fieldBool("session_ended_cleanly", m.has_final);
    try w.fieldInt("conflicts", conflicts);
    if (verified) |v| try w.fieldInt("verified", v) else try w.fieldNull("verified");
    try w.key("mismatches");
    try w.beginArray();
    for (mism) |x| {
        try w.beginObject();
        try w.fieldStr("path", x.path);
        try w.fieldStr("why", x.why);
        try w.endObject();
    }
    try w.endArray();
    try w.fieldInt("exit", code);
    try w.endObject();
}
