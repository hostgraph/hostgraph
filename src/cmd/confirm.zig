//! `hostgraph confirm [TX] [--from-any] [--wait | --end]` (phase 3 step 5,
//! D15): ends the wait of a `try` from a new SSH login. The login counts
//! only when its per-connection sshd started after the session's last
//! recorded change and its client address is not the host's own;
//! `--from-any` accepts any other login and records which (`old`,
//! `local`, `console`, `none`). With the session's root still running:
//! at its prompt, the root is ended first; a command running refuses,
//! unless `--wait` (for that step's end) or `--end` (now, recorded as
//! `ended_running`). The judgment that counts comes last: once the root
//! has ended and the health checks have passed, right before the
//! decision; the one at the start only refuses sooner.
//!
//! Exactly one of `confirmed` and the deadline's rollback wins: the
//! decision file (decision.zig), created by one exclusive operation and
//! durable before anything acts. `confirm` takes it as `confirmed`, then
//! records, removes the marker and stops the watcher and the timer; if the
//! deadline took it first (`expired`), it says "too late" and exits 2.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const arm = @import("../try/arm.zig");
const own = @import("../own.zig");
const pending = @import("../pending.zig");
const record = @import("../try/record.zig");
const watch = @import("../try/watch.zig");
const login = @import("../try/login.zig");
const keepalive = @import("../try/keepalive.zig");
const units = @import("../try/units.zig");
const decision = @import("../try/decision.zig");
const leftovers = @import("../rollback/leftovers.zig");
const sockdiag = @import("../linux/sockdiag.zig");
const control = @import("../supervisor/control.zig");
const tools = @import("../net/tools.zig");
const jsonread = @import("../view/jsonread.zig");
const vmodel = @import("../view/model.zig");
const view = @import("view.zig");
const Value = jsonread.Value;
const event = @import("../events/event.zig");
const checks = @import("../try/checks.zig");
const pathclass = @import("../pathclass.zig");
const txmod = @import("../tx/tx.zig");

const EXIT_OK = 0;
const EXIT_ERROR = 1;
const EXIT_REFUSED = 2;

/// The start-time rule's window (D15): a doubt refuses.
const WINDOW_NS: u64 = 20 * std.time.ns_per_ms;
/// Ending a root at its prompt: SIGHUP, SIGKILL after this.
const END_KILL_MS: u64 = 10_000;
/// How long the last judgment waits for the session's end to be written
/// (then it refuses).
const END_LOG_MS: u64 = 5_000;
/// How long it waits for the watcher to end on its own.
const WATCHER_END_MS: u64 = 10_000;

pub const usage =
    \\  hostgraph confirm [TX] [--from-any] [--wait | --end] [--state-dir DIR]
    \\
;

const Opts = struct {
    tx: ?[]const u8 = null,
    from_any: bool = false,
    /// Where a `try` that is no longer armed is looked up (its decision).
    state_dir: []const u8 = "/var/lib/hostgraph",
    /// Test only: SIGKILL right after the decision is durable
    /// (`--test-crash-mode sysrq`: sysrq b, the machine reboots).
    test_crash_after_decision: bool = false,
    test_crash_sysrq: bool = false,
    wait: bool = false,
    end: bool = false,
};

fn parse(args: []const [*:0]const u8) ?Opts {
    var o: Opts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = std.mem.span(args[i]);
        if (std.mem.eql(u8, x, "--test-crash-at")) {
            @import("../testhooks.zig").check(x);
            i += 1;
            if (i >= args.len or !std.mem.eql(u8, std.mem.span(args[i]), "after-decision")) return null;
            o.test_crash_after_decision = true;
        } else if (std.mem.eql(u8, x, "--test-crash-mode")) {
            @import("../testhooks.zig").check(x);
            i += 1;
            if (i >= args.len) return null;
            const v = std.mem.span(args[i]);
            if (std.mem.eql(u8, v, "sysrq")) o.test_crash_sysrq = true else if (!std.mem.eql(u8, v, "kill")) return null;
        } else if (std.mem.eql(u8, x, "--state-dir")) {
            i += 1;
            if (i >= args.len) return null;
            o.state_dir = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, x, "--from-any")) {
            o.from_any = true;
        } else if (std.mem.eql(u8, x, "--wait")) {
            o.wait = true;
        } else if (std.mem.eql(u8, x, "--end")) {
            o.end = true;
        } else if (x.len > 0 and x[0] == '-') {
            return null;
        } else if (o.tx == null) {
            o.tx = x;
        } else return null;
    }
    if (o.wait and o.end) return null;
    return o;
}

fn refuse(comptime fmt: []const u8, args: anytype) u8 {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    return EXIT_REFUSED;
}

fn sleepMs(ms: u64) void {
    var pf = [0]sys.pollfd{};
    _ = sys.poll(&pf, @intCast(ms)) catch {};
}

/// The armed marker TX names (a full txid, its short id, or a unique
/// prefix), or the only one.
fn findMarker(a: std.mem.Allocator, arg: ?[]const u8) union(enum) { one: []const u8, none, many: []const []const u8, unknown, unreadable } {
    const all = arm.list(a, arm.ARMED_DIR) catch return .unreadable;
    if (arg == null) {
        if (all.len == 0) return .none;
        if (all.len > 1) return .{ .many = all };
        return .{ .one = all[0] };
    }
    var hit: ?[]const u8 = null;
    var n: usize = 0;
    for (all) |t| {
        if (std.mem.eql(u8, t, arg.?) or std.mem.eql(u8, control.shortId(t), arg.?) or std.mem.startsWith(u8, t, arg.?) or std.mem.startsWith(u8, control.shortId(t), arg.?)) {
            hit = t;
            n += 1;
        }
    }
    if (n == 1) return .{ .one = hit.? };
    if (n > 1) return .{ .many = all };
    return .unknown;
}

/// The session's last recorded change (D15): the newest event that
/// changes state. Any mutation, `net`, `sysctl`, `uncaptured`, an `exec`
/// of a daemon client, an `external` event at its change's ctime (the
/// live path's, else its detection). Not: other execs, record-only
/// events, markers, `identity`, `final`.
const Change = struct {
    seq: u64 = 0,
    step: u64 = 0,
    op: []const u8 = "",
    what: []const u8 = "",
    /// Wall time, ns since the epoch, rounded up (errs toward refusal).
    wall_ns: i128 = 0,
    ts: []const u8 = "",
    /// Who made it, by the log: its pid, then its ancestors (login.ancestry);
    /// empty for an `external` event (its pid is the supervisor's).
    by: []const i32 = &.{},
    /// Why it is not known.
    unread: ?[]const u8 = null,
};

fn changes(op: []const u8) bool {
    const ops = [_][]const u8{ "create", "write", "truncate", "unlink", "rename", "mkdir", "rmdir", "chmod", "chown", "link", "symlink", "setxattr", "setattr", "utimes", "sysctl", "net", "uncaptured", "external" };
    for (ops) |o| if (std.mem.eql(u8, o, op)) return true;
    return false;
}

/// An event that cannot move the last change (D15): every path of it is
/// record-only (`record_only`, the class's name: logs, runtime, shell
/// history, caches, application data, Hostgraph's own), so the rollback
/// never puts it back. The last change is the last event on a path the
/// rollback would put back. What a login reads in /run (`/run/nologin`,
/// `/run/sshd`) is run-config, not record-only, so it counts. A daemon
/// the session started keeps writing under /run and into logs while the
/// clock runs: if those writes counted, no login could ever be newer than
/// the last change.
fn recordOnly(v: Value) bool {
    const x = v.get("record_only") orelse return false;
    return x == .string or (x == .bool and x.bool);
}

test recordOnly {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { line: []const u8, skip: bool }{
        // The class's name, a string (a boolean test passed silently).
        .{ .line = "{\"op\":\"write\",\"path\":\"/root/.bash_history\",\"record_only\":\"shell-history\"}", .skip = true },
        .{ .line = "{\"op\":\"write\",\"path\":\"/var/log/x.log\",\"record_only\":\"log\"}", .skip = true },
        .{ .line = "{\"op\":\"create\",\"path\":\"/var/cache/x\",\"record_only\":\"cache\"}", .skip = true },
        .{ .line = "{\"op\":\"write\",\"path\":\"/var/lib/postgresql/x\",\"record_only\":\"app-data\"}", .skip = true },
        // A daemon's writes under /run: never put back, never counted.
        .{ .line = "{\"op\":\"write\",\"path\":\"/run/x.pid\",\"record_only\":\"runtime\"}", .skip = true },
        // Restorable: no `record_only` (/run/nologin is run-config).
        .{ .line = "{\"op\":\"create\",\"path\":\"/run/nologin\"}", .skip = false },
        .{ .line = "{\"op\":\"rmdir\",\"path\":\"/run/sshd\"}", .skip = false },
        .{ .line = "{\"op\":\"create\",\"path\":\"/etc/nologin\"}", .skip = false },
    };
    for (cases) |c| try t.expectEqual(c.skip, recordOnly(try jsonread.parse(a, c.line)));
    // The class of each path, as capture records it (record_only is set
    // for record-only classes only).
    try t.expectEqualStrings("runtime", pathclass.classify("/run/x.pid").name());
    try t.expect(pathclass.recordOnly(pathclass.classify("/run/x.pid")));
    try t.expectEqualStrings("shell-history", pathclass.classify("/root/.bash_history").name());
    for ([_][]const u8{ "/run/nologin", "/run/sshd", "/etc/nologin" }) |p| {
        try t.expect(!pathclass.recordOnly(pathclass.classify(p)));
        try t.expect(pathclass.isAccess(p));
    }
    try t.expectEqual(pathclass.Class.run_config, pathclass.classify("/run/nologin"));
    try t.expectEqual(pathclass.Class.system, pathclass.classify("/etc/nologin"));
}

/// `unread`: the log cannot be read, so no login can be judged by it.
fn lastChange(a: std.mem.Allocator, txdir: []const u8) Change {
    var best: Change = .{};
    const p = std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch return .{ .unread = "out of memory" };
    const body = view.mapLog(a, p) catch return .{ .unread = own.errnoText(a) };
    // A process's parent at its last event.
    var ppids: std.AutoHashMapUnmanaged(i32, i32) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (it.peek() == null) break; // cut short
        if (l.len == 0) continue;
        const v = jsonread.parse(a, l) catch continue;
        const op = Value.str(v.get("op")) orelse continue;
        const pid = std.math.cast(i32, Value.int(v.get("pid")) orelse 0) orelse 0;
        if (Value.int(v.get("ppid"))) |pp| ppids.put(a, pid, std.math.cast(i32, pp) orelse 0) catch {};
        if (recordOnly(v)) continue;
        var what: []const u8 = Value.str(v.get("path")) orelse "";
        if (std.mem.eql(u8, op, "exec")) {
            const av = v.get("argv") orelse continue;
            if (!av.isArray()) continue;
            var argv: std.ArrayList([]const u8) = .empty;
            for (av.array) |x| argv.append(a, Value.str(x) orelse "") catch break;
            if (!vmodel.isDaemonClient(argv.items)) continue;
            what = std.mem.join(a, " ", argv.items[0..@min(argv.items.len, 4)]) catch "";
        } else if (!changes(op)) continue;
        const ts = Value.str(v.get("ts")) orelse continue;
        var wall: i128 = @as(i128, vmodel.parseTsMs(ts) orelse continue) * std.time.ns_per_ms + std.time.ns_per_ms;
        if (std.mem.eql(u8, op, "external")) {
            // At its change's ctime: the live path's, when it is there.
            if (Value.str(v.get("path"))) |path| if (a.dupeSentinel(u8, path, 0)) |z| {
                var stx: sys.Statx = undefined;
                if (sys.statx(sys.AT_FDCWD, z, sys.AT_SYMLINK_NOFOLLOW, &stx)) |_| {
                    const ct = event.Time.of(&stx.ctime);
                    wall = @as(i128, ct.sec) * std.time.ns_per_s + ct.nsec;
                } else |_| {}
            } else |_| {};
        }
        if (wall >= best.wall_ns) best = .{
            .seq = @intCast(Value.int(v.get("seq")) orelse 0),
            .step = @intCast(Value.int(v.get("step")) orelse 0),
            .op = op,
            .what = what,
            .wall_ns = wall,
            .ts = ts,
            .by = if (std.mem.eql(u8, op, "external")) &.{} else login.ancestry(a, pid, &ppids),
        };
    }
    return best;
}

/// The login `p` against the session's last change (D15), now.
const Judged = struct {
    chg: Change,
    /// The change and the connection's start on CLOCK_BOOTTIME.
    chg_boot: u64,
    start_boot: u64,
    order: login.Order,
    /// "step 4, write /etc/x".
    what: []const u8,

    fn kind(j: Judged) []const u8 {
        return if (j.order == .older) "old" else "close";
    }
};

fn judge(a: std.mem.Allocator, txdir: []const u8, p: login.Proc) Judged {
    return judgeBy(a, lastChange(a, txdir), p);
}

fn judgeBy(a: std.mem.Allocator, chg: Change, p: login.Proc) Judged {
    // Through this moment's pair of clock readings.
    const wall = sys.clockRealtime();
    const boot = watch.bootNs();
    const ago: i128 = @as(i128, wall.sec) * std.time.ns_per_s + wall.nsec - chg.wall_ns;
    const chg_boot: u64 = if (chg.wall_ns == 0) 0 else if (ago <= 0) boot else boot -| @as(u64, @intCast(ago));
    const start_boot = login.ticksToNs(p.start_ticks);
    return .{
        .chg = chg,
        .chg_boot = chg_boot,
        .start_boot = start_boot,
        .order = if (chg.unread != null) .older else if (chg.wall_ns == 0) .newer else login.order(start_boot, chg_boot, WINDOW_NS),
        .what = std.fmt.allocPrint(a, "step {d}, {s}{s}{s}", .{ chg.step, chg.op, if (chg.what.len > 0) " " else "", chg.what }) catch chg.op,
    };
}

/// Whether a judgment by the session's log can stand.
const LogState = union(enum) {
    /// It holds everything up to now. What a process of the session does
    /// is in the file before the call goes on; only what the session's end
    /// adds (changes by others in the risk zone) comes later, and with
    /// something of the session still running there is no end yet.
    complete,
    /// The session is ending, and its end is not written after END_LOG_MS.
    ending,
    /// Its supervisor died before writing the end, which never comes: when
    /// the watcher saw it (wall clock ns; null: not recorded yet).
    dead: ?i128,
};

/// Waits up to END_LOG_MS for the log to be complete.
fn logState(a: std.mem.Allocator, txid: []const u8, txdir: []const u8) LogState {
    const p = std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return .ending;
    var waited: u64 = 0;
    while (true) : (waited += 100) {
        // Its processes first: one that ends in between is seen as ending.
        const runs = leftovers.populated(a, txid) orelse false;
        const meta = metaOf(a, p);
        if (meta) |m| if (!txmod.Tx.openStatus(Value.str(m.get("status")) orelse "")) return .complete;
        const alive = if (meta) |m| @import("rollback.zig").runningPid(m) != null else true;
        if (runs and alive) return .complete;
        const gone = if (alive) null else goneAt(a, txdir);
        if (gone != null) return .{ .dead = gone };
        if (waited >= END_LOG_MS) return if (alive) .ending else .{ .dead = null };
        sleepMs(100);
    }
}

fn metaOf(a: std.mem.Allocator, p: []const u8) ?Value {
    return jsonread.parse(a, view.readAll(a, p, 64 << 20) catch return null) catch null;
}

/// When the watcher saw that the supervisor is gone (its `notice` with
/// `supervisor_gone`).
fn goneAt(a: std.mem.Allocator, txdir: []const u8) ?i128 {
    const recs = record.readAll(a, txdir) catch return null;
    for (recs) |v| if (Value.boolean(v.get("supervisor_gone"))) {
        const ms = vmodel.parseTsMs(Value.str(v.get("ts")) orelse continue) orelse continue;
        return @as(i128, ms + 1) * std.time.ns_per_ms;
    };
    return null;
}

/// When the deadline rolls it back: "13:05:38 UTC (in 211 s)". The root's
/// exit keeps the earliest start (clock.zig), so the deadline stays.
fn deadlineText(a: std.mem.Allocator, st: watch.State) []const u8 {
    const dl = st.clock.deadline() orelse return "its deadline";
    var db: [32]u8 = undefined;
    const nw = sys.clockRealtime();
    const left: i128 = @as(i128, dl) - @as(i128, watch.bootNs());
    return std.fmt.allocPrint(a, "{s} (in {d} s)", .{ hms(&db, @as(i128, nw.sec) * std.time.ns_per_s + nw.nsec + left), @max(0, @divFloor(left, std.time.ns_per_s)) }) catch "its deadline";
}

/// The process of the session, still running, that the last change comes
/// from: the one that made it or its nearest living ancestor. Not the
/// session's root `root` (a shell at its prompt changes nothing more; a
/// running command has its own refusal), nor a process younger than the
/// change (a reused pid).
fn stillRunning(a: std.mem.Allocator, txid: []const u8, root: i32, by: []const i32, chg_boot: u64) ?login.Proc {
    for (by) |pid| {
        if (pid == root) return null;
        var cb: [4096]u8 = undefined;
        const of = control.sessionOf(pid, &cb) orelse continue;
        if (!std.mem.eql(u8, of, txid)) continue;
        var pb: [48]u8 = undefined;
        var sb: [1024]u8 = undefined;
        const st = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{pid}), &sb) catch continue;
        var p = login.parseStat(st) orelse continue;
        if (login.ticksToNs(p.start_ticks) > chg_boot + WINDOW_NS) continue;
        p.comm = a.dupe(u8, p.comm) catch continue;
        return p;
    }
    return null;
}

/// The session's root pid (meta.json), 0 while it names none.
fn rootPid(a: std.mem.Allocator, txdir: []const u8) i32 {
    const meta = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return 0, 64 << 20) catch return 0;
    const mv = jsonread.parse(a, meta) catch return 0;
    return std.math.cast(i32, Value.int(if (mv.get("supervisor")) |sv| sv.get("root_pid") else null) orelse 0) orelse 0;
}

/// The step running in the shell: the last `step` marker without its
/// `step_end`, with its typed line.
const Running = struct { step: u64, line: []const u8 };

fn runningStep(a: std.mem.Allocator, txdir: []const u8) ?Running {
    const p = std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch return null;
    const body = view.mapLog(a, p) catch return null;
    var cur: ?Running = null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (std.mem.find(u8, l, "\"op\":\"step") == null) continue;
        const v = jsonread.parse(a, l) catch continue;
        const op = Value.str(v.get("op")) orelse continue;
        const n: u64 = @intCast(Value.int(v.get("step")) orelse 0);
        if (std.mem.eql(u8, op, "step")) {
            cur = .{ .step = n, .line = Value.str(v.get("line")) orelse "" };
        } else if (std.mem.eql(u8, op, "step_end")) {
            if (cur) |c| if (c.step == n) {
                cur = null;
            };
        }
    }
    return cur;
}

/// `try` of a shell: its record; else (try.jsonl cannot be read)
/// meta.json's `shell`.
fn isShell(a: std.mem.Allocator, txdir: []const u8, recs: []const Value) bool {
    if (record.last(recs, .armed)) |ar| return Value.boolean(ar.get("shell"));
    const mv = metaOf(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return false) orelse return false;
    return Value.str(mv.get("shell")) != null;
}

/// What keeps the session's root from being idle. The kernel says it: a
/// shell is idle only if no other process in the session's cgroup has its
/// session id (a daemon that called setsid has left). bash's step marker
/// adds the typed line; a line open with no process beside the shell is a
/// loop of builtins, running too. A root that is no shell is CMD itself.
const Busy = struct {
    step: ?Running = null,
    cmd: bool = false,
    procs: []const login.Proc = &.{},

    fn any(b: Busy) bool {
        return b.cmd or b.step != null or b.procs.len > 0;
    }

    /// "step 4 `apt full-upgrade`", "the command", "sleep (pid 812), cat
    /// (pid 813)": the processes when no line names them.
    fn name(b: Busy, a: std.mem.Allocator) []const u8 {
        if (b.step) |r| return std.fmt.allocPrint(a, "step {d} `{s}`", .{ r.step, r.line }) catch "a command";
        if (b.cmd) return "the command";
        return procNames(a, b.procs);
    }

    /// Whether the change (its step, and the pids that made it) is its.
    fn made(b: Busy, chg: Change) bool {
        if (b.cmd) return true;
        if (b.step) |r| if (r.step == chg.step) return true;
        for (b.procs) |p| for (chg.by) |pid| if (pid == @as(i32, @intCast(p.pid))) return true;
        return false;
    }
};

fn procNames(a: std.mem.Allocator, procs: []const login.Proc) []const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (procs, 0..) |p, i| {
        if (i == 5) {
            o.print(a, " and {d} more", .{procs.len - 5}) catch {};
            break;
        }
        o.print(a, "{s}{s} (pid {d})", .{ if (i > 0) ", " else "", p.comm, p.pid }) catch {};
    }
    return o.items;
}

fn statOf(a: std.mem.Allocator, pid: i32) ?login.Proc {
    var pb: [48]u8 = undefined;
    var sb: [1024]u8 = undefined;
    const b = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{pid}), &sb) catch return null;
    var p = login.parseStat(b) orelse return null;
    p.comm = a.dupe(u8, p.comm) catch return null;
    return p;
}

/// The other processes in the session's cgroup with session id `sid`.
fn withSid(a: std.mem.Allocator, txid: []const u8, root: i32, sid: i32) []const login.Proc {
    var o: std.ArrayList(login.Proc) = .empty;
    for (leftovers.list(a, txid)) |x| {
        if (x.pid == root) continue;
        const p = statOf(a, x.pid) orelse continue;
        if (p.sid != sid or p.state == 'Z') continue;
        o.append(a, p) catch break;
    }
    return o.items;
}

fn busyNow(a: std.mem.Allocator, txid: []const u8, txdir: []const u8, recs: []const Value, root: i32) Busy {
    var b: Busy = .{ .step = runningStep(a, txdir), .cmd = !isShell(a, txdir, recs) };
    const r = statOf(a, root) orelse return b;
    b.procs = withSid(a, txid, root, r.sid);
    // A prompt's own helpers (PROMPT_COMMAND) come and go: what is still
    // there a moment later counts.
    if (b.procs.len > 0 and b.step == null and !b.cmd) {
        sleepMs(300);
        var o: std.ArrayList(login.Proc) = .empty;
        for (withSid(a, txid, root, r.sid)) |p| for (b.procs) |q| if (p.pid == q.pid and p.start_ticks == q.start_ticks) {
            o.append(a, p) catch {};
        };
        b.procs = o.items;
        b.step = runningStep(a, txdir);
    }
    return b;
}

/// `--end`: what still runs with the old shell's session id once the root
/// is gone (an sh may die and leave its command): SIGTERM, SIGKILL after
/// END_KILL_MS, each through a pidfd whose process is still the
/// session's. What is left then is returned.
fn endProcs(a: std.mem.Allocator, txid: []const u8, root: i32, sid: i32) []const login.Proc {
    var waited: u64 = 0;
    while (true) : (waited += 100) {
        const left = withSid(a, txid, root, sid);
        if (left.len == 0 or waited >= END_KILL_MS + 5_000) return left;
        if (waited == 0 or waited >= END_KILL_MS) for (left) |p| {
            const fd = sys.pidfdOpen(@intCast(p.pid)) catch continue;
            defer sys.close(fd);
            var b: [4096]u8 = undefined;
            const of = control.sessionOf(@intCast(p.pid), &b) orelse continue;
            if (!std.mem.eql(u8, of, txid)) continue;
            sys.pidfdSendSignal(fd, if (waited == 0) sys.SIGTERM else sys.SIGKILL) catch {};
        };
        sleepMs(100);
    }
}

/// Local time of a wall-clock instant, HH:MM:SS (UTC when no zone).
fn hms(buf: []u8, wall_ns: i128) []const u8 {
    const s: i64 = @intCast(@divFloor(wall_ns, std.time.ns_per_s));
    const d: u64 = @intCast(@mod(s, 86400));
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2} UTC", .{ d / 3600, d / 60 % 60, d % 60 }) catch "?";
}

/// The addresses of this network namespace (`ip -o addr`).
fn localAddrs(a: std.mem.Allocator) []const []const u8 {
    var ob: [65536]u8 = undefined;
    const r = tools.run(a, "ip", &.{ "-o", "addr", "show" }, &ob, false) catch return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, r.out, '\n');
    while (it.next()) |l| {
        var t = std.mem.tokenizeScalar(u8, l, ' ');
        while (t.next()) |w| if (std.mem.eql(u8, w, "inet") or std.mem.eql(u8, w, "inet6")) {
            const cidr = t.next() orelse break;
            const addr = cidr[0 .. std.mem.findScalar(u8, cidr, '/') orelse cidr.len];
            out.append(a, a.dupe(u8, addr) catch break) catch break;
            break;
        };
    }
    return out.items;
}

/// The client address of the per-connection sshd `pid`: its established
/// TCP socket's peer, through sock_diag (not SSH_CONNECTION).
const Peer = struct { addr: []const u8, local: bool, why: []const u8 = "" };

fn peerOf(a: std.mem.Allocator, pid: u32) ?Peer {
    const inodes = keepalive.socketInodes(a, pid) catch return null;
    const mine_addrs = localAddrs(a);
    for (inodes) |ino| {
        const s = (sockdiag.byInode(a, ino) catch null) orelse continue;
        if (s.state != sockdiag.TCP_ESTABLISHED) continue;
        var b: [64]u8 = undefined;
        const addr = a.dupe(u8, sockdiag.fmtAddr(&b, s.family, s.dstAddr())) catch continue;
        if (sockdiag.isLoopback(s.family, s.dstAddr())) return .{ .addr = addr, .local = true, .why = "loopback" };
        var lb: [64]u8 = undefined;
        const mine = sockdiag.fmtAddr(&lb, s.family, s.srcAddr());
        if (std.mem.eql(u8, mine, addr)) return .{ .addr = addr, .local = true, .why = "the host's own address" };
        for (mine_addrs) |o| if (std.mem.eql(u8, o, addr)) return .{ .addr = addr, .local = true, .why = "the host's own address" };
        return .{ .addr = addr, .local = false };
    }
    return null;
}

fn systemctl(a: std.mem.Allocator, args: []const []const u8) u8 {
    var ob: [1024]u8 = undefined;
    const r = tools.run(a, "systemctl", args, &ob, false) catch return 127;
    return r.status;
}

/// Ends the session's root: SIGHUP, then SIGKILL after END_KILL_MS;
/// waits for its `root_exit` record.
fn endRoot(a: std.mem.Allocator, txdir: []const u8, txid: []const u8, root: i32) bool {
    var b: [512]u8 = undefined;
    // Only a process of this session (pid reuse).
    const of = control.sessionOf(root, &b) orelse return rootExited(a, txid, txdir, root);
    if (!std.mem.eql(u8, of, txid)) return rootExited(a, txid, txdir, root);
    sys.kill(root, sys.SIGHUP) catch {};
    var waited: u64 = 0;
    while (waited < END_KILL_MS + 5_000) : (waited += 100) {
        if (rootExited(a, txid, txdir, root)) return true;
        if (waited == END_KILL_MS) {
            if (control.sessionOf(root, &b)) |o2| if (std.mem.eql(u8, o2, txid)) sys.kill(root, sys.SIGKILL) catch {};
        }
        sleepMs(100);
    }
    return rootExited(a, txid, txdir, root);
}

/// The session's root has exited: its record; when try.jsonl cannot be
/// read, no process of the session has its pid any more.
fn rootExited(a: std.mem.Allocator, txid: []const u8, txdir: []const u8, root: i32) bool {
    if (record.load(a, txdir).orNull()) |recs| return record.last(recs, .root_exit) != null;
    if (root <= 0) return false;
    var b: [4096]u8 = undefined;
    return !std.mem.eql(u8, control.sessionOf(root, &b) orelse "", txid);
}

pub fn main(gpa: std.mem.Allocator, args: []const [*:0]const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o = parse(args) orelse {
        sys.stderrPrint("usage:\n{s}", .{usage});
        return EXIT_REFUSED;
    };
    {
        var b: [512]u8 = undefined;
        if (control.sessionOf(0, &b)) |tx| return refuse("inside session {s}: confirm from a new SSH login, outside any session", .{control.shortId(tx)});
    }
    if (o.tx) |t| if (std.mem.eql(u8, t, "last")) {
        const ids = view.txids(a, o.state_dir) catch return refuse("cannot read {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
        o.tx = switch (view.resolve(a, o.state_dir, ids, t) catch return EXIT_ERROR) {
            .one => |x| x,
            .none, .unreadable => |why| return refuse("{s}", .{why}),
            .many => unreachable,
        };
    };
    const txid = switch (findMarker(a, o.tx)) {
        .one => |t| t,
        .none => return refuse("nothing is waiting for confirmation", .{}),
        .unknown => return notArmed(a, o),
        .unreadable => return refuse("cannot read {s} (errno {d}): what waits for confirmation is not known", .{ arm.ARMED_DIR, sys.last_errno }),
        .many => |all| {
            var l: std.ArrayList(u8) = .empty;
            for (all) |t| l.print(a, " {s}", .{control.shortId(t)}) catch {};
            return refuse("several transactions are waiting:{s}; name one", .{l.items});
        },
    };
    const short = control.shortId(txid);
    const m = switch (arm.load(a, txid)) {
        .there => |x| x,
        .absent => return notArmed(a, .{ .tx = txid }),
        .err => |e| return refuse("cannot read the marker {s}/{s} ({s}); nothing was confirmed", .{ arm.ARMED_DIR, txid, e }),
    };
    sys.state_dir = m.state_dir;
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ m.state_dir, m.tx }) catch return EXIT_ERROR;
    if (armingLive(a, txdir)) return refuse("{s} is still arming (its watcher is starting; its command has not run): confirm once it runs", .{short});
    const ld = watch.load(a, m, txdir);
    var recs = ld.recs;
    var st = ld.st;
    if (m.from == .name) return refuse("neither the marker {s}/{s} nor {s}/" ++ record.NAME ++ " can be read: until when {s} waits is not known, so it is rolled back now; nothing was confirmed", .{ arm.ARMED_DIR, txid, txdir, short });
    if (tooLateMsg(a, txid, txdir)) |msg| return refuse("{s}", .{msg});
    if (decidedMsg(a, short, txdir)) |msg| return refuse("{s}", .{msg});
    if (st.ended) |e| return refuse("{s} already ended ({s})", .{ short, e });
    // Its record cannot be read: the deadline the watcher put into the
    // marker for that; the login is judged by the session's log.
    if (ld.bad) |e| {
        if (st.clock.deadline() == null) return refuse("{s}/" ++ record.NAME ++ " cannot be read ({s}): its watcher sets a new deadline within a minute and says so; confirm again then", .{ txdir, e });
        st.root_exited = rootExited(a, txid, txdir, rootPid(a, txdir));
        sys.stderrPrint("hostgraph: {s}/" ++ record.NAME ++ " cannot be read ({s}): judged by the marker and the session's log\n", .{ txdir, e });
    }
    if (st.clock.deadline() == null)
        return refuse("{s} is still running; end it, then confirm", .{short});

    // The login (D15).
    const self_chain = login.chainOf(a, @intCast(sys.getpid())) catch return EXIT_ERROR;
    var kind: []const u8 = "new";
    var addr: []const u8 = "";
    var proc: ?login.Proc = null;
    // For the record: the change the login was judged against.
    var chg: Change = .{};
    var cb: [32]u8 = undefined;
    if (login.perConnection(self_chain)) |k| {
        const p = self_chain[k];
        proc = p;
        if (st.login) |l| if (l.pid == p.pid and l.start_ticks == p.start_ticks) if (!o.from_any)
            return refuse("this is the SSH connection that ran the try: confirm from a new one", .{});
        // The early judgment: it only refuses sooner. A login too old now
        // cannot become newer; the one that counts is right before the
        // decision, below.
        const j = judge(a, txdir, p);
        chg = j.chg;
        if (j.order != .newer) {
            if (!o.from_any) {
                if (chg.unread) |e| return refuse(unread_log, .{ txdir, e, deadlineText(a, st) });
                // What runs in the old shell made it: it has its own
                // refusal, and waiting does not make this login newer.
                if (!st.root_exited) {
                    const root = rootPid(a, txdir);
                    const bz = busyNow(a, m.tx, txdir, recs, root);
                    if (bz.any() and bz.made(chg))
                        if (login.runningRefusal(a, j.what, hms(&cb, chg.wall_ns), bz.name(a), root)) |msg| return refuse("{s}", .{msg});
                }
                if (stillRunning(a, m.tx, rootPid(a, txdir), chg.by, j.chg_boot)) |lp|
                    if (login.leftoverRefusal(a, j.what, hms(&cb, chg.wall_ns), lp.comm, @intCast(lp.pid))) |msg| return refuse("{s}", .{msg});
                return refuse("{s}", .{login.orderRefusal(a, j.order, j.what, hms(&cb, chg.wall_ns), j.start_boot, j.chg_boot) orelse "this SSH connection is not newer than the last change: open a new one"});
            }
            kind = j.kind();
        }
        if (peerOf(a, p.pid)) |pr| {
            addr = pr.addr;
            if (pr.local) {
                if (!o.from_any) return refuse("this login comes from the host itself ({s}, {s}): it never crossed the firewall", .{ pr.addr, pr.why });
                kind = "local";
            }
        } else {
            if (!o.from_any) return refuse("the client address of this SSH login (pid {d}) cannot be read", .{p.pid});
            kind = "none";
        }
    } else {
        const tk = login.ttyKind(self_chain[0].tty_nr);
        if (tk == .console) {
            if (!o.from_any) return refuse("this is a console login, not SSH: it proves nothing about remote access (--from-any accepts it)", .{});
            kind = "console";
        } else {
            if (!o.from_any) return refuse("no SSH login found above this shell (a tmux or screen pane?): run `ssh HOST hostgraph confirm {s}` from your machine", .{short});
            kind = "none";
        }
    }

    // Every refusal that does not depend on the session's end comes
    // before its root is touched (--end): the login rules above, a
    // decision taken meanwhile here.
    if (tooLateMsg(a, txid, txdir)) |msg| return refuse("{s}", .{msg});
    if (decidedMsg(a, short, txdir)) |msg| return refuse("{s}", .{msg});
    // The session's root still running (a `loss` or `max` clock).
    var ended_running = false;
    // This confirm ended the session's root (at its prompt, or --end): its pid.
    var ended_root: ?i32 = null;
    if (!st.root_exited) {
        const root = rootPid(a, txdir);
        if (root <= 0) return refuse("{s}/meta.json names no root process yet; nothing was confirmed", .{txdir});
        const shell = isShell(a, txdir, recs);
        const sid: i32 = if (statOf(a, root)) |r| r.sid else 0;
        const bz = busyNow(a, m.tx, txdir, recs, root);
        if (bz.any()) {
            if (o.wait) {
                sys.stderrPrint("hostgraph: waiting for {s} to end (the clock keeps running)\n", .{bz.name(a)});
                while (!rootExited(a, txid, txdir, root) and (!shell or busyNow(a, m.tx, txdir, recs, root).any())) {
                    recs = record.load(a, txdir).orNull() orelse recs;
                    if (tooLateMsg(a, txid, txdir)) |msg| return refuse("{s}", .{msg});
                    sleepMs(500);
                }
                // Again before the root is ended: what ran may have changed
                // something after this login, and an idle shell need not
                // end for that refusal.
                if (proc) |p| if (!o.from_any and !rootExited(a, txid, txdir, root)) {
                    const j = judge(a, txdir, p);
                    if (j.chg.unread) |e| return refuse(unread_log, .{ txdir, e, deadlineText(a, st) });
                    if (j.order != .newer)
                        return refuse("{s}", .{login.waitedRefusal(a, j.what, hms(&cb, j.chg.wall_ns)) orelse "this SSH connection is not newer than the last change any more"});
                };
            } else if (o.end) {
                ended_running = true;
            } else return refuse("{s} is still running in the old shell, pid {d}: --wait waits for it, --end ends it now", .{ bz.name(a), root });
        }
        if (!rootExited(a, txid, txdir, root)) {
            if (!endRoot(a, txdir, txid, root))
                return refuse("the session's root (pid {d}) did not end; nothing was confirmed", .{root});
            ended_root = root;
        }
        if (ended_running and sid != 0) {
            const left = endProcs(a, m.tx, root, sid);
            if (left.len > 0) sys.stderrPrint("hostgraph: --end: still running, although killed: {s}\n", .{procNames(a, left)});
        }
    }

    // The health checks (D16): every one must pass, the banner probe
    // included; a failure confirms nothing and the clock keeps running.
    const cl: ?checks.Loaded = switch (checks.load(a, txdir)) {
        .there => |l| l,
        .absent => null,
        .err => |e| return refuse("the health checks of {s}, {s}/" ++ checks.FILE ++ ", cannot be read ({s}): what must pass is not known; nothing was confirmed. It is rolled back at {s}", .{ short, txdir, e, deadlineText(a, st) }),
    };
    if (cl) |l| if (l.config.any()) {
        // In the session's network namespace, as the watcher's.
        if (checks.enterNetns(a, m.netns)) |why|
            sys.stderrPrint("hostgraph: confirm: the checks run in this login's network namespace (the session's: {s})\n", .{why});
        const rs = checks.runAll(a, l.config, .confirm, txdir, l.start_ports);
        checks.recordAll(a, txdir, .confirm, rs);
        for (rs) |r| if (r.notice) |n| sys.stderrPrint("hostgraph: {s}\n", .{n});
        if (checks.firstFailure(a, rs)) |why| {
            const when = deadlineText(a, st);
            // Or sooner: the watcher's runs of the failing check, N in a
            // row roll it back (this run does not count).
            const name = checks.firstFailingName(rs).?;
            const now = record.readAll(a, txdir) catch &.{};
            const sooner = std.fmt.allocPrint(a, "or sooner if {s} keeps failing ({d} of {d} in a row)", .{ name, checks.inARow(now, name), l.config.failures }) catch "or sooner if it keeps failing";
            if (ended_root) |r|
                return refuse("a check fails ({s}): nothing was confirmed. The session has ended (this confirm ended its root, pid {d}); it is rolled back at {s} unless confirmed, {s}: confirm again once the check passes", .{ why, r, when, sooner });
            return refuse("a check fails ({s}): nothing was confirmed; the clock keeps running: rolled back at {s} unless confirmed, {s}", .{ why, when, sooner });
        }
        const names = l.config.names(a) catch &.{};
        sys.stderrPrint("hostgraph: checks: {s}: passed.\n", .{std.mem.join(a, ", ", names) catch ""});
    };

    // D15, the judgment that counts, as late as it can be: what changed
    // something until now (a command ended by --end, a shell as it exited,
    // a daemon while a check ran) makes this login too old.
    // By a complete log only: what is not in it cannot be judged.
    if (proc != null and !o.from_any) switch (logState(a, m.tx, txdir)) {
        .complete => {},
        .ending => return refuse("nothing was confirmed: {s} is ending and its log is not complete after {d} s, so its last change is not known. It is rolled back at {s} unless confirmed: confirm again once it has ended (hostgraph list)", .{ short, END_LOG_MS / 1000, deadlineText(a, st) }),
        .dead => |at| {
            // Its end will not be written. What is missing from the log was
            // there when it died, so a login made after that proves access.
            if (at == null) if (ld.bad) |e| return refuse("nothing was confirmed: the supervisor of {s} died and its log is not complete; when is only in {s}/" ++ record.NAME ++ ", which cannot be read ({s}). It is rolled back at {s} unless confirmed (--from-any confirms it without that proof)", .{ short, txdir, e, deadlineText(a, st) });
            const t = at orelse return refuse("nothing was confirmed: the supervisor of {s} died and its log is not complete; its watcher has not recorded when. It is rolled back at {s} unless confirmed: confirm again from a new connection", .{ short, deadlineText(a, st) });
            if (judgeBy(a, .{ .wall_ns = t }, proc.?).order != .newer)
                return refuse("nothing was confirmed: the supervisor of {s} died at {s} before it completed the log, and this SSH connection is not newer than that. It is rolled back at {s} unless confirmed: confirm from a new connection", .{ short, hms(&cb, t), deadlineText(a, st) });
        },
    };
    if (proc) |p| {
        const j = judge(a, txdir, p);
        if (j.order != .newer) {
            if (!o.from_any) {
                if (tooLateMsg(a, txid, txdir)) |msg| return refuse("{s}", .{msg});
                if (j.chg.unread) |e| return refuse(unread_log, .{ txdir, e, deadlineText(a, st) });
                const from = if (stillRunning(a, m.tx, rootPid(a, txdir), j.chg.by, j.chg_boot)) |lp|
                    std.fmt.allocPrint(a, "{s}, pid {d}", .{ lp.comm, lp.pid }) catch ""
                else
                    "";
                return refuse("{s}", .{login.lateRefusal(a, j.what, hms(&cb, j.chg.wall_ns), ended_root, from, deadlineText(a, st)) orelse "nothing was confirmed: the session has ended, and this SSH connection is not newer than its last change: confirm from a new connection"});
            }
            kind = j.kind();
        }
        chg = j.chg;
    } else chg = lastChange(a, txdir);

    // The decision: one exclusive, durable operation; nothing acts before it.
    switch (decision.take(a, txdir, .confirmed, "confirm") catch |e|
        return if (e == error.DecisionUnreadable)
            refuse("{s}", .{decidedMsg(a, short, txdir) orelse "the decision cannot be read; nothing was confirmed"})
        else
            refuse("cannot write {s}/" ++ decision.NAME ++ " ({s}, errno {d}); nothing was confirmed", .{ txdir, @errorName(e), sys.last_errno })) {
        .won => {},
        .lost => |d| {
            if (d.kind == .confirmed) return refuse("{s} was already confirmed at {s} ({s})", .{ short, d.ts, d.by });
            recs = record.load(a, txdir).orNull() orelse recs;
            return refuse("{s}", .{tooLateMsg(a, txid, txdir) orelse "too late"});
        },
    }
    if (o.test_crash_after_decision) {
        sys.stderrPrint("hostgraph: test: {s} after the decision (--test-crash-at after-decision)\n", .{if (o.test_crash_sysrq) "the machine crashes (sysrq)" else "killed"});
        @import("../try/arming.zig").crashNow(o.test_crash_sysrq);
    }
    const f = record.Fields.init(a);
    f.w.fieldStr("kind", kind) catch {};
    f.w.fieldStr("address", addr) catch {};
    if (proc) |p| {
        f.w.key("process") catch {};
        f.w.beginObject() catch {};
        f.w.fieldInt("pid", p.pid) catch {};
        f.w.fieldStr("comm", p.comm) catch {};
        f.w.fieldInt("start_boot_ns", login.ticksToNs(p.start_ticks)) catch {};
        f.w.endObject() catch {};
    } else f.w.fieldNull("process") catch {};
    if (chg.wall_ns != 0) {
        f.w.key("change") catch {};
        f.w.beginObject() catch {};
        f.w.fieldInt("seq", chg.seq) catch {};
        f.w.fieldInt("step", chg.step) catch {};
        f.w.fieldStr("op", chg.op) catch {};
        f.w.fieldStr("what", chg.what) catch {};
        f.w.fieldStr("ts", chg.ts) catch {};
        f.w.endObject() catch {};
    } else f.w.fieldNull("change") catch {};
    f.w.fieldBool("ended_running", ended_running) catch {};
    f.w.fieldInt("uid", sys.geteuid()) catch {};
    // "It will not be rolled back" holds even if the decision itself could
    // not be read one day: its record, or the marker's removal, is durable.
    var secured = false;
    if (record.append(a, txdir, .confirmed, f, true)) |_| {
        secured = true;
    } else |e| sys.stderrPrint("hostgraph: cannot write {s}/" ++ record.NAME ++ " ({s}, errno {d}); the decision file holds it\n", .{ txdir, @errorName(e), sys.last_errno });
    if (arm.remove(a, arm.ARMED_DIR, txid)) |_| {
        secured = true;
    } else |e| sys.stderrPrint("hostgraph: cannot remove the marker {s}/{s} ({s}, errno {d})\n", .{ arm.ARMED_DIR, txid, @errorName(e), sys.last_errno });
    if (arm.list(a, arm.ARMED_DIR)) |left| {
        if (left.len == 0) _ = systemctl(a, &.{ "stop", "--no-block", units.TIMER });
    } else |_| {}

    // The watcher sees `confirmed`, puts keepalive back and ends.
    var waited: u64 = 0;
    while (waited < WATCHER_END_MS and systemctl(a, &.{ "is-active", "--quiet", m.unit }) == 0) : (waited += 200) sleepMs(200);
    if (systemctl(a, &.{ "is-active", "--quiet", m.unit }) == 0) _ = systemctl(a, &.{ "stop", m.unit });
    if (record.load(a, txdir).orNull()) |r| st = watch.replay(r);
    if (st.keepalive_old != null and !st.keepalive_restored) restoreKeepalive(a, txdir, st);

    var ob: std.ArrayList(u8) = .empty;
    ob.print(a, "hostgraph: confirmed {s}", .{short}) catch {};
    if (proc) |p| ob.print(a, " (from {s}, {s} pid {d}", .{ if (addr.len > 0) addr else "?", p.comm, p.pid }) catch {};
    if (proc != null and chg.wall_ns != 0) ob.print(a, ", newer than the last change: step {d}, {s} at {s}", .{ chg.step, chg.op, hms(&cb, chg.wall_ns) }) catch {};
    if (proc != null) ob.appendSlice(a, ")") catch {};
    if (!std.mem.eql(u8, kind, "new")) ob.print(a, " with --from-any ({s})", .{kind}) catch {};
    if (ended_running) ob.appendSlice(a, "; the running command was ended") catch {};
    if (!secured) {
        sys.stderrPrint("{s}: the decision is written ({s}/" ++ decision.NAME ++ ") but could not be secured: neither its record nor the removal of its marker could be written. If the decision cannot be read later, the change may still be rolled back\n", .{ ob.items, txdir });
        return EXIT_ERROR;
    }
    ob.appendSlice(a, ": it will not be rolled back\n") catch {};
    sys.writeAll(1, ob.items) catch {};
    return EXIT_OK;
}

const unread_log = "the session's log {s}/events.jsonl cannot be read ({s}): no login can be judged by it; nothing was confirmed. It is rolled back at {s} unless confirmed (--from-any confirms it without that proof)";

/// The decision says there is nothing left to confirm: already confirmed,
/// or one that cannot be read. Null: none, or one that rolls back
/// (tooLateMsg).
fn decidedMsg(a: std.mem.Allocator, short: []const u8, txdir: []const u8) ?[]const u8 {
    return switch (decision.read(a, txdir)) {
        .absent => null,
        .there => |d| if (d.kind == .confirmed) std.fmt.allocPrint(a, "{s} was already confirmed at {s} ({s})", .{ short, d.ts, d.by }) catch "already confirmed" else null,
        .err => |e| std.fmt.allocPrint(a, "{s} is decided, and {s}/" ++ decision.NAME ++ " cannot be read ({s}): nothing was confirmed now. Its watcher goes by its record and its marker (hostgraph list)", .{ short, txdir, e }) catch "the decision cannot be read",
    };
}

/// meta.json says `arming` (before its marker) and its supervisor runs.
fn armingLive(a: std.mem.Allocator, txdir: []const u8) bool {
    const mb = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return false, 64 << 20) catch return false;
    const meta = jsonread.parse(a, mb) catch return false;
    if (!std.mem.eql(u8, Value.str(meta.get("status")) orelse "", "arming")) return false;
    const sup = meta.get("supervisor") orelse return false;
    const pid = Value.int(sup.get("pid")) orelse return false;
    return @import("../cmd/rollback.zig").hostgraphAlive(pid);
}

/// TX is not armed: what its decision says, when the state dir has it.
fn notArmed(a: std.mem.Allocator, o: Opts) u8 {
    const ids = view.txids(a, o.state_dir) catch return refuse("cannot read {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    var hit: ?[]const u8 = null;
    for (ids) |t| if (std.mem.eql(u8, t, o.tx.?) or std.mem.startsWith(u8, control.shortId(t), o.tx.?) or std.mem.startsWith(u8, t, o.tx.?)) {
        hit = t;
        break;
    };
    const t = hit orelse return refuse("{s} is not waiting for confirmation (hostgraph list)", .{o.tx.?});
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, t }) catch return EXIT_ERROR;
    if (armingLive(a, txdir)) return refuse("{s} is still arming (its watcher is starting; its command has not run): confirm once it runs", .{control.shortId(t)});
    if (decidedMsg(a, control.shortId(t), txdir)) |msg| return refuse("{s}", .{msg});
    return refuse("{s}", .{tooLateMsg(a, t, txdir) orelse std.fmt.allocPrint(a, "{s} is not waiting for confirmation (hostgraph list)", .{control.shortId(t)}) catch "not waiting"});
}

/// "too late" when the deadline won (the decision is `expired`): when,
/// and the rollback's state from the record.
fn tooLateMsg(a: std.mem.Allocator, txid: []const u8, txdir: []const u8) ?[]const u8 {
    const d = decision.read(a, txdir).orNull() orelse return null;
    if (!d.kind.rollsBack()) return null;
    const recs = record.readAll(a, txdir) catch &.{};
    // Who decided: the deadline, or a person's rollback (Q2).
    const why = if (d.kind == .requested)
        std.fmt.allocPrint(a, "requested by {s} at {s}", .{ d.by, d.ts }) catch "requested"
    else if (d.kind == .check_failed)
        std.fmt.allocPrint(a, "a health check failed at {s}", .{d.ts}) catch "a health check failed"
    else
        std.fmt.allocPrint(a, "the deadline passed at {s}", .{d.ts}) catch "the deadline passed";
    if (record.last(recs, .rolled_back)) |r| {
        const rid = Value.str(r.get("rollback")) orelse "";
        if (d.kind == .requested)
            return std.fmt.allocPrint(a, "too late: rolled back by {s} at {s}{s}{s}", .{
                d.by, Value.str(r.get("ts")) orelse "?", if (rid.len > 0) ", rollback " else "", if (rid.len > 0) control.shortId(rid) else "",
            }) catch null;
        return std.fmt.allocPrint(a, "too late: rolled back at {s}{s}{s} ({s})", .{
            Value.str(r.get("ts")) orelse "?", if (rid.len > 0) ", rollback " else "", if (rid.len > 0) control.shortId(rid) else "", why,
        }) catch null;
    }
    const rb = pending.of(a, txid).orNull();
    return std.fmt.allocPrint(a, "too late: rolling back since {s}{s}{s}{s}{s}", .{
        d.ts, if (rb != null) ", rollback " else "", if (rb) |x| control.shortId(x) else "",
        if (d.kind == .requested) " (requested by " else "", if (d.kind == .requested) std.fmt.allocPrint(a, "{s})", .{d.by}) catch d.by else "",
    }) catch null;
}

/// The login socket's keepalive values back, when the watcher did not
/// (it was stopped): through a copy of the socket, as the watcher took it.
fn restoreKeepalive(a: std.mem.Allocator, txdir: []const u8, st: watch.State) void {
    const old = st.keepalive_old orelse return;
    const l = st.login orelse return;
    const f = record.Fields.init(a);
    if (!watch.sameProcess(l.pid, l.start_ticks)) {
        f.w.fieldBool("restored", true) catch {};
        f.w.fieldStr("note", "the login socket is gone") catch {};
        _ = record.append(a, txdir, .keepalive, f, true) catch {};
        return;
    }
    const pfd = sys.pidfdOpen(@intCast(l.pid)) catch return;
    defer sys.close(pfd);
    const n = keepalive.fdOfSocket(l.pid, l.inode) orelse return;
    const fd = keepalive.getfd(pfd, n) catch return;
    defer sys.close(fd);
    keepalive.write(fd, old) catch {};
    const back = keepalive.read(fd) catch return;
    f.w.fieldBool("restored", back.eql(old)) catch {};
    f.w.fieldStr("by", "confirm") catch {};
    _ = record.append(a, txdir, .keepalive, f, true) catch {};
}

test parse {
    const t = std.testing;
    const a1 = [_][*:0]const u8{ "abc", "--from-any" };
    const o1 = parse(&a1).?;
    try t.expectEqualStrings("abc", o1.tx.?);
    try t.expect(o1.from_any);
    const a2 = [_][*:0]const u8{ "--wait", "--end" };
    try t.expect(parse(&a2) == null);
    const a3 = [_][*:0]const u8{"--bogus"};
    try t.expect(parse(&a3) == null);
}

test changes {
    try std.testing.expect(changes("rename"));
    try std.testing.expect(changes("external"));
    try std.testing.expect(!changes("exec"));
    try std.testing.expect(!changes("identity"));
    try std.testing.expect(!changes("step_end"));
}
