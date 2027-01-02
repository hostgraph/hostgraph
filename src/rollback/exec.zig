//! Executing a rollback plan (docs/phases/phase-2.md, step 3).
//!
//! `check` evaluates every step against the live host before anything
//! changes: done (its done-check already holds), ready (its precondition
//! holds) or conflict. Later steps depend on earlier ones (`move b -> a`
//! then `recreate b` needs b empty), so each step is evaluated against an
//! overlay: the steps before it that would run are applied virtually, and a
//! path is translated back through them to the live host (or to "absent",
//! or to "the object a step put there").
//!
//! `run` executes the steps in order against the real host (empty overlay,
//! each step evaluated again right before it runs). The rollback is itself
//! a transaction (D3): before each action it logs the action in the same
//! ops a session uses (`create` of a temp file, `rename` over the target,
//! `unlink`, ...) with the state it overwrites captured like any original
//! (content in its own undo store), synced; after the action is durable,
//! `rb_done`. So an interrupted rollback can be resumed (each step's
//! done-check), and a finished one can itself be rolled back.

const std = @import("std");
const sysctlmod = @import("../sysctl/sysctl.zig");
const sys = @import("../linux/sys.zig");
const event = @import("../events/event.zig");
const json = @import("../events/json.zig");
const writer_mod = @import("../events/writer.zig");
const stats_mod = @import("../tx/stats.zig");
const undo = @import("../capture/undo.zig");
const meta = @import("../capture/meta.zig");
const fsmap = @import("../tx/fsmap.zig");
const model = @import("model.zig");
const planmod = @import("plan.zig");
const live = @import("live.zig");
const hashpool = @import("hashpool.zig");
const pathclass = @import("../pathclass.zig");
const tz = @import("../view/tz.zig");
const member = @import("../pkg/member.zig");
const jsonread = @import("../view/jsonread.zig");
const endstate = @import("endstate.zig");
const Value = model.Value;
const Step = planmod.Step;
const CHANGED_AGAIN = "an earlier run of this rollback did it; changed again since: left";
const FL_IA = planmod.FL_IA;
const Status = planmod.Status;

pub const Mode = enum { stop, skip_conflicts, force };

pub const Conflict = struct {
    why: []const u8,
    forceable: bool,
    /// --force does not force it, but runs it once the conflict it names
    /// is forced.
    follows: bool = false,
};
pub const Verdict = union(enum) {
    /// The done-check holds; `note` says something worth reporting.
    done: []const u8,
    ready,
    conflict: Conflict,
    /// Why it cannot be done in this run (a mount that does not answer).
    failed: []const u8,
};

const WAITS = "waits for a step that failed";

const VOp = union(enum) {
    move: struct { from: []const u8, to: []const u8 },
    gone: []const u8,
    put: struct { path: []const u8, obj: u32, fresh: bool },
    swap: struct { a: []const u8, b: []const u8 },
};

const Where = union(enum) { absent, virt: u32, live: []const u8 };

/// The steps done so far on paper, in order, with an index by path: a
/// large plan has 100 000 of them, and every path is looked up against all.
const Ops = struct {
    items: []const VOp = &.{},
    list: std.ArrayList(VOp) = .empty,
    /// Path an op names -> its indexes, ascending.
    by: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// Directory -> the ops that put something beneath it, ascending.
    into: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,

    fn add(o: *Ops, a: std.mem.Allocator, op: VOp) !void {
        const k: u32 = @intCast(o.list.items.len);
        try o.list.append(a, op);
        o.items = o.list.items;
        const two: [2]?[]const u8 = switch (op) {
            .put => |x| .{ x.path, null },
            .gone => |g| .{ g, null },
            .move => |x| .{ x.from, x.to },
            .swap => |x| .{ x.a, x.b },
        };
        for (two) |q| if (q) |p| try put(&o.by, a, p, k);
        var d: []const u8 = switch (op) {
            .put => |x| x.path,
            .move => |x| x.to,
            else => return,
        };
        while (std.fs.path.dirname(d)) |up| : (d = up) try put(&o.into, a, up, k);
    }

    fn put(m: *std.StringHashMapUnmanaged(std.ArrayList(u32)), a: std.mem.Allocator, p: []const u8, k: u32) !void {
        const g = try m.getOrPut(a, p);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, k);
    }

    fn clear(o: *Ops) void {
        o.list.clearRetainingCapacity();
        o.items = &.{};
        // The lists' memory is the run's: emptied, not lost.
        for ([_]*std.StringHashMapUnmanaged(std.ArrayList(u32)){ &o.by, &o.into }) |m| {
            var it = m.valueIterator();
            while (it.next()) |l| l.clearRetainingCapacity();
        }
    }

    /// The last op before `lim` that names `p` or a directory above it.
    fn last(o: *const Ops, p: []const u8, lim: usize) ?usize {
        var best: ?usize = null;
        var d: ?[]const u8 = p;
        while (d) |q| : (d = std.fs.path.dirname(q)) {
            const l = o.by.get(q) orelse continue;
            var lo: usize = 0;
            var hi: usize = l.items.len;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (l.items[mid] < lim) lo = mid + 1 else hi = mid;
            }
            if (lo > 0) if (best == null or l.items[lo - 1] > best.?) {
                best = l.items[lo - 1];
            };
        }
        return best;
    }
};

const Look = union(enum) {
    absent,
    /// A step before this one put object n here (in its original state).
    virt: u32,
    live: struct { st: live.State, path: []const u8 },
};

pub const Error = live.Error || error{ BlobCorrupt, BlobMissing, BlobUnread, TimesRefused, ExtInPlace, Action, Log, Deadline };

/// Test failpoints (`--test-crash-at POINT:N --test-crash-mode kill|sysrq`):
/// the process dies at POINT of plan step N, as a crash or power loss
/// would stop it. Ignored unless given explicitly.
pub const Crash = struct {
    point: Point,
    n: usize = 0,
    mode: How = .kill,
    /// `--test-crash-wait FILE`: at the failpoint, first wait (up to 60 s)
    /// until FILE exists (the crash test removes the binary first).
    wait: ?[*:0]const u8 = null,

    pub const Point = enum { after_wal, after_temp_write, after_rename, before_rb_done, after_end_times, before_pending_removal, before_units, before_sysctl, before_net, after_net_action, before_stop, after_stop, after_decision, after_meta };
    pub const How = enum { kill, sysrq };

    /// "after-rename:17", "before-pending-removal".
    pub fn parse(at: []const u8, mode: []const u8) ?Crash {
        const colon = std.mem.findScalar(u8, at, ':');
        const name = at[0 .. colon orelse at.len];
        var buf: [32]u8 = undefined;
        if (name.len > buf.len) return null;
        for (name, 0..) |c, k| buf[k] = if (c == '-') '_' else c;
        const point = std.meta.stringToEnum(Point, buf[0..name.len]) orelse return null;
        const n = if (colon) |c| std.fmt.parseInt(usize, at[c + 1 ..], 10) catch return null else 0;
        const m = std.meta.stringToEnum(How, mode) orelse return null;
        return .{ .point = point, .n = n, .mode = m };
    }

    pub fn now(c: Crash) noreturn {
        if (c.wait) |w| {
            var k: usize = 0;
            while (k < 12_000) : (k += 1) {
                var st: sys.Statx = undefined;
                if (sys.statx(sys.AT_FDCWD, w, 0, &st)) |_| break else |_| {}
                sys.sleepMs(5);
            }
        }
        if (c.mode == .sysrq) {
            if (sys.open("/proc/sysrq-trigger", sys.O_WRONLY | sys.O_CLOEXEC, 0)) |fd| {
                _ = sys.writeAll(fd, "b") catch {};
            } else |_| {}
        }
        _ = sys.kill(sys.getpid(), sys.SIGKILL) catch {};
        sys.exit(137);
    }
};

/// Test only (the boot-crash failpoints): unless `mark` exists, make it
/// (synced, its directory too), then crash the machine (sysrq b, no
/// sync). A failpoint fires once per rollback.
pub fn bootCrashOnce(mark: [:0]const u8, what: []const u8) void {
    const fd = sys.open(mark, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch return;
    sys.fsync(fd) catch {};
    sys.close(fd);
    const slash = std.mem.findScalarLast(u8, mark, '/') orelse return;
    var db: [4096]u8 = undefined;
    if (sys.open(sys.bufPrintZ(&db, "{s}", .{mark[0..slash]}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |dfd| {
        sys.fsync(dfd) catch {};
        sys.close(dfd);
    } else |_| {}
    sys.stderrPrint("hostgraph: test: boot-crash {s}: the machine crashes (sysrq)\n", .{what});
    (Crash{ .point = .after_wal, .mode = .sysrq }).now();
}

/// A file a rollback removed, by identity: the kernel names a deleted file
/// by where it was when it went, which need not be the plan's name.
pub const Gone = struct { major: u32, minor: u32, ino: u64, path: []const u8 };

pub const Run = struct {
    /// The names of files with several, indexed once (linkIndex).
    link_index: ?planmod.LinkIndex = null,
    a: std.mem.Allocator,
    m: *model.Model,
    p: planmod.Plan,
    host: live.Host,
    mode: Mode,
    /// The rolled-back transaction's directory (its undo blobs).
    txdir: []const u8,
    /// Per object: the identity to expect instead of the recorded one (an
    /// object this rollback, or an earlier run of it, created).
    want: []?live.Want,
    ops: Ops = .{},
    status: []Status,
    /// Per step: something to report besides its status (`check` fills
    /// it, `applyNotes` copies it into `status`).
    notes: []?[]const u8 = &.{},
    /// An earlier run of this rollback exists (its objects are expected).
    earlier_runs: bool = false,
    /// Objects that later rollbacks (of other transactions) put in place of
    /// an object: rollback restores by replacing, so the object this
    /// transaction knows may now be such a replacement.
    successors: std.ArrayList(struct { o: u32, w: live.Want }) = .empty,
    /// Every copy of an object this rollback (or an earlier run of it) put
    /// back, `want` holding the newest: an object put back at several
    /// names in turn (dpkg's status rotated twice: at `status-old`, then at
    /// `status`) is itself at each of them until a step removes the name.
    copies: std.ArrayList(struct { o: u32, w: live.Want }) = .empty,
    /// Paths the changed packages owned before the session or own now
    /// (`cmd/rollback.zig` fills it from their info/*.list files).
    pkg_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// At boot (R1): the enablement links as files, run once by `run`
    /// after the entry steps and before the directory times (the first
    /// `times` or `flag` step, or the end), so the one place that sets
    /// directory times covers the links' directories too.
    links: ?*const fn (ctx: ?*anyopaque, lg: *Log) void = null,
    links_ctx: ?*anyopaque = null,
    /// Links the planned disables take away before the file steps: no
    /// entry that keeps its directory (cleared when the steps run).
    leaving: std.StringHashMapUnmanaged(void) = .empty,
    /// Per step: why it cannot run (a package step while the package
    /// database has a conflict); empty when nothing is blocked.
    blocked: []?[]const u8 = &.{},
    /// planmod.lastCopies.
    last_copy: []const ?[]const u8,
    /// Unattended, dpkg or apt running outside the session (why): the
    /// package steps and the files they cover are skipped, access files
    /// excepted, as for a package database conflict (D17).
    pkg_busy: ?[]const u8 = null,
    /// A step on the package database that conflicts: the rollback stops
    /// whatever the mode (maintainer scripts changed files no package
    /// lists, /etc/passwd, unit links: no mode can split them from it).
    pkg_conflict: ?usize = null,
    /// The host rebooted since the session: steps on run-config paths
    /// count as done (src/pathclass.zig).
    boot_changed: bool = false,
    /// Unattended (D17): a forceable conflict on an access object
    /// (src/pathclass.zig) is forced whatever the mode, and a package
    /// database conflict does not block its access files.
    access: bool = false,
    /// Regular files this run unlinked or renamed over (their last name
    /// gone): a process may still map or hold one (packages: reported).
    gone: std.ArrayList(Gone) = .empty,

    /// Per object: i/a bits handled by `unflag` / `flag` steps of the
    /// plan, so the other steps' comparisons leave them out.
    ia_end: []u32,
    ia_orig: []u32,
    /// What the session's file says of its end (endstate.zig), per plan
    /// object: its verdict, a directory's times against its `final` event
    /// (null: no line). Set by the caller before `check`; steps judge by
    /// them, never by time.
    verdict: []?endstate.Verdict = &.{},
    dir_times: []?endstate.Times = &.{},
    /// Objects of this session that could not be looked at when it was
    /// judged (id -> errno): nothing is known about them, so a conflict in
    /// this run and no line in the file.
    unread: std.StringHashMapUnmanaged(u16) = .empty,
    /// Unattended, the session's `end_state` cannot be read or is
    /// malformed (the file and why): nothing is judged by it anew, and
    /// directory times are kept (docs/rollback.md -> Hostgraph's own files
    /// that cannot be read).
    end_unread: ?[]const u8 = null,
    /// ... and the `final` events do not tell what the session left: an
    /// object that is not its original is a conflict.
    end_unknown: bool = false,
    /// errno of the last BlobUnread.
    blob_errno: u16 = 0,
    /// Looks go on without a content that cannot be read (evaluateBlind).
    blind: bool = false,
    /// The conflict for a change after E ("changed after the session's
    /// end (TS: what set it)").
    end_conflict: []const u8 = "changed after the session's end",
    /// E itself, for the rollback's meta.json.
    end_rec: ?@import("sessend.zig").Rec = null,
    /// Objects judged by this run, and how long that took (the
    /// rollback's meta.json).
    judged: usize = 0,
    judged_ms: u64 = 0,
    /// Before the stop of what the session left running: per object,
    /// whether that may still change it (null: nothing runs, or the stop
    /// was tried): conflicts on it are `provisional`.
    running: ?[]const bool = null,
    /// ... and whether it changed since the session's last event.
    changed_since: []const bool = &.{},
    /// Conflicts of the last check that are provisional.
    provisional: usize = 0,
    /// Crashed sessions: how far before the last event a ctime still counts
    /// as "at or after" it (file times come from the coarse clock).
    ctime_window_ns: i64 = 0,
    /// verify compares every flag.
    strict: bool = false,
    /// Times in reasons (ctime of a conflict).
    zone: *const tz.Zone = &tz.Zone.utc,

    /// Failpoint for the crash tests.
    crash: ?Crash = null,
    /// Failpoints `boot-ext-eio`, `boot-ext-enospc` (test only, set by
    /// the caller only at boot): the machine's error on an extraction
    /// step, EIO on the read of the kept .deb or ENOSPC on the step's
    /// temp write (the outcome rule's failed half, D24).
    test_ext_err: enum { none, eio, enospc } = .none,
    /// The move steps (nowAt), and which are done.
    moves: ?planmod.Moves = null,
    moved_now: std.AutoHashMapUnmanaged(u32, bool) = .empty,
    /// Start path -> the object the plan puts there (atStart).
    start_of: std.StringHashMapUnmanaged(u32) = .empty,
    /// The plan's steps by the paths they name and by object, in order.
    at_path: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    of_obj: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty,
    /// `times` steps: whether the directory was unchanged since the session
    /// ended when this rollback started ("" yes, else why its times are
    /// kept; null: not decided yet). Decided once, before any action (a
    /// resumed run takes the first run's decisions from its meta.json).
    times_why: []?[]const u8 = &.{},
    /// Resuming: per step, whether the log already has actions of it, and
    /// its `rb_done`. A step found done that has actions ran here.
    acted: ?[]const bool = null,
    /// The early part of the boot split (phase 3 step 5): stop running
    /// steps at this CLOCK_MONOTONIC time (ns; 0: none); `timed_out` says
    /// it did.
    deadline_ns: u64 = 0,
    timed_out: bool = false,
    /// Test only (failpoint `recover --test-crash-at early-steps:N`): the early part's time
    /// runs out at plan step N (0: never).
    deadline_step: usize = 0,
    /// Test only (`early-judged:N`): it runs out while judging, at the Nth
    /// object or step looked at (0: never).
    test_judge_left: usize = 0,
    /// Test only, the early part (failpoint `early-slow:MS`, adopted
    /// at boot): each plan step waits MS first, until the deadline at
    /// most; (failpoint `early-hang:N`): at plan step N it waits forever,
    /// deadline or not, as a hung filesystem would (the unit's start
    /// timeout ends it).
    test_slow_ms: u64 = 0,
    test_hang: usize = 0,
    /// Test only (`boot-crash:early-files:N`, `boot-crash:late:N`): at plan
    /// step N, a crash (sysrq b), once: `test_crash_mark` is made durable
    /// first, and a run that finds it goes on.
    test_crash_step: usize = 0,
    test_crash_mark: ?[:0]const u8 = null,
    slow_at: ?usize = null,
    /// Resuming: objects an earlier run put back, found rewritten with
    /// their original content since (only the times differ): verified
    /// without their times.
    same_content: []bool = &.{},
    done_logged: ?[]const bool = null,
    /// Resuming: the steps an earlier run did (`rb_done`), not done again.
    finished: []const bool = &.{},
    /// Steps that began to write a file in place, in an earlier run (by the
    /// log) or in this one.
    wrote: []bool = &.{},
    /// Bytes each step has yet to put back on the state directory's
    /// filesystem, and their sum: a step done or skipped leaves it.
    put: []u64 = &.{},
    to_put: u64 = 0,

    // Execution (run) only.
    log: ?*Log = null,
    /// The last action cleared i/a that no `unflag` step had (forced).
    cleared_ia: bool = false,
    /// Which part of a step's action `act` does (run's batches): `log`
    /// decides it and writes its write-ahead events, `temp` writes the
    /// temp file of an original put back, `act` does the rest; `all` does
    /// everything with its own fsyncs (outside batches).
    phase: Phase = .all,
    /// Per step: what its log phase decided, for its later phases.
    pend: []Pend = &.{},
    /// `recover` (the boot unit): "step N/M" on stdout every this many
    /// seconds (0: off), prefixed with `progress_label`.
    progress_s: u64 = 0,
    progress_label: []const u8 = "",
    progress_next_ns: u64 = 0,
    /// Error text of the step that stopped the run.
    failure: ?[]const u8 = null,
    /// The early part of the boot split: steps that take a package file
    /// from a kept .deb (`Step.ext`), and the times and flags of their
    /// directories (`deferred`), are left to the late part.
    skip_ext: bool = false,
    deferred: []bool = &.{},
    /// Per step (D24): why an extraction step cannot be done (the
    /// material is missing or wrong; skipped, the path untouched), or why
    /// it failed (an error the machine returned to our own calls).
    ext_why: []?[]const u8 = &.{},
    ext_fail: []?[]const u8 = &.{},
    ext_staged: bool = false,

    pub const Phase = enum { all, log, temp, act };

    pub const Pend = struct {
        /// restore: metadata only, content in place, or through a temp.
        how: enum { none, meta, in_place, put } = .none,
        /// A put over an existing object; restore: in place is possible
        /// if the rename meets a mount point (EBUSY).
        over: bool = false,
        in_place_ok: bool = false,
        /// recreate, replace: a name that holds the original inode,
        /// unchanged; the temp is a hard link of it, not a copy.
        link_src: ?[:0]const u8 = null,
        /// The same by the file's handle: no name of it is known (Run.unnamed). Its
        /// ctime when it was checked.
        unnamed: ?event.Time = null,
        /// The session changed it: the original goes in under the temp name.
        changed: bool = false,
        /// The inode of link_src when it was checked.
        sib_ino: u64 = 0,
        /// The temp is a hard link: the file itself, so nothing is written through it
        /// (content, mode, owner, times, xattrs, flags are for the file's own steps).
        linked: bool = false,
        tmp: ?[:0]u8 = null,
        /// seq of the temp's create (its identity event points at it).
        created: u64 = 0,
    };

    fn logs(r: *const Run) bool {
        return r.phase == .all or r.phase == .log;
    }
    fn temps(r: *const Run) bool {
        return r.phase == .all or r.phase == .temp;
    }
    fn acts(r: *const Run) bool {
        return r.phase == .all or r.phase == .act;
    }
    /// Per-file fsyncs: outside batches only (a batch syncs the whole
    /// filesystem at its barriers).
    fn syncsEach(r: *const Run) bool {
        return r.phase == .all;
    }

    pub fn init(a: std.mem.Allocator, m: *model.Model, p: planmod.Plan, txdir: []const u8, mode: Mode, max_hash: u64) !Run {
        const want = try a.alloc(?live.Want, m.objs.items.len);
        @memset(want, null);
        const st = try a.alloc(Status, p.steps.len);
        @memset(st, .{});
        const times_why = try a.alloc(?[]const u8, p.steps.len);
        @memset(times_why, null);
        const ia_end = try a.alloc(u32, m.objs.items.len);
        const ia_orig = try a.alloc(u32, m.objs.items.len);
        @memset(ia_end, 0);
        @memset(ia_orig, 0);
        for (p.steps) |s| switch (s.kind) {
            .unflag => ia_end[s.obj] |= s.flags,
            .flag => ia_orig[s.obj] |= s.flags,
            else => {},
        };
        const verdict = try a.alloc(?endstate.Verdict, m.objs.items.len);
        @memset(verdict, null);
        const dir_times = try a.alloc(?endstate.Times, m.objs.items.len);
        @memset(dir_times, null);
        var start_of: std.StringHashMapUnmanaged(u32) = .empty;
        for (p.start, 0..) |sp, o| if (sp) |path| try start_of.put(a, path, @intCast(o));
        var at_path: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
        var of_obj: std.AutoHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty;
        for (p.steps, 0..) |s, k| {
            try Ops.put(&at_path, a, s.path, @intCast(k));
            if (s.from) |f| if (!std.mem.eql(u8, f, s.path)) try Ops.put(&at_path, a, f, @intCast(k));
            const g = try of_obj.getOrPut(a, s.obj);
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(a, @intCast(k));
        }
        // Package files from a kept .deb (D24): their original is the
        // recorded metadata with the member's content (one name: the
        // `before` of a dpkg-renamed file counts dpkg's backup link).
        var host = try live.Host.init(a, max_hash);
        for (p.steps) |pst| if (pst.ext) |x| {
            const ob = &m.objs.items[pst.obj];
            if (ob.original) |orig| ob.original = try withContent(a, orig, p.ext[x].sha256);
            try host.hash_paths.put(a, pst.path, {});
        };
        const ext_why = try a.alloc(?[]const u8, p.steps.len);
        @memset(ext_why, null);
        const ext_fail = try a.alloc(?[]const u8, p.steps.len);
        @memset(ext_fail, null);
        return .{
            .last_copy = try planmod.lastCopies(a, m, p.steps),
            .ext_why = ext_why,
            .ext_fail = ext_fail, .a = a, .m = m, .p = p, .host = host, .mode = mode, .txdir = txdir, .want = want, .status = st, .ia_end = ia_end, .ia_orig = ia_orig, .verdict = verdict, .dir_times = dir_times, .times_why = times_why, .ctime_window_ns = ctimeWindow(recordedResolution(m) orelse sys.coarseResolutionNs()), .start_of = start_of, .at_path = at_path, .of_obj = of_obj };
    }

    /// `orig` with content `sha` and one link (D24).
    fn withContent(a: std.mem.Allocator, orig: Value, sha: []const u8) !Value {
        if (!orig.isObject()) return orig;
        var fs: std.ArrayList(jsonread.Field) = .empty;
        var it = jsonread.Fields.of(orig);
        while (it.next()) |f| {
            if (std.mem.eql(u8, f.key, "sha256") or std.mem.eql(u8, f.key, "nlink")) continue;
            try fs.append(a, f);
        }
        try fs.append(a, .{ .key = "sha256", .value = .{ .string = sha } });
        try fs.append(a, .{ .key = "nlink", .value = .{ .number = "1" } });
        // Its names before the session (preNlink): a file from a .deb is
        // never written in place, but its names are linked again.
        if (orig.get("nlink")) |n| try fs.append(a, .{ .key = "pre_nlink", .value = n });
        return .{ .object = fs.items };
    }

    /// The early part (boot split): extraction steps, and the times and
    /// i/a flags set again on the directories they change and on their own
    /// objects, wait for the late part (an `unflag` runs: other steps in
    /// that directory need it).
    pub fn deferExt(r: *Run) !void {
        r.skip_ext = true;
        r.deferred = try r.a.alloc(bool, r.p.steps.len);
        @memset(r.deferred, false);
        var dirs: std.StringHashMapUnmanaged(void) = .empty;
        var objs: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (r.p.steps) |st| if (st.ext != null) {
            try objs.put(r.a, st.obj, {});
            if (std.fs.path.dirname(st.path)) |d| try dirs.put(r.a, d, {});
        };
        if (objs.count() == 0) return;
        for (r.p.steps, 0..) |st, i| switch (st.kind) {
            .times => r.deferred[i] = dirs.contains(st.path),
            .flag => r.deferred[i] = dirs.contains(st.path) or objs.contains(st.obj),
            .unflag => {},
            else => r.deferred[i] = st.ext != null,
        };
    }

    /// Whether the plan has extraction steps left for the late part.
    pub fn extLeft(r: *const Run) bool {
        for (r.p.steps, 0..) |st, i| if (st.ext != null and r.status[i].tag == .todo) return true;
        return false;
    }

    /// Stage the members the extraction steps need (D24): per kept .deb,
    /// its sha256 by our own read, then one pass of `dpkg-deb
    /// --fsys-tarfile` writing each wanted member's bytes as a blob
    /// (`<txdir>/members/<sha256>`, through a temp, fsynced) when they
    /// have the recorded hash. Each step's outcome: ready, cannot be done
    /// (`ext_why`), or failed (`ext_fail`).
    fn stageExt(r: *Run) Error!void {
        r.ext_staged = true;
        sys.keep = sys.RESERVE; // no fixed size
        defer sys.keep = 0;
        const a = r.a;
        const dirz = try std.fmt.allocPrintSentinel(a, "{s}/members", .{r.txdir}, 0);
        var debs_seen: std.StringHashMapUnmanaged(void) = .empty;
        for (r.p.steps) |st0| {
            const x0 = st0.ext orelse continue;
            const deb = r.p.ext[x0].deb;
            if ((try debs_seen.getOrPut(a, deb)).found_existing) continue;
            const e = r.p.ext[x0];
            // The steps that take members of this .deb.
            var mine: std.ArrayList(usize) = .empty;
            for (r.p.steps, 0..) |st, i| if (st.ext) |x| if (std.mem.eql(u8, r.p.ext[x].deb, deb)) try mine.append(a, i);
            const setAll = struct {
                fn f(rr: *Run, is: []const usize, why: []const u8, failed: bool) void {
                    for (is) |i| if (failed) {
                        rr.ext_fail[i] = why;
                    } else {
                        rr.ext_why[i] = why;
                    };
                }
            }.f;
            const deb_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ r.txdir, deb });
            const have = (if (r.test_ext_err == .eio) blk: {
                sys.last_errno = 5; // EIO
                break :blk error.ReadFailed;
            } else member.hashFile(deb_path, r.host.buf)) catch {
                setAll(r, mine.items, try std.fmt.allocPrint(a, "reading the kept .deb {s} failed (errno {d})", .{ deb, sys.last_errno }), true);
                continue;
            } orelse {
                setAll(r, mine.items, try std.fmt.allocPrint(a, "not put back from the package archive: the kept .deb {s} is missing", .{deb}), false);
                continue;
            };
            if (!std.mem.eql(u8, &have, e.deb_sha256)) {
                setAll(r, mine.items, try std.fmt.allocPrint(a, "not put back from the package archive: the kept .deb is damaged ({s}: its sha256 differs from the record)", .{deb}), false);
                continue;
            }
            sys.mkdirat(sys.AT_FDCWD, dirz, 0o700) catch if (sys.last_errno != sys.EEXIST) {
                setAll(r, mine.items, try std.fmt.allocPrint(a, "cannot create {s} (errno {d})", .{ dirz, sys.last_errno }), true);
                continue;
            };
            const dfd = sys.open(dirz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch {
                setAll(r, mine.items, try std.fmt.allocPrint(a, "cannot open {s} (errno {d})", .{ dirz, sys.last_errno }), true);
                continue;
            };
            defer sys.close(dfd);
            // Wanted: data members whose blob is not staged yet.
            var want: std.StringHashMapUnmanaged([64]u8) = .empty;
            for (mine.items) |i| {
                const x = r.p.ext[r.p.steps[i].ext.?];
                if (x.sha256.len != 64) continue;
                if (r.checkBlob(x.sha256)) |_| continue else |_| {}
                var h: [64]u8 = undefined;
                @memcpy(&h, x.sha256);
                try want.put(a, x.data, h);
            }
            if (want.count() == 0) continue;
            const ps = try member.pass(a, deb_path, null, .{ .dirfd = dfd, .want = &want }, 600_000, null);
            for (mine.items) |i| {
                const x = r.p.ext[r.p.steps[i].ext.?];
                if (r.checkBlob(x.sha256)) |_| continue else |_| {}
                if (ps.write_errno != 0) {
                    r.ext_fail[i] = try std.fmt.allocPrint(a, "staging {s} from the kept .deb failed: {s}", .{ x.data, ps.err orelse "write error" });
                } else if (ps.mismatch.contains(x.data)) {
                    r.ext_why[i] = try std.fmt.allocPrint(a, "not put back from the package archive: the extracted bytes of {s} differ from the recorded sha256", .{x.data});
                } else if (ps.err) |why| {
                    r.ext_why[i] = try std.fmt.allocPrint(a, "not put back from the package archive: {s}{s}{s}", .{ why, if (ps.stderr.len > 0) ": " else "", ps.stderr });
                } else {
                    r.ext_why[i] = try std.fmt.allocPrint(a, "not put back from the package archive: the kept .deb is damaged (member {s} is missing or not a regular file)", .{x.data});
                }
            }
        }
    }

    fn wantOf(r: *Run, o: u32) ?live.Want {
        if (r.want[o]) |w| return w;
        return r.recordedWant(o);
    }

    fn recordedWant(r: *Run, o: u32) ?live.Want {
        const key = r.m.obj(o).id orelse return null;
        return live.Want.fromKey(key, r.m.meta.get("filesystems") orelse .null);
    }

    // ---------------------------------------------------------- overlay

    /// Where `path` is on the host, the steps in `ops` done: the ops that
    /// name it or a directory above it, the last first (Ops.last).
    fn resolve(r: *Run, path: []const u8) !Where {
        var p = path;
        var i = r.ops.items.len;
        while (r.ops.last(p, i)) |k| {
            i = k;
            switch (r.ops.items[i]) {
                .put => |x| {
                    if (std.mem.eql(u8, p, x.path)) return .{ .virt = x.obj };
                    if (x.fresh) return .absent;
                },
                .gone => return .absent,
                .move => |x| {
                    if (!atOrBeneath(p, x.to)) return .absent;
                    p = try rebase(r.host.sa, p, x.to, x.from);
                },
                .swap => |x| p = if (atOrBeneath(p, x.a)) try rebase(r.host.sa, p, x.a, x.b) else try rebase(r.host.sa, p, x.b, x.a),
            }
        }
        return .{ .live = p };
    }

    fn look(r: *Run, path: []const u8, full: bool) Error!Look {
        switch (try r.resolve(path)) {
            .absent => return .absent,
            .virt => |o| return .{ .virt = o },
            .live => |lp| {
                const st = try (if (full and r.blind) r.host.lookupForced(lp) else r.host.lookup(lp, full)) orelse return .absent;
                return .{ .live = .{ .st = st, .path = lp } };
            },
        }
    }

    fn holds(r: *Run, l: Look, o: u32) bool {
        return switch (l) {
            .absent => false,
            .virt => |v| v == o,
            .live => |x| {
                // The copy this rollback (or an earlier run) put back, or
                // the recorded object: an original with several names put
                // back anew at one is still itself at the others.
                if (r.wantOf(o)) |w| if (r.host.holds(&x.st, x.path, w)) return true;
                if (r.want[o] != null) if (r.recordedWant(o)) |w| if (r.host.holds(&x.st, x.path, w)) return true;
                for (r.successors.items) |sc| if (sc.o == o and r.host.holds(&x.st, x.path, sc.w)) return true;
                // Only with a birth time or generation: a copy a later step
                // removed may have its inode number reused.
                for (r.copies.items) |cp| if (cp.o == o and stamped(cp.w) and r.host.holds(&x.st, x.path, cp.w)) return true;
                return false;
            },
        };
    }

    /// A `times` step's directory; null: not the session's (a new /tmp).
    fn timesDir(r: *Run, s: Step) Error!?Look {
        const l = try r.look(s.path, false);
        return if (r.holds(l, s.obj)) l else null;
    }

    fn stamped(w: live.Want) bool {
        return switch (w) {
            .cur => |c| c.btime != null or c.gen != null,
            .rec => |c| !std.mem.eql(u8, c.stamp, "-"),
        };
    }

    /// Whether the recorded identity `w` (from another transaction's log)
    /// names object o or one of its successors.
    pub fn isObject(r: *Run, o: u32, w: live.Want) bool {
        if (r.want[o] == null) if (r.wantOf(o)) |mine| if (live.sameRec(mine, w)) return true;
        for (r.successors.items) |sc| if (sc.o == o and live.sameRec(sc.w, w)) return true;
        return false;
    }

    /// null: `l` equals object o's original state; else what differs.
    fn vsOriginal(r: *Run, l: Look, o: u32) ?[]const u8 {
        const orig = r.m.obj(o).original orelse return "original not recorded";
        return switch (l) {
            .absent => "missing",
            .virt => |v| if (v == o) null else "another object",
            .live => |x| blk: {
                // A directory's mtime: the earliest record (its entries may
                // have changed before its own `before` was taken).
                const dir = x.st.kind == .dir;
                if (live.differsExcept(r.host.sa, &x.st, orig, !dir, if (r.strict) 0 else r.ia_orig[o])) |d| break :blk d;
                if (dir) if (r.m.obj(o).origTimes()) |t| if (Value.str(t.get("mtime"))) |mt| {
                    if (!sameTime(x.st.mtime, mt)) break :blk "mtime";
                };
                break :blk null;
            },
        };
    }

    fn runningObj(r: *const Run, s: Step) bool {
        const rn = r.running orelse return false;
        for ([_]?u32{ s.obj, s.displaces, s.other }) |x| if (x) |o| if (o < rn.len and rn[o]) return true;
        return false;
    }

    pub const provisional_why = "changed after the session's last event; a process the session left running may have done it (judged again after it is stopped)";

    /// null: `l` (holding o) is as the session left it; else what changed.
    fn vsFinal(r: *Run, l: Look, o: u32) ?[]const u8 {
        const x = switch (l) {
            .live => |x| x,
            else => return null,
        };
        const ob = r.m.obj(o);
        // Not a directory's mtime: earlier steps of this rollback change
        // entries; `times` steps judge directory times (at the start).
        const dir = x.st.kind == .dir;
        // The state an earlier rollback of the session left comes first:
        // the file says what the session left, not what was made of it since.
        if (ob.final_of == null and r.end_unknown)
            return std.fmt.allocPrint(r.a, "not judged: what the session left is not known ({s})", .{r.end_unread.?}) catch "not judged: what the session left is not known";
        if (ob.final_of == null) if (r.verdict[o]) |v| switch (v) {
            .state => |s| {
                const f = endstate.asFinal(r.host.sa, s) catch return "not judged: out of memory";
                return live.differsExcept(r.host.sa, &x.st, f, !dir, r.ia_end[o]);
            },
            .changed => |c| {
                var tb: [64]u8 = undefined;
                const ct = tz.format(&tb, r.zone, c.ctime.sec, true);
                return std.fmt.allocPrint(r.a, "{s} (ctime {s})", .{ r.whyText(c.why), ct }) catch r.whyText(c.why);
            },
            .missing => return "not found where the session left it when its end was judged",
        };
        if (r.unreadWhy(ob)) |why| return why;
        if (ob.final) |f| return live.differsExcept(r.host.sa, &x.st, f, !dir, r.ia_end[o]);
        if (ob.final_unread) |why|
            return std.fmt.allocPrint(r.a, "not judged: it could not be read when the session ended ({s}), so what the session left is not known", .{why}) catch "not judged: it could not be read when the session ended";
        if (r.m.has_final) return null;
        // Decided after the stop.
        if (r.running != null) return if (o < r.changed_since.len and r.changed_since[o]) provisional_why else null;
        return "not judged: its identity is not in the session's log";
    }

    fn unreadWhy(r: *const Run, ob: *const model.Obj) ?[]const u8 {
        const e = r.unread.get(ob.id orelse return null) orelse return null;
        return std.fmt.allocPrint(r.a, "not judged: it could not be read (errno {d}), so what the session left is not known", .{e}) catch "not judged: it could not be read";
    }

    fn whyText(r: *const Run, w: endstate.Why) []const u8 {
        return switch (w) {
            .left => "changed after the session's command had ended, by nothing it left running",
            .end => r.end_conflict,
            .last => "changed after the session's last recorded event, cannot tell by whom; --force if it was the session",
            .running => "a process of the session that could not be stopped may still change it",
        };
    }

    /// Lines for the directories with a `final` event that have none yet:
    /// do their times go back (unchanged since that event)? Before the
    /// first change, for all of them at once: from then on the rollback's
    /// own steps change them.
    pub fn judgeTimes(r: *Run, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        for (r.m.objs.items, 0..) |*ob, i| {
            const f = ob.final orelse continue;
            if (r.dir_times[i] != null or !std.mem.eql(u8, ob.kind, "dir")) continue;
            const p = ob.final_path orelse continue;
            const now: ?live.State = while (true) {
                break r.host.lookup(p, false) catch |e| switch (e) {
                    error.Unreadable => {
                        if (r.host.again()) continue;
                        if (ob.id) |k| try r.unread.put(r.a, k, r.host.errno);
                        break null;
                    },
                    error.Symlink => null,
                    else => return e,
                };
            };
            const st = now orelse continue;
            if (!r.holds(.{ .live = .{ .st = st, .path = p } }, @intCast(i))) continue;
            const same = sameTime(st.mtime, Value.str(f.get("mtime"))) and sameTime(st.ctime, Value.str(f.get("ctime")));
            try endstate.lineT(out, a, ob, .{ .kept = if (same) null else st.ctime });
        }
    }

    /// For every `times` step not decided yet: do its directory's times go
    /// back ("")? By the session's file; without a line for it, why not.
    pub fn decideTimes(r: *Run) Error!void {
        for (r.p.steps, 0..) |s, i| {
            if (s.kind != .times or r.times_why[i] != null) continue;
            const ob = r.m.obj(s.obj);
            if (r.end_unread) |why| {
                r.times_why[i] = try std.fmt.allocPrint(r.a, "whether it changed after the session is not known ({s}); its times are kept", .{why});
                continue;
            }
            if (ob.final_of == null) if (r.verdict[s.obj]) |v| {
                r.times_why[i] = switch (v) {
                    .state => "",
                    .changed => |c| try r.timesKept(c.ctime),
                    .missing => "not found where the session left it; its times are kept",
                };
                continue;
            };
            if (r.unreadWhy(ob)) |why| {
                r.times_why[i] = try std.fmt.allocPrint(r.a, "{s}; its times are kept", .{why});
            } else if (r.dir_times[s.obj]) |t| {
                r.times_why[i] = if (t.kept) |c| try r.timesKept(c) else "";
            } else if (ob.final == null and r.m.has_final) {
                r.times_why[i] = "its state at session end is not recorded; its times are kept";
            } else if (ob.final == null and r.running != null) {
                r.times_why[i] = "";
            } else r.times_why[i] = "not found where the session left it; its times are kept";
        }
    }

    fn timesKept(r: *Run, t: event.Time) Error![]const u8 {
        var tb: [64]u8 = undefined;
        return std.fmt.allocPrint(r.a, "changed after the session; its times are kept (ctime {s})", .{tz.format(&tb, r.zone, t.sec, true)});
    }

    fn changedAfter(r: *Run, l: Look, what: []const u8) ![]const u8 {
        const x = switch (l) {
            .live => |x| x,
            else => return what,
        };
        var tb: [64]u8 = undefined;
        const ct = tz.format(&tb, r.zone, x.st.ctime.sec, true);
        // The file's verdicts carry the ctime they were judged by.
        if (std.mem.startsWith(u8, what, "not found ") or std.mem.startsWith(u8, what, "not judged") or std.mem.indexOf(u8, what, " (ctime ") != null) return what;
        if (std.mem.startsWith(u8, what, "changed ")) return std.fmt.allocPrint(r.a, "{s} (ctime {s})", .{ what, ct });
        return std.fmt.allocPrint(r.a, "{s} changed after the session (ctime {s})", .{ what, ct });
    }

    /// The i/a bits of a live object (statx, else its flags).
    fn iaOf(r: *Run, x: anytype) Error!u32 {
        if (x.st.iaBits()) |b| return b;
        const st = try r.host.lookup(x.path, true) orelse return 0;
        return (st.flags orelse 0) & FL_IA;
    }

    fn parentMissing(r: *Run, path: []const u8) Error!bool {
        const d = std.fs.path.dirname(path) orelse return false;
        return switch (try r.look(d, false)) {
            .absent => true,
            .virt => |o| !std.mem.eql(u8, r.m.obj(o).kind, "dir"),
            .live => |x| x.st.kind != .dir,
        };
    }

    /// The steps that name `path` (`path` or `from`), in plan order.
    fn stepsAt(r: *const Run, path: []const u8) []const u32 {
        return if (r.at_path.get(path)) |l| l.items else &.{};
    }

    /// A later step puts an object at `path` and that object is already
    /// there (a previous run did it): the name is not foreign.
    fn laterPutHolds(r: *Run, i: usize, l: Look, path: []const u8) bool {
        for (r.stepsAt(path)) |k| {
            const s = r.p.steps[k];
            if (k <= i or !std.mem.eql(u8, s.path, path)) continue;
            switch (s.kind) {
                .recreate, .replace, .move => if (r.holds(l, s.obj) or r.vsOriginal(l, s.obj) == null) return true,
                .exchange => if (s.other) |o| if (r.holds(l, o)) return true,
                else => {},
            }
        }
        return false;
    }

    /// A copy of step i's object's original is at its path, and an earlier
    /// step puts that object there: an interrupted run's copy (the run that
    /// put it kept no identity this run knows, e.g. rollback.sh), so the
    /// object step i removes. The plan run in one go removes it too.
    /// Learnt as this run's copy (`holds` then finds it, as the action
    /// checks). The look is full: an unlink's own look reads no content.
    fn earlierPutCopy(r: *Run, i: usize, l: Look, s: Step) Error!Copy {
        if (l != .live) return .no;
        for (r.stepsAt(s.path)) |k| {
            const e = r.p.steps[k];
            if (k >= i or e.obj != s.obj or !std.mem.eql(u8, e.path, s.path)) continue;
            switch (e.kind) {
                .restore, .recreate, .replace, .move => {
                    const lf = try r.look(s.path, true);
                    if (lf != .live) return .no;
                    if (r.vsOriginal(lf, s.obj)) |d| return if (isUnread(d)) .unknown else .no;
                    try r.addCopy(s.obj, live.Want.ofState(&lf.live.st));
                    return .yes;
                },
                else => {},
            }
        }
        return .no;
    }

    /// unknown: equal in everything but a content that cannot be read.
    const Copy = enum { yes, no, unknown };

    fn isUnread(d: []const u8) bool {
        return std.mem.eql(u8, d, live.UNREAD);
    }

    /// The last step after i that moves or removes object o finds o where
    /// it puts it (or gone).
    fn laterDone(r: *Run, i: usize, o: u32) Error!bool {
        const l = r.of_obj.get(o) orelse return false;
        var k = l.items.len;
        while (k > 0) {
            k -= 1;
            if (l.items[k] <= i) break;
            const s = r.p.steps[l.items[k]];
            switch (s.kind) {
                .move, .exchange => return r.holds(try r.look(s.path, false), o),
                .remove, .unlink => return !r.holds(try r.look(s.path, false), o),
                else => {},
            }
        }
        return false;
    }

    /// How many names of step i's object this and later steps remove.
    fn goingFrom(r: *Run, i: usize) u64 {
        var n: u64 = 0;
        for (r.of_obj.get(r.p.steps[i].obj).?.items) |k| if (k >= i) switch (r.p.steps[k].kind) {
            .remove, .unlink => n += 1,
            else => {},
        };
        return n;
    }

    /// The directory holding `path` is the one that held it when the
    /// session ended (or the session did not know it): a name there is
    /// where the session left its object. A directory moved back in its
    /// place holds its own entries.
    fn sameDirAsLeft(r: *Run, path: []const u8) Error!bool {
        const d = std.fs.path.dirname(path) orelse return true;
        const o = r.m.names.get(d) orelse return true;
        return r.holds(try r.look(d, false), o);
    }

    /// Object o, and every directory above it that the plan puts back,
    /// are where they were when the session started (the same object or a
    /// copy of its original): the plan's structural steps for o are done.
    /// A rerun finds an object that went back by way of a name in between (a
    /// swap, a name beside) neither where that step takes it from nor where it
    /// puts it. No answer for an object the
    /// session itself left there (another of its names, or put back by it),
    /// nor for a step that puts it at another name of its own (`path`).
    fn atStart(r: *Run, o: u32, path: []const u8) Error!bool {
        const p = r.p.start[o] orelse return false;
        if (r.p.ends(path, o) and !std.mem.eql(u8, path, p)) return false;
        if (r.m.names.get(p) == o or !try r.isBack(p, o)) return false;
        var d = p;
        while (std.fs.path.dirname(d)) |up| : (d = up) {
            if (r.start_of.get(up)) |a| if (!try r.isBack(up, a)) return false;
        }
        return true;
    }

    /// o is at path: the object itself, or a copy of its original that no
    /// step of the plan knows as another object (a directory the session
    /// created there with the same mode is not a copy of the original).
    fn isBack(r: *Run, path: []const u8, o: u32) Error!bool {
        const l = try r.look(path, true);
        if (r.holds(l, o)) return true;
        if (l == .absent or r.vsOriginal(l, o) != null) return false;
        for (r.stepsAt(path)) |k| {
            const s = r.p.steps[k];
            if (s.obj != o and r.holds(l, s.obj)) return false;
            if (s.displaces) |x| if (r.holds(l, x)) return false;
            if (s.other) |x| if (x != o and r.holds(l, x)) return false;
        }
        return true;
    }

    /// Entries of directory `path` (looked up as `l`) that no earlier step
    /// removes or moves away: what keeps it from being removed. One that
    /// cannot be listed is not an empty one (error.Unreadable).
    fn foreignEntry(r: *Run, path: []const u8, l: Look) Error!?[]const u8 {
        const lp = switch (l) {
            .live => |x| x.path,
            else => return null,
        };
        const z = try r.host.sa.dupeSentinel(u8, lp, 0);
        const fd = sys.open(z, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC | sys.O_NOATIME, 0) catch
            sys.open(z, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch return r.unlisted();
        defer sys.close(fd);
        var buf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &buf, .fd = fd };
        while (it.next() catch return r.unlisted()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const child = try std.fs.path.join(r.host.sa, &.{ path, e.name });
            if (r.leaving.contains(child)) continue;
            switch (try r.resolve(child)) {
                .absent => {},
                else => return try r.a.dupe(u8, e.name),
            }
        }
        // Objects earlier steps put beneath it.
        if (r.ops.into.get(path)) |ks| for (ks.items) |k| {
            const dst = switch (r.ops.items[k]) {
                .put => |x| x.path,
                .move => |x| x.to,
                else => unreachable,
            };
            switch (try r.resolve(dst)) {
                .absent => {},
                else => return dst[path.len + 1 ..],
            }
        };
        return null;
    }

    fn unlisted(r: *Run) Error {
        r.host.errno = sys.last_errno;
        r.host.content = false;
        return error.Unreadable;
    }

    /// Why a directory's entry keeps it: made outside the session and not
    /// attributed to it (an `external` event names it, by its live path or
    /// the step's), or nothing in the record names it.
    fn foreignText(r: *Run, path: []const u8, l: Look, name: []const u8) Error![]const u8 {
        const at_step = try std.fs.path.join(r.a, &.{ path, name });
        const at_live = switch (l) {
            .live => |x| try std.fs.path.join(r.a, &.{ x.path, name }),
            else => at_step,
        };
        if (r.m.outside_new.contains(at_live) or r.m.outside_new.contains(at_step))
            return std.fmt.allocPrint(r.a, "directory holds {s}, made outside the session and not attributed to it (kept)", .{name});
        return std.fmt.allocPrint(r.a, "directory holds {s}, which the session's record does not name (kept)", .{name});
    }

    /// An earlier step at, beneath or above `path` that does not run (a
    /// conflict, skipped, failed): what blocks step i is then its
    /// leftover, not a change made after the session.
    fn blockedBy(r: *Run, i: usize, path: []const u8) ?usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            switch (r.status[j].tag) {
                .conflict, .skipped, .failed => {},
                else => continue,
            }
            const s = r.p.steps[j];
            if (related(s.path, path)) return j;
            if (s.from) |f| if (related(f, path)) return j;
        }
        return null;
    }

    fn dependsOn(r: *Run, j: usize) Error!Verdict {
        const x = r.status[j];
        const follows = x.tag == .conflict and (!x.unforceable or x.follows);
        const word = if (follows) "follows the conflict at" else if (x.tag == .conflict) "depends on the conflict at" else "depends on the step not run at";
        return .{ .conflict = .{ .why = try std.fmt.allocPrint(r.a, "{s} {s}", .{ word, r.p.steps[j].path }), .forceable = false, .follows = follows } };
    }

    fn missingParent(r: *Run, i: usize, path: []const u8) Error!Verdict {
        if (r.blockedBy(i, std.fs.path.dirname(path).?)) |j| return r.dependsOn(j);
        return conflict("parent directory missing", false);
    }

    fn conflict(why: []const u8, forceable: bool) Verdict {
        return .{ .conflict = .{ .why = why, .forceable = forceable } };
    }

    /// Evaluate step i (see the table in plan.zig).
    pub fn evaluate(r: *Run, i: usize) Error!Verdict {
        if (r.blocked.len > 0) if (r.blocked[i]) |why| return conflict(why, false);
        // Configuration in /run after a reboot: the boot rebuilt /run, the
        // session's changes there are gone (docs/path-classes.md).
        if (r.boot_changed and r.p.steps[i].touches(.run_config)) return .{ .done = "the reboot since the session discarded its changes in /run" };
        const v = try r.evaluateStep(i);
        if (v == .conflict) {
            if (r.sameContent(i)) |why| return .{ .done = why };
            // The package database changed after the session: overwriting
            // it would corrupt it for that change (docs/rollback.md ->
            // Packages).
            if (r.p.steps[i].touches(.dpkg_db)) return conflict(v.conflict.why, false);
        }
        // What differs now is somebody's later change (times and flags
        // follow the steps this run does).
        if (v != .done and i < r.finished.len and r.finished[i]) switch (r.p.steps[i].kind) {
            .times, .flag, .unflag => {},
            else => return .{ .done = CHANGED_AGAIN },
        };
        return v;
    }

    /// "Already as the rollback wants it", for every run (docs/rollback.md
    /// -> Conditional steps): beyond a step's own condition, a path that
    /// holds its original's content and metadata, times aside, and is
    /// not as the session left it (a rewrite after the session, or after
    /// the rollback put it back: cloud-init at boot) is done; its times
    /// are left as they are. Times alone that the session changed are
    /// still put back (the path is then as the session left it).
    fn sameContent(r: *Run, i: usize) ?[]const u8 {
        const s = r.p.steps[i];
        switch (s.kind) {
            .restore, .recreate, .replace, .move => {},
            else => return null,
        }
        const l = r.look(s.path, true) catch return null;
        if (l != .live) return null;
        const ob = r.m.obj(s.obj);
        const orig = ob.original orelse return null;
        if (live.differsExcept(r.host.sa, &l.live.st, orig, false, r.ia_orig[s.obj]) != null) return null;
        // Not as the session left the path: what it left there (restore:
        // the object, replace: the one it put there; recreate, move:
        // nothing, or another object).
        const at_end: ?u32 = switch (s.kind) {
            .restore => s.obj,
            .replace => s.displaces,
            else => null,
        };
        if (at_end) |x| {
            if (r.m.obj(x).final) |f| {
                if (live.differsExcept(r.host.sa, &l.live.st, f, true, r.ia_end[x]) == null) return null;
            } else if (r.holds(l, x)) return null;
        }
        // A move: the object is no longer at its source (else it stays
        // there, a leftover).
        if (s.kind == .move) if (s.from) |f| {
            const lf = r.look(f, false) catch return null;
            if (r.holds(lf, s.obj)) return null;
        };
        if (r.same_content.len == 0) {
            r.same_content = r.a.alloc(bool, r.m.objs.items.len) catch return null;
            @memset(r.same_content, false);
        }
        r.same_content[s.obj] = true;
        return "the original's content and metadata are there (written again after the session or after the rollback put it back); its times are left as they are";
    }

    pub fn isPackageStep(r: *const Run, s: Step) bool {
        if (s.touches(.dpkg_db)) return true;
        if (r.pkg_paths.contains(s.path)) return true;
        if (s.from) |f| if (r.pkg_paths.contains(f)) return true;
        return false;
    }

    fn evaluateStep(r: *Run, i: usize) Error!Verdict {
        const s = r.p.steps[i];
        if (s.refused) |why| return conflict(why, false);
        while (true) {
            const v = r.evaluateInner(i, s) catch |e| switch (e) {
                error.Symlink => conflict("a directory on the path is now a symlink", false),
                error.Unreadable => if (r.host.silent) |mp| return .{ .failed = try std.fmt.allocPrint(r.a, "the filesystem at {s} does not answer", .{mp}) } else if (r.host.again()) continue else if (r.host.content) return r.evaluateBlind(i, s) else conflict(try std.fmt.allocPrint(r.a, "cannot examine (errno {d})", .{r.host.errno}), false),
                else => return e,
            };
            const data = v == .ready and (s.data == .last or s.data == .name and if (r.look(s.path, false)) |l| l == .live and l.live.st.nlink == 1 else |_| true);
            return if (v == .ready and (data or r.last_copy[i] != null) and r.mode != .force) conflict(if (data) planmod.data_why else r.last_copy[i].?, true) else v;
        }
    }

    /// A file on the way whose metadata can be read and whose content
    /// cannot: everything else decides as always (is it the session's
    /// object at all, is what the step moves still there), its content
    /// counts as changed. So never a step that just runs, and one that can
    /// be forced only where a changed file could be.
    fn evaluateBlind(r: *Run, i: usize, s: Step) Error!Verdict {
        const e = r.host.errno;
        const why = try std.fmt.allocPrint(r.a, "cannot examine its content (errno {d}): if it is replaced, no copy of it is kept", .{e});
        r.blind = true;
        defer r.blind = false;
        const v = r.evaluateInner(i, s) catch |x| return switch (x) {
            error.Symlink => conflict("a directory on the path is now a symlink", false),
            error.Unreadable => conflict(try std.fmt.allocPrint(r.a, "cannot examine (errno {d})", .{r.host.errno}), false),
            else => x,
        };
        return switch (v) {
            .ready => conflict(why, true),
            .conflict => |c| if (c.forceable) conflict(why, true) else v,
            .done, .failed => v,
        };
    }

    /// The early part's deadline, before any step runs.
    pub fn outOfTime(r: *Run) bool {
        if (r.test_judge_left != 0) {
            r.test_judge_left -= 1;
            if (r.test_judge_left == 0) return true;
        }
        return r.deadline_ns != 0 and stats_mod.monoNs() >= r.deadline_ns;
    }

    fn evaluateInner(r: *Run, i: usize, s: Step) Error!Verdict {
        switch (s.kind) {
            .restore => {
                const l = try r.look(s.path, true);
                // (Held as a last copy, its move back too: where the session left it.)
                if (l == .absent and r.last_copy[i] != null and r.mode != .force) if (r.blockedBy(i, s.path)) |j| if (r.p.steps[j].obj == s.obj) return r.dependsOn(j);
                if (l == .absent) return conflict("missing (removed after the session)", true);
                if (!r.holds(l, s.obj)) {
                    if (r.vsOriginal(l, s.obj) == null) return .{ .done = "" };
                    // An earlier step that should have put it here did not.
                    if (r.blockedBy(i, s.path)) |j| return r.dependsOn(j);
                    return conflict("replaced by another file after the session", true);
                }
                if (r.vsOriginal(l, s.obj) == null) return .{ .done = "" };
                if (r.vsFinal(l, s.obj)) |d| if (l != .live or !r.half(i, l.live.path, s.obj)) return conflict(try r.changedAfter(l, d), true);
                return .ready;
            },
            .recreate => {
                const l = try r.look(s.path, true);
                if (s.link != null and r.holds(l, s.obj)) return .{ .done = "" };
                if (l != .absent) {
                    if (r.vsOriginal(l, s.obj) == null) return .{ .done = "" };
                    if (r.blockedBy(i, s.path)) |j| return r.dependsOn(j);
                    return conflict("exists (created after the session)", true);
                }
                if (try r.parentMissing(s.path)) return r.missingParent(i, s.path);
                return try r.noSource(i, s) orelse .ready;
            },
            .replace => {
                const l = try r.look(s.path, true);
                const x = s.displaces.?;
                if (s.link != null and r.holds(l, s.obj)) return .{ .done = "" };
                if (r.holds(l, x)) {
                    if (r.vsFinal(l, x)) |d| return conflict(try r.changedAfter(l, d), true);
                    return try r.noSource(i, s) orelse .ready;
                }
                if (l != .absent and r.vsOriginal(l, s.obj) == null) return .{ .done = "" };
                if (l == .absent) {
                    if (try r.parentMissing(s.path)) return r.missingParent(i, s.path);
                    return conflict("missing (removed after the session)", true);
                }
                return conflict("replaced by another file after the session", true);
            },
            .move => {
                // Over a session file: it goes, so it must be as the session
                // left it (its content too, as for `replace`).
                const to = try r.look(s.path, s.displaces != null);
                const from = try r.look(s.from.?, false);
                if (r.holds(to, s.obj) and !r.holds(from, s.obj)) return .{ .done = "" };
                if (!r.holds(from, s.obj)) {
                    // On its way back through several steps (or out: a
                    // session object moved back, then removed): the last
                    // later step that moves or removes it is done, or it is
                    // back where it started (an earlier run).
                    if (!r.holds(to, s.obj) and !r.p.ends(s.path, s.obj) and try r.laterDone(i, s.obj)) return .{ .done = "" };
                    if (try r.atStart(s.obj, s.path)) return .{ .done = "" };
                    return conflict(try std.fmt.allocPrint(r.a, "not found at {s} (moved or replaced after the session)", .{s.from.?}), false);
                }
                if (to != .absent) {
                    if (s.displaces) |x| if (r.holds(to, x)) {
                        if (r.vsFinal(to, x)) |d| return conflict(try r.changedAfter(to, d), true);
                        return .ready;
                    };
                    if (r.blockedBy(i, s.path)) |j| return r.dependsOn(j);
                    return conflict("the destination exists (created after the session)", true);
                }
                if (try r.parentMissing(s.path)) {
                    // An intermediate directory an earlier run already
                    // moved back (and o with it, to its start).
                    if (try r.atStart(s.obj, s.path)) return .{ .done = "" };
                    return r.missingParent(i, s.path);
                }
                return .ready;
            },
            .exchange => {
                const pa = try r.look(s.path, false);
                const pb = try r.look(s.from.?, false);
                const other_ok_a = if (s.other) |o| r.holds(pa, o) else pa != .absent;
                const other_ok_b = if (s.other) |o| r.holds(pb, o) else pb != .absent;
                if (r.holds(pa, s.obj) and other_ok_b) return .{ .done = "" };
                if (r.holds(pb, s.obj) and other_ok_a) return .ready;
                // The other one was the session's, and a later step took it away
                // from there (not `rollback.sh`, stopped between its renames).
                if (r.holds(pa, s.obj) and !r.holds(pb, s.obj)) {
                    const t = try @import("script.zig").xchgTemp(r.a, s.path, i);
                    if (try r.look(t, false) == .absent) return .{ .done = "" };
                }
                if (try r.atStart(s.obj, s.path)) if (s.other) |o| if (try r.atStart(o, s.from.?)) return .{ .done = "" };
                return conflict("the two names no longer hold the swapped objects", false);
            },
            .keep => return .{ .done = "" },
            .times => {
                const l = try r.timesDir(s) orelse return .{ .done = "not the directory the session changed; its times are kept" };
                const x = switch (l) {
                    .live => |x| x,
                    else => return .ready,
                };
                const want = r.m.obj(s.obj).origTimes() orelse return .{ .done = "times not recorded" };
                if (sameTime(x.st.mtime, Value.str(want.get("mtime")))) return .{ .done = "" };
                if (r.times_why[i] == null) try r.decideTimes();
                if (r.times_why[i].?.len > 0) return .{ .done = r.times_why[i].? };
                return .ready;
            },
            .unflag => {
                const l = try r.look(s.path, false);
                // Not the session's object (gone, replaced): nothing to clear
                // here; the step that needs it decides.
                if (!r.holds(l, s.obj)) return .{ .done = "" };
                return switch (l) {
                    .live => |x| if ((try r.iaOf(x)) & s.flags == 0) .{ .done = "" } else .ready,
                    else => .{ .done = "" },
                };
            },
            .flag => {
                const l = try r.look(s.path, false);
                if (!r.holds(l, s.obj)) {
                    const lf = try r.look(s.path, true);
                    if (lf == .live and r.vsOriginal(lf, s.obj) == null) {
                        // A copy of the original (an earlier run put it
                        // there); its flags decide.
                        if ((try r.iaOf(lf.live)) == s.flags) return .{ .done = "" };
                        return .ready;
                    }
                    if (r.blockedBy(i, s.path)) |j| return r.dependsOn(j);
                    return conflict("not the original put back by this rollback", false);
                }
                return switch (l) {
                    .live => |x| if ((try r.iaOf(x)) == s.flags) .{ .done = "" } else .ready,
                    else => .ready,
                };
            },
            .remove, .unlink => {
                const l = try r.look(s.path, s.kind == .remove);
                if (l == .absent) {
                    // Left out by an earlier run, then a directory above
                    // it was moved back: it is there still, elsewhere.
                    const q = try r.nowAt(i, s.path);
                    if (!std.mem.eql(u8, q, s.path) and r.holds(try r.look(q, false), s.obj))
                        return conflict(try std.fmt.allocPrint(r.a, "at {s} now: its directory was moved back without it (look at it, and remove it if it is not wanted)", .{q}), false);
                    return .{ .done = "" };
                }
                const put: Copy = if (r.holds(l, s.obj)) .yes else try r.earlierPutCopy(i, l, s);
                if (put != .yes) {
                    // The session's object is gone from this name: nothing
                    // to remove. What is there now is never removed without
                    // --force (but an interrupted run's copy of the object,
                    // earlierPutCopy, which is the object here).
                    if (r.laterPutHolds(i, l, s.path)) return .{ .done = "" };
                    // A copy of what the session left: likely put back by a
                    // rollback of another transaction that recreated it
                    // (only replacements are followed, loadSuccessors).
                    // Never skipped without a word. Not what the session's
                    // end already found there instead of its object.
                    var unknown = put == .unknown;
                    if (l == .live and r.m.obj(s.obj).final != null and !r.m.obj(s.obj).final_other and try r.sameDirAsLeft(s.path)) {
                        if (r.vsFinal(l, s.obj)) |d| {
                            if (isUnread(d)) unknown = true;
                        } else return conflict("another object, the same as the session left it (put back by another rollback?); --force removes it", true);
                    }
                    if (unknown) return conflict("another file is there now and its content cannot be read: whether it is a copy of the session's is not known (kept; look at it, and remove it if it is not wanted)", false);
                    if (r.earlier_runs) return .{ .done = "" };
                    return .{ .done = "the session's object is gone; another one is there now (kept)" };
                }
                // A name goes, its content only with the last one.
                if (s.kind == .unlink) {
                    if (l != .live or l.live.st.nlink > r.goingFrom(i)) return .ready;
                    if (s.unnamed) return conflict(planmod.only_name, false);
                    const c = try r.look(s.path, true);
                    if (r.vsOriginal(c, s.obj) != null) if (r.vsFinal(c, s.obj)) |d| return conflict(try r.changedAfter(c, d), true);
                    return .ready;
                }
                if (std.mem.eql(u8, r.m.obj(s.obj).kind, "dir")) {
                    if (try r.foreignEntry(s.path, l)) |name| {
                        const child = try std.fs.path.join(r.a, &.{ s.path, name });
                        if (r.blockedBy(i, child)) |j| return r.dependsOn(j);
                        return conflict(try r.foreignText(s.path, l, name), false);
                    }
                    return .ready;
                }
                if (r.vsFinal(l, s.obj)) |d| return conflict(try r.changedAfter(l, d), true);
                return .ready;
            },
        }
    }

    /// Step i's link has no source any more, and the original was not saved.
    fn noSource(r: *Run, i: usize, s: Step) Error!?Verdict {
        const h = s.link orelse return null;
        if (r.holds(try r.look(h, false), s.obj)) return null;
        if (r.m.obj(s.obj).original) |o| if (o.get("sha256") != null) return null;
        if (r.blockedBy(i, h)) |j| return try r.dependsOn(j);
        return conflict(try std.fmt.allocPrint(r.a, "not found at {s} (moved or replaced after the session)", .{h}), false);
    }

    /// Where name `p` of step i is now: the later steps that move it (or
    /// a directory above it) may be done already, by an earlier run.
    pub fn nowAt(r: *Run, i: usize, p: []const u8) Error![]const u8 {
        if (r.moves == null) r.moves = try planmod.Moves.init(r.a, r.p.steps);
        var cur = p;
        var at = i;
        while (r.moves.?.next(cur, at)) |j| {
            at = j;
            if (try r.movedNow(j)) cur = try planmod.Moves.after(r.a, r.p.steps[j], cur);
        }
        return cur;
    }

    /// Whether move step j is done on the host (its object is where the
    /// step, and the done ones after it, put it).
    fn movedNow(r: *Run, j: u32) Error!bool {
        const g = try r.moved_now.getOrPut(r.a, j);
        if (g.found_existing) return g.value_ptr.*;
        g.value_ptr.* = false;
        // Not looked at is no answer: the next look asks again.
        errdefer _ = r.moved_now.remove(j);
        const s = r.p.steps[j];
        const to = try r.nowAt(j, s.path);
        const l = r.onHost(to) catch |e| return notMoved(e);
        var done = r.holds(l, s.obj);
        if (done) if (s.kind == .exchange) {
            const o = r.onHost(try r.nowAt(j, s.from.?)) catch |e| return notMoved(e);
            done = if (s.other) |x| r.holds(o, x) else o != .absent;
        } else {
            done = !r.holds(r.onHost(s.from.?) catch |e| return notMoved(e), s.obj);
        };
        try r.moved_now.put(r.a, j, done);
        return done;
    }

    /// A directory on the path is a symlink now: the move is not done; its
    /// own step says why. A path that cannot be looked at: not known.
    fn notMoved(e: Error) Error!bool {
        return if (e == error.Symlink) false else e;
    }

    fn onHost(r: *Run, p: []const u8) Error!Look {
        const st = try r.host.lookup(p, false) orelse return .absent;
        return .{ .live = .{ .st = st, .path = p } };
    }

    fn applyVirtual(r: *Run, s: Step) !void {
        try r.ops.add(r.a, switch (s.kind) {
            .restore => .{ .put = .{ .path = s.path, .obj = s.obj, .fresh = false } },
            .recreate, .replace => .{ .put = .{ .path = s.path, .obj = s.obj, .fresh = true } },
            .move => .{ .move = .{ .from = s.from.?, .to = s.path } },
            .exchange => .{ .swap = .{ .a = s.path, .b = s.from.? } },
            .remove, .unlink => .{ .gone = s.path },
            .keep, .unflag, .flag, .times => return,
        });
    }

    /// Whether step i's conflict is run anyway.
    fn overrides(r: *Run, i: usize, c: Conflict) bool {
        if (!c.forceable) return false;
        return r.mode == .force or (r.access and r.isAccessStep(r.p.steps[i]));
    }

    /// An access object (D17), by the names the step acts on (the path
    /// before the session's renames, as for classes).
    pub fn isAccessStep(r: *const Run, s: Step) bool {
        _ = r;
        if (pathclass.isAccess(s.path)) return true;
        if (s.from) |f| if (pathclass.isAccess(f)) return true;
        return false;
    }

    /// The saved original of step i's object (at most `max` bytes), for
    /// the report of a forced account file; null if it has none.
    pub fn originalContent(r: *Run, i: usize, max: usize) ?[]u8 {
        const o = r.m.obj(r.p.steps[i].obj).original orelse return null;
        const sha = Value.str(o.get("sha256")) orelse return null;
        const fd = r.openBlob(sha) catch return null;
        defer sys.close(fd);
        const buf = r.a.alloc(u8, max) catch return null;
        var n: usize = 0;
        while (n < max) {
            const k = sys.read(fd, buf[n..]) catch return null;
            if (k == 0) break;
            n += k;
        }
        return buf[0..n];
    }

    /// Evaluate every step against the host as the steps before it would
    /// leave it. Fills `status`; returns the number of conflicts that
    /// would not run.
    pub fn check(r: *Run) Error!usize {
        const n = try r.checkOnce();
        if (r.blocked.len > 0) return n;
        if (r.pkg_busy) |busy| {
            r.blocked = try r.a.alloc(?[]const u8, r.p.steps.len);
            @memset(r.blocked, null);
            const why = try std.fmt.allocPrint(r.a, "{s}: the package part is left", .{busy});
            for (r.p.steps, 0..) |s, i| if (r.isPackageStep(s) and !(r.access and r.isAccessStep(s))) {
                r.blocked[i] = why;
            };
            return r.checkOnce();
        }
        // A conflict on the package database stops the whole package unit,
        // whatever the mode: its files restored without the database (or
        // the other way round) would not match.
        var db: ?usize = null;
        for (r.p.steps, 0..) |s, i| if (r.status[i].tag == .conflict and s.touches(.dpkg_db)) {
            db = i;
            break;
        };
        const j = db orelse return n;
        r.pkg_conflict = j;
        r.blocked = try r.a.alloc(?[]const u8, r.p.steps.len);
        @memset(r.blocked, null);
        const why = try std.fmt.allocPrint(r.a, "depends on the conflict at {s} (packages changed after the session: roll that change back first)", .{r.p.steps[j].path});
        // Unattended: access files are not held back by packages (D17).
        for (r.p.steps, 0..) |s, i| if (i != j and r.isPackageStep(s) and !(r.access and r.isAccessStep(s))) {
            r.blocked[i] = why;
        };
        return r.checkOnce();
    }

    /// Every step on its own (check: the package part as one unit).
    pub fn checkOnce(r: *Run) Error!usize {
        r.ops.clear();
        var full: std.ArrayList([]const u8) = .empty;
        for (r.p.steps) |s| switch (s.kind) {
            .restore, .recreate, .replace => try full.append(r.a, s.path),
            .move => if (s.displaces != null) try full.append(r.a, s.path),
            .remove => if (std.mem.eql(u8, r.m.obj(s.obj).kind, "file")) try full.append(r.a, s.path),
            else => {},
        };
        var pass: live.Pass = undefined;
        try pass.begin(&r.host, full.items);
        defer pass.end();
        r.moved_now.clearRetainingCapacity();
        try r.decideTimes();
        try r.decideNotes();
        var conflicts: usize = 0;
        var held = Batch{};
        r.provisional = 0;
        for (r.p.steps, 0..) |s, i| {
            pass.next();
            if (r.outOfTime()) return error.Deadline;
            const waits = held.items.items.len > 0 and try held.touches(r, s, false);
            switch (if (waits) Verdict{ .failed = WAITS } else try r.evaluate(i)) {
                .failed => |why| {
                    r.status[i] = .{ .tag = .failed, .waits = waits, .why = why };
                    try held.add(r, i, .ready, s);
                },
                .done => |why| r.status[i] = .{ .tag = .done, .why = why },
                .ready => {
                    r.status[i] = .{ .tag = .todo };
                    try r.applyVirtual(s);
                },
                .conflict => |c| {
                    if (r.overrides(i, c)) {
                        r.status[i] = .{ .tag = .forced, .why = c.why };
                        try r.applyVirtual(s);
                    } else {
                        // Any conflict on an object a process still running
                        // may have changed (its ctime, its identity: a rename
                        // over it) is provisional.
                        const prov = std.mem.indexOf(u8, c.why, provisional_why) != null or r.runningObj(s);
                        r.status[i] = .{ .tag = .conflict, .why = c.why, .unforceable = !c.forceable, .follows = c.follows, .provisional = prov };
                        conflicts += 1;
                        if (prov) r.provisional += 1;
                    }
                },
            }
            // Whatever the verdict: an object a process the session left
            // running changed or holds open for writing may change again
            // before the stop, so the verdict is provisional (the preview
            // says so; the rollback judges again after the stop).
            if (r.runningObj(s)) r.status[i].provisional = true;
        }
        r.ops.clear();
        r.applyNotes();
        return conflicts;
    }

    /// Notes judged on the live host before any step runs: an object the
    /// session only moved (no step restores its content) is moved back by
    /// identity, so changes made to it after the session go back with it.
    /// Not a conflict (nothing is overwritten), but said, on its first
    /// move step (`moved_only`), where the session left it.
    fn decideNotes(r: *Run) Error!void {
        if (r.notes.len != r.p.steps.len) r.notes = try r.a.alloc(?[]const u8, r.p.steps.len);
        @memset(r.notes, null);
        for (r.p.steps, 0..) |s, i| {
            if (!s.moved_only) continue;
            if (r.outOfTime()) return error.Deadline;
            // ctime first: unchanged since the session ended means nothing
            // changed, without reading the file.
            const l0 = r.look(s.from.?, false) catch continue;
            if (l0 != .live or !r.holds(l0, s.obj)) continue;
            const f = r.m.obj(s.obj).final orelse continue;
            if (sameTime(l0.live.st.ctime, Value.str(f.get("ctime")))) continue;
            const l = r.look(s.from.?, true) catch continue;
            if (!r.holds(l, s.obj)) continue;
            const d = r.vsFinal(l, s.obj) orelse continue;
            const x = l.live;
            var tb: [64]u8 = undefined;
            const ct = tz.format(&tb, r.zone, x.st.ctime.sec, true);
            r.notes[i] = try std.fmt.allocPrint(r.a, "moved back with changes made after the session: {s}, ctime {s}", .{ d, ct });
        }
    }

    /// Copy the notes into `status` (after `check` and after `run`).
    pub fn applyNotes(r: *Run) void {
        for (r.notes, 0..) |n, i| if (n) |t| {
            if (i < r.status.len) r.status[i].note = t;
        };
    }

    // ---------------------------------------------------------- running

    /// Run the steps. `check` must have run, and under Mode.stop found no
    /// conflicts. A step that fails is left out like a skipped one; only
    /// what cannot be recorded stops the run (`failure`).
    /// Resuming: remove a temp file (or directory) an interrupted run of
    /// step i created and never renamed into place. Its name is unique
    /// to this rollback; logged like any removal.
    pub fn removeLeftover(r: *Run, i: usize, path: []const u8, dir: bool) Error!void {
        if (fsmap.silentAt(path) != null) return; // the next run's
        if (try r.host.lookup(path, false) == null) return;
        const s = r.p.steps[i];
        try r.log.?.mutation(i, s, if (dir) .rmdir else .unlink, path, .{});
        const pd = try r.openParent(path);
        defer sys.close(pd.fd);
        sys.unlinkat(pd.fd, pd.name, if (dir) sys.AT_REMOVEDIR else 0) catch
            return r.fail("remove leftover {s}: errno {d}", .{ path, sys.last_errno });
        try r.syncDir(pd.fd);
    }

    /// Before `name` in `dirfd` is unlinked or renamed over: remember the
    /// regular file there with its last name (best effort, reporting only).
    fn noteGone(r: *Run, dirfd: sys.fd_t, name: [*:0]const u8, path: []const u8) void {
        var st: sys.Statx = undefined;
        sys.statx(dirfd, name, sys.AT_SYMLINK_NOFOLLOW, &st) catch return;
        if (st.mode & sys.S_IFMT != sys.S_IFREG or st.nlink != 1) return;
        r.gone.append(r.a, .{ .major = st.dev_major, .minor = st.dev_minor, .ino = st.ino, .path = path }) catch {};
    }

    pub fn failpoint(r: *Run, p: Crash.Point, i: usize) void {
        const c = r.crash orelse return;
        if (c.point == p and c.n == i) c.now();
    }

    /// Steps run in batches of up to this many independent steps.
    pub const BATCH_MAX = 256;
    /// ...or until they hold this much.
    const SCRATCH_MAX = 32 << 20;

    pub fn run(r: *Run, lg: *Log) Error!void {
        r.log = lg;
        r.ops.clear();
        r.leaving.clearRetainingCapacity();
        if (r.pend.len != r.p.steps.len) {
            r.pend = try r.a.alloc(Pend, r.p.steps.len);
            @memset(r.pend, .{});
        }
        try r.countToPut(lg);
        var times_done = false;
        var b = Batch{};
        var i: usize = 0;
        // Steps that failed are tried again while fewer fail: before the
        // directory times, whose steps come last. In the plan's order: what
        // is related to one of them (`held`) waits, and is tried with it.
        var held = Batch{};
        var failed: usize = std.math.maxInt(usize);
        var again = false;
        var settled = false;
        // What a batch allocates on its way is gone at the next one.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        r.host.sa = scratch.allocator();
        defer r.host.sa = r.a;
        while (i < r.p.steps.len or !settled) {
            if (b.items.items.len == 0) _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
            if (!settled and (i == r.p.steps.len or r.p.steps[i].kind == .times or r.p.steps[i].kind == .flag)) {
                if (b.items.items.len > 0) if (!try r.flush(lg, &b, &held)) return;
                var n: usize = 0;
                for (r.status) |st| n += @intFromBool(st.tag == .failed);
                again = n > 0 and n < failed;
                failed = n;
                settled = !again;
                if (again) held.clear();
                if (again) i = 0 else if (r.links) |f| f(r.links_ctx, lg);
                continue;
            }
            if (again and (r.status[i].unsynced or r.status[i].tag != .failed)) {
                if (r.status[i].unsynced) try held.add(r, i, .ready, r.p.steps[i]);
                i += 1;
                continue;
            }
            r.tick(i);
            // The early part's own deadline: what is batched goes, then it
            // stops; the late part resumes (every step is conditional).
            if ((r.deadline_ns != 0 and stats_mod.monoNs() >= r.deadline_ns) or (r.deadline_step != 0 and i + 1 >= r.deadline_step)) {
                if (b.items.items.len > 0) if (!try r.flush(lg, &b, &held)) return;
                r.timed_out = true;
                return;
            }
            if (r.test_crash_step != 0 and i + 1 == r.test_crash_step) if (r.test_crash_mark) |mk| {
                if (b.items.items.len > 0) if (!try r.flush(lg, &b, &held)) return;
                bootCrashOnce(mk, "at a plan step");
            };
            if (r.deadline_ns != 0 and r.test_hang != 0 and i + 1 == r.test_hang) {
                if (b.items.items.len > 0) if (!try r.flush(lg, &b, &held)) return;
                sys.stderrPrint("hostgraph: test: the early part hangs at plan step {d} (failpoint early-hang)\n", .{i + 1});
                while (true) sys.sleepMs(60_000);
            }
            if (r.deadline_ns != 0 and r.test_slow_ms != 0 and r.slow_at != i) {
                r.slow_at = i;
                const now = stats_mod.monoNs();
                const left_ms = if (r.deadline_ns > now) (r.deadline_ns - now) / std.time.ns_per_ms else 0;
                sys.sleepMs(@intCast(@min(r.test_slow_ms, left_ms, std.math.maxInt(i32))));
                continue;
            }
            const s = r.p.steps[i];
            const needs_times = s.kind == .flag and !times_done;
            // A step related to one of the batch's (docs/rollback.md ->
            // Batches) waits for the batch: judged after its actions.
            if (b.items.items.len > 0 and (needs_times or b.items.items.len >= BATCH_MAX or scratch.queryCapacity() > SCRATCH_MAX or try b.touches(r, s, false))) {
                if (!try r.flush(lg, &b, &held)) return;
                continue;
            }
            if (needs_times) {
                // An immutable directory takes no times: those first.
                try r.endTimes(lg);
                times_done = true;
            }
            if (r.skip_ext and r.deferred.len > 0 and r.deferred[i]) {
                // The late part's (boot split): left as it is here.
                i += 1;
                continue;
            }
            // (A directory's own mode, owner and xattrs do not wait for what is in it.)
            if (held.items.items.len > 0 and try held.touches(r, s, s.kind == .restore and std.mem.eql(u8, r.m.obj(s.obj).kind, "dir"))) {
                r.status[i] = .{ .tag = .failed, .waits = true, .why = WAITS };
                try lg.skipped(i, s, r.status[i].why);
                try held.add(r, i, .ready, s);
                i += 1;
                continue;
            }
            const v = try r.evaluate(i);
            switch (v) {
                .done => |why| {
                    const ran_before = if (r.acted) |ac| ac[i] else false;
                    if (ran_before) {
                        // An earlier run of this rollback did it; its
                        // rb_done may have been lost with the crash. A
                        // note (the same-content rule) stays.
                        if (!(r.done_logged.?[i])) try lg.done(i, s);
                        r.end(i, .{ .tag = .ran, .note = why });
                    } else r.end(i, .{ .tag = .done, .why = why });
                    i += 1;
                    continue;
                },
                .conflict => |c| if (!r.overrides(i, c)) {
                    // (One tried in this run meets its own half-done work: it stays failed.)
                    if (r.status[i].tag == .failed and !r.status[i].waits) try held.add(r, i, v, s) else r.end(i, .{ .tag = .skipped, .why = c.why, .unforceable = !c.forceable });
                    try lg.skipped(i, s, c.why);
                    i += 1;
                    continue;
                },
                .failed => |why| {
                    r.status[i] = .{ .tag = .failed, .why = why };
                    try lg.skipped(i, s, why);
                    try held.add(r, i, .ready, s);
                    i += 1;
                    continue;
                },
                .ready => {},
            }
            if (s.ext != null) {
                if (!r.ext_staged) try r.stageExt();
                if (r.ext_fail[i]) |why| {
                    // An error of the machine: a failed step (R5).
                    r.status[i] = .{ .tag = .failed, .why = why };
                    try lg.skipped(i, s, why);
                    try held.add(r, i, v, s);
                    i += 1;
                    continue;
                }
                if (r.ext_why[i]) |why| {
                    // The material is missing or wrong: the path untouched.
                    r.end(i, .{ .tag = .skipped, .why = why });
                    try lg.skipped(i, s, why);
                    i += 1;
                    continue;
                }
            }
            try b.add(r, i, v, s);
            i += 1;
        }
        if (b.items.items.len > 0) if (!try r.flush(lg, &b, &held)) return;
        if (!times_done) try r.endTimes(lg);
    }

    /// `put` and `to_put`, from the originals whose content is not what the
    /// session left.
    fn countToPut(r: *Run, lg: *Log) Error!void {
        r.put = try r.a.alloc(u64, r.p.steps.len);
        @memset(r.put, 0);
        r.to_put = 0;
        var st: sys.Statx = undefined;
        sys.fstatx(lg.store.dirfd, &st) catch return error.Log;
        const home = @as(u64, st.dev_major) << 32 | st.dev_minor;
        const uuid = r.host.desc(home, r.txdir).uuid orelse "-"; // (btrfs: a device per subvolume)
        var on: std.StringHashMapUnmanaged(bool) = .empty; // per directory
        for (r.p.steps, r.put, r.status) |s, *n, was| {
            if (was.tag == .done or was.tag == .failed or (s.kind != .restore and s.kind != .recreate and s.kind != .replace)) continue;
            const ob = r.m.obj(s.obj);
            const orig = ob.original orelse continue;
            if (s.ext == null) if (ob.final) |f| if (std.mem.eql(u8, Value.str(orig.get("sha256")) orelse "", Value.str(f.get("sha256")) orelse "")) continue;
            var d = std.fs.path.dirname(s.path) orelse "/";
            const g = try on.getOrPut(r.a, d);
            if (!g.found_existing) g.value_ptr.* = while (true) : (d = std.fs.path.dirname(d) orelse break false) {
                sys.statx(sys.AT_FDCWD, try r.host.sa.dupeSentinel(u8, d, 0), 0, &st) catch continue; // to be made: where its parent is
                const dev = @as(u64, st.dev_major) << 32 | st.dev_minor;
                break dev == home or std.mem.eql(u8, r.host.desc(dev, d).uuid orelse "", uuid);
            };
            if (g.value_ptr.*) n.* = std.mem.alignForward(u64, @intCast(Value.int(orig.get("size")) orelse 0), 4096);
            r.to_put += n.*;
        }
    }

    /// Step i's outcome.
    fn end(r: *Run, i: usize, st: Status) void {
        r.status[i] = st;
        if (st.tag == .failed) return;
        r.to_put -= r.put[i];
        r.put[i] = 0;
    }

    /// The object of step i holds the first bytes of its original, and an
    /// earlier try of the step began to write them: our own half file.
    fn half(r: *Run, i: usize, path: []const u8, o: u32) bool {
        const fd = sys.open(r.host.sa.dupeSentinel(u8, path, 0) catch return false, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch return false;
        defer sys.close(fd);
        return r.halfOf(i, fd, o);
    }

    fn halfOf(r: *Run, i: usize, fd: sys.fd_t, o: u32) bool {
        if (i >= r.wrote.len or !r.wrote[i]) return false;
        const blob = r.openBlob(Value.str(r.m.obj(o).original.?.get("sha256")) orelse return false) catch return false;
        defer sys.close(blob);
        _ = sys.lseek(fd, 0, 0) catch return false;
        const mid = r.host.buf.len / 2;
        while (true) {
            const n = sys.read(fd, r.host.buf[0..mid]) catch return false;
            if (n == 0) return true;
            const w = sys.read(blob, r.host.buf[mid..][0..n]) catch return false;
            if (!std.mem.eql(u8, r.host.buf[0..n], r.host.buf[mid..][0..w])) return false;
        }
    }

    fn tick(r: *Run, i: usize) void {
        if (r.progress_s == 0) return;
        const now = stats_mod.monoNs();
        if (r.progress_next_ns == 0) {
            r.progress_next_ns = now + r.progress_s * std.time.ns_per_s;
            return;
        }
        if (now < r.progress_next_ns) return;
        r.progress_next_ns = now + r.progress_s * std.time.ns_per_s;
        var b: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&b, "{s}step {d}/{d}\n", .{ r.progress_label, i + 1, r.p.steps.len }) catch return;
        sys.writeAll(1, line) catch {};
    }

    /// Steps run together: no two are related, so each one's evaluation is
    /// what the steps before the batch left, and their actions commute.
    /// Two steps are related when a path of one (`path`, `from` or `link`) is a
    /// path of the other, an ancestor or a descendant of one (a directory
    /// rename and a step beneath it), or when they share an object
    /// (`obj`, `displaces`, `other`: hard links of one inode are one
    /// object) or the live inode at one of their paths (a link made after
    /// the session). The source of a link is a path of its step: in one batch with
    /// the step that moves its directory it would be looked for at the old place.
    const Batch = struct {
        items: std.ArrayList(Item) = .empty,
        paths: std.StringHashMapUnmanaged(void) = .empty,
        above: std.StringHashMapUnmanaged(void) = .empty,
        objs: std.AutoHashMapUnmanaged(u32, void) = .empty,
        inodes: std.AutoHashMapUnmanaged([2]u64, void) = .empty,

        const Item = struct {
            i: usize,
            v: Verdict,
            out: enum { todo, skipped, failed, acted } = .todo,
            why: []const u8 = "",
            cleared_ia: bool = false,
            unsynced: bool = false,
        };

        fn related(b: *const Batch, p: []const u8, own: bool) bool {
            if (b.paths.contains(p) or !own and b.above.contains(p)) return true;
            var d = p;
            while (std.fs.path.dirname(d)) |up| : (d = up) if (b.paths.contains(up)) return true;
            return false;
        }

        fn objects(s: Step) [3]?u32 {
            return .{ s.obj, s.displaces, s.other };
        }

        /// The live inode at `p` (not a directory: those are not linked;
        /// their relations are the paths'), if any.
        fn inode(r: *Run, p: []const u8) Error!?[2]u64 {
            const st = (r.host.lookup(p, false) catch |e| switch (e) {
                // Nothing is changed through a path that cannot be looked
                // at: its own step is a conflict.
                error.Symlink, error.Unreadable => return null,
                else => return e,
            }) orelse return null;
            if (st.kind == .dir) return null;
            return .{ st.dev, st.ino };
        }

        /// `own`: what is beneath its path does not count.
        fn touches(b: *const Batch, r: *Run, s: Step, own: bool) Error!bool {
            if (b.related(s.path, own)) return true;
            if (s.link) |p| if (b.related(p, own)) return true;
            if (s.from) |f| if (b.related(f, own)) return true;
            for (objects(s)) |o| if (o) |x| if (b.objs.contains(x)) return true;
            const paths = [2]?[]const u8{ s.path, s.from };
            for (paths) |pp| if (pp) |p| if (try inode(r, p)) |k| if (b.inodes.contains(k)) return true;
            return false;
        }

        fn note(b: *Batch, a: std.mem.Allocator, p: []const u8) !void {
            try b.paths.put(a, p, {});
            var d = p;
            while (std.fs.path.dirname(d)) |up| : (d = up) try b.above.put(a, up, {});
        }

        fn add(b: *Batch, r: *Run, i: usize, v: Verdict, s: Step) Error!void {
            const a = r.a;
            try b.items.append(a, .{ .i = i, .v = v });
            try b.note(a, s.path);
            if (s.from) |f| try b.note(a, f);
            if (s.link) |p| try b.note(a, p);
            for (objects(s)) |o| if (o) |x| try b.objs.put(a, x, {});
            const paths = [2]?[]const u8{ s.path, s.from };
            for (paths) |pp| if (pp) |p| if (try inode(r, p)) |k| try b.inodes.put(a, k, {});
        }

        fn clear(b: *Batch) void {
            b.items.clearRetainingCapacity();
            b.paths.clearRetainingCapacity();
            b.above.clearRetainingCapacity();
            b.objs.clearRetainingCapacity();
            b.inodes.clearRetainingCapacity();
        }
    };

    /// One phase of step `it`; an error of its own (skipped, or failed: of
    /// the machine) is recorded in `it`, which then takes no further phase.
    fn attempt(r: *Run, it: *Batch.Item) Error!void {
        const s = r.p.steps[it.i];
        r.cleared_ia = false;
        r.log.?.no_room = false;
        sys.keep = if (r.phase == .log) 0 else sys.RESERVE; // restored files: no fixed size
        defer sys.keep = 0;
        r.act(it.i, s, it.v) catch |e| switch (e) {
            error.BlobCorrupt, error.BlobMissing, error.BlobUnread, error.TimesRefused, error.ExtInPlace => {
                it.out = .skipped;
                it.why = switch (e) {
                    error.BlobCorrupt => "saved original is corrupted (hash mismatch); nothing written",
                    error.BlobMissing => "saved original is missing",
                    error.BlobUnread => try std.fmt.allocPrint(r.a, "saved original cannot be read (errno {d})", .{r.blob_errno}),
                    error.ExtInPlace => "not put back from the package archive: other names share the file now (a file from a .deb is never written in place)",
                    else => "the directory is immutable or append-only (not planned to be cleared); its times are kept",
                };
                return;
            },
            error.Action => {
                it.out = .failed;
                it.why = r.failure orelse "error";
                r.failure = null;
                return;
            },
            else => return e,
        };
        if (r.cleared_ia) it.cleared_ia = true;
        // By hand (--force) somebody else's version goes only with a copy.
        if (r.phase == .log and r.mode == .force and it.v == .conflict and r.log.?.no_room and r.pend[it.i].how != .meta) {
            it.out = .failed;
            it.why = "changed after the session, and no room for a copy of it: make room, then run it again";
        }
    }

    /// Run a batch with its write-ahead batched (invariant 1 kept: every
    /// ordering a step had alone still holds, with shared syncs):
    ///   1. each step decided and logged: events held, blobs of what it
    ///      overwrites written unsynced;
    ///   2. the state dir's filesystem synced (blobs durable), then the
    ///      events written and synced: write-ahead before any action;
    ///   3. temp files of originals written, then their filesystems synced
    ///      (never a half-written object renamed into place);
    ///   4. the actions, then their filesystems synced;
    ///   5. `rb_done` per step (group-committed).
    /// A step that fails is left out, the others go on (no two of a batch
    /// are related) and it goes into `held`. Returns false when the run stops: the state dir's
    /// filesystem could not be synced.
    fn flush(r: *Run, lg: *Log, b: *Batch, held: *Batch) Error!bool {
        defer b.clear();
        defer r.phase = .all;
        const items = b.items.items;

        lg.store.defer_sync = true;
        lg.w.hold = true;
        // Stopped before the barrier: write what is held anyway (seq stays
        // contiguous). None of those steps acted, so a blob that is not
        // durable loses nothing; a resume captures again.
        errdefer abortHold(lg);
        r.phase = .log;
        for (items) |*it| try r.attempt(it);
        lg.store.defer_sync = false;
        r.phase = .all;
        sys.syncfs(lg.store.dirfd) catch {
            r.failure = try std.fmt.allocPrint(r.a, "syncfs of the state directory: errno {d}", .{sys.last_errno});
            abortHold(lg);
            return false;
        };
        lg.store.commitPending();
        lg.w.release() catch return error.Log;

        var any_temp = false;
        r.phase = .temp;
        for (items) |*it| {
            if (it.out != .todo) continue;
            try r.attempt(it);
            if (r.pend[it.i].tmp != null) any_temp = true;
        }
        r.phase = .all;
        if (any_temp) try r.syncOrFail(items);

        r.phase = .act;
        for (items) |*it| {
            if (it.out != .todo) continue;
            try r.attempt(it);
            if (it.out == .todo) it.out = .acted;
        }
        r.phase = .all;
        try r.syncOrFail(items);

        for (items) |*it| {
            const s = r.p.steps[it.i];
            switch (it.out) {
                .acted => {
                    var why: []const u8 = if (it.v == .conflict) it.v.conflict.why else "";
                    if (it.cleared_ia) why = try std.fmt.allocPrint(r.a, "{s}; immutable/append-only cleared", .{why});
                    r.end(it.i, .{ .tag = if (it.v == .conflict) .forced else .ran, .why = why });
                    r.failpoint(.before_rb_done, it.i);
                    try lg.done(it.i, s);
                },
                .skipped => {
                    r.end(it.i, .{ .tag = .skipped, .why = it.why });
                    try lg.skipped(it.i, s, it.why);
                },
                .failed => {
                    r.status[it.i] = .{ .tag = .failed, .why = it.why, .unsynced = it.unsynced };
                    try held.add(r, it.i, it.v, s);
                    try lg.skipped(it.i, s, it.why);
                },
                .todo => {},
            }
        }
        return true;
    }

    /// The batch's filesystems synced; else its steps failed: what they
    /// did may not be durable.
    fn syncOrFail(r: *Run, items: []Batch.Item) Error!void {
        if (try r.syncTargets(items)) return;
        for (items) |*it| if (it.out == .todo or it.out == .acted) {
            it.out = .failed;
            it.why = r.failure.?;
            it.unsynced = true;
        };
        r.failure = null;
    }

    fn abortHold(lg: *Log) void {
        lg.store.defer_sync = false;
        lg.store.pending.clearRetainingCapacity();
        lg.w.release() catch {};
    }

    /// syncfs every filesystem the steps' paths are on. False (and
    /// `failure`): their actions may not be durable, so none of them gets
    /// its rb_done (a resume finds them done).
    fn syncTargets(r: *Run, items: []const Batch.Item) Error!bool {
        var paths: std.ArrayList([]const u8) = .empty;
        for (items) |it| {
            // No rb_done follows for these, whatever is synced.
            if (it.out == .skipped or it.out == .failed) continue;
            try paths.appendSlice(r.host.sa, &.{ r.p.steps[it.i].path, r.p.steps[it.i].from orelse "" });
        }
        fsmap.onDisk(r.host.sa, paths.items) catch {
            r.failure = try std.fmt.allocPrint(r.a, "syncfs for {s}: errno {d}", .{ fsmap.not_on_disk, sys.last_errno });
            return false;
        };
        return true;
    }

    /// After every entry change, before i/a are set again: directories
    /// whose entries this rollback changed but no `times` step restored
    /// get the times they had when the rollback first changed them
    /// (`Log.kept`, from its `parent_before` records: a restore through a
    /// temp file changes its directory too); then directories recreated, or
    /// restored themselves, get their original times. Idempotent (a resumed run repeats it).
    fn endTimes(r: *Run, lg: *Log) Error!void {
        var dirs: std.ArrayList(u32) = .empty;
        var skip: std.StringHashMapUnmanaged(void) = .empty;
        for (r.p.steps, r.status) |s, st| {
            const good = st.tag == .ran or st.tag == .forced or st.tag == .done;
            if (!good) continue;
            if ((s.kind == .recreate or s.kind == .replace or s.kind == .restore and st.tag != .done) and std.mem.eql(u8, r.m.obj(s.obj).kind, "dir")) {
                try dirs.append(r.a, s.obj);
                try skip.put(r.a, s.path, {});
            }
            if (s.kind == .times and st.tag != .done) try skip.put(r.a, s.path, {});
        }
        try r.keptTimes(lg, &skip);
        r.dirTimes(dirs.items);
        r.failpoint(.after_end_times, 0);
    }

    fn keptTimes(r: *Run, lg: *Log, skip: *std.StringHashMapUnmanaged(void)) Error!void {
        for (lg.kept.items) |k| {
            if (skip.contains(k.path) or fsmap.silentAt(k.path) != null) continue;
            const pd = r.openParent(k.path) catch {
                r.failure = null;
                continue;
            };
            defer sys.close(pd.fd);
            const st = (r.host.lookup(k.path, false) catch null) orelse continue;
            if (st.dev != k.key[0] or st.ino != k.key[1]) continue; // not the directory recorded
            // Its entries changed in this rollback: its state at the end
            // goes into a `final`, also when its times are already back (a
            // run interrupted after putting them back, whose group-committed
            // `utimes` the crash lost). A later rollback of the session
            // (after `--to`) expects the directory as that `final` says.
            try lg.touch(k.path);
            if (st.mtime.sec == k.mtime.sec and st.mtime.nsec == k.mtime.nsec) continue;
            try lg.keptTimes(k.path);
            const ts = [2]sys.timespec{ .{ .sec = k.atime.sec, .nsec = k.atime.nsec }, .{ .sec = k.mtime.sec, .nsec = k.mtime.nsec } };
            sys.utimensat(pd.fd, pd.name, &ts, sys.AT_SYMLINK_NOFOLLOW) catch continue;
            const fd = sys.openat(pd.fd, pd.name, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch continue;
            defer sys.close(fd);
            sys.fsync(fd) catch {};
        }
    }

    /// Directories recreated before their entries: their times (and
    /// flags other than i/a) again, deepest first.
    fn dirTimes(r: *Run, dirs: []u32) void {
        std.mem.sort(u32, dirs, r, struct {
            fn deeper(rr: *Run, x: u32, y: u32) bool {
                return std.mem.count(u8, rr.p.start[x] orelse "", "/") > std.mem.count(u8, rr.p.start[y] orelse "", "/");
            }
        }.deeper);
        for (dirs) |o| {
            const p = r.p.start[o] orelse continue;
            const times = r.m.obj(o).origTimes() orelse continue;
            const pd = r.openParent(p) catch continue;
            defer sys.close(pd.fd);
            setTimes(pd.fd, pd.name, times) catch {};
            r.setFlags(pd.fd, pd.name, o) catch {
                r.failure = null;
            };
        }
    }

    const Parent = struct { fd: sys.fd_t, name: [:0]const u8 };

    fn openParent(r: *Run, path: []const u8) Error!Parent {
        const d = std.fs.path.dirname(path) orelse "/"; // (the parent of `/`: itself, its name there `.`)
        const z = try r.host.sa.dupeSentinel(u8, d, 0);
        const how = sys.OpenHow{ .flags = sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, .mode = 0, .resolve = sys.RESOLVE_NO_SYMLINKS };
        const fd = sys.openat2(sys.AT_FDCWD, z, &how) catch return r.fail("open {s}: errno {d}", .{ d, sys.last_errno });
        return .{ .fd = fd, .name = try r.host.sa.dupeSentinel(u8, if (path.len == 1) "." else std.fs.path.basename(path), 0) };
    }

    fn fail(r: *Run, comptime fmt: []const u8, args: anytype) error{ Action, OutOfMemory } {
        r.failure = try std.fmt.allocPrint(r.a, fmt, args);
        return error.Action;
    }

    fn tmpName(r: *Run, i: usize) ![:0]u8 {
        var rnd: [4]u8 = undefined;
        sys.getrandom(&rnd);
        return std.fmt.allocPrintSentinel(r.host.sa, ".hostgraph-rb-{d}-{x}", .{ i, rnd }, 0);
    }

    fn act(r: *Run, i: usize, s: Step, v: Verdict) Error!void {
        const lg = r.log.?;
        switch (s.kind) {
            .restore => try r.restore(i, s, v),
            .recreate, .replace => {
                const pd = try r.openParent(s.path);
                defer sys.close(pd.fd);
                // Directories too go through a temp name: a crash leaves a
                // leftover the resume recognises, never a half-made object
                // at the path.
                if (r.logs()) r.pend[i].over = (try r.host.lookup(s.path, false)) != null;
                try r.putOriginal(i, s, pd, r.pend[i].over);
            },
            .move => {
                const to = try r.openParent(s.path);
                defer sys.close(to.fd);
                const from = try r.openParent(s.from.?);
                defer sys.close(from.fd);
                if (r.logs()) {
                    r.pend[i].over = (try r.host.lookup(s.path, false)) != null;
                    try lg.rename(i, s, s.from.?, s.path, false);
                }
                if (r.acts()) {
                    const over = r.pend[i].over;
                    r.failpoint(.after_wal, i);
                    if (over) _ = r.clearIA(to.fd, to.name);
                    if (over) r.noteGone(to.fd, to.name, s.path);
                    sys.renameat2(from.fd, from.name, to.fd, to.name, if (over) 0 else sys.RENAME_NOREPLACE) catch
                        return r.fail("rename {s} -> {s}: errno {d}", .{ s.from.?, s.path, sys.last_errno });
                    try r.syncDir(to.fd);
                    try r.syncDir(from.fd);
                    r.failpoint(.after_rename, i);
                }
            },
            .exchange => {
                const pa = try r.openParent(s.path);
                defer sys.close(pa.fd);
                const pb = try r.openParent(s.from.?);
                defer sys.close(pb.fd);
                if (r.logs()) try lg.rename(i, s, s.path, s.from.?, true);
                if (r.acts()) {
                    r.failpoint(.after_wal, i);
                    sys.renameat2(pa.fd, pa.name, pb.fd, pb.name, sys.RENAME_EXCHANGE) catch
                        return r.fail("exchange {s} <-> {s}: errno {d}", .{ s.path, s.from.?, sys.last_errno });
                    try r.syncDir(pa.fd);
                    try r.syncDir(pb.fd);
                    r.failpoint(.after_rename, i);
                }
            },
            .remove, .unlink => {
                const pd = try r.openParent(s.path);
                defer sys.close(pd.fd);
                const dir = s.kind == .remove and std.mem.eql(u8, r.m.obj(s.obj).kind, "dir");
                if (r.logs()) try lg.mutation(i, s, if (dir) .rmdir else .unlink, s.path, .{ .capture = true });
                if (r.acts()) {
                    r.failpoint(.after_wal, i);
                    _ = r.clearIA(pd.fd, pd.name);
                    if (!dir) r.noteGone(pd.fd, pd.name, s.path);
                    sys.unlinkat(pd.fd, pd.name, if (dir) sys.AT_REMOVEDIR else 0) catch
                        return r.fail("remove {s}: errno {d}", .{ s.path, sys.last_errno });
                    try r.syncDir(pd.fd);
                }
            },
            .unflag => {
                const pd = try r.openParent(s.path);
                defer sys.close(pd.fd);
                try r.setIA(i, s, pd, null);
            },
            .flag => {
                const pd = try r.openParent(s.path);
                defer sys.close(pd.fd);
                try r.setIA(i, s, pd, s.flags);
            },
            .times => {
                const pd = try r.openParent(s.path);
                defer sys.close(pd.fd);
                const want = r.m.obj(s.obj).origTimes().?;
                if (r.logs()) try lg.mutation(i, s, .utimes, s.path, .{ .capture = true });
                if (r.acts()) {
                    r.failpoint(.after_wal, i);
                    setTimes(pd.fd, pd.name, want) catch {
                        if (sys.last_errno == sys.EPERM) return error.TimesRefused;
                        return r.fail("set times of {s}: errno {d}", .{ s.path, sys.last_errno });
                    };
                    if (r.syncsEach()) {
                        const fd = sys.openat(pd.fd, pd.name, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch
                            return r.fail("open {s}: errno {d}", .{ s.path, sys.last_errno });
                        defer sys.close(fd);
                        sys.fsync(fd) catch return r.fail("fsync {s}: errno {d}", .{ s.path, sys.last_errno });
                    }
                    r.failpoint(.after_rename, i);
                }
            },
            .keep => {},
        }
    }

    /// Clear i/a (`on` null) or set them to `on`, keeping every other
    /// flag; logged as `setattr` with the old and new flags, synced first.
    fn setIA(r: *Run, i: usize, s: Step, pd: Parent, on: ?u32) Error!void {
        const lg = r.log.?;
        if (r.phase == .temp) return;
        const fd = sys.openat(pd.fd, pd.name, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOFOLLOW | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch
            return r.fail("open {s} for flags: errno {d}", .{ s.path, sys.last_errno });
        defer sys.close(fd);
        const have = meta.getFlags(fd) orelse return r.fail("read flags of {s}", .{s.path});
        const want = (have & ~FL_IA) | (on orelse 0);
        if (want == have) return;
        if (r.logs()) try lg.flags(i, s, s.path, have, want);
        if (r.acts()) {
            r.failpoint(.after_wal, i);
            var v: u64 = want;
            _ = sys.ioctl(fd, sys.FS_IOC_SETFLAGS, @intFromPtr(&v)) catch return r.fail("set flags of {s}: errno {d}", .{ s.path, sys.last_errno });
            if (r.syncsEach()) sys.fsync(fd) catch return r.fail("fsync {s}: errno {d}", .{ s.path, sys.last_errno });
        }
    }

    /// Write object o's original next to `pd.name` under a temp name and
    /// rename it into place (over what is there when `over`).
    ///
    /// Log order: the temp's create (carrying `parent_before` when it is
    /// the directory's first entry change) and the rename's write-ahead
    /// event go first, synced together, before the temp exists: the
    /// directory's times record is durable before the directory changes,
    /// with no fsync of its own. The temp's identity follows group-
    /// committed (the rename event has no `id`); a lost one costs nothing:
    /// a resumed step finds a copy of the original at the path and counts
    /// it done, and `final` records what is there.
    fn putOriginal(r: *Run, i: usize, s: Step, pd: Parent, over: bool) Error!void {
        const lg = r.log.?;
        const pe = &r.pend[i];
        const ob = r.m.obj(s.obj);
        const orig = ob.original orelse Value.null;
        const kind = std.meta.stringToEnum(event.FileKind, ob.kind) orelse .file;
        var held: ?sys.fd_t = null;
        defer if (held) |fd| sys.close(fd);
        if (r.logs()) {
            pe.link_src = null;
            pe.unnamed = null;
            pe.changed = false;
            // The file itself, still at another name: the plan says which. Else the
            // file by its handle, at a name the log never mentions, or a name an earlier
            // step of the same object put back: the names of one inode before the
            // session are one again. A restore puts a copy where the original is gone.
            if (kind == .file and s.kind != .restore) {
                const l = if (s.link) |h| r.onHost(h) catch Look.absent else Look.absent;
                if (l == .live and r.holds(l, s.obj)) {
                    pe.link_src = try r.host.sa.dupeSentinel(u8, s.link.?, 0);
                    pe.sib_ino = l.live.st.ino;
                } else if (try r.unnamed(i, s, pd.fd)) |f| {
                    held = f.fd;
                    pe.unnamed = f.ctime;
                    pe.changed = f.changed;
                } else if (try r.siblingSource(i, s)) |src| {
                    pe.link_src = try r.host.sa.dupeSentinel(u8, src.path, 0);
                    pe.sib_ino = src.ino;
                }
            }
            // A missing or damaged blob skips the step before anything is
            // logged (no rename in the log that never happened).
            if (kind == .file and (pe.changed or pe.link_src == null and pe.unnamed == null)) try r.checkBlob(Value.str(orig.get("sha256")) orelse return error.BlobMissing);
            pe.tmp = try r.tmpName(i);
        }
        const tmp = pe.tmp.?;
        const tmp_path = try std.fs.path.join(r.host.sa, &.{ std.fs.path.dirname(s.path).?, tmp });
        if (r.logs()) {
            if (pe.link_src) |src| {
                try lg.mutation(i, s, .link, tmp_path, .{ .target = src });
            } else if (held) |fd| {
                try lg.mutation(i, s, .link, tmp_path, .{ .fd = fd });
            } else try lg.mutation(i, s, switch (kind) {
                .dir => .mkdir,
                .symlink => .symlink,
                else => .create,
            }, tmp_path, .{ .node = if (kind == .fifo) .fifo else null, .target = if (kind == .symlink) Value.str(orig.get("link")) else null });
            pe.created = lg.w.next_seq - 1;
            if (pe.changed) {
                // Before the temp name exists: the link alone gives the file a new ctime, and
                // from then on only this event and its copy tell it from somebody's change.
                try lg.mutation(i, s, .write, tmp_path, .{ .capture = true, .fd = held });
                if (i < r.wrote.len) r.wrote[i] = true;
            }
            try lg.rename(i, s, tmp_path, s.path, false);
        }
        if (r.temps()) {
            pe.linked = false;
            // (Opened again: a batch holds no file open per step.)
            const file = if (pe.unnamed != null) meta.openHandle(pd.fd, Value.str(orig.get("handle")).?, if (pe.changed) sys.O_WRONLY else sys.O_RDONLY) catch null else null;
            defer if (file) |fd| sys.close(fd);
            if (file) |fd| {
                // Somebody's change since it was checked is not overwritten either.
                var stx: sys.Statx = undefined;
                sys.fstatx(fd, &stx) catch return r.fail("look at the file of {s}: errno {d}", .{ s.path, sys.last_errno });
                if (std.meta.eql(event.Time.of(&stx.ctime), pe.unnamed.?)) {
                    if (sys.linkat(fd, "", pd.fd, tmp, sys.AT_EMPTY_PATH)) |_| pe.linked = true else |_| {}
                }
            } else if (pe.link_src) |src| {
                if (sys.linkat(sys.AT_FDCWD, src, pd.fd, tmp, 0)) |_| {
                    pe.linked = true;
                    // The inode checked when it was chosen (the source
                    // not replaced since)?
                    const st = try r.host.lookup(tmp_path, false);
                    const st_src = try r.host.lookup(src, false);
                    if (st == null or st_src == null or st.?.dev != st_src.?.dev or st.?.ino != st_src.?.ino or pe.sib_ino != st.?.ino) {
                        sys.unlinkat(pd.fd, tmp, 0) catch {};
                        pe.linked = false;
                    }
                } else |_| {}
            }
            if (!pe.linked and (pe.unnamed != null or pe.link_src != null)) {
                // A copy after all, logged as one (a leftover either way).
                try lg.mutation(i, s, .create, tmp_path, .{});
                pe.created = lg.w.next_seq - 1;
                try r.checkBlob(Value.str(orig.get("sha256")) orelse return error.BlobMissing);
            }
            // The content goes in before the file gets its name back: a kill at any point
            // leaves the step to do.
            const put = if (!pe.linked) r.writeOriginal(s.obj, pd.fd, tmp) else if (pe.changed) r.writeThrough(s, file.?, .{ .fd = pd.fd, .name = tmp }) else {};
            put catch |e| {
                sys.unlinkat(pd.fd, tmp, if (kind == .dir) sys.AT_REMOVEDIR else 0) catch {};
                // One identity per create, also for one that is gone again.
                lg.identity(i, s, tmp_path, s.obj, pe.created) catch {};
                return e;
            };
            try r.noteNew(i, s, tmp_path, s.obj, pe.created);
            r.failpoint(.after_temp_write, i);
        }
        if (r.acts()) {
            r.failpoint(.after_wal, i);
            if (over) _ = r.clearIA(pd.fd, pd.name);
            if (over) r.noteGone(pd.fd, pd.name, s.path);
            sys.renameat2(pd.fd, tmp, pd.fd, pd.name, if (over) 0 else sys.RENAME_NOREPLACE) catch {
                const e = sys.last_errno;
                sys.unlinkat(pd.fd, tmp, if (kind == .dir) sys.AT_REMOVEDIR else 0) catch {};
                return r.fail("rename into {s}: errno {d}", .{ s.path, e });
            };
            try r.syncDir(pd.fd);
            r.failpoint(.after_rename, i);
            if (kind != .dir and !pe.linked) try r.setFlags(pd.fd, pd.name, s.obj); // directories: at the end
            try r.learn(s.path, s.obj);
        }
    }

    const Unnamed = struct { fd: sys.fd_t, ctime: event.Time, changed: bool };

    /// The file of step i still has a name, which the log never mentions: it, open, when it
    /// is exactly as before the session, or as the session left it (`changed`). Else null:
    /// the step makes a copy, also where there is no handle, where the file cannot be reached
    /// by it (ESTALE does not prove that it is gone), and where it cannot be read, or not
    /// written (a program runs from it). One from a kept .deb is never written in place.
    fn unnamed(r: *Run, i: usize, s: Step, at: sys.fd_t) Error!?Unnamed {
        const ob = r.m.obj(s.obj);
        const orig = ob.original orelse return null;
        const h = Value.str(orig.get("handle")) orelse return null;
        const fd = meta.openHandle(at, h, sys.O_RDONLY) catch return null;
        var ok = false;
        defer if (!ok) sys.close(fd);
        const st = r.host.stateOf(fd, s.path, true) catch |e| return if (e == error.OutOfMemory) e else null;
        const l = Look{ .live = .{ .st = st, .path = s.path } };
        if (st.nlink == 0 or (st.ia orelse 0) & FL_IA != 0 or !r.holds(l, s.obj)) return null;
        const changed = r.vsOriginal(l, s.obj) != null;
        if (changed) {
            if (s.ext != null or !ob.touched or orig.get("sha256") == null or !r.asLeft(i, fd, &st, s.obj)) return null;
            sys.close(meta.openHandle(at, h, sys.O_WRONLY) catch return null);
        }
        ok = true;
        return .{ .fd = fd, .ctime = st.ctime, .changed = changed };
    }

    /// Nobody but the session changed the file open at `fd`, which has no `final` event (no
    /// name of it was in the log at the end): somebody's change is never overwritten. By
    /// its ctime; or an earlier try of step i began to write it, and it holds what that
    /// try saved, or the first bytes of the original.
    fn asLeft(r: *Run, i: usize, fd: sys.fd_t, st: *const live.State, o: u32) bool {
        const ended = (@import("../view/model.zig").parseTsMs(r.m.ended_ts) orelse 0) * std.time.ns_per_ms;
        // (`ts` is cut to milliseconds.)
        if (if (r.m.ended) endstate.ns(st.ctime) <= ended + std.time.ns_per_ms else beforeEnd(st.ctime, ended, r.ctime_window_ns)) return true;
        if (i >= r.wrote.len or !r.wrote[i]) return false;
        if (st.sha256) |sha| if (r.log.?.store.holds(&sha)) return true;
        return r.halfOf(i, fd, o);
    }

    /// The original into the file open at `fd`, whose temp name is `t`.
    fn writeThrough(r: *Run, s: Step, fd: sys.fd_t, t: Parent) Error!void {
        const blob = try r.checkedBlob(Value.str(r.m.obj(s.obj).original.?.get("sha256")).?);
        defer sys.close(blob);
        sys.ftruncate(fd, 0) catch return r.fail("truncate the file of {s}: errno {d}", .{ s.path, sys.last_errno });
        try r.copy(blob, fd, s.path);
        if (r.syncsEach()) sys.fsync(fd) catch return r.fail("fsync {s}: errno {d}", .{ s.path, sys.last_errno });
        try r.applyMeta(t.fd, t.name, s.obj, true);
    }

    /// The name an earlier step of the plan put s's object back at, when it
    /// holds a file exactly like the original (content, metadata, mtime):
    /// s's put is then a hard link of it, in any directory, so the names
    /// of one inode before the session are one inode again. Only for files
    /// that had other names (`nlink`) and no immutable or append-only flag
    /// (`link` refuses those: EPERM). The earliest such step; rollback.sh
    /// does the same (`sib_src`). The plan says it too (`Step.link`); this helps when
    /// somebody replaced that source since, and for a kept .deb's files.
    fn siblingSource(r: *Run, i: usize, s: Step) Error!?struct { path: []const u8, ino: u64 } {
        const li = try r.linkIndex();
        for (li.others(r.m, r.p, i)) |j| {
            if (j >= i) break;
            const t = r.p.steps[j];
            if (std.mem.eql(u8, t.path, s.path)) continue;
            switch (r.status[j].tag) {
                .ran, .forced, .done => {},
                else => continue,
            }
            const st = r.host.lookup(t.path, true) catch continue orelse continue;
            if (st.kind != .file) continue;
            if (r.vsOriginal(.{ .live = .{ .st = st, .path = t.path } }, s.obj) != null) continue;
            return .{ .path = t.path, .ino = st.ino };
        }
        return null;
    }

    pub fn linkIndex(r: *Run) Error!*const planmod.LinkIndex {
        if (r.link_index == null) r.link_index = try planmod.LinkIndex.build(r.a, r.m, r.p);
        return &r.link_index.?;
    }

    /// The undo blob `sha` exists and has that hash.
    fn checkBlob(r: *Run, sha: []const u8) Error!void {
        sys.close(try r.checkedBlob(sha));
    }

    /// The undo blob `sha`, its hash checked, open at its start. One that
    /// cannot be read is not missing; unattended it is tried again.
    fn checkedBlob(r: *Run, sha: []const u8) Error!sys.fd_t {
        while (true) return r.checkedOnce(sha) catch |e| {
            if (e == error.BlobUnread and r.host.again()) continue;
            return e;
        };
    }

    fn checkedOnce(r: *Run, sha: []const u8) Error!sys.fd_t {
        const blob = try r.openBlob(sha);
        errdefer sys.close(blob);
        switch (hashpool.hashOpen(blob, r.host.buf)) {
            .ok => |got| if (!std.mem.eql(u8, &got, sha)) return error.BlobCorrupt,
            .failed => |e| {
                r.blob_errno = e;
                return error.BlobUnread;
            },
        }
        _ = sys.lseek(blob, 0, 0) catch return r.blobUnread();
        return blob;
    }

    fn blobUnread(r: *Run) Error {
        r.blob_errno = sys.last_errno;
        return error.BlobUnread;
    }

    fn restore(r: *Run, i: usize, s: Step, v: Verdict) Error!void {
        const lg = r.log.?;
        const pd = try r.openParent(s.path);
        defer sys.close(pd.fd);
        const pe = &r.pend[i];
        if (r.logs()) try r.restoreHow(s, v, pe);
        switch (pe.how) {
            .meta => {
                if (r.logs()) try lg.mutation(i, s, .setattr, s.path, .{ .capture = true });
                if (r.acts()) {
                    r.failpoint(.after_wal, i);
                    _ = r.clearIA(pd.fd, pd.name);
                    try r.applyMeta(pd.fd, pd.name, s.obj, true);
                }
            },
            .in_place => try r.writeInPlace(i, s, pd),
            .put => r.putOriginal(i, s, pd, pe.over) catch |e| {
                if (e == error.Action and std.mem.endsWith(u8, r.failure orelse "", "errno 16") and pe.in_place_ok) {
                    // A mount point (EBUSY on rename): restore in place,
                    // with its own write-ahead.
                    r.failure = null;
                    const saved = r.phase;
                    r.phase = .all;
                    defer r.phase = saved;
                    return r.writeInPlace(i, s, pd);
                }
                return e;
            },
            .none => unreachable,
        }
    }

    /// How a restore puts the original back, from the live object now.
    fn restoreHow(r: *Run, s: Step, v: Verdict, pe: *Pend) Error!void {
        const orig = r.m.obj(s.obj).original.?;
        const cur = try (if (v == .conflict) r.host.lookupForced(s.path) else r.host.lookup(s.path, true)) orelse {
            // Forced over a missing file: put the original back.
            pe.* = .{ .how = .put, .over = false };
            return;
        };
        const kind = Value.str(orig.get("kind")) orelse "file";
        const same_kind = std.mem.eql(u8, kind, @tagName(cur.kind));
        const content_differs = blk: {
            if (!same_kind) break :blk true;
            if (cur.kind == .symlink) break :blk !std.mem.eql(u8, Value.str(orig.get("link")) orelse "", cur.link orelse "");
            if (cur.kind != .file) break :blk false;
            const want = Value.str(orig.get("sha256")) orelse break :blk false;
            break :blk cur.sha256 == null or !std.mem.eql(u8, want, &cur.sha256.?);
        };
        const foreign = v == .conflict and !r.holds(.{ .live = .{ .st = cur, .path = s.path } }, s.obj);
        if (!content_differs and !foreign) {
            pe.* = .{ .how = .meta };
            return;
        }
        // In place when other names share the inode (they get the content
        // back too) and it is still the original object; else atomic.
        if (cur.kind == .file and same_kind and cur.nlink > 1 and !foreign) {
            if (s.ext != null) return error.ExtInPlace;
            pe.* = .{ .how = .in_place };
            return;
        }
        pe.* = .{ .how = .put, .over = true, .in_place_ok = cur.kind == .file and same_kind and s.ext == null };
    }

    fn writeInPlace(r: *Run, i: usize, s: Step, pd: Parent) Error!void {
        const lg = r.log.?;
        if (r.phase == .temp) return;
        const sha = Value.str(r.m.obj(s.obj).original.?.get("sha256")).?;
        // Verified before truncating anything (and before logging it).
        const blob = try r.checkedBlob(sha);
        defer sys.close(blob);
        if (r.logs()) try lg.mutation(i, s, .write, s.path, .{ .capture = true });
        if (r.logs() and i < r.wrote.len) r.wrote[i] = true;
        if (!r.acts()) return;
        r.failpoint(.after_wal, i);
        _ = r.clearIA(pd.fd, pd.name);
        const fd = sys.openat(pd.fd, pd.name, sys.O_WRONLY | sys.O_TRUNC | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch
            return r.fail("open {s} for writing: errno {d}", .{ s.path, sys.last_errno });
        defer sys.close(fd);
        try r.copy(blob, fd, s.path);
        if (r.syncsEach()) sys.fsync(fd) catch return r.fail("fsync {s}: errno {d}", .{ s.path, sys.last_errno });
        try r.applyMeta(pd.fd, pd.name, s.obj, true);
    }

    fn openBlob(r: *Run, sha: []const u8) Error!sys.fd_t {
        if (sha.len != 64) return error.BlobMissing;
        for (sha) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.BlobMissing;
        const p = try std.fmt.allocPrintSentinel(r.host.sa, "{s}/undo/{s}/{s}", .{ r.txdir, sha[0..2], sha }, 0);
        return sys.open(p, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch {
            if (sys.last_errno != sys.ENOENT) return r.blobUnread();
            // A member staged from a kept .deb (D24).
            const q = try std.fmt.allocPrintSentinel(r.host.sa, "{s}/members/{s}", .{ r.txdir, sha }, 0);
            return sys.open(q, sys.O_RDONLY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch
                return if (sys.last_errno == sys.ENOENT) error.BlobMissing else r.blobUnread();
        };
    }

    fn copy(r: *Run, from: sys.fd_t, to: sys.fd_t, what: []const u8) Error!void {
        while (true) {
            // The file is truncated already: a step that failed, not one skipped.
            const n = sys.read(from, r.host.buf) catch return r.fail("read the saved original of {s}: errno {d}", .{ what, sys.last_errno });
            if (n == 0) break;
            sys.writeAll(to, r.host.buf[0..n]) catch return r.fail("write {s}: errno {d}", .{ what, sys.last_errno });
        }
    }

    /// Create `name` in `dirfd` as object o's original: content (hash
    /// verified while copying), then metadata.
    fn isExtObj(r: *Run, o: u32) bool {
        for (r.p.steps) |st| if (st.ext != null and st.obj == o) return true;
        return false;
    }

    fn writeOriginal(r: *Run, o: u32, dirfd: sys.fd_t, name: [:0]const u8) Error!void {
        const orig = r.m.obj(o).original.?;
        const kind = Value.str(orig.get("kind")) orelse "file";
        if (std.mem.eql(u8, kind, "file")) {
            const sha = Value.str(orig.get("sha256")) orelse return error.BlobMissing;
            const blob = try r.openBlob(sha);
            defer sys.close(blob);
            const fd = sys.openat(dirfd, name, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o600) catch
                return r.fail("create temp file: errno {d}", .{sys.last_errno});
            defer sys.close(fd);
            if (r.test_ext_err == .enospc and r.isExtObj(o)) return r.fail("write temp file: errno {d} (failpoint boot-ext-enospc)", .{28});
            var hs = @import("../sha256.zig").Sha256.init();
            while (true) {
                const n = sys.read(blob, r.host.buf) catch return r.blobUnread();
                if (n == 0) break;
                hs.update(r.host.buf[0..n]);
                sys.writeAll(fd, r.host.buf[0..n]) catch return r.fail("write temp file: errno {d}", .{sys.last_errno});
            }
            if (!std.mem.eql(u8, &hs.finalHex(), sha)) return error.BlobCorrupt;
            if (r.syncsEach()) sys.fsync(fd) catch return r.fail("fsync temp file: errno {d}", .{sys.last_errno});
        } else if (std.mem.eql(u8, kind, "symlink")) {
            const target = try r.host.sa.dupeSentinel(u8, Value.str(orig.get("link")) orelse return error.BlobMissing, 0);
            sys.symlinkat(target, dirfd, name) catch return r.fail("symlink: errno {d}", .{sys.last_errno});
        } else if (std.mem.eql(u8, kind, "fifo")) {
            sys.mknodat(dirfd, name, sys.S_IFIFO | 0o600, 0) catch return r.fail("mkfifo: errno {d}", .{sys.last_errno});
        } else if (std.mem.eql(u8, kind, "dir")) {
            sys.mkdirat(dirfd, name, 0o700) catch return r.fail("mkdir: errno {d}", .{sys.last_errno});
        } else return r.fail("cannot create a {s}", .{kind});
        try r.applyMeta(dirfd, name, o, false);
    }

    /// Owner, mode, xattrs, times, then (`flags`) inode flags and project
    /// id, from o's original. Flags come last and separately: an
    /// append-only or immutable file can be neither renamed into place nor
    /// changed, and an immutable directory cannot get entries.
    fn applyMeta(r: *Run, dirfd: sys.fd_t, name: [:0]const u8, o: u32, flags: bool) Error!void {
        const orig = r.m.obj(o).original.?;
        const kind = Value.str(orig.get("kind")) orelse "file";
        const is_link = std.mem.eql(u8, kind, "symlink");
        const uid: u32 = @intCast(Value.int(orig.get("uid")) orelse 0);
        const gid: u32 = @intCast(Value.int(orig.get("gid")) orelse 0);
        sys.fchownat(dirfd, name, uid, gid, sys.AT_SYMLINK_NOFOLLOW) catch return r.fail("chown {s}: errno {d}", .{ name, sys.last_errno });
        if (!is_link) if (Value.int(orig.get("mode"))) |m| {
            sys.fchmodat(dirfd, name, @intCast(m)) catch return r.fail("chmod {s}: errno {d}", .{ name, sys.last_errno });
        };
        if (orig.get("xattrs")) |xv| if (xv.isObject()) try r.setXattrs(dirfd, name, xv, orig.get("xattrs_unreadable"));
        setTimes(dirfd, name, orig) catch return r.fail("set times of {s}: errno {d}", .{ name, sys.last_errno });
        if (flags) try r.setFlags(dirfd, name, o);
    }

    fn setFlags(r: *Run, dirfd: sys.fd_t, name: [:0]const u8, o: u32) Error!void {
        const orig = r.m.obj(o).original.?;
        const kind = Value.str(orig.get("kind")) orelse "file";
        const is_reg_or_dir = std.mem.eql(u8, kind, "file") or std.mem.eql(u8, kind, "dir");
        if (!is_reg_or_dir) return;
        const want_flags = Value.int(orig.get("flags"));
        const want_proj = if (orig.get("fsx")) |fx| Value.int(fx.get("projid")) else null;
        if (want_flags == null and want_proj == null) return;
        const fd = sys.openat(dirfd, name, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOFOLLOW | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch
            return r.fail("open {s} for flags: errno {d}", .{ name, sys.last_errno });
        defer sys.close(fd);
        if (want_proj) |pj| if (meta.getFsx(fd)) |fx| if (fx.projid != pj) {
            var x = sys.FsXattr{};
            _ = sys.ioctl(fd, sys.FS_IOC_FSGETXATTR, @intFromPtr(&x)) catch {};
            x.projid = @intCast(pj);
            _ = sys.ioctl(fd, sys.FS_IOC_FSSETXATTR, @intFromPtr(&x)) catch return r.fail("set project id of {s}: errno {d}", .{ name, sys.last_errno });
        };
        if (want_flags) |wf| if (meta.getFlags(fd)) |have| {
            // i/a only through `flag` steps, at the end.
            const mod = live.FLAGS_MODIFIABLE & ~FL_IA;
            const nf = (have & ~mod) | (@as(u32, @intCast(wf)) & mod);
            if (nf != have) {
                var v: u64 = nf;
                _ = sys.ioctl(fd, sys.FS_IOC_SETFLAGS, @intFromPtr(&v)) catch return r.fail("set flags of {s}: errno {d}", .{ name, sys.last_errno });
            }
        };
    }

    fn setXattrs(r: *Run, dirfd: sys.fd_t, name: [:0]const u8, xv: Value, unreadable: ?Value) Error!void {
        const p = try std.fmt.allocPrintSentinel(r.host.sa, "/proc/self/fd/{d}/{s}", .{ dirfd, name }, 0);
        const skip = struct {
            fn f(u: ?Value, n: []const u8) bool {
                const v = u orelse return false;
                return v.isObject() and v.get(n) != null;
            }
        }.f;
        // Remove what the original did not have.
        var lb: [65536]u8 = undefined;
        const n = sys.llistxattr(p, &lb) catch 0;
        var it = std.mem.splitScalar(u8, lb[0..n], 0);
        while (it.next()) |x| {
            if (x.len == 0 or skip(unreadable, x) or xv.get(x) != null) continue;
            const xz = try r.host.sa.dupeSentinel(u8, x, 0);
            sys.lremovexattr(p, xz) catch return r.fail("remove xattr {s} of {s}: errno {d}", .{ x, name, sys.last_errno });
        }
        const dec = std.base64.standard.Decoder;
        var fields = jsonread.Fields.of(xv);
        while (fields.next()) |f| {
            const b64 = Value.str(f.value) orelse continue;
            const val = try r.host.sa.alloc(u8, dec.calcSizeForSlice(b64) catch continue);
            dec.decode(val, b64) catch continue;
            const xz = try r.host.sa.dupeSentinel(u8, f.key, 0);
            sys.lsetxattr(p, xz, val) catch return r.fail("set xattr {s} of {s}: errno {d}", .{ f.key, name, sys.last_errno });
        }
    }

    /// Clear immutable/append-only on `name` (they block every change).
    /// Only ever does something when a conflict is forced: otherwise an
    /// `unflag` step cleared them, or the flags were checked unchanged.
    fn clearIA(r: *Run, dirfd: sys.fd_t, name: [:0]const u8) bool {
        const fd = sys.openat(dirfd, name, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOFOLLOW | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch return false;
        defer sys.close(fd);
        const f = meta.getFlags(fd) orelse return false;
        if (f & (live.FS_IMMUTABLE_FL | live.FS_APPEND_FL) == 0) return false;
        var v: u64 = f & ~(live.FS_IMMUTABLE_FL | live.FS_APPEND_FL);
        _ = sys.ioctl(fd, sys.FS_IOC_SETFLAGS, @intFromPtr(&v)) catch return false;
        r.cleared_ia = true;
        return true;
    }

    fn syncDir(r: *Run, fd: sys.fd_t) Error!void {
        if (!r.syncsEach()) return;
        sys.fsync(fd) catch return r.fail("fsync of a directory: errno {d}", .{sys.last_errno});
    }

    /// Object o now lives at `path` as a new inode: expect that identity.
    fn learn(r: *Run, path: []const u8, o: u32) Error!void {
        const st = try r.host.lookup(path, false) orelse return;
        try r.addCopy(o, live.Want.ofState(&st));
    }

    /// Object o is (also) the object `w`, put back by this rollback.
    pub fn addCopy(r: *Run, o: u32, w: live.Want) Error!void {
        if (r.want[o]) |old| try r.copies.append(r.a, .{ .o = o, .w = old });
        r.want[o] = w;
    }

    fn noteNew(r: *Run, i: usize, s: Step, path: []const u8, o: u32, of: u64) Error!void {
        try r.learn(path, o);
        try r.log.?.identity(i, s, path, o, of);
    }

    // ---------------------------------------------------------- verify

    /// The state this plan left, as `final` event lines, for a rollback
    /// that `rollback.sh` finished: it records nothing, so a later rollback
    /// of the session cannot read the state from its log (docs/rollback.md
    /// -> Chains). `check` must have run. Taken from the host now, for the
    /// paths of the steps found done as planned (and the parents of those
    /// that change directory entries), except paths changed (ctime) after
    /// the script's end (`end_ms`, whole seconds): those keep the state the
    /// session left, so a later step finds them changed (a conflict, or a
    /// directory's times kept).
    /// The state a rollback finished by `rollback.sh` left, as `final`
    /// events: the paths of the steps found done, as they are now, if
    /// their ctime is clearly before the script's end (`end_ns`, minus the
    /// coarse clock's window: a ctime within it may be a change after the
    /// script; such a path keeps its earlier expectation, a conflict).
    pub fn endState(r: *Run, end_ns: i64, window_ns: i64) Error![]const u8 {
        var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (r.p.steps, r.status, 0..) |s, st, i| {
            if (st.tag != .done or st.why.len > 0) continue;
            switch (s.kind) {
                .keep => continue,
                .times, .flag, .unflag => try paths.put(r.a, s.path, {}),
                .restore, .recreate, .replace, .move, .exchange, .remove, .unlink => {
                    try paths.put(r.a, s.path, {});
                    if (r.nowAt(i, s.path)) |p| try paths.put(r.a, p, {}) else |e| if (e != error.Unreadable) return e;
                    try paths.put(r.a, std.fs.path.dirname(s.path) orelse "/", {});
                    if (s.from) |f| {
                        try paths.put(r.a, f, {});
                        try paths.put(r.a, std.fs.path.dirname(f) orelse "/", {});
                    }
                },
            }
        }
        var out: std.ArrayList(u8) = .empty;
        for (paths.keys()) |p| {
            var id: ?event.Id = null;
            const st = r.host.finalState(p, &id) catch continue;
            if (st) |b| if (b.ctime) |ct| if (!beforeEnd(ct, end_ns, window_ns)) continue;
            const e = event.Event{ .step = 0, .pid = 0, .chain = &.{}, .op = .final, .path = p, .state = st, .id = id };
            try event.encode(&out, r.a, e);
            try out.append(r.a, '\n');
        }
        return out.items;
    }

    pub const Mismatch = struct { path: []const u8, why: []const u8 };

    /// A file that had several names before the session, put back
    /// anew at the names the log knows, whose names are not one inode
    /// now as before (content and metadata are back either way): `names`
    /// hold the file put back first, `separate` are other inodes (a link
    /// that could not be made), `nlink_before` > `nlink_now` when the
    /// file had names the log never mentions (not proven, not linked).
    pub const LinkNote = struct {
        names: []const []const u8,
        separate: []const []const u8,
        nlink_before: u64,
        nlink_now: u64,
        obj: u32,
        /// The names all its files have now, counted once per file.
        nlink_all: u64,
    };

    /// After a run: the link notes of the files it put back (steps that
    /// ran, were forced or found done).
    pub fn linkNotes(r: *Run) Error![]const LinkNote {
        const a = r.a;
        const li = try r.linkIndex();
        var out: std.ArrayList(LinkNote) = .empty;
        var it = li.names.iterator();
        var firsts: std.ArrayList(usize) = .empty;
        while (it.next()) |e| try firsts.append(a, e.value_ptr.items[0]);
        std.mem.sort(usize, firsts.items, {}, std.sort.asc(usize));
        for (firsts.items) |k0| {
            const s0 = r.p.steps[k0];
            const l = li.others(r.m, r.p, k0);
            if (l.len == 0) continue;
            switch (r.status[k0].tag) {
                .ran, .forced, .done => {},
                else => continue,
            }
            const before = li.preNlink(s0.obj);
            const st0 = r.host.lookup(s0.path, false) catch continue orelse continue;
            var names: std.ArrayList([]const u8) = .empty;
            var sep: std.ArrayList([]const u8) = .empty;
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            try seen.put(a, st0.ino, {});
            var all: u64 = st0.nlink;
            try names.append(a, s0.path);
            for (l[1..]) |j| {
                const t = r.p.steps[j];
                switch (r.status[j].tag) {
                    .ran, .forced, .done => {},
                    else => continue,
                }
                const st = r.host.lookup(t.path, false) catch continue orelse continue;
                if (!(try seen.getOrPut(a, st.ino)).found_existing) all += st.nlink;
                if (st.dev == st0.dev and st.ino == st0.ino) try names.append(a, t.path) else try sep.append(a, t.path);
            }
            if (sep.items.len == 0 and st0.nlink >= before) continue;
            try out.append(a, .{ .names = names.items, .separate = sep.items, .nlink_before = before, .nlink_now = st0.nlink, .obj = s0.obj, .nlink_all = all });
        }
        return out.items;
    }

    pub const Stray = struct { obj: u32, path: []const u8 };

    /// The files that the session changed in place and that had a name the log never
    /// mentions, put back anew: that name keeps the session's file. Also those an earlier
    /// rollback put back (`from.jsonl`): it is part of the state it left, and still so
    /// when there is nothing left to do (a 4 is not followed by a 0). Whether there is such
    /// a name the log decides (`Plan.known`), never what is not found on the disk.
    pub fn strays(r: *Run) Error![]const Stray {
        var out: std.ArrayList(Stray) = .empty;
        for (r.m.objs.items, 0..) |*o, i| if (o.stray) try out.append(r.a, .{ .obj = @intCast(i), .path = o.original_path });
        for (try r.linkNotes()) |x| {
            const o = r.m.obj(x.obj);
            if (!o.stray and o.touched and x.nlink_before > @max(x.nlink_all, r.p.known[x.obj])) try out.append(r.a, .{ .obj = x.obj, .path = x.names[0] });
        }
        return out.items;
    }

    /// Said at every end of a rollback, also when there was nothing left to do.
    pub fn sayStrays(r: *Run, out: *std.ArrayList(Mismatch)) Error!void {
        for (try r.strays()) |x| try out.append(r.a, .{ .path = x.path, .why = "changed in the session and had another name, which the log never mentions: that name may still hold the change" });
    }

    /// Compare the host with the target state: every pre-session object a
    /// step put back is at its start path (and, if restored, equals its
    /// original); every name a step removed is gone. Only steps that ran or
    /// were already done count; a skipped step's objects are not checked.
    pub fn verify(r: *Run, out: *std.ArrayList(Mismatch)) Error!usize {
        r.ops.clear();
        r.strict = true;
        defer r.strict = false;
        const n = r.m.objs.items.len;
        const ok = try r.a.alloc(bool, n);
        const check_content = try r.a.alloc(bool, n);
        @memset(ok, true);
        @memset(check_content, false);
        for (r.p.steps, r.status) |s, st| {
            // run-config after a reboot: not put back, not checked.
            const good = (st.tag == .ran or st.tag == .done or st.tag == .forced) and !(r.boot_changed and s.touches(.run_config));
            inline for (.{ "obj", "other" }) |f| {
                const x: ?u32 = @field(s, f);
                if (x) |o| {
                    if (!good) ok[o] = false;
                    if (s.kind == .restore or s.kind == .recreate or s.kind == .replace) check_content[o] = true;
                }
            }
        }
        var full: std.ArrayList([]const u8) = .empty;
        for (r.p.start, ok, check_content) |p, good, c| if (p) |x| if (good and c) try full.append(r.a, x);
        var pass: live.Pass = undefined;
        try pass.begin(&r.host, full.items);
        defer pass.end();
        var verified: usize = 0;
        for (0..n) |i| {
            pass.next();
            const o: u32 = @intCast(i);
            const p = r.p.start[o] orelse continue;
            if (!ok[o]) continue;
            const l = r.look(p, check_content[o]) catch {
                try out.append(r.a, .{ .path = p, .why = "cannot examine" });
                continue;
            };
            // A file rewritten with the same content after the rollback
            // put it back (sameContent): its content, not its identity
            // or times.
            var same = false;
            if (o < r.same_content.len and r.same_content[o] and l == .live) if (r.m.obj(o).original) |orig| {
                same = live.differsExcept(r.host.sa, &l.live.st, orig, false, 0) == null;
            };
            if (!same and !r.holds(l, o)) {
                if (!(check_content[o] and l != .absent and r.vsOriginal(l, o) == null)) {
                    try out.append(r.a, .{ .path = p, .why = if (l == .absent) "missing" else "another object is there" });
                    continue;
                }
            }
            if (check_content[o] and !same) if (r.vsOriginal(l, o)) |d| {
                try out.append(r.a, .{ .path = p, .why = try std.fmt.allocPrint(r.a, "{s} differs from the original", .{d}) });
                continue;
            };
            verified += 1;
        }
        // Every name the session took away or gave, also where the plan has
        // no step for it: what the plan does not know is not done.
        var out_of: std.StringHashMapUnmanaged(void) = .empty;
        for (r.p.left) |l| {
            try out_of.put(r.a, l.path, {});
            if (l.obj) |o| ok[o] = false;
        }
        for ([_]*const std.StringHashMapUnmanaged(u32){ &r.p.names, &r.m.names }, [_]*const std.StringHashMapUnmanaged(u32){ &r.m.names, &r.p.names }, [_]bool{ true, false }) |names, other, was| {
            var it = names.iterator();
            while (it.next()) |kv| {
                const path, const o = .{ kv.key_ptr.*, kv.value_ptr.* };
                if (path[0] != '/' or !ok[o] or out_of.contains(path)) continue;
                // As the session left it, and no step is about it. (What the session made had no name before.)
                const pre = r.m.obj(o).origin == .pre;
                if (if (pre) other.get(path) == o and !(was and r.p.start[o] != null) else was) continue;
                const l = r.look(path, false) catch |e| {
                    if (e != error.Symlink or was) try out.append(r.a, .{ .path = path, .why = "cannot examine" });
                    continue;
                };
                if (was and l == .absent) try out.append(r.a, .{ .path = path, .why = "missing" }) else if (!was and r.holds(l, o)) try out.append(r.a, .{ .path = path, .why = "still there" }) else verified += 1;
            }
        }
        try r.sayStrays(out);
        // Directory times put back (or found as the original already).
        for (r.p.steps, r.status) |s, st| {
            if (s.kind != .times) continue;
            if (r.boot_changed and s.touches(.run_config)) continue;
            if (!(st.tag == .ran or st.tag == .forced or (st.tag == .done and st.why.len == 0))) continue;
            const want = r.m.obj(s.obj).origTimes() orelse continue;
            const l = (r.timesDir(s) catch {
                try out.append(r.a, .{ .path = s.path, .why = "cannot examine" });
                continue;
            }) orelse continue;
            if (!sameTime(l.live.st.mtime, Value.str(want.get("mtime")))) {
                try out.append(r.a, .{ .path = s.path, .why = "mtime differs from the original" });
            } else verified += 1;
        }
        return verified;
    }
};

/// One path is at, beneath or above the other.
fn related(x: []const u8, y: []const u8) bool {
    return atOrBeneath(x, y) or atOrBeneath(y, x);
}

/// The coarse clock's resolution where the session ran (meta.json
/// `clock.coarse_res_ns`, rollback_data 2): a crashed session rolled back
/// after a reboot into a kernel with another HZ still uses its own tick.
pub fn recordedResolution(m: *const model.Model) ?i64 {
    const c = m.meta.get("clock") orelse return null;
    const n = Value.int(c.get("coarse_res_ns")) orelse return null;
    return if (n > 0) n else null;
}

/// File timestamps come from CLOCK_REALTIME_COARSE and lag the event
/// clock by up to about two of its ticks (measured: 6.4 ms with 4 ms ticks
/// on 6.12, 1.8 ms with 1 ms ticks on 7.0; docs/notes.md). The window is
/// three ticks plus the log's millisecond.
pub fn ctimeWindow(res_ns: i64) i64 {
    const tick = if (res_ns > 0) res_ns else 10_000_000;
    return 3 * tick + 1_000_000;
}

/// A crashed session (D4): `ctime` is at or after the last event's
/// timestamp, give or take the coarse clock's lag (`window_ns`). A ctime
/// in that window cannot be told from the session's own last change, so
/// it counts as changed after it.
/// A ctime clearly before `end_ns`: earlier than the coarse clock's
/// window before it. File times lag the clock that took `end_ns`, so a
/// change after it can carry a ctime up to the window before it.
fn beforeEnd(ctime: event.Time, end_ns: i64, window_ns: i64) bool {
    const c = ctime.sec * 1_000_000_000 + @as(i64, ctime.nsec);
    return c < end_ns - window_ns;
}

test "beforeEnd: the window errs toward conflict" {
    const t = std.testing;
    const w = ctimeWindow(4_000_000); // 13 ms
    const end: i64 = 100 * 1_000_000_000;
    try t.expect(beforeEnd(.{ .sec = 99, .nsec = 900_000_000 }, end, w));
    try t.expect(!beforeEnd(.{ .sec = 99, .nsec = 990_000_000 }, end, w)); // 10 ms before: may be after
    try t.expect(!beforeEnd(.{ .sec = 100, .nsec = 0 }, end, w));
    try t.expect(!beforeEnd(.{ .sec = 101, .nsec = 0 }, end, w));
}

test "Crash.parse" {
    const t = std.testing;
    const c = Crash.parse("after-rename:17", "kill").?;
    try t.expect(c.point == .after_rename and c.n == 17 and c.mode == .kill);
    try t.expect(Crash.parse("before-pending-removal", "sysrq").?.point == .before_pending_removal);
    try t.expect(Crash.parse("nowhere:1", "kill") == null);
    try t.expect(Crash.parse("after-wal:x", "kill") == null);
    try t.expect(Crash.parse("after-wal:1", "boom") == null);
}

fn atOrBeneath(p: []const u8, dir: []const u8) bool {
    return std.mem.eql(u8, p, dir) or model.isBeneath(p, dir);
}

fn rebase(a: std.mem.Allocator, p: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (p.len == from.len) return to;
    return std.mem.concat(a, u8, &.{ to, p[from.len..] });
}

/// A live time equals a recorded "sec.nsec".
fn sameTime(t: event.Time, rec: ?[]const u8) bool {
    const ts = parseTime(rec orelse return false) orelse return false;
    return ts.sec == t.sec and ts.nsec == t.nsec;
}

pub fn parseTime(s: []const u8) ?sys.timespec {
    const t = event.parseTime(s) orelse return null;
    return .{ .sec = t.sec, .nsec = t.nsec };
}

fn setTimes(dirfd: sys.fd_t, name: [:0]const u8, orig: Value) sys.Error!void {
    const at = parseTime(Value.str(orig.get("atime")) orelse return) orelse return;
    const mt = parseTime(Value.str(orig.get("mtime")) orelse return) orelse return;
    try sys.utimensat(dirfd, name, &.{ at, mt }, sys.AT_SYMLINK_NOFOLLOW);
}

// ------------------------------------------------------------------ log

/// The rollback transaction's event log and undo store.
pub const Log = struct {
    a: std.mem.Allocator,
    w: *writer_mod.Writer,
    store: *undo.Store,
    host: *live.Host,
    pid: i32,
    /// Paths this rollback touched (for its `final` events).
    touched: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Devices of the objects it logged (for its `filesystems`).
    devs: std.AutoArrayHashMapUnmanaged(u64, []const u8) = .empty,
    /// Directories (dev, ino) whose times are recorded (`parent_before`).
    parents: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
    /// The same, with the times and the directory's current path (moves
    /// by this rollback follow it): what `Run.endTimes` puts back.
    kept: std.ArrayList(Kept) = .empty,
    /// Called when a device is seen for the first time (meta.json rewrite).
    on_new_dev: ?*const fn (*Log) void = null,
    /// Called once, before the first event of a change to the host (a
    /// file, a link, a directory; not rb_done, identities, finals or
    /// commands): the boot split's `stepped` mark (R2). False: it could not
    /// be made durable, and nothing is changed.
    on_first_change: ?*const fn (*Log) bool = null,
    changed: bool = false,
    /// A boot part: its `rb_done` says so (cmd/rollback.zig loggedSteps).
    at_boot: bool = false,
    /// What was logged as taken away or overwritten without a copy, this
    /// run's and (`resumeLog`) an earlier one's: path -> why, step.
    no_copy: std.StringArrayHashMapUnmanaged(struct { why: []const u8, step: usize }) = .empty,
    /// The step being logged found no room for a copy.
    no_room: bool = false,
    ctx: ?*anyopaque = null,

    pub const Kept = struct { path: []const u8, key: [2]u64, atime: event.Time, mtime: event.Time };

    /// A recorded directory, from this log or (resuming) an earlier run's.
    pub fn keep(l: *Log, path: []const u8, key: [2]u64, atime: event.Time, mtime: event.Time) !bool {
        const g = try l.parents.getOrPut(l.a, key);
        if (g.found_existing) return false;
        try l.kept.append(l.a, .{ .path = try l.a.dupe(u8, path), .key = key, .atime = atime, .mtime = mtime });
        return true;
    }

    /// Paths of recorded directories at or beneath `from` now live
    /// beneath `to` (and the reverse, for an exchange).
    pub fn rebaseKept(l: *Log, from: []const u8, to: []const u8, exchange: bool) !void {
        for (l.kept.items) |*k| {
            if (atOrBeneath(k.path, from)) {
                k.path = try rebase(l.a, k.path, from, to);
            } else if (exchange and atOrBeneath(k.path, to)) k.path = try rebase(l.a, k.path, to, from);
        }
    }

    /// A directory's times put back by `Run.endTimes`: logged (its state
    /// captured) like any mutation, outside the plan's steps.
    pub fn keptTimes(l: *Log, path: []const u8) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .utimes, .path = path };
        try l.touch(path);
        var unc: ?[]const u8 = null;
        try l.capture(path, &e.before, &e.id, &unc);
        if (unc != null) e.before = null;
        try l.emit(e, false);
    }

    const Opts = struct {
        capture: bool = false,
        node: ?event.FileKind = null,
        target: ?[]const u8 = null,
        /// link, write: the file, when no name of it is known. (A `link` event with an `id`
        /// and no `target`: a rollback of this one puts the content back, then takes the
        /// name away, never the file's last: plan.Builder.dropName.)
        fd: ?sys.fd_t = null,
    };

    fn base(l: *Log, op: event.Op, path: ?[]const u8, i: usize, s: Step) event.Event {
        return .{ .step = s.step, .pid = l.pid, .chain = &.{}, .op = op, .path = path, .rb_step = @intCast(i), .rb_of = s.of };
    }

    fn noteDev(l: *Log, id: event.Id, path: []const u8) !void {
        const dev = @as(u64, id.dev_major) << 32 | id.dev_minor;
        if (l.devs.contains(dev)) return;
        try l.devs.put(l.a, dev, try l.a.dupe(u8, path));
        if (l.on_new_dev) |f| f(l);
    }

    /// State of `path` now, captured (content saved), and its identity.
    fn capture(l: *Log, path: []const u8, b: *?event.Before, id: *?event.Id, unc: *?[]const u8) Error!void {
        const fd = try l.host.openPath(path) orelse return;
        defer sys.close(fd);
        return l.captureFd(fd, path, b, id, unc);
    }

    fn captureFd(l: *Log, fd: sys.fd_t, path: []const u8, b: *?event.Before, id: *?event.Id, unc: *?[]const u8) Error!void {
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return error.Unreadable;
        id.* = meta.idOfFd(fd, &stx);
        try l.noteDev(id.*.?, path);
        b.* = try l.host.snapshot(fd, path, l.store, unc);
        if (unc.*) |why| l.no_room = std.mem.endsWith(u8, why, "errno 28") or std.mem.endsWith(u8, why, "errno 122");
    }

    /// The times of the directory holding `path` on its first entry change
    /// (as a session records them), so a rollback of this rollback puts
    /// them back. The directory gets a `final` event.
    fn parentTimes(l: *Log, path: []const u8) Error!?event.ParentTimes {
        const dir = std.fs.path.dirname(path) orelse return null;
        const fd = try l.host.openPath(dir) orelse return null;
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return null;
        const at = event.Time.of(&stx.atime);
        const mt = event.Time.of(&stx.mtime);
        if (!try l.keep(dir, .{ (@as(u64, stx.dev_major) << 32) | stx.dev_minor, stx.ino }, at, mt)) return null;
        const id = meta.idOfFd(fd, &stx);
        try l.noteDev(id, dir);
        try l.touch(dir);
        return .{ .id = id, .atime = event.Time.of(&stx.atime), .mtime = event.Time.of(&stx.mtime), .ctime = event.Time.of(&stx.ctime) };
    }

    /// A command the rollback runs that changes the host outside files
    /// (`systemctl stop x`): an `exec` event, synced before it runs, so a
    /// rollback of this rollback knows which units are its (D6).
    /// A kernel parameter the rollback writes (step 12): its value now and
    /// the one written, synced before the write (D3: a rollback of this
    /// rollback puts `value_before` back).
    pub fn sysctl(l: *Log, path: []const u8, key: []const u8, now: []const u8, value: []const u8) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .sysctl, .path = path };
        e.key = key;
        e.value_before = now;
        e.value = value;
        try l.touch(path);
        try l.emit(e, true);
    }

    /// A network action (step 13): an `exec` event with the keys of the
    /// objects it puts back, synced before it runs (a resumed rollback
    /// knows its own half-done work).
    pub fn netCommand(l: *Log, path: []const u8, argv: []const []const u8, objects: []const []const u8) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .exec, .path = path };
        e.argv = argv;
        e.objects = objects;
        try l.emit(e, true);
    }

    /// An enablement link the early part of a boot-time rollback removes
    /// as a file (its unit file is gone: no `systemctl disable`): an
    /// `unlink` of no plan step, its link target saved, synced before
    /// the removal (invariant 1: it existed when the rollback started).
    /// A rollback of this rollback puts it back like any unlink.
    pub fn linkRemoval(l: *Log, path: []const u8) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .unlink, .path = path };
        try l.touch(path);
        e.parent_before = try l.parentTimes(path);
        try l.original(&e);
        try l.emit(e, true);
    }

    /// An enablement link a boot-time rollback puts back as a file (R1:
    /// the boot reads the enablement from the links): a `symlink` of no
    /// plan step, synced before it is made (a name the rollback creates;
    /// a link it replaces was removed first by `linkRemoval`). A rollback
    /// of this rollback removes it like any created object.
    /// Returns the event's seq (for `createdIdentity`).
    pub fn linkCreate(l: *Log, path: []const u8, target: []const u8) Error!u64 {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .symlink, .path = path };
        e.target = target;
        try l.touch(path);
        e.parent_before = try l.parentTimes(path);
        try l.emit(e, true);
        return l.w.next_seq - 1;
    }

    /// The identity of an object a stepless create (`linkCreate`,
    /// `dirCreate`, event `of`) made, group-committed.
    pub fn createdIdentity(l: *Log, path: []const u8, of: u64) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .identity, .path = path };
        e.of = of;
        e.id = try l.idOf(path);
        if (e.id == null) e.reason = "absent right after it was created";
        try l.emit(e, false);
    }

    /// A directory for such a link (`multi-user.target.wants`), created
    /// first: a `mkdir` of no plan step, synced.
    pub fn dirCreate(l: *Log, path: []const u8) Error!u64 {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .mkdir, .path = path };
        try l.touch(path);
        e.parent_before = try l.parentTimes(path);
        try l.emit(e, true);
        return l.w.next_seq - 1;
    }

    pub fn command(l: *Log, path: []const u8, argv: []const []const u8) Error!void {
        var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .exec, .path = path };
        e.argv = argv;
        try l.emit(e, true);
    }

    fn emit(l: *Log, e: event.Event, sync: bool) Error!void {
        if (!l.changed and isChange(e.op)) {
            if (l.on_first_change) |f| if (!f(l)) return error.Log;
            l.changed = true;
        }
        if (e.op == .uncaptured and e.for_op != .setattr) if (e.rb_step) |i| try l.no_copy.put(l.a, try l.a.dupe(u8, e.path.?), .{ .why = try l.a.dupe(u8, e.reason.?), .step = i });
        _ = l.w.append(e, sync) catch return error.Log;
    }

    /// A change to what a boot reads (R2': `stepped`). Times alone are
    /// not: the rollback sets times only on directories on their own
    /// (`times` steps, kept times) and as the last action of a restore
    /// whose earlier events count; no boot sets anything up from a
    /// directory's times, so a reboot for them would change nothing.
    fn isChange(op: event.Op) bool {
        return switch (op) {
            .create, .write, .truncate, .unlink, .rename, .mkdir, .rmdir, .chmod, .chown, .link, .symlink, .setxattr, .setattr => true,
            else => false,
        };
    }

    pub fn touch(l: *Log, p: []const u8) !void {
        try l.touched.put(l.a, try l.a.dupe(u8, p), {});
    }

    /// One mutation of `path`, logged (synced) before it happens.
    pub fn mutation(l: *Log, i: usize, s: Step, op: event.Op, path: []const u8, o: Opts) Error!void {
        var e = l.base(op, path, i, s);
        e.node = o.node;
        e.target = o.target;
        try l.touch(path);
        switch (op) {
            .create, .mkdir, .symlink, .link, .unlink, .rmdir => e.parent_before = try l.parentTimes(path),
            else => {},
        }
        // (Which file gets the name: without it a rollback of this one takes it for a new file.)
        if (op == .link) e.id = if (o.fd) |fd| try l.idOfFd(fd, path) else try l.idOf(o.target.?);
        if (o.capture) try l.originalOf(&e, o.fd);
        // Creates of new names only leave leftovers if lost; the rest is
        // write-ahead (invariant 1).
        try l.emit(e, !(op == .create or op == .mkdir or op == .symlink or op == .link));
    }

    /// What is at the path of `e` now, as its original; without a copy of
    /// it, an `uncaptured` event comes first.
    fn original(l: *Log, e: *event.Event) Error!void {
        return l.originalOf(e, null);
    }

    fn originalOf(l: *Log, e: *event.Event, fd: ?sys.fd_t) Error!void {
        var unc: ?[]const u8 = null;
        if (fd) |f| try l.captureFd(f, e.path.?, &e.before, &e.id, &unc) else try l.capture(e.path.?, &e.before, &e.id, &unc);
        var u = event.Event{ .step = e.step, .pid = e.pid, .chain = e.chain, .op = .uncaptured, .path = e.path, .for_op = e.op, .reason = unc orelse return, .id = e.id, .before = e.before };
        u.rb_step = e.rb_step;
        u.rb_of = e.rb_of;
        try l.emit(u, true);
        e.before = null;
        e.prior = l.w.next_seq - 1;
    }

    pub fn rename(l: *Log, i: usize, s: Step, from: []const u8, to: []const u8, exchange: bool) Error!void {
        var e = l.base(.rename, from, i, s);
        e.to = to;
        e.exchange = exchange;
        try l.touch(from);
        try l.touch(to);
        e.parent_before = try l.parentTimes(from);
        e.to_parent_before = try l.parentTimes(to);
        try l.rebaseKept(from, to, exchange);
        // The moved object keeps its content and metadata: its identity
        // is enough. What it replaces (or exchanges with) is captured.
        e.id = try l.idOf(from);
        var unc: ?[]const u8 = null;
        try l.capture(to, &e.to_before, &e.to_id, &unc);
        if (e.to_before == null) e.to_absent = true;
        if (unc) |why| {
            var u = l.base(.uncaptured, to, i, s);
            u.for_op = .rename;
            u.reason = why;
            u.id = e.to_id;
            // Its metadata, as for any first touch: a rollback of this
            // rollback judges it by them (D24: size and mtime).
            u.before = e.to_before;
            try l.emit(u, true);
            e.to_before = null;
            e.to_prior = l.w.next_seq - 1;
        }
        try l.emit(e, true);
    }

    fn idOf(l: *Log, path: []const u8) Error!?event.Id {
        const fd = try l.host.openPath(path) orelse return null;
        defer sys.close(fd);
        return l.idOfFd(fd, path);
    }

    fn idOfFd(l: *Log, fd: sys.fd_t, path: []const u8) Error!?event.Id {
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return null;
        const id = meta.idOfFd(fd, &stx);
        try l.noteDev(id, path);
        return id;
    }

    /// The identity of the object `of` (the seq of its create) made.
    pub fn identity(l: *Log, i: usize, s: Step, path: []const u8, o: u32, of: u64) Error!void {
        var e = l.base(.identity, path, i, s);
        e.of = of;
        e.rb_obj = o;
        e.id = try l.idOf(path);
        if (e.id == null) e.reason = "absent right after it was created";
        try l.emit(e, false);
    }

    /// Inode flags of `path` change from `old` to `new` (unflag, flag).
    /// The object's state is captured like any other first touch: a
    /// rollback of this rollback needs it as the original.
    pub fn flags(l: *Log, i: usize, s: Step, path: []const u8, old: u32, new: u32) Error!void {
        var e = l.base(.setattr, path, i, s);
        try l.touch(path);
        try l.original(&e);
        e.flags_before = old;
        e.flags_new = new;
        try l.emit(e, true);
    }

    pub fn done(l: *Log, i: usize, s: Step) Error!void {
        var e = l.base(.rb_done, null, i, s);
        if (l.at_boot) e.via = "boot";
        try l.emit(e, false);
    }

    pub fn skipped(l: *Log, i: usize, s: Step, why: []const u8) Error!void {
        var e = l.base(.rb_skipped, s.path, i, s);
        e.reason = why;
        try l.emit(e, false);
    }

    /// `final` events for every touched path, then a sync.
    /// `final` events (the value now) of the kernel parameters this
    /// rollback wrote, then a sync.
    pub fn sysctlFinals(l: *Log) Error!void {
        for (l.touched.keys()) |p| {
            const rel = sysctlmod.relOf(p) orelse continue;
            var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .final, .path = p };
            e.key = sysctlmod.keyOf(l.a, rel) catch null;
            e.value = sysctlmod.readRel(l.a, rel);
            if (e.value == null) e.reason = "unreadable";
            try l.emit(e, false);
        }
        l.w.flush();
    }

    /// The paths of the steps `r` left out are not what this rollback left:
    /// an earlier run of it may have changed one, and somebody after that
    /// (no `final`: its state is not known). error.Action: not on disk.
    pub fn finals(l: *Log, r: *Run) Error!void {
        // Where what it changed is now: a later step may have moved its directory.
        for (r.p.steps, 0..) |s, i| for ([_]?[]const u8{ s.path, s.from }) |x| if (x) |p| {
            if (l.touched.contains(p)) try l.touched.put(l.a, try r.nowAt(i, p), {});
        };
        for (r.p.steps, r.status) |s, st| switch (st.tag) {
            .conflict, .skipped, .failed, .ran => {
                if (s.kind == .times or (st.tag == .ran and !std.mem.eql(u8, st.note, CHANGED_AGAIN))) continue;
                _ = l.touched.swapRemove(s.path);
                if (s.from) |f| _ = l.touched.swapRemove(f);
            },
            else => {},
        };
        // A sorted copy: sorting the map's own keys would break its index.
        const keys = l.a.dupe([]const u8, l.touched.keys()) catch return error.Log;
        std.mem.sort([]const u8, keys, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        var pass: live.Pass = undefined;
        pass.begin(l.host, keys) catch return error.Log;
        defer pass.end();
        var left: std.ArrayList([]const u8) = .empty;
        for (keys) |p| {
            pass.next();
            // Kernel parameters: written after the units, see sysctlFinals.
            if (sysctlmod.relOf(p) != null) continue;
            var e = event.Event{ .step = 0, .pid = l.pid, .chain = &.{}, .op = .final, .path = p };
            var id: ?event.Id = null;
            e.state = l.host.finalState(p, &id) catch |x| blk: {
                // Not "nothing is there": said, as at a session's end.
                // (A symlink on the way: nothing of this rollback is there.)
                if (x != error.Symlink) e.reason = if (x == error.Unreadable) try std.fmt.allocPrint(l.a, "unreadable: errno {d}", .{l.host.errno}) else "unreadable";
                break :blk null;
            };
            e.id = id;
            // The package database's content, as at a session's end: what this
            // rollback took away (keepNeed) is the difference to it.
            if (e.state != null and std.mem.eql(u8, p, @import("../pkg/txpkg.zig").status_path)) if (l.host.openPath(p) catch null) |fd| {
                defer sys.close(fd);
                _ = l.store.save(fd, e.state.?.size);
            };
            if (id) |x| try l.noteDev(x, p);
            try l.emit(e, false);
            if (e.reason == null) try left.append(l.a, p);
        }
        fsmap.onDisk(l.a, left.items) catch return error.Action;
        l.w.flush();
    }
};

// ------------------------------------------------------------------ tests

test "overlay: resolve through moves, removals and puts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Run = undefined;
    r.host.sa = a;
    r.ops = .{};
    try r.ops.add(a, .{ .move = .{ .from = "/e/m", .to = "/e/n" } });
    try r.ops.add(a, .{ .move = .{ .from = "/e/n/f", .to = "/e/f" } });
    try r.ops.add(a, .{ .gone = "/e/x" });
    try r.ops.add(a, .{ .put = .{ .path = "/e/d", .obj = 7, .fresh = true } });
    try r.ops.add(a, .{ .swap = .{ .a = "/e/p", .b = "/e/q" } });
    try t.expectEqualStrings("/e/m/f", (try r.resolve("/e/f")).live);
    try t.expectEqualStrings("/e/m/g", (try r.resolve("/e/n/g")).live);
    try t.expect((try r.resolve("/e/n/f")) == .absent);
    try t.expect((try r.resolve("/e/m")) == .absent);
    try t.expect((try r.resolve("/e/x/y")) == .absent);
    try t.expectEqual(@as(u32, 7), (try r.resolve("/e/d")).virt);
    try t.expect((try r.resolve("/e/d/c")) == .absent);
    try t.expectEqualStrings("/e/q/z", (try r.resolve("/e/p/z")).live);
    try t.expectEqualStrings("/e/p", (try r.resolve("/e/q")).live);
}

/// Every op against the path, the last first: what `resolve` was before
/// the index, kept as what its answers are compared with.
fn resolveLinear(a: std.mem.Allocator, ops: []const VOp, path: []const u8) !Where {
    var p = path;
    var i = ops.len;
    while (i > 0) {
        i -= 1;
        switch (ops[i]) {
            .put => |x| {
                if (std.mem.eql(u8, p, x.path)) return .{ .virt = x.obj };
                if (x.fresh and model.isBeneath(p, x.path)) return .absent;
            },
            .gone => |g| if (atOrBeneath(p, g)) return .absent,
            .move => |x| {
                if (atOrBeneath(p, x.to)) {
                    p = try rebase(a, p, x.to, x.from);
                } else if (atOrBeneath(p, x.from)) return .absent;
            },
            .swap => |x| {
                if (atOrBeneath(p, x.a)) {
                    p = try rebase(a, p, x.a, x.b);
                } else if (atOrBeneath(p, x.b)) p = try rebase(a, p, x.b, x.a);
            },
        }
    }
    return .{ .live = p };
}

test "overlay: the index answers as a look at every op, random sequences" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const names = [_][]const u8{ "/", "/a", "/a/b", "/a/b/c", "/a/bc", "/a/b/c/d", "/b", "/b/a", "/b/a/c", "/c", "/c/b", "/c/b/a/d", "/ab" };
    var seed: u64 = 1;
    var answers = [_]usize{ 0, 0, 0 };
    while (seed <= 3000) : (seed += 1) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var rnd = std.Random.DefaultPrng.init(seed);
        const x = rnd.random();
        var r: Run = undefined;
        r.host.sa = a;
        r.ops = .{};
        // Twice: `clear` leaves nothing of the first.
        for (0..2) |_| {
            r.ops.clear();
            for (0..x.uintLessThan(usize, 14)) |k| {
                const p = names[1 + x.uintLessThan(usize, names.len - 1)];
                const q = names[1 + x.uintLessThan(usize, names.len - 1)];
                const op: VOp = switch (x.uintLessThan(u8, 4)) {
                    0 => .{ .put = .{ .path = p, .obj = @intCast(k), .fresh = x.boolean() } },
                    1 => .{ .gone = p },
                    2 => .{ .move = .{ .from = p, .to = q } },
                    else => .{ .swap = .{ .a = p, .b = q } },
                };
                // Not a tree into itself: no rename does that.
                if (op == .move or op == .swap) if (std.mem.eql(u8, p, q) or related(p, q)) continue;
                try r.ops.add(a, op);
                for (names) |n| {
                    const want = try resolveLinear(a, r.ops.items, n);
                    const got = try r.resolve(n);
                    errdefer std.debug.print("seed {d}, {d} ops, {s}: {any} {any}\n", .{ seed, r.ops.items.len, n, want, got });
                    try t.expectEqualDeep(want, got);
                    answers[@backingInt(std.meta.activeTag(got))] += 1;
                    // What is put beneath a directory.
                    var beneath: usize = 0;
                    for (r.ops.items) |o| switch (o) {
                        .put => |y| beneath += @intFromBool(model.isBeneath(y.path, n)),
                        .move => |y| beneath += @intFromBool(model.isBeneath(y.to, n)),
                        else => {},
                    };
                    try t.expectEqual(beneath, if (r.ops.into.get(n)) |l| l.items.len else 0);
                }
            }
        }
    }
    for (answers) |n| try t.expect(n > 10_000);
}

/// A path every look at fails with ENAMETOOLONG: an errno that is not
/// "nothing is there".
const unlookable: []const u8 = "/" ++ @as([300]u8, @splat('x'));

fn testRun(a: std.mem.Allocator, steps: []Step) !Run {
    var l = model.TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/a\",\"to\":\"/e/b\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(1, "dir"), try l.before(1, "dir", "") }));
    const m = try model.load(a, model.test_meta, l.buf.items);
    const start = try a.alloc(?[]const u8, m.objs.items.len);
    @memset(start, null);
    return Run.init(a, m, .{ .steps = steps, .left = &.{}, .start = start }, "/nonexistent", .stop, 1 << 20);
}

test "a directory that cannot be opened or listed is not an empty one" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var r = try testRun(arena.allocator(), &.{});
    const at = struct {
        fn f(p: []const u8) Look {
            return .{ .live = .{ .st = undefined, .path = p } };
        }
    }.f;
    try t.expectError(error.Unreadable, r.foreignEntry(unlookable, at(unlookable)));
    try t.expectEqual(@as(u16, 36), r.host.errno);
    try t.expect((try r.foreignEntry("/usr", at("/usr"))) != null);
}

test "syncTargets: only a directory that is gone needs no sync" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var steps = [_]Step{
        .{ .kind = .remove, .obj = 0, .path = "/nonexistent-hgt/f", .of = 0, .step = 1 },
        .{ .kind = .remove, .obj = 0, .path = "/" ++ @as([300]u8, @splat('x')) ++ "/f", .of = 0, .step = 1 },
    };
    var r = try testRun(arena.allocator(), &steps);
    var b = [_]Run.Batch.Item{.{ .i = 0, .v = .ready, .out = .acted }};
    try t.expect(try r.syncTargets(&b));
    b[0].i = 1;
    try t.expect(!try r.syncTargets(&b));
    try t.expect(std.mem.endsWith(u8, r.failure.?, "errno 36"));
    // No rb_done follows for it.
    b[0].out = .skipped;
    try t.expect(try r.syncTargets(&b));
    // The step failed; the run goes on.
    b[0].out = .acted;
    try r.syncOrFail(&b);
    try t.expect(b[0].out == .failed and r.failure == null);
}

test "nowAt: a move that cannot be looked at is not one that was not done" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var steps = [_]Step{
        .{ .kind = .remove, .obj = 0, .path = "/e/b/f", .of = 0, .step = 1 },
        .{ .kind = .move, .obj = 0, .path = unlookable, .from = "/e/b", .of = 0, .step = 1 },
    };
    var r = try testRun(arena.allocator(), &steps);
    // Asked twice: the failed look is not remembered as an answer.
    try t.expectError(error.Unreadable, r.nowAt(0, "/e/b/f"));
    try t.expectError(error.Unreadable, r.nowAt(0, "/e/b/f"));
}

test "Log.finals: what cannot be looked at is not absent" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try testRun(a, &.{});
    const fd: sys.fd_t = @intCast(std.os.linux.memfd_create("finals", 0));
    defer sys.close(fd);
    var stats = @import("../tx/stats.zig").Stats{};
    var w = writer_mod.Writer{ .fd = fd, .gpa = a, .stats = &stats };
    var lg = Log{ .a = a, .w = &w, .store = undefined, .host = &r.host, .pid = 1 };
    try lg.touch(unlookable);
    try lg.finals(&r);
    var buf: [4096]u8 = undefined;
    const ev = buf[0..try sys.pread(fd, &buf, 0)];
    try t.expect(std.mem.indexOf(u8, ev, "\"reason\":\"unreadable: errno 36\"") != null);
    try t.expect(std.mem.indexOf(u8, ev, "\"state\":null") != null);
}

test "the source of a link is a path of its step: not in one batch with the move that hides it" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try testRun(a, &.{});
    var s = Step{ .kind = .recreate, .obj = 7, .path = "/nonexistent-hgt/o", .link = "/nonexistent-hgt/d/f", .of = 0, .step = 1 };
    const mv = Step{ .kind = .move, .obj = 3, .path = "/nonexistent-hgt/d", .from = "/nonexistent-hgt/e", .of = 0, .step = 1 };
    var b = Run.Batch{};
    try b.add(&r, 0, .ready, mv);
    try t.expect(try b.touches(&r, s, false));
    s.link = null;
    try t.expect(!try b.touches(&r, s, false));
    // The other way round too.
    b.clear();
    s.link = "/nonexistent-hgt/e/f";
    try b.add(&r, 0, .ready, s);
    try t.expect(try b.touches(&r, mv, false));
}

test "a link is the file itself: nothing is written through it" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fmt.allocPrintSentinel(a, "/tmp/hg-link-{d}", .{sys.getpid()}, 0);
    const src = try std.fmt.allocPrintSentinel(a, "{s}/p", .{dir}, 0);
    const dst = try std.fmt.allocPrintSentinel(a, "{s}/o", .{dir}, 0);
    try sys.mkdirat(sys.AT_FDCWD, dir, 0o700);
    defer sys.unlinkat(sys.AT_FDCWD, dir, sys.AT_REMOVEDIR) catch {};
    const f = try sys.open(src, sys.O_WRONLY | sys.O_CREAT | sys.O_CLOEXEC, 0o600);
    sys.close(f);
    defer sys.unlinkat(sys.AT_FDCWD, src, 0) catch {};
    defer sys.unlinkat(sys.AT_FDCWD, dst, 0) catch {};

    // Its original had another mode (0644) and content: for its own step.
    var l = model.TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"{s}\",\"id\":{s},\"before\":{s},\"after\":null", .{ dst, try l.id(1, "file"), try l.before(1, "file", "aa") }));
    const m = try model.load(a, model.test_meta, l.buf.items);
    var steps = [_]Step{.{ .kind = .recreate, .obj = 0, .path = dst, .link = src, .of = 0, .step = 1 }};
    var r = try Run.init(a, m, .{ .steps = &steps, .left = &.{}, .start = &.{null} }, "/nonexistent", .stop, 1 << 20);
    try r.learn(src, 0);
    r.pend = try a.dupe(Run.Pend, &.{.{}});
    const fd: sys.fd_t = @intCast(std.os.linux.memfd_create("link", 0));
    defer sys.close(fd);
    var stats = @import("../tx/stats.zig").Stats{};
    var w = writer_mod.Writer{ .fd = fd, .gpa = a, .stats = &stats };
    var lg = Log{ .a = a, .w = &w, .store = undefined, .host = &r.host, .pid = 1 };
    r.log = &lg;
    try r.act(0, steps[0], .ready);
    const was = (try r.host.lookup(src, false)).?;
    const now = (try r.host.lookup(dst, false)).?;
    try t.expect(was.ino == now.ino and now.nlink == 2 and now.mode & 0o777 == 0o600 and now.size == 0);
}
