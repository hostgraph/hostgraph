//! In-memory model of one transaction for `hostgraph show` and `list`:
//! meta.json and events.jsonl parsed, the log replayed to know whether each
//! event's path existed before and after it, steps, processes, checkpoints,
//! and net changes per scope (whole session, one step). Pure: the caller
//! reads the files.
//!
//! Net change of a path over a set of events compares its existence before
//! the first and after the last of them: a path that did not exist before
//! and does not exist after (sed's temp file, `*.dpkg-new`) is not a change;
//! a rename whose destination did not exist and still does is shown as one
//! rename (`a → b`), following chains (a → tmp → b).

const std = @import("std");
const J = @import("jsonread.zig");
const Value = J.Value;

pub const Op = enum {
    exec,
    create,
    write,
    truncate,
    unlink,
    rename,
    mkdir,
    rmdir,
    chmod,
    chown,
    link,
    symlink,
    setxattr,
    setattr,
    denied,
    uncaptured,
    checkpoint,
    step,
    step_end,
    utimes,
    identity,
    held,
    final,
    sysctl,
    net,
    netstate,
    external,
    left,
    unknown,
};

/// A change outside the session in the risk zone that rollback leaves
/// (an `external` event not attributed to the session, or one whose
/// original has no copy: `uncaptured` with `found`).
pub const Outside = struct {
    seq: u64,
    path: []const u8,
    change: []const u8,
    found: []const u8,
    reason: []const u8,
    no_copy: bool,
};

/// A network object the session changed (or that changed during it), from
/// a `netstate` event (phase 2 step 13).
pub const NetChange = struct {
    seq: u64,
    object: []const u8,
    source: []const u8,
    change: []const u8,
    by: []const u8,
    steps: []const u32,
    outside: []const []const u8,

    pub fn external(c: NetChange) bool {
        return std.mem.eql(u8, c.by, "external");
    }

    pub fn inStep(c: NetChange, n: u32) bool {
        return std.mem.indexOfScalar(u32, c.steps, n) != null;
    }
};

pub const Ev = struct {
    seq: u64,
    ts: []const u8,
    ms: i64,
    step: u32,
    pid: i32,
    ppid: ?i32,
    chain: []const []const u8,
    op: Op,
    /// `op`, or for `uncaptured` / `denied` the op in `for`.
    eff: Op,
    path: ?[]const u8,
    to: ?[]const u8,
    raw: Value,
    // Existence of `path` / `to` before and after this event (replay).
    pre: bool = false,
    post: bool = false,
    to_pre: bool = false,
    to_post: bool = false,
};

pub const Meta = struct {
    raw: Value,
    txid: []const u8 = "",
    kind: []const u8 = "trace",
    status: []const u8 = "running",
    command: []const []const u8 = &.{},
    shell: ?[]const u8 = null,
    start: ?[]const u8 = null,
    end: ?[]const u8 = null,
    exit_code: ?i64 = null,
    end_reason: ?[]const u8 = null,
    /// A rollback that `rollback.sh --pending` finished (its `completed`
    /// record; meta.json still says how the binary left it).
    finished_by: ?[]const u8 = null,
    hostname: []const u8 = "",
    os: []const u8 = "",
    kernel: []const u8 = "",
    supervisor_pid: ?i64 = null,
    state_dir: []const u8 = "",
};

pub const Proc = struct {
    pid: i32,
    ppid: ?i32,
    step: u32,
    /// argv of the last exec (null: never exec'd in the session).
    argv: ?[]const []const u8 = null,
    name: []const u8,
    first_seq: u64,
    /// Hostgraph's own processes (step hooks, checkpoint, end): never shown.
    internal: bool = false,
    /// A client whose effect happens in a daemon (systemctl restart, ...).
    daemon: bool = false,
};

pub const Step = struct {
    n: u32,
    /// From a `step` event (typed line). `line_absent`: the line did not
    /// reach history.
    typed: bool = false,
    line: ?[]const u8 = null,
    line_absent: bool = false,
    first_seq: u64,
    start_ms: i64,
    end_ms: i64,
    ended: bool = false,
    events: std.ArrayList(u32) = .empty,
};

pub const Checkpoint = struct { n: i64, label: []const u8, seq: u64, ts: []const u8, step: u32 };

/// `record_only`: the event said so (phase 2 step 9): metadata recorded,
/// content not copied, never restored.
pub const Original = struct { before: Value, seq: u64, record_only: bool = false };

pub const Kind = enum { created, changed, removed, renamed, denied };

pub const Change = struct {
    path: []const u8,
    /// renamed: the final name.
    to: ?[]const u8 = null,
    /// removed: by a rename over this name, which existed and is there.
    over: ?[]const u8 = null,
    rename_seq: u64 = 0, // `to`, `over`: the event
    kind: Kind,
    first_seq: u64,
    /// Last event on the path (renamed: on the final name) in the scope.
    last_seq: u64,
    /// The process that left the path this way (last event on it).
    pid: i32,
    uncaptured: ?[]const u8 = null,
    /// created: how (mkdir, symlink, link, create, rename) and the event.
    created_by: ?Op = null,
    created_raw: ?Value = null,
    content: bool = false,
    mode_to: ?i64 = null,
    uid_to: ?i64 = null,
    gid_to: ?i64 = null,
    xattr: bool = false,
    denied_reason: ?[]const u8 = null,
    /// A kernel parameter (op `sysctl`): its key and value before.
    sysctl_key: ?[]const u8 = null,
    sysctl_before: ?[]const u8 = null,
    /// Its value at session end (`final`).
    sysctl_end: ?[]const u8 = null,
};

pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    meta: Meta,
    events: []Ev = &.{},
    /// Lines that could not be parsed (not counting a final partial line).
    bad_lines: usize = 0,
    /// The log ends without a newline (supervisor killed mid-write, or still
    /// running): that last line was ignored.
    partial_tail: bool = false,
    procs: std.AutoArrayHashMapUnmanaged(i32, Proc) = .empty,
    steps: []Step = &.{},
    checkpoints: []Checkpoint = &.{},
    originals: std.StringHashMapUnmanaged(Original) = .empty,
    /// path -> `state` of its `final` event (the object at the path when the
    /// session ended; `.null`: nothing there). Empty for logs written before
    /// `final` events existed, or when the session did not end cleanly.
    finals: std.StringHashMapUnmanaged(Value) = .empty,
    /// path -> value of its `final` event, for kernel parameters.
    sysctl_finals: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Network changes (`netstate`), in log order.
    net: []NetChange = &.{},
    /// Changes outside the session in the risk zone, left by rollback.
    outside: []Outside = &.{},

    pub fn deinit(m: *Model) void {
        m.arena.deinit();
    }

    pub fn alloc(m: *Model) std.mem.Allocator {
        return m.arena.allocator();
    }

    pub fn proc(m: *const Model, pid: i32) ?*const Proc {
        return m.procs.getPtr(pid);
    }

    /// The original state of a path, if the log has it (null: never touched;
    /// `.before == .null`: did not exist).
    pub fn original(m: *const Model, path: []const u8) ?Original {
        return m.originals.get(path);
    }

    /// The sha256 the file at `path` had when the session ended, if a
    /// `final` event recorded it.
    pub fn finalSha(m: *const Model, path: []const u8) ?[]const u8 {
        const st = m.finals.get(path) orelse return null;
        if (!st.isObject()) return null;
        return Value.str(st.get("sha256"));
    }

    pub fn isRollback(m: *const Model) bool {
        return std.mem.eql(u8, m.meta.kind, "rollback");
    }

    /// A rollback transaction: its plan's action count (meta.json
    /// `summary.steps`; while it runs or after a crash, the actions its
    /// log has so far).
    pub fn actions(m: *const Model) usize {
        if (m.meta.raw.get("summary")) |sm| if (Value.int(sm.get("steps"))) |n| return @intCast(@max(0, n));
        var hi: i64 = -1;
        for (m.events) |*e| if (Value.int(e.raw.get("rb_step"))) |n| {
            hi = @max(hi, n);
        };
        return @intCast(hi + 1);
    }

    pub fn stepByN(m: *const Model, n: u32) ?*const Step {
        for (m.steps) |*s| if (s.n == n) return s;
        return null;
    }
};

// ------------------------------------------------------------------ load

/// The model keeps its own copy of both inputs (parsed strings point into it).
pub fn load(gpa: std.mem.Allocator, meta_in: []const u8, events_in: []const u8) !*Model {
    const m = try gpa.create(Model);
    errdefer gpa.destroy(m);
    m.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .meta = .{ .raw = .null } };
    errdefer m.arena.deinit();
    const a = m.alloc();
    const meta_json = try a.dupe(u8, meta_in);
    const events_jsonl = try a.dupe(u8, events_in);
    m.meta = try parseMeta(a, meta_json);

    var evs: std.ArrayList(Ev) = .empty;
    var start: usize = 0;
    while (start < events_jsonl.len) {
        const nl = std.mem.findScalar(u8, events_jsonl[start..], '\n') orelse {
            m.partial_tail = true;
            break;
        };
        const line = events_jsonl[start .. start + nl];
        start += nl + 1;
        if (line.len == 0) continue;
        const v = J.parse(a, line) catch {
            m.bad_lines += 1;
            continue;
        };
        const ev = toEv(a, v) catch {
            m.bad_lines += 1;
            continue;
        };
        try evs.append(a, ev);
    }
    m.events = evs.items;
    try replay(m);
    try buildProcsAndSteps(m);
    return m;
}

pub fn parseMeta(a: std.mem.Allocator, src: []const u8) !Meta {
    const v = J.parse(a, src) catch return .{ .raw = .null };
    var mt = Meta{ .raw = v };
    mt.txid = Value.str(v.get("txid")) orelse "";
    mt.kind = Value.str(v.get("kind")) orelse "trace";
    mt.status = Value.str(v.get("status")) orelse "running";
    mt.command = try Value.strings(v.get("command"), a);
    mt.shell = Value.str(v.get("shell"));
    mt.start = Value.str(v.get("start"));
    mt.end = Value.str(v.get("end"));
    mt.exit_code = Value.int(v.get("exit_code"));
    mt.end_reason = Value.str(v.get("end_reason"));
    if (v.get("host")) |h| {
        mt.hostname = Value.str(h.get("hostname")) orelse "";
        mt.os = Value.str(h.get("os")) orelse "";
        mt.kernel = Value.str(h.get("kernel")) orelse "";
    }
    if (v.get("supervisor")) |s| {
        mt.supervisor_pid = Value.int(s.get("pid"));
        mt.state_dir = Value.str(s.get("state_dir")) orelse "";
    }
    return mt;
}

fn toEv(a: std.mem.Allocator, v: Value) !Ev {
    if (!v.isObject()) return error.Syntax;
    const op = std.meta.stringToEnum(Op, Value.str(v.get("op")) orelse return error.Syntax) orelse .unknown;
    var eff = op;
    if (op == .uncaptured or op == .denied) {
        eff = std.meta.stringToEnum(Op, Value.str(v.get("for")) orelse "") orelse .unknown;
    }
    // Risk zone: attributed to a step, it is that step's change; else
    // outside the session.
    if (op == .external) eff = if (Value.boolean(v.get("attributed"))) std.meta.stringToEnum(Op, Value.str(v.get("for")) orelse "") orelse .unknown else .external;
    if (op == .uncaptured and v.get("found") != null) eff = .external;
    const ts = Value.str(v.get("ts")) orelse "";
    const ppid_v = Value.int(v.get("ppid"));
    return .{
        .seq = @intCast(Value.int(v.get("seq")) orelse return error.Syntax),
        .ts = ts,
        .ms = parseTsMs(ts) orelse 0,
        .step = @intCast(@max(0, Value.int(v.get("step")) orelse 0)),
        .pid = @intCast(Value.int(v.get("pid")) orelse 0),
        .ppid = if (ppid_v) |p| @as(i32, @intCast(p)) else null,
        .chain = try Value.strings(v.get("chain"), a),
        .op = op,
        .eff = eff,
        .path = Value.str(v.get("path")),
        .to = Value.str(v.get("to")),
        .raw = v,
    };
}

/// "2026-12-08T18:40:12.345Z" -> ms since the epoch.
pub fn parseTsMs(ts: []const u8) ?i64 {
    if (ts.len < 20 or ts[4] != '-' or ts[10] != 'T') return null;
    const y = std.fmt.parseInt(i64, ts[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(i64, ts[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, ts[8..10], 10) catch return null;
    const h = std.fmt.parseInt(i64, ts[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, ts[14..16], 10) catch return null;
    const s = std.fmt.parseInt(i64, ts[17..19], 10) catch return null;
    var ms: i64 = 0;
    if (ts.len >= 23 and ts[19] == '.') ms = std.fmt.parseInt(i64, ts[20..23], 10) catch 0;
    // days_from_civil (Howard Hinnant).
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return ((days * 24 + h) * 60 + mi) * 60 * 1000 + s * 1000 + ms;
}

// ---------------------------------------------------------------- replay

fn replay(m: *Model) !void {
    const a = m.alloc();
    var state: std.StringHashMapUnmanaged(bool) = .empty;
    for (m.events) |*e| {
        const p = e.path orelse continue;
        switch (e.op) {
            .final => {
                if (e.raw.get("key") != null) {
                    if (Value.str(e.raw.get("value"))) |v| try m.sysctl_finals.put(a, p, v);
                    continue;
                }
                try m.finals.put(a, p, e.raw.get("state") orelse .null);
                continue;
            },
            .exec, .checkpoint, .step, .step_end, .unknown, .identity, .held => continue,
            else => {},
        }
        // Existence of `path` before the event.
        if (e.raw.get("before")) |b| {
            const g = try m.originals.getOrPut(a, p);
            if (!g.found_existing) g.value_ptr.* = .{ .before = b, .seq = e.seq, .record_only = e.raw.get("record_only") != null };
        }
        e.pre = state.get(p) orelse blk: {
            // A kernel parameter always exists.
            if (e.eff == .sysctl) break :blk true;
            if (e.raw.get("before")) |b| if (b != .null) break :blk true;
            // A rename's source exists. A rollback logs its moves without
            // the state (`before` null): not "created" by the move.
            if (e.eff == .rename and e.raw.get("prior") == null) break :blk true;
            break :blk false;
        };
        if (e.to) |t| {
            if (e.raw.get("to_before")) |b| {
                const g = try m.originals.getOrPut(a, t);
                if (!g.found_existing) g.value_ptr.* = .{ .before = b, .seq = e.seq, .record_only = e.raw.get("record_only") != null };
            }
            e.to_pre = state.get(t) orelse blk: {
                if (e.raw.get("to_before")) |b| break :blk b != .null;
                break :blk false;
            };
        }
        e.post = e.pre;
        e.to_post = e.to_pre;
        if (e.op != .denied) switch (e.eff) {
            .create, .mkdir, .link, .symlink, .write, .truncate, .chmod, .chown, .setxattr, .setattr, .utimes, .sysctl => e.post = true,
            .unlink, .rmdir => e.post = false,
            // (Made or removed outside the session: what its next event finds.)
            .external => e.post = if (e.op == .external) !std.mem.eql(u8, Value.str(e.raw.get("change")) orelse "", "removed") else e.pre,
            .rename => {
                if (Value.boolean(e.raw.get("exchange"))) {
                    e.post = e.to_pre;
                    e.to_post = e.pre;
                } else {
                    e.post = false;
                    e.to_post = true;
                }
            },
            else => {},
        };
        try state.put(a, p, e.post);
        if (e.to) |t| try state.put(a, t, e.to_post);
    }
}

// ------------------------------------------------------- procs and steps

/// A daemon client's verbs that start or reload a unit: code that runs
/// outside the session (and may set kernel parameters).
pub fn isStartVerb(x: []const u8) bool {
    for ([_][]const u8{ "start", "restart", "reload", "try-restart", "reload-or-restart", "try-reload-or-restart", "force-reload", "condrestart", "isolate" }) |v|
        if (std.mem.eql(u8, x, v)) return true;
    return false;
}

const daemon_verbs = [_][]const u8{
    "stop",          "enable",      "disable",       "reenable",
    "mask",          "unmask",      "preset",        "preset-all",  "link",
    "revert",        "set-default", "kill",          "daemon-reload",
    "daemon-reexec", "set-property", "edit",         "add-wants",   "add-requires",
    "set-environment", "unset-environment", "import-environment", "reset-failed",
};

fn basename(p: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, p, '/')) |i| p[i + 1 ..] else p;
}

/// An exec whose effect happens in a daemon outside the session.
pub fn isDaemonClient(argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    const b = basename(argv[0]);
    if (std.mem.eql(u8, b, "systemctl")) {
        for (argv[1..]) |x| {
            if (x.len > 0 and x[0] == '-') continue;
            for (daemon_verbs) |v| if (std.mem.eql(u8, x, v)) return true;
            return isStartVerb(x);
        }
        return false;
    }
    if (std.mem.eql(u8, b, "hostnamectl") or std.mem.eql(u8, b, "timedatectl") or std.mem.eql(u8, b, "localectl")) {
        for (argv[1..]) |x| {
            if (x.len > 0 and x[0] == '-') continue;
            return std.mem.startsWith(u8, x, "set-");
        }
    }
    return false;
}

fn isInternal(e: *const Ev, argv: []const []const u8) bool {
    if (Value.boolean(e.raw.get("argv_redacted"))) return true;
    const path = e.path orelse return false;
    const b = basename(path);
    if (!std.mem.eql(u8, b, "hostgraph")) return false;
    if (argv.len < 2) return false;
    for ([_][]const u8{ "_step", "checkpoint", "end" }) |c| if (std.mem.eql(u8, argv[1], c)) return true;
    return false;
}

fn buildProcsAndSteps(m: *Model) !void {
    const a = m.alloc();
    var steps: std.AutoArrayHashMapUnmanaged(u32, Step) = .empty;
    var cps: std.ArrayList(Checkpoint) = .empty;
    var nets: std.ArrayList(NetChange) = .empty;
    var outside: std.ArrayList(Outside) = .empty;
    for (m.events, 0..) |*e, idx| {
        // Risk zone: no process of the session; a step's change when
        // attributed to it.
        if (e.eff == .external) {
            // (A unit link is the unit part's to report.)
            if (!@import("../units/systemd.zig").isUnitLink(e.path, e.raw.get("id"))) try outside.append(a, .{
                .seq = e.seq,
                .path = e.path orelse "?",
                .change = Value.str(e.raw.get("change")) orelse "changed",
                .found = Value.str(e.raw.get("found")) orelse "?",
                .reason = Value.str(e.raw.get("reason")) orelse "",
                .no_copy = e.op == .uncaptured,
            });
            continue;
        }
        if (e.op == .external) {
            const sg = try steps.getOrPut(a, e.step);
            if (!sg.found_existing) sg.value_ptr.* = .{ .n = e.step, .first_seq = e.seq, .start_ms = e.ms, .end_ms = e.ms };
            try sg.value_ptr.events.append(a, @intCast(idx));
            continue;
        }
        // Records written by the supervisor itself (end state, identities
        // learned later, files held at a checkpoint) are not activity of a
        // process or a step.
        switch (e.op) {
            .identity, .final, .held, .left => continue,
            .netstate => {
                var nsteps: std.ArrayList(u32) = .empty;
                if (e.raw.get("steps")) |sv| if (sv.isArray()) for (sv.array) |x| {
                    if (Value.int(x)) |n| try nsteps.append(a, @intCast(@max(0, n)));
                };
                try nets.append(a, .{
                    .seq = e.seq,
                    .object = Value.str(e.raw.get("object")) orelse "?",
                    .source = Value.str(e.raw.get("source")) orelse "?",
                    .change = Value.str(e.raw.get("change")) orelse "?",
                    .by = Value.str(e.raw.get("by")) orelse "external",
                    .steps = nsteps.items,
                    .outside = try Value.strings(e.raw.get("outside"), a),
                });
                continue;
            },
            // A commit by a process outside the session.
            .net => if (e.raw.get("outside_pid") != null) continue,
            else => {},
        }
        const g = try m.procs.getOrPut(a, e.pid);
        if (!g.found_existing) {
            g.value_ptr.* = .{
                .pid = e.pid,
                .ppid = e.ppid,
                .step = e.step,
                .name = if (e.chain.len > 0) e.chain[e.chain.len - 1] else "?",
                .first_seq = e.seq,
            };
        } else if (g.value_ptr.ppid == null) g.value_ptr.ppid = e.ppid;
        if (e.op == .exec) {
            const argv = try Value.strings(e.raw.get("argv"), a);
            g.value_ptr.argv = argv;
            if (argv.len > 0) g.value_ptr.name = basename(argv[0]);
            g.value_ptr.internal = isInternal(e, argv);
            g.value_ptr.daemon = isDaemonClient(argv);
        }
        if (e.op == .checkpoint) {
            try cps.append(a, .{
                .n = Value.int(e.raw.get("n")) orelse 0,
                .label = Value.str(e.raw.get("label")) orelse "",
                .seq = e.seq,
                .ts = e.ts,
                .step = e.step,
            });
            continue;
        }
        const sg = try steps.getOrPut(a, e.step);
        if (!sg.found_existing) sg.value_ptr.* = .{ .n = e.step, .first_seq = e.seq, .start_ms = e.ms, .end_ms = e.ms };
        const s = sg.value_ptr;
        switch (e.op) {
            .step => {
                s.typed = true;
                s.line = Value.str(e.raw.get("line"));
                s.line_absent = s.line == null;
                s.first_seq = @min(s.first_seq, e.seq);
                s.start_ms = e.ms;
            },
            .step_end => {
                s.ended = true;
                s.end_ms = e.ms;
            },
            else => {
                if (!s.ended) s.end_ms = @max(s.end_ms, e.ms);
                try s.events.append(a, @intCast(idx));
            },
        }
    }
    const list = steps.values();
    std.mem.sort(Step, list, {}, struct {
        fn lt(_: void, x: Step, y: Step) bool {
            return x.first_seq < y.first_seq;
        }
    }.lt);
    m.steps = list;
    m.checkpoints = cps.items;
    m.net = nets.items;
    m.outside = outside.items;
}

// --------------------------------------------------------------- changes

const Agg = struct {
    path: []const u8,
    first_seq: u64,
    last_seq: u64,
    pre: bool,
    post: bool,
    last_pid: i32,
    mutated: bool = false,
    any_real: bool = false,
    denied_reason: ?[]const u8 = null,
    uncaptured: ?[]const u8 = null,
    content: bool = false,
    created_by: ?Op = null,
    created_raw: ?Value = null,
    rename_to: ?[]const u8 = null,
    rename_seq: u64 = 0,
    over: ?[]const u8 = null,
    mode_to: ?i64 = null,
    uid_to: ?i64 = null,
    gid_to: ?i64 = null,
    xattr: bool = false,
    kind: ?Kind = null,
    hidden: bool = false,
    sysctl_key: ?[]const u8 = null,
    sysctl_before: ?[]const u8 = null,
};

/// Net changes over the events at `idxs` (indexes into m.events, in log
/// order), ordered by first touch.
pub fn changes(m: *const Model, a: std.mem.Allocator, idxs: []const u32) ![]Change {
    var aggs: std.StringArrayHashMapUnmanaged(Agg) = .empty;
    defer aggs.deinit(a);
    for (idxs) |i| {
        const e = &m.events[i];
        switch (e.op) {
            .exec, .checkpoint, .step, .step_end, .unknown, .identity, .held, .final => continue,
            else => {},
        }
        if (e.op == .external and e.eff == .external) continue; // not the session's
        const p = e.path orelse continue;
        const ag = try touch(&aggs, a, p, e.seq, e.pre, e.post, e.pid);
        if (e.op == .denied) {
            ag.denied_reason = Value.str(e.raw.get("reason")) orelse "denied";
            continue;
        }
        ag.any_real = true;
        if (e.op == .uncaptured) ag.uncaptured = Value.str(e.raw.get("reason")) orelse "unknown";
        switch (e.eff) {
            .create, .mkdir, .link, .symlink => {
                ag.mutated = true;
                if (!e.pre) {
                    ag.created_by = e.eff;
                    ag.created_raw = e.raw;
                }
                // New content, or a path removed and created again (dpkg's
                // status-old: unlink + link).
                if (e.eff == .create or e.eff == .link or ag.pre) ag.content = true;
            },
            .write, .truncate => {
                ag.mutated = true;
                ag.content = true;
            },
            .chmod => {
                ag.mutated = true;
                if (Value.int(e.raw.get("new_mode"))) |md| ag.mode_to = md;
            },
            .chown => {
                ag.mutated = true;
                if (Value.int(e.raw.get("new_uid"))) |u| if (u >= 0) {
                    ag.uid_to = u;
                };
                if (Value.int(e.raw.get("new_gid"))) |g| if (g >= 0) {
                    ag.gid_to = g;
                };
            },
            .setxattr, .setattr => {
                ag.mutated = true;
                ag.xattr = true;
            },
            .utimes => ag.mutated = true,
            .sysctl => {
                ag.mutated = true;
                if (ag.sysctl_key == null) {
                    ag.sysctl_key = Value.str(e.raw.get("key")) orelse "?";
                    ag.sysctl_before = Value.str(e.raw.get("value_before"));
                }
            },
            .unlink, .rmdir => ag.mutated = true,
            .rename => {
                ag.mutated = true;
                const t = e.to orelse continue;
                const exchange = Value.boolean(e.raw.get("exchange"));
                if (!exchange) ag.rename_to = t;
                ag.rename_seq = e.seq;
                const tg = try touch(&aggs, a, t, e.seq, e.to_pre, e.to_post, e.pid);
                tg.any_real = true;
                tg.mutated = true;
                tg.content = true;
                if (!e.to_pre) {
                    tg.created_by = .rename;
                    tg.created_raw = e.raw;
                }
                if (e.op == .uncaptured) tg.uncaptured = ag.uncaptured;
            },
            else => {},
        }
    }
    // Classify.
    for (aggs.values()) |*g| {
        if (!g.any_real) {
            if (g.denied_reason != null) g.kind = .denied;
            continue;
        }
        if (!g.pre and !g.post) continue;
        if (!g.pre and g.post) g.kind = .created;
        if (g.pre and !g.post) g.kind = .removed;
        if (g.pre and g.post and g.mutated) g.kind = .changed;
    }
    // Renames: a removed path whose last rename leads (through transient
    // names) to a created one is one rename.
    var out: std.ArrayList(Change) = .empty;
    for (aggs.values()) |*g| {
        if (g.kind != .removed) continue;
        var t = g.rename_to orelse continue;
        var hops: usize = 0;
        while (hops < 64) : (hops += 1) {
            const tg = aggs.getPtr(t) orelse break;
            if (tg.kind == null and !tg.post) {
                t = tg.rename_to orelse break;
                continue;
            }
            if (tg.kind == .created and tg.created_by == .rename) {
                g.kind = .renamed;
                g.rename_to = t;
                g.last_pid = tg.last_pid;
                g.last_seq = tg.last_seq;
                g.content = g.content or tg.content;
                if (tg.mode_to) |x| g.mode_to = x;
                if (tg.uid_to) |x| g.uid_to = x;
                if (tg.gid_to) |x| g.gid_to = x;
                g.xattr = g.xattr or tg.xattr;
                if (tg.uncaptured) |u| g.uncaptured = u;
                tg.hidden = true;
            } else if (tg.kind == .changed) g.over = t;
            break;
        }
    }
    for (aggs.values()) |*g| {
        const k = g.kind orelse continue;
        if (g.hidden) continue;
        try out.append(a, .{
            .path = g.path,
            .to = if (k == .renamed) g.rename_to else null,
            .over = g.over,
            .rename_seq = g.rename_seq,
            .kind = k,
            .first_seq = g.first_seq,
            .last_seq = g.last_seq,
            .pid = g.last_pid,
            .uncaptured = g.uncaptured,
            .created_by = g.created_by,
            .created_raw = g.created_raw,
            .content = g.content,
            .mode_to = g.mode_to,
            .uid_to = g.uid_to,
            .gid_to = g.gid_to,
            .xattr = g.xattr,
            .denied_reason = g.denied_reason,
            .sysctl_key = g.sysctl_key,
            .sysctl_before = g.sysctl_before,
            .sysctl_end = if (g.sysctl_key != null) m.sysctl_finals.get(g.path) else null,
        });
    }
    return out.toOwnedSlice(a);
}

fn touch(aggs: *std.StringArrayHashMapUnmanaged(Agg), a: std.mem.Allocator, p: []const u8, seq: u64, pre: bool, post: bool, pid: i32) !*Agg {
    const g = try aggs.getOrPut(a, p);
    if (!g.found_existing) g.value_ptr.* = .{ .path = p, .first_seq = seq, .last_seq = seq, .pre = pre, .post = post, .last_pid = pid };
    g.value_ptr.post = post;
    g.value_ptr.last_seq = seq;
    g.value_ptr.last_pid = pid;
    return g.value_ptr;
}

pub const Fate = struct {
    kind: enum { removed, renamed, changed_again },
    to: ?[]const u8 = null,
    step: u32,
};

/// What happened to `path` after the event `seq`, in later steps: the first
/// removal or rename away (why it may be gone now), otherwise the first
/// later step that changed it again (line counts are against the current
/// file). null: nothing later touched it.
pub fn fateAfter(m: *const Model, path: []const u8, seq: u64, step: u32) ?Fate {
    var again: ?u32 = null;
    for (m.events) |*e| {
        if (e.seq <= seq) continue;
        switch (e.op) {
            .exec, .checkpoint, .step, .step_end, .unknown, .denied, .identity, .held, .final => continue,
            else => {},
        }
        if (e.path) |p| if (std.mem.eql(u8, p, path)) {
            switch (e.eff) {
                .unlink, .rmdir => return .{ .kind = .removed, .step = e.step },
                .rename => if (!Value.boolean(e.raw.get("exchange"))) return .{ .kind = .renamed, .to = e.to, .step = e.step },
                else => {},
            }
            if (again == null and e.step != step) again = e.step;
        };
        if (e.to) |t| if (std.mem.eql(u8, t, path) and again == null and e.step != step) {
            again = e.step;
        };
    }
    if (again) |s| return .{ .kind = .changed_again, .step = s };
    return null;
}

/// Indexes of every event (whole-session scope).
/// Whether the original of a changed path or kernel parameter is saved: the
/// one rule (docs/events.md -> Originals saved).
pub fn originalSaved(m: *const Model, c: Change) bool {
    if (c.uncaptured != null or c.kind == .created or c.kind == .denied) return false;
    if (c.sysctl_key != null) return c.sysctl_before != null;
    const o = m.original(c.path) orelse return false;
    return o.before.isObject() and !o.record_only;
}

/// How many of a session's net changes have their original saved: the count
/// of the session's end line, `show` and `show --json`.
pub fn originalsSaved(m: *const Model, cs: []const Change) usize {
    var n: usize = 0;
    for (cs) |c| n += @intFromBool(originalSaved(m, c));
    return n;
}

pub fn allEvents(m: *const Model, a: std.mem.Allocator) ![]u32 {
    const out = try a.alloc(u32, m.events.len);
    for (out, 0..) |*x, i| x.* = @intCast(i);
    return out;
}

// ----------------------------------------------------------------- tests

pub const testing_meta =
    \\{"v":1,"txid":"20261209T101512.031Z-a1b2c3","mode":"transact","kind":"shell","status":"finished","command":["bash","--rcfile","/s/tx/x/shellrc","-i"],"shell":"/usr/bin/bash","start":"2026-12-09T10:15:12.031Z","end":"2026-12-09T10:16:24.500Z","exit_code":0,"end_reason":"exit","checkpoints":1,"user":{"uid":0,"name":"root","login_uid":1000,"login_name":"alice","sudo_user":"alice"},"host":{"hostname":"box","os":"Ubuntu 26.04.1 LTS","kernel":"7.0.0"},"supervisor":{"pid":100,"root_pid":101}}
;

/// A fixture log: a bash session with typed lines (see render.zig tests).
pub fn testingLog(a: std.mem.Allocator) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const L = struct {
        fn ev(buf: *std.ArrayList(u8), al: std.mem.Allocator, seq: u32, ms: u32, step: u32, pid: u32, ppid: u32, chain: []const u8, rest: []const u8) !void {
            try buf.print(al, "{{\"v\":1,\"seq\":{d},\"ts\":\"2026-12-09T10:15:{d:0>2}.{d:0>3}Z\",\"step\":{d},\"pid\":{d},\"ppid\":{d},\"chain\":[{s}],{s}}}\n", .{ seq, 13 + ms / 1000, ms % 1000, step, pid, ppid, chain, rest });
        }
    };
    const f = "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":2,\"nlink\":1,\"ino\":5,\"sha256\":\"aa11\"}";
    // step 1: echo x > a.conf (the shell itself), a.conf existed.
    try L.ev(&b, a, 0, 0, 1, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":\"echo x > /etc/demo/a.conf\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 1, 10, 1, 101, 100, "\"bash\"", "\"op\":\"truncate\",\"path\":\"/etc/demo/a.conf\",\"flags\":577,\"before\":" ++ f ++ ",\"after\":null");
    try L.ev(&b, a, 2, 20, 1, 101, 100, "\"bash\"", "\"op\":\"step_end\",\"path\":null,\"before\":null,\"after\":null");
    // step 2: sed -i: temp file renamed over a.conf.
    try L.ev(&b, a, 3, 1000, 2, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":\"sed -i s/x/y/ /etc/demo/a.conf\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 4, 1010, 2, 200, 101, "\"bash\"", "\"op\":\"exec\",\"path\":\"/usr/bin/sed\",\"argv\":[\"sed\",\"-i\",\"s/x/y/\",\"/etc/demo/a.conf\"],\"before\":null,\"after\":null");
    try L.ev(&b, a, 5, 1020, 2, 200, 101, "\"bash\",\"sed\"", "\"op\":\"create\",\"path\":\"/etc/demo/sedAbc\",\"flags\":194,\"before\":null,\"after\":null");
    try L.ev(&b, a, 6, 1030, 2, 200, 101, "\"bash\",\"sed\"", "\"op\":\"rename\",\"path\":\"/etc/demo/sedAbc\",\"to\":\"/etc/demo/a.conf\",\"prior\":5,\"to_prior\":1,\"after\":null");
    try L.ev(&b, a, 7, 1400, 2, 101, 100, "\"bash\"", "\"op\":\"step_end\",\"path\":null,\"before\":null,\"after\":null");
    // step 3: mv a.conf b.conf (b.conf did not exist).
    try L.ev(&b, a, 8, 2000, 3, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":\"mv /etc/demo/a.conf /etc/demo/b.conf\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 9, 2010, 3, 201, 101, "\"bash\"", "\"op\":\"exec\",\"path\":\"/usr/bin/mv\",\"argv\":[\"mv\",\"/etc/demo/a.conf\",\"/etc/demo/b.conf\"],\"before\":null,\"after\":null");
    try L.ev(&b, a, 10, 2020, 3, 201, 101, "\"bash\",\"mv\"", "\"op\":\"rename\",\"path\":\"/etc/demo/a.conf\",\"to\":\"/etc/demo/b.conf\",\"prior\":1,\"to_before\":null,\"after\":null");
    try L.ev(&b, a, 11, 2030, 3, 101, 100, "\"bash\"", "\"op\":\"step_end\",\"path\":null,\"before\":null,\"after\":null");
    // checkpoint (its own line, no changes).
    try L.ev(&b, a, 12, 3000, 4, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":\"hostgraph checkpoint after mv\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 13, 3010, 4, 202, 101, "\"bash\"", "\"op\":\"exec\",\"path\":\"/opt/hostgraph\",\"argv\":[\"hostgraph\",\"checkpoint\",\"after mv\"],\"before\":null,\"after\":null");
    try L.ev(&b, a, 14, 3020, 4, 202, 101, "\"bash\",\"hostgraph\"", "\"op\":\"checkpoint\",\"path\":null,\"n\":1,\"label\":\"after mv\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 15, 3030, 4, 101, 100, "\"bash\"", "\"op\":\"step_end\",\"path\":null,\"before\":null,\"after\":null");
    // step 5: a package-like step: many files in /usr, a conffile, a postinst
    // that restarts a service through systemctl.
    try L.ev(&b, a, 16, 4000, 5, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":\"dpkg -i /var/tmp/pkg/hostgraph-testpkg.deb\",\"before\":null,\"after\":null");
    try L.ev(&b, a, 17, 4010, 5, 300, 101, "\"bash\"", "\"op\":\"exec\",\"path\":\"/usr/bin/dpkg\",\"argv\":[\"dpkg\",\"-i\",\"/var/tmp/pkg/hostgraph-testpkg.deb\"],\"before\":null,\"after\":null");
    var seq: u32 = 18;
    var k: u32 = 0;
    while (k < 7) : (k += 1) {
        var nb: [160]u8 = undefined;
        const rest = try std.fmt.bufPrint(&nb, "\"op\":\"create\",\"path\":\"/usr/share/pkg/f{d}.dpkg-new\",\"flags\":193,\"before\":null,\"after\":null", .{k});
        try L.ev(&b, a, seq, 4020 + seq, 5, 300, 101, "\"bash\",\"dpkg\"", rest);
        seq += 1;
        var rb: [200]u8 = undefined;
        const rest2 = try std.fmt.bufPrint(&rb, "\"op\":\"rename\",\"path\":\"/usr/share/pkg/f{d}.dpkg-new\",\"to\":\"/usr/share/pkg/f{d}\",\"prior\":{d},\"to_before\":null,\"after\":null", .{ k, k, seq - 1 });
        try L.ev(&b, a, seq, 4020 + seq, 5, 300, 101, "\"bash\",\"dpkg\"", rest2);
        seq += 1;
    }
    try L.ev(&b, a, seq, 4100, 5, 300, 101, "\"bash\",\"dpkg\"", "\"op\":\"create\",\"path\":\"/etc/pkg.conf\",\"flags\":193,\"before\":null,\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 4200, 5, 301, 300, "\"bash\",\"dpkg\"", "\"op\":\"exec\",\"path\":\"/var/lib/dpkg/info/pkg.postinst\",\"argv\":[\"/var/lib/dpkg/info/pkg.postinst\",\"configure\"],\"before\":null,\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 4300, 5, 302, 301, "\"bash\",\"dpkg\",\"pkg.postinst\"", "\"op\":\"exec\",\"path\":\"/usr/bin/systemctl\",\"argv\":[\"systemctl\",\"restart\",\"nginx\"],\"before\":null,\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 4400, 5, 301, 300, "\"bash\",\"dpkg\",\"pkg.postinst\"", "\"op\":\"write\",\"path\":\"/var/log/pkg.log\",\"flags\":1089,\"before\":" ++ f ++ ",\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 6400, 5, 101, 100, "\"bash\"", "\"op\":\"step_end\",\"path\":null,\"before\":null,\"after\":null");
    seq += 1;
    // step 6: a line kept out of history, an escape sequence in a name,
    // and a denied write.
    try L.ev(&b, a, seq, 7000, 6, 101, 100, "\"bash\"", "\"op\":\"step\",\"path\":null,\"line\":null,\"before\":null,\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 7010, 6, 101, 100, "\"bash\"", "\"op\":\"create\",\"path\":\"/tmp/\\u001b[31mred\\udcff\",\"flags\":577,\"before\":null,\"after\":null");
    seq += 1;
    try L.ev(&b, a, seq, 7020, 6, 101, 100, "\"bash\"", "\"op\":\"denied\",\"path\":\"/var/lib/hostgraph/tx/x/events.jsonl\",\"for\":\"write\",\"reason\":\"beneath the state dir\",\"before\":null,\"after\":null");
    seq += 1;
    // A partial last line (supervisor killed mid-write).
    try b.appendSlice(a, "{\"v\":1,\"seq\":99,\"ts\"");
    return b.items;
}

test "replay and net changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try load(std.testing.allocator, testing_meta, try testingLog(a));
    defer {
        m.deinit();
        std.testing.allocator.destroy(m);
    }
    const t = std.testing;
    try t.expect(m.partial_tail);
    try t.expectEqual(@as(usize, 0), m.bad_lines);
    try t.expectEqualStrings("shell", m.meta.kind);
    try t.expectEqual(@as(usize, 1), m.checkpoints.len);
    try t.expectEqualStrings("after mv", m.checkpoints[0].label);
    // Steps in order, with their lines.
    try t.expectEqual(@as(usize, 6), m.steps.len);
    try t.expectEqualStrings("echo x > /etc/demo/a.conf", m.steps[0].line.?);
    try t.expect(m.steps[5].line_absent);
    try t.expectEqual(@as(i64, 400), m.steps[1].end_ms - m.steps[1].start_ms);
    // Session net: a.conf renamed to b.conf; temp and .dpkg-new names gone.
    const all = try changes(m, a, try allEvents(m, a));
    try t.expectEqual(Kind.renamed, all[0].kind);
    try t.expectEqualStrings("/etc/demo/a.conf", all[0].path);
    try t.expectEqualStrings("/etc/demo/b.conf", all[0].to.?);
    try t.expect(all[0].content);
    for (all) |c| try t.expect(std.mem.find(u8, c.path, "dpkg-new") == null and std.mem.find(u8, c.path, "sedAbc") == null);
    var created: usize = 0;
    for (all) |c| if (c.kind == .created) {
        created += 1;
    };
    try t.expectEqual(@as(usize, 9), created); // 7 in /usr, pkg.conf, the escaped name
    // Step 2 alone: a.conf changed (sed's rename over it).
    const s2 = try changes(m, a, m.steps[1].events.items);
    try t.expectEqual(@as(usize, 1), s2.len);
    try t.expectEqual(Kind.changed, s2[0].kind);
    try t.expectEqual(@as(i32, 200), s2[0].pid);
    // Processes: hooks and checkpoint are internal; systemctl is a daemon client.
    try t.expect(m.proc(202).?.internal);
    try t.expect(m.proc(302).?.daemon);
    try t.expectEqualStrings("pkg.postinst", m.proc(301).?.name);
    // Fates: a.conf changed in step 1 is renamed to b.conf in step 3.
    const s1 = try changes(m, a, m.steps[0].events.items);
    const f = fateAfter(m, s1[0].path, s1[0].last_seq, 1).?;
    // (sed's rename over it in step 2 is not a removal: the rename away wins)
    try t.expect(f.kind == .renamed and f.step == 3);
    try t.expectEqualStrings("/etc/demo/b.conf", f.to.?);
    // /var/log/pkg.log: nothing later.
    try t.expect(fateAfter(m, "/var/log/pkg.log", 0, 5) == null or fateAfter(m, "/var/log/pkg.log", 1000, 5) == null);
    // Original of a path touched first with `prior` elsewhere.
    try t.expect(m.original("/etc/demo/a.conf").?.before == .object);
    try t.expect(m.original("/etc/demo/b.conf").?.before == .null);
}

test "made and removed outside the session: what its next event finds" {
    const t = std.testing;
    const log =
        \\{"v":1,"seq":0,"ts":"","step":0,"pid":1,"chain":[],"op":"external","path":"/a","for":"create","change":"created","attributed":false,"before":null}
        \\{"v":1,"seq":1,"ts":"","step":1,"pid":2,"chain":["sh"],"op":"write","path":"/a","prior":0}
        \\{"v":1,"seq":2,"ts":"","step":0,"pid":1,"chain":[],"op":"external","path":"/b","for":"unlink","change":"removed","attributed":false,"before":{"kind":"file"}}
        \\{"v":1,"seq":3,"ts":"","step":1,"pid":2,"chain":["sh"],"op":"create","path":"/b","prior":2}
        \\{"v":1,"seq":4,"ts":"","step":0,"pid":1,"chain":[],"op":"external","path":"/c","for":"create","change":"created","attributed":false,"before":null}
        \\
    ;
    const m = try load(t.allocator, testing_meta, log);
    defer t.allocator.destroy(m);
    defer m.deinit();
    const cs = try changes(m, m.alloc(), try allEvents(m, m.alloc()));
    try t.expectEqual(@as(usize, 2), cs.len);
    try t.expectEqual(Kind.changed, cs[0].kind);
    try t.expectEqual(Kind.created, cs[1].kind);
}

test isDaemonClient {
    try std.testing.expect(isDaemonClient(&.{ "systemctl", "--no-block", "restart", "x" }));
    try std.testing.expect(isDaemonClient(&.{ "systemctl", "force-reload", "x" }) and isDaemonClient(&.{ "systemctl", "condrestart", "x" }));
    try std.testing.expect(!isDaemonClient(&.{ "systemctl", "status", "x" }));
    try std.testing.expect(!isDaemonClient(&.{ "systemctl", "is-active", "x" }));
    try std.testing.expect(isDaemonClient(&.{ "/usr/bin/hostnamectl", "set-hostname", "x" }));
    try std.testing.expect(!isDaemonClient(&.{ "hostnamectl", "status" }));
}

test parseTsMs {
    try std.testing.expectEqual(@as(i64, 0), parseTsMs("1970-01-01T00:00:00.000Z").?);
    try std.testing.expectEqual(@as(i64, 1796755212345), parseTsMs("2026-12-08T18:40:12.345Z").?);
}
