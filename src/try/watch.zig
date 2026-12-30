//! The watcher of a `try` (phase 3 step 5, D14): `hostgraph _watch TXID`,
//! run by its transient unit (units.zig). It follows the supervisor
//! (pidfd), the session's records (`try.jsonl`: the root's exit,
//! confirm) and steps (`events.jsonl`: the idle limit), samples the
//! login socket (sock_diag, keepalive), keeps the clock (clock.zig),
//! warns before the deadline, and at the deadline runs the unattended
//! rollback. Everything it decides is in `try.jsonl`, so a restarted
//! watcher (Restart=on-failure, the backstop) carries on with the same
//! clock.
//!
//! Cadence (decided with the watcher, step 5's second half):
//! - samples of the login socket every 5 s (loss.SAMPLE_MS);
//! - one warning 60 s before the deadline (wall and the session's
//!   terminal), and one when the rollback starts;
//! - a rollback deferred (exit 5: another rollback runs) is retried every
//!   10 s, with a wall line every 5 min while it waits;
//! - a rollback that fails to start or ends with an internal error (exit
//!   1 or 2) is retried every 10 s, 3 times; then a wall line says a
//!   person is needed, the record says so, and the marker stays (the
//!   boot units roll it back at the next boot).

const std = @import("std");
const linux = std.os.linux;
const sys = @import("../linux/sys.zig");
const sockdiag = @import("../linux/sockdiag.zig");
const jsonread = @import("../view/jsonread.zig");
const json = @import("../events/json.zig");
const Value = jsonread.Value;
const arm = @import("arm.zig");
const record = @import("record.zig");
const decision = @import("decision.zig");
const arming = @import("arming.zig");
const clockmod = @import("clock.zig");
const loss = @import("loss.zig");
const keepalive = @import("keepalive.zig");
const units = @import("units.zig");
const checks = @import("checks.zig");
const tools = @import("../net/tools.zig");
const own = @import("../own.zig");

pub const RETRY_MS: u64 = 10_000;
pub const DEFERRED_WALL_MS: u64 = 5 * 60_000;
pub const FAIL_RETRIES: u32 = 3;

/// CLOCK_BOOTTIME (7), ns: keeps counting across a suspend, as
/// `/proc/PID/stat` start times do.
pub fn bootNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.syscall2(.clock_gettime, 7, @intFromPtr(&ts));
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn i(v: ?Value) u64 {
    const x = Value.int(v) orelse return 0;
    return if (x < 0) 0 else @intCast(x);
}

/// The login the `try` ran from (the `armed` record's `login`).
pub const Login = struct {
    pid: u32,
    start_ticks: u64,
    inode: u32,
};

/// What the records say, replayed in order.
pub const State = struct {
    clock: clockmod.Clock,
    start_ns: u64 = 0,
    idle_ms: u64 = 0,
    max_ms: u64 = 0,
    /// A shell's maximum duration where (e) is not set (refused, or no
    /// login socket): 4h unless `--max-duration` was given.
    max_fallback_ms: u64 = 0,
    login: ?Login = null,
    want_keepalive: bool = false,
    tty: []const u8 = "",
    root_exited: bool = false,
    exit_ns: u64 = 0,
    /// The deadline the last `warned` record was for.
    warned_for: u64 = 0,
    expired: bool = false,
    /// confirmed, aborted or rolled_back: nothing left to do.
    ended: ?[]const u8 = null,
    keepalive_old: ?keepalive.Values = null,
    keepalive_restored: bool = false,
    watchers: u32 = 0,
};

fn sourceOf(s: []const u8) ?clockmod.Source {
    return std.meta.stringToEnum(clockmod.Source, s);
}

pub fn replay(recs: []const Value) State {
    var st: State = .{ .clock = .{ .dur_ns = 0 } };
    for (recs) |r| {
        const t = Value.str(r.get("type")) orelse continue;
        const ty = std.meta.stringToEnum(record.Type, t) orelse continue;
        switch (ty) {
            .armed => {
                st.clock.dur_ns = i(r.get("confirm_ms")) * std.time.ns_per_ms;
                st.start_ns = i(r.get("start_boot_ns"));
                st.idle_ms = i(r.get("idle_ms"));
                st.max_ms = i(r.get("max_ms"));
                st.max_fallback_ms = i(r.get("max_fallback_ms"));
                st.want_keepalive = Value.boolean(r.get("keepalive"));
                st.tty = Value.str(r.get("tty")) orelse "";
                if (r.get("login")) |l| if (!Value.isNull(l)) {
                    st.login = .{ .pid = @intCast(i(l.get("pid"))), .start_ticks = i(l.get("start_ticks")), .inode = @intCast(i(l.get("inode"))) };
                };
            },
            .watcher => st.watchers += 1,
            .keepalive => {
                if (r.get("old")) |o| if (!Value.isNull(o)) {
                    st.keepalive_old = .{ .on = @intCast(i(o.get("on"))), .idle = @intCast(i(o.get("idle"))), .intvl = @intCast(i(o.get("intvl"))), .cnt = @intCast(i(o.get("cnt"))) };
                };
                if (Value.boolean(r.get("restored"))) st.keepalive_restored = true;
            },
            .clock => {
                const src = sourceOf(Value.str(r.get("source")) orelse "") orelse continue;
                const run: clockmod.Running = .{ .source = src, .start_ns = i(r.get("start_boot_ns")), .signal = Value.str(r.get("signal")) orelse "" };
                switch (src) {
                    .loss => st.clock.loss = run,
                    .exit, .crash => {
                        st.clock.firm = run;
                        st.clock.loss = null;
                    },
                    .max => st.clock.firm = run,
                }
            },
            .clock_cancelled => st.clock.loss = null,
            .warned => st.warned_for = i(r.get("deadline_boot_ns")),
            .expired, .requested, .check_failed => st.expired = true,
            .confirmed, .aborted, .rolled_back => st.ended = t,
            .root_exit => {
                st.root_exited = true;
                st.exit_ns = i(r.get("boot_ns"));
            },
            else => {},
        }
    }
    return st;
}

/// A `try`'s records replayed, with its marker's deadline. `bad`: why
/// try.jsonl cannot be read (tried again unattended); the state then has
/// only what the marker says.
/// `exit`: the root exited and nobody was there to start its clock (it
/// runs in `st`; a watcher records it).
pub const Loaded = struct { st: State, recs: []const Value = &.{}, bad: ?[]const u8 = null, exit: clockmod.Clock.Change = .none };

pub fn load(a: std.mem.Allocator, m: arm.Marker, txdir: []const u8) Loaded {
    var bad: ?[]const u8 = null;
    const recs: []const Value = while (true) switch (record.load(a, txdir)) {
        .there => |r| break r,
        // Written before the marker: gone is as bad as not read.
        .absent => {
            bad = "it is gone";
            break &.{};
        },
        // The marker has the deadline for it already: the time for trying
        // again was spent, and must not run past that deadline.
        .err => |e| if (m.deadline_boot_ns != 0 or !own.again()) {
            bad = e;
            break &.{};
        },
    };
    var st = replay(recs);
    if (st.clock.dur_ns == 0) st.clock.dur_ns = m.confirm_ms * std.time.ns_per_ms;
    if (m.deadline_boot_ns != 0) st.clock.fixed = m.deadline_boot_ns;
    const exit = if (st.root_exited) st.clock.onExit(st.exit_ns) else .none;
    return .{ .st = st, .recs = recs, .bad = bad, .exit = exit };
}

/// The deadline of a `try` whose try.jsonl cannot be read, so that no
/// clock could ever start or be remembered: `known`, a firm clock's this
/// process knows, else one full `--confirm` period from now; once, in the
/// armed marker, where every watcher, the backstop and `confirm` read it.
/// Now, when nobody could confirm (the session's log cannot be read
/// either) or the marker cannot be written. Null: not armed any more.
pub const Period = struct { deadline_ns: u64, now_why: []const u8 = "" };

pub fn setPeriod(a: std.mem.Allocator, m: arm.Marker, txdir: []const u8, known: ?u64) ?Period {
    const now = bootNs();
    if (m.confirm_ms == 0) return .{ .deadline_ns = now, .now_why = "nor can its marker" };
    if (own.readThrough(a, std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch "") != .there)
        return .{ .deadline_ns = now, .now_why = "nor can the session's log: no login could be judged by it, so nobody could confirm" };
    const d = arm.setDeadline(a, arm.ARMED_DIR, m, known orelse now + m.confirm_ms * std.time.ns_per_ms) catch |e| {
        if (e == error.NotArmed) return null;
        return .{ .deadline_ns = now, .now_why = std.fmt.allocPrint(a, "and its deadline cannot be written to the marker (errno {d})", .{sys.last_errno}) catch "and its deadline cannot be written to the marker" };
    };
    return .{ .deadline_ns = d };
}

const W = struct {
    a: std.mem.Allocator,
    txid: []const u8,
    txdir: []const u8,
    state_dir: []const u8,
    st: State,
    m: arm.Marker,
    sock: loss.Socket = .{ .keepalive = false },
    idle: loss.Idle = .{ .limit_ms = 0, .prompt_since = null },
    ev_off: u64 = 0,
    rec_off: u64 = 0,
    sup_fd: sys.fd_t = -1,
    sup_gone: bool = false,
    /// Health checks (phase 3 step 6): what `try` chose, the ssh port
    /// set at the start, failures in a row, the next run.
    checks: checks.Config = .{},
    start_ports: []const u8 = "",
    counters: checks.Counters = .{},
    checks_started: bool = false,
    next_check: u64 = 0,
    last_notice: []const u8 = "",
    /// The supervisor was gone when this watcher started (a restart):
    /// end snapshots taken now are late.
    sup_gone_at_start: bool = false,
    /// Since when try.jsonl cannot be read (0: it can); whether the
    /// deadline was set for it.
    rec_bad_since: u64 = 0,
    rec_lost: bool = false,
    rec_why: []const u8 = "",
    ka_fd: sys.fd_t = -1,

    fn rec(w: *W, t: record.Type, f: ?*record.Fields) void {
        _ = record.append(w.a, w.txdir, t, f, true) catch |e| {
            sys.stderrPrint("hostgraph: watcher: cannot write {s}/" ++ record.NAME ++ " ({s}, errno {d})\n", .{ w.txdir, @errorName(e), sys.last_errno });
        };
    }

    fn say(w: *W, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(w.a, fmt, args) catch return;
        sys.stderrPrint("{s}\n", .{msg});
        // The session's terminal, if it is still there.
        if (w.st.tty.len > 0) {
            const p = w.a.dupeSentinel(u8, w.st.tty, 0) catch return;
            if (sys.open(p, sys.O_WRONLY | sys.O_NOCTTY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0)) |fd| {
                defer sys.close(fd);
                const line = std.fmt.allocPrint(w.a, "\r\n{s}\r\n", .{msg}) catch return;
                sys.writeAll(fd, line) catch {};
            } else |_| {}
        }
        var ob: [256]u8 = undefined;
        _ = tools.run(w.a, "wall", &.{msg}, &ob, false) catch {};
    }

    fn clockChange(w: *W, ch: clockmod.Clock.Change, now: u64) void {
        switch (ch) {
            .none => {},
            .started => |r| {
                const f = record.Fields.init(w.a);
                f.w.fieldStr("source", @tagName(r.source)) catch {};
                f.w.fieldInt("start_boot_ns", r.start_ns) catch {};
                const dl = w.st.clock.fixed orelse r.start_ns + w.st.clock.dur_ns;
                f.w.fieldInt("deadline_boot_ns", dl) catch {};
                f.w.fieldInt("now_boot_ns", now) catch {};
                if (r.signal.len > 0) f.w.fieldStr("signal", r.signal) catch {};
                w.rec(.clock, f);
                var db: [32]u8 = undefined;
                const left = dl -| now;
                sys.stderrPrint("hostgraph: watcher: clock started ({s}{s}{s}): rollback in {s} unless confirmed\n", .{
                    @tagName(r.source), if (r.signal.len > 0) ": " else "", r.signal, arm.fmtDur(&db, left / std.time.ns_per_ms),
                });
            },
            .cancelled => |c| {
                const f = record.Fields.init(w.a);
                f.w.fieldStr("signal", c.signal) catch {};
                f.w.fieldStr("evidence", c.evidence) catch {};
                w.rec(.clock_cancelled, f);
                sys.stderrPrint("hostgraph: watcher: clock cancelled ({s}: {s})\n", .{ c.signal, c.evidence });
            },
        }
    }

    fn lossSignal(w: *W, s: loss.Signal, detail: []const u8, now: u64) void {
        switch (s) {
            .none => {},
            .loss => |name| {
                const f = record.Fields.init(w.a);
                f.w.fieldStr("signal", name) catch {};
                if (detail.len > 0) f.w.fieldStr("detail", detail) catch {};
                w.rec(.loss, f);
                w.clockChange(w.st.clock.onLoss(name, now), now);
            },
            .life => |ev| w.clockChange(w.st.clock.onLife(ev), now),
        }
    }

    /// Keepalive (e) on the login socket: set once, the old values in
    /// the record first.
    fn setKeepalive(w: *W) void {
        if (!w.st.want_keepalive or w.st.root_exited) return;
        const l = w.st.login orelse return;
        if (w.st.keepalive_old != null and !w.st.keepalive_restored) {
            w.sock.keepalive = true; // a restarted watcher: already set
            return;
        }
        const f = record.Fields.init(w.a);
        const got: ?sys.fd_t = if (w.m.test_refuse_getfd) blk: {
            sys.last_errno = 1; // EPERM, as pidfd_getfd under Yama ptrace_scope 3
            break :blk null;
        } else w.openLoginSocket(l);
        const fd = got orelse {
            f.w.fieldStr("refused", "pidfd_getfd") catch {};
            f.w.fieldInt("errno", sys.last_errno) catch {};
            w.rec(.keepalive, f);
            sys.stderrPrint("hostgraph: watcher: keepalive not set on the login socket (errno {d}): the idle limit and unacked output cover the session\n", .{sys.last_errno});
            return;
        };
        const old = keepalive.read(fd) catch {
            sys.close(fd);
            f.w.fieldStr("refused", "getsockopt") catch {};
            f.w.fieldInt("errno", sys.last_errno) catch {};
            w.rec(.keepalive, f);
            return;
        };
        // The old values are durable before anything changes.
        writeValues(f, "old", old);
        writeValues(f, "new", keepalive.WANT);
        w.rec(.keepalive, f);
        keepalive.write(fd, keepalive.WANT) catch {
            sys.stderrPrint("hostgraph: watcher: setting keepalive failed (errno {d})\n", .{sys.last_errno});
        };
        w.st.keepalive_old = old;
        w.ka_fd = fd;
        w.sock.keepalive = true;
    }

    fn openLoginSocket(w: *W, l: Login) ?sys.fd_t {
        _ = w;
        if (!sameProcess(l.pid, l.start_ticks)) return null;
        const pfd = sys.pidfdOpen(@intCast(l.pid)) catch return null;
        defer sys.close(pfd);
        const n = keepalive.fdOfSocket(l.pid, l.inode) orelse return null;
        return keepalive.getfd(pfd, n) catch null;
    }

    /// Puts the old keepalive values back (the root exited, the end).
    fn restoreKeepalive(w: *W) void {
        const old = w.st.keepalive_old orelse return;
        if (w.st.keepalive_restored) return;
        w.st.keepalive_restored = true;
        w.sock.keepalive = false;
        var fd = w.ka_fd;
        if (fd < 0) fd = w.openLoginSocket(w.st.login orelse return) orelse {
            // The connection is gone: nothing to put back.
            const f = record.Fields.init(w.a);
            f.w.fieldBool("restored", true) catch {};
            f.w.fieldStr("note", "the login socket is gone") catch {};
            w.rec(.keepalive, f);
            return;
        };
        defer {
            sys.close(fd);
            w.ka_fd = -1;
        }
        keepalive.write(fd, old) catch {};
        const back = keepalive.read(fd) catch keepalive.Values{ .on = -1, .idle = -1, .intvl = -1, .cnt = -1 };
        const f = record.Fields.init(w.a);
        f.w.fieldBool("restored", back.eql(old)) catch {};
        writeValues(f, "now", back);
        w.rec(.keepalive, f);
    }

    /// New lines of `<txdir>/NAME` since `off.*` (complete lines only);
    /// null: it cannot be read.
    fn newLines(w: *W, name: []const u8, off: *u64) ?[]const u8 {
        const p = std.fmt.allocPrintSentinel(w.a, "{s}/{s}", .{ w.txdir, name }, 0) catch return null;
        const fd = sys.open(p, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
        defer sys.close(fd);
        var out: std.ArrayList(u8) = .empty;
        var buf: [65536]u8 = undefined;
        var at = off.*;
        while (true) {
            const n = sys.pread(fd, &buf, at) catch return null;
            if (n == 0) break;
            out.appendSlice(w.a, buf[0..n]) catch return null;
            at += n;
        }
        const end = std.mem.findScalarLast(u8, out.items, '\n') orelse return "";
        off.* += end + 1;
        return out.items[0 .. end + 1];
    }

    fn followRecords(w: *W, now: u64) void {
        const body = w.newLines(record.NAME, &w.rec_off) orelse {
            // The root's exit would be told only there: after the bounded
            // time a deadline that does not need it (main's loop).
            const e = own.errnoText(w.a);
            if (!std.mem.eql(u8, e, w.rec_why)) w.rec_why = e;
            if (w.rec_bad_since == 0) {
                w.rec_bad_since = now;
                sys.stderrPrint("hostgraph: watcher: cannot read {s}/" ++ record.NAME ++ " ({s}); trying again\n", .{ w.txdir, w.rec_why });
            }
            return;
        };
        w.rec_bad_since = 0;
        if (body.len == 0) return;
        const recs = record.parseAll(w.a, body) catch return;
        for (recs) |r| {
            const t = Value.str(r.get("type")) orelse continue;
            if (std.mem.eql(u8, t, "root_exit")) {
                w.st.root_exited = true;
                w.restoreKeepalive();
                const at = i(r.get("boot_ns"));
                w.clockChange(w.st.clock.onExit(if (at > 0) at else now), now);
            } else if (std.mem.eql(u8, t, "confirmed") or std.mem.eql(u8, t, "aborted") or std.mem.eql(u8, t, "rolled_back")) {
                w.st.ended = t;
            }
        }
    }

    fn followSteps(w: *W, now: u64) void {
        const body = w.newLines("events.jsonl", &w.ev_off) orelse return;
        if (body.len == 0) return;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| {
            // Only markers matter here: a cheap test before parsing.
            if (std.mem.find(u8, l, "\"op\":\"step") == null) continue;
            const v = jsonread.parse(w.a, l) catch continue;
            const op = Value.str(v.get("op")) orelse continue;
            if (std.mem.eql(u8, op, "step")) {
                w.lossSignal(w.idle.typedLine(), "", now);
            } else if (std.mem.eql(u8, op, "step_end")) {
                w.idle.stepEnd(now / std.time.ns_per_ms);
            }
        }
    }

    fn sample(w: *W, now: u64) void {
        const l = w.st.login orelse return;
        if (w.st.root_exited) return;
        const s = (sockdiag.byInode(w.a, l.inode) catch null) orelse {
            w.sock.gone();
            return;
        };
        const t = s.tcp orelse return;
        var db: [96]u8 = undefined;
        const detail = std.fmt.bufPrint(&db, "unacked {d}, last ack {d} ms ago, probes {d}", .{ t.unacked, t.last_ack_recv, t.probes }) catch "";
        w.lossSignal(w.sock.sample(t), detail, now);
    }

    /// The supervisor is gone: a crash unless the session finished.
    fn supervisorGone(w: *W, now: u64) void {
        w.sup_gone = true;
        if (w.sup_fd >= 0) {
            sys.close(w.sup_fd);
            w.sup_fd = -1;
        }
        // The root's exit was recorded before the session's end.
        w.followRecords(now);
        if (w.sessionEnded()) return;
        sys.stderrPrint("hostgraph: watcher: the supervisor of {s} is gone without ending the session{s}\n", .{
            w.txid, if (w.st.root_exited) " (its root had exited)" else "",
        });
        // `confirm` accepts no login made before this: the log lacks what
        // the session's end would have added.
        const f = record.Fields.init(w.a);
        f.w.fieldBool("supervisor_gone", true) catch {};
        w.rec(.notice, f);
        w.restoreKeepalive();
        // Also when the root had exited: leftovers still ran, or session
        // end was cut short before its snapshots.
        w.takeEndSnapshots();
        // An exit clock already runs once the root exited.
        if (!w.st.root_exited) w.clockChange(w.st.clock.onCrash(now), now);
    }

    /// meta.json has the session's end (written by session end, last).
    fn sessionEnded(w: *W) bool {
        const p = std.fmt.allocPrint(w.a, "{s}/meta.json", .{w.txdir}) catch return false;
        const body = @import("../cmd/view.zig").readAll(w.a, p, 64 << 20) catch return false;
        const v = jsonread.parse(w.a, body) catch return false;
        const e = v.get("end") orelse return false;
        return !Value.isNull(e);
    }

    /// The supervisor died without ending the session: the end snapshots
    /// it could not take (units, sysctl, network: this watcher runs in
    /// the session's network namespace), each only where its start
    /// snapshot exists and the end one is missing, through a temp name.
    /// `end_snapshots` says who took them, when, and whether late (a
    /// restarted watcher: changes by others since the supervisor died
    /// are then taken for the session's).
    fn takeEndSnapshots(w: *W) void {
        _ = takeEndSnapshotsOf(w.a, w.txdir, "watcher", w.sup_gone_at_start, null);
    }

    /// try.jsonl cannot be read: the deadline that stands without it
    /// (setPeriod), said once. An exit code: this watcher ends with it.
    fn recordsLost(w: *W) ?u8 {
        w.rec_lost = true;
        if (w.st.clock.fixed != null) return null;
        const known: ?u64 = if (w.st.clock.firm != null) w.st.clock.deadline() else null;
        const p = setPeriod(w.a, w.m, w.txdir, known) orelse return null; // the marker is gone: the loop finds why
        if (p.now_why.len > 0) {
            w.say("hostgraph: {s}: {s}/" ++ record.NAME ++ " cannot be read ({s}), {s}: rolling back now (unattended)", .{ shortId(w.txid), w.txdir, w.rec_why, p.now_why });
            return w.expire();
        }
        w.st.clock.fixed = p.deadline_ns;
        var db: [32]u8 = undefined;
        w.say("hostgraph: {s}: {s}/" ++ record.NAME ++ " cannot be read ({s}): when its command ends would not be seen, so it rolls back in {s} unless confirmed (hostgraph confirm {s}, from a new SSH login)", .{
            shortId(w.txid), w.txdir, w.rec_why, arm.fmtDur(&db, (p.deadline_ns -| bootNs()) / std.time.ns_per_ms), shortId(w.txid),
        });
        return null;
    }

    fn warn(w: *W, d: u64, now: u64) void {
        w.st.warned_for = d;
        const f = record.Fields.init(w.a);
        f.w.fieldInt("deadline_boot_ns", d) catch {};
        w.rec(.warned, f);
        var db: [32]u8 = undefined;
        w.say("hostgraph: {s} is not confirmed: it rolls back in {s} (hostgraph confirm {s}, from a new SSH login)", .{
            shortId(w.txid), arm.fmtDur(&db, (d -| now) / std.time.ns_per_ms), shortId(w.txid),
        });
    }

    /// The decision cannot be read, nothing says what it was, and the
    /// `try` is not armed any more.
    fn unknown(w: *W) u8 {
        w.restoreKeepalive();
        const why = switch (decision.read(w.a, w.txdir)) {
            .err => |e| e,
            else => "an error",
        };
        w.say("hostgraph: {s}: {s}/" ++ decision.NAME ++ " cannot be read ({s}), and it is not armed any more: nothing runs unattended (hostgraph rollback {s} rolls it back)", .{ shortId(w.txid), w.txdir, why, shortId(w.txid) });
        return 0;
    }

    /// The deadline passed: the unattended rollback, retried as the
    /// header says.
    fn expire(w: *W) u8 {
        // The decision (decision.zig): `expired` unless `confirm` decided
        // first; durable before the rollback starts.
        const out = decision.take(w.a, w.txdir, .expired, "watcher") catch |e| {
            if (e == error.DecisionUnknown) return w.unknown();
            sys.stderrPrint("hostgraph: watcher: cannot write {s}/" ++ decision.NAME ++ " ({s}, errno {d}); retrying\n", .{ w.txdir, @errorName(e), sys.last_errno });
            return 1; // Restart=on-failure: a new watcher tries again
        };
        switch (out) {
            .won => if (w.m.test_crash_after_decision) {
                sys.stderrPrint("hostgraph: test: watcher {s} after the decision\n", .{if (w.m.test_crash_sysrq) "crashes the machine (sysrq)" else "killed"});
                arming.crashNow(w.m.test_crash_sysrq);
            },
            .lost => |d| switch (d.kind) {
                .confirmed => return w.confirmedBy(d),
                .requested => return w.requestedBy(d),
                .expired => {},
                .check_failed => return w.rollbackLoop("check-failed"),
            },
        }
        if (!w.st.expired) {
            w.st.expired = true;
            w.rec(.expired, null);
        }
        return w.rollbackLoop("expired");
    }

    /// The checks' turn: the root has exited (an `exit` clock, or a
    /// `crash` clock: the supervisor died). Never during a `loss` or
    /// `max` clock while the root runs.
    fn checksDue(w: *W) bool {
        if (!w.checks.any()) return false;
        const f = w.st.clock.firm orelse return false;
        return f.source == .exit or f.source == .crash or w.st.root_exited;
    }

    /// One run of every check (`start`: with the banner probe), recorded;
    /// a failure says so on the terminal and in wall; the failure rule
    /// (`--check-failures` in a row, the clock's start included) returns
    /// the rollback's exit code, else null. A run's memory is its own
    /// (a run every 10 s for up to 24 h).
    fn runChecks(w: *W, phase: checks.Phase) ?u8 {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const ra = arena.allocator();
        const rs = checks.runAll(ra, w.checks, phase, w.txdir, w.start_ports);
        checks.recordAll(ra, w.txdir, phase, rs);
        const hit = w.counters.update(w.a, rs, w.checks.failures) catch null;
        for (rs) |r| {
            if (r.notice) |n| if (!std.mem.eql(u8, n, w.last_notice)) {
                w.last_notice = w.a.dupe(u8, n) catch "";
                w.say("hostgraph: {s}: {s}", .{ shortId(w.txid), n });
            };
            if (r.ok) continue;
            if (hit) |h| if (std.mem.eql(u8, h, r.name)) continue;
            var eb: [32]u8 = undefined;
            w.say("hostgraph: check failed: {s} ({s}), {d} of {d}", .{ r.name, checks.exitText(&eb, r), w.counters.count(r.name), w.checks.failures });
        }
        if (hit) |h| for (rs) |r| if (std.mem.eql(u8, r.name, h)) {
            const name = w.a.dupe(u8, r.name) catch r.name;
            const output = w.a.dupe(u8, r.output) catch "";
            var eb: [32]u8 = undefined;
            w.say("hostgraph: check failed: {s} ({s}), {d} of {d}: rolling back {s} (unattended)", .{ name, checks.exitText(&eb, r), w.checks.failures, w.checks.failures, shortId(w.txid) });
            return w.checkFailed(name, output);
        };
        return null;
    }

    /// A check failed `--check-failures` times in a row: the decision
    /// `check_failed` (unless `confirm` or a person decided first), its
    /// record, then the unattended rollback (`check-failed`), before the
    /// deadline.
    fn checkFailed(w: *W, name: []const u8, output: []const u8) u8 {
        const out = decision.take(w.a, w.txdir, .check_failed, "watcher") catch |e| {
            if (e == error.DecisionUnknown) return w.unknown();
            sys.stderrPrint("hostgraph: watcher: cannot write {s}/" ++ decision.NAME ++ " ({s}, errno {d}); retrying\n", .{ w.txdir, @errorName(e), sys.last_errno });
            return 1;
        };
        switch (out) {
            .won => {},
            .lost => |d| switch (d.kind) {
                .confirmed => return w.confirmedBy(d),
                .requested => return w.requestedBy(d),
                .expired => return w.rollbackLoop("expired"),
                .check_failed => {},
            },
        }
        if (!w.st.expired) {
            w.st.expired = true;
            const f = record.Fields.init(w.a);
            f.w.fieldStr("check", name) catch {};
            f.w.fieldStr("output", output[0..@min(output.len, checks.OUTPUT_MAX)]) catch {};
            f.w.fieldInt("failures", w.checks.failures) catch {};
            w.rec(.check_failed, f);
        }
        return w.rollbackLoop("check-failed");
    }

    /// A person's rollback took the decision (`requested`): it runs the
    /// rollback on their terminal, records `rolled_back` and removes the
    /// marker. While it runs this waits; if it dies first (or its rollback
    /// did not finish) this finishes it, as the deadline's rollback.
    fn requestedBy(w: *W, d: decision.Decision) u8 {
        w.restoreKeepalive();
        sys.stderrPrint("hostgraph: watcher: {s}: rollback requested at {s} ({s}); the watcher follows it\n", .{ w.txid, d.ts, d.by });
        const mp = std.fmt.allocPrint(w.a, "{s}/{s}", .{ arm.ARMED_DIR, w.txid }) catch return 0;
        while (decision.deciderAlive(d)) {
            if (!own.exists(mp)) return 0; // the decider finished
            sleepMs(100);
        }
        if (!own.exists(mp)) return 0;
        w.say("hostgraph: the rollback of {s} requested by {s} did not finish: the watcher finishes it", .{ shortId(w.txid), d.by });
        return w.rollbackLoop("requested");
    }

    /// The unattended rollback (`reason`), retried as the header says.
    fn rollbackLoop(w: *W, reason: [:0]const u8) u8 {
        // The rollback's own first line says it, as a wall line too (step 4).
        var fails: u32 = 0;
        // The first deferral reaches wall at once, a new reason too, the
        // same one every 5 min.
        var last_wall: u64 = 0;
        var last_why: []const u8 = "";
        while (true) {
            const code = w.runRollback(reason);
            switch (code) {
                0, 3, 4 => {
                    w.restoreKeepalive();
                    const f = record.Fields.init(w.a);
                    f.w.fieldInt("exit_code", code) catch {};
                    w.rec(.rolled_back, f);
                    w.disarm();
                    return 0;
                },
                5 => {
                    const now = bootNs();
                    const why = deferredWhy(w.a, w.txdir);
                    if (last_wall == 0 or now - last_wall >= DEFERRED_WALL_MS * std.time.ns_per_ms or !std.mem.eql(u8, why, last_why)) {
                        last_wall = now;
                        last_why = why;
                        w.say("hostgraph: the rollback of {s} is deferred ({s}); retrying every 10 s", .{ shortId(w.txid), why });
                    }
                },
                else => {
                    fails += 1;
                    if (fails >= FAIL_RETRIES) {
                        const f = record.Fields.init(w.a);
                        f.w.fieldInt("exit_code", code) catch {};
                        f.w.fieldStr("needs_person", "the unattended rollback failed") catch {};
                        w.rec(.notice, f);
                        w.say("hostgraph: the rollback of {s} failed (exit {d}) {d} times: a person is needed (hostgraph rollback {s}); the next boot rolls it back", .{ shortId(w.txid), code, fails, shortId(w.txid) });
                        return 1;
                    }
                },
            }
            sleepMs(RETRY_MS);
        }
    }

    /// `confirm` decided: what it may not have finished (it can be killed
    /// right after the decision) is done here, as it would have done it.
    fn confirmedBy(w: *W, d: decision.Decision) u8 {
        w.restoreKeepalive();
        sys.stderrPrint("hostgraph: watcher: {s} was confirmed at {s} ({s}); nothing to roll back\n", .{ w.txid, d.ts, d.by });
        // The decider still runs: it finishes (the marker goes), or it
        // dies first and this follows it.
        const mp = std.fmt.allocPrint(w.a, "{s}/{s}", .{ arm.ARMED_DIR, w.txid }) catch return 0;
        while (!arming.followConfirmed(w.a, w.txid, w.txdir, d, "watcher")) {
            if (!own.exists(mp)) return 0; // the decider did it
            sleepMs(100);
        }
        return 0;
    }

    fn runRollback(w: *W, reason: [:0]const u8) u8 {
        var eb: [4096]u8 = undefined;
        const exe = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &eb) catch return 127;
        const exe_z = w.a.dupeSentinel(u8, exe, 0) catch return 127;
        const sd = w.a.dupeSentinel(u8, w.state_dir, 0) catch return 127;
        const tx = w.a.dupeSentinel(u8, w.txid, 0) catch return 127;
        var av: std.ArrayList(?[*:0]const u8) = .empty;
        av.appendSlice(w.a, &.{ exe_z.ptr, "rollback", "--state-dir", sd.ptr, tx.ptr, "--unattended", reason.ptr }) catch return 127;
        // Test only (the crash test): the marker's failpoint for it.
        if (w.m.test_rollback_crash.len > 0) {
            av.appendSlice(w.a, &.{ "--test-crash-at", (w.a.dupeSentinel(u8, w.m.test_rollback_crash, 0) catch return 127).ptr, "--test-crash-mode", "sysrq" }) catch return 127;
            if (w.m.test_rollback_wait.len > 0) av.appendSlice(w.a, &.{ "--test-crash-wait", (w.a.dupeSentinel(u8, w.m.test_rollback_wait, 0) catch return 127).ptr }) catch return 127;
        }
        av.append(w.a, null) catch return 127;
        const argv: [*:null]const ?[*:0]const u8 = @ptrCast(av.items.ptr);
        // JOURNAL_STREAM: the rollback's stderr is this unit's journal
        // stream (it then does not write its lines to the journal twice).
        const js = journalStream(w.a);
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", js };
        return sys.runWait(argv, &envp) catch 127;
    }

    /// The marker goes (durably), and the backstop's timer with the last one.
    fn disarm(w: *W) void {
        _ = arm.remove(w.a, arm.ARMED_DIR, w.txid) catch {};
        const left = arm.list(w.a, arm.ARMED_DIR) catch return;
        if (left.len == 0) {
            var ob: [256]u8 = undefined;
            _ = tools.run(w.a, "systemctl", &.{ "stop", "--no-block", units.TIMER }, &ob, false) catch {};
        }
    }
};

/// `JOURNAL_STREAM=...` from this process's environment (systemd sets it
/// for a unit whose stderr is the journal), else null.
fn journalStream(a: std.mem.Allocator) ?[*:0]const u8 {
    const b = a.alloc(u8, 64 << 10) catch return null;
    const env = sys.readFile("/proc/self/environ", b) catch return null;
    var it = std.mem.splitScalar(u8, env, 0);
    while (it.next()) |kv| if (std.mem.startsWith(u8, kv, "JOURNAL_STREAM=")) return (a.dupeSentinel(u8, kv, 0) catch return null).ptr;
    return null;
}

/// Why the unattended rollback was deferred: `deferred` in the session's
/// directory, written by the rollback (retryLater).
pub fn deferredWhy(a: std.mem.Allocator, txdir: []const u8) []const u8 {
    const p = std.fmt.allocPrintSentinel(a, "{s}/deferred", .{txdir}, 0) catch return "another rollback is running";
    const b = a.alloc(u8, 1024) catch return "another rollback is running";
    const s = sys.readFile(p, b) catch return "another rollback is running";
    return if (s.len > 0) s else "another rollback is running";
}

fn watcherFields(a: std.mem.Allocator, n: u32) *record.Fields {
    const f = record.Fields.init(a);
    f.w.fieldInt("pid", sys.getpid()) catch {};
    f.w.fieldInt("n", n) catch {};
    return f;
}

fn writeValues(f: *record.Fields, key: []const u8, v: keepalive.Values) void {
    f.w.key(key) catch return;
    f.w.beginObject() catch return;
    f.w.fieldInt("on", v.on) catch {};
    f.w.fieldInt("idle", v.idle) catch {};
    f.w.fieldInt("intvl", v.intvl) catch {};
    f.w.fieldInt("cnt", v.cnt) catch {};
    f.w.endObject() catch {};
}

/// Puts the login socket's keepalive values back from the records, when
/// a `keepalive` record holds old values and none says they are back:
/// for `try` after it stopped a watcher that came too late (an abort).
/// `by` goes into the record.
pub fn restoreKeepaliveOf(a: std.mem.Allocator, txdir: []const u8, by: []const u8) void {
    const recs = record.readAll(a, txdir) catch return;
    const st = replay(recs);
    if (st.keepalive_old == null or st.keepalive_restored) return;
    var w: W = .{ .a = a, .txid = "", .txdir = txdir, .state_dir = "", .st = st, .m = .{ .tx = "", .state_dir = "", .confirm_ms = 0, .pid = 0, .start_ticks = 0, .boot = "" } };
    sys.stderrPrint("hostgraph: {s}: the login socket's keepalive values go back (the watcher had set them)\n", .{by});
    w.restoreKeepalive();
}

/// `<txdir>/end_snapshots`: the watcher took the end snapshots of a
/// session whose supervisor died (key=value lines: taken_by, at, late,
/// parts).
pub const END_SNAPSHOTS = "end_snapshots";

fn present(dirfd: sys.fd_t, name: [*:0]const u8) bool {
    var stx: sys.Statx = undefined;
    sys.statx(dirfd, name, sys.AT_SYMLINK_NOFOLLOW, &stx) catch return false;
    return true;
}

fn addPart(a: std.mem.Allocator, l: *std.ArrayList(u8), p: []const u8) void {
    if (l.items.len > 0) l.append(a, ',') catch return;
    l.appendSlice(a, p) catch {};
}

pub fn shortId(txid: []const u8) []const u8 {
    return if (txid.len > 6) txid[txid.len - 6 ..] else txid;
}

fn sleepMs(ms: u64) void {
    var pf = [0]sys.pollfd{};
    _ = sys.poll(&pf, @intCast(ms)) catch {};
}

/// `pid` is the process that started at `start_ticks` (not a reused pid).
pub fn sameProcess(pid: u32, start_ticks: u64) bool {
    var pb: [64]u8 = undefined;
    var sb: [1024]u8 = undefined;
    const body = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{pid}), &sb) catch return false;
    const p = @import("login.zig").parseStat(body) orelse return false;
    return p.start_ticks == start_ticks;
}

/// Whether the session's cgroup (`/sys/fs/cgroup/hostgraph/<txid>`) has
/// no process now: `populated 0`, or the cgroup is gone.
pub fn cgroupEmpty(txid: []const u8) bool {
    var pb: [256]u8 = undefined;
    var buf: [256]u8 = undefined;
    const body = sys.readFile(sys.bufPrintZ(&pb, "/sys/fs/cgroup/hostgraph/{s}/cgroup.events", .{txid}), &buf) catch return sys.last_errno == sys.ENOENT;
    return std.mem.indexOf(u8, body, "populated 0") != null;
}

/// `end_snapshots` as written: who took them, when, which parts, whether
/// the session's cgroup was empty then (old records lack it: null).
pub const EndSnaps = struct {
    taken_by: []const u8 = "",
    at: []const u8 = "",
    parts: []const u8 = "",
    late: bool = false,
    cgroup_empty: ?bool = null,
    /// A rollback that took them again at E: whose it replaced, and when
    /// those were taken.
    replaced: []const u8 = "",
    replaced_at: []const u8 = "",
    /// `kill` (the rollback killed the supervisor) or `stop` (it emptied
    /// the cgroup of a session whose supervisor was gone).
    after: []const u8 = "",
    rollback: []const u8 = "",
};

pub fn readEndSnaps(a: std.mem.Allocator, txdir: []const u8) ?EndSnaps {
    const pth = std.fmt.allocPrint(a, "{s}/{s}", .{ txdir, END_SNAPSHOTS }) catch return null;
    const body = @import("../cmd/view.zig").readAll(a, pth, 1 << 12) catch return null;
    var e = EndSnaps{};
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const eq = std.mem.findScalar(u8, l, '=') orelse continue;
        const k = l[0..eq];
        const v = l[eq + 1 ..];
        if (std.mem.eql(u8, k, "taken_by")) e.taken_by = v;
        if (std.mem.eql(u8, k, "at")) e.at = v;
        if (std.mem.eql(u8, k, "parts")) e.parts = v;
        if (std.mem.eql(u8, k, "late")) e.late = std.mem.eql(u8, v, "1");
        if (std.mem.eql(u8, k, "cgroup_empty")) e.cgroup_empty = std.mem.eql(u8, v, "1");
        if (std.mem.eql(u8, k, "replaced")) e.replaced = v;
        if (std.mem.eql(u8, k, "replaced_at")) e.replaced_at = v;
        if (std.mem.eql(u8, k, "after")) e.after = v;
        if (std.mem.eql(u8, k, "rollback")) e.rollback = v;
    }
    return e;
}

fn hasPart(parts: []const u8, p: []const u8) bool {
    var it = std.mem.splitScalar(u8, parts, ',');
    while (it.next()) |x| if (std.mem.eql(u8, x, p)) return true;
    return false;
}

/// How a rollback that established E (case 2) takes the end snapshots.
pub const AtE = struct {
    /// The rollback's txid.
    rollback: []const u8,
    /// `kill` or `stop` (EndSnaps.after).
    after: []const u8,
};

/// The end snapshots of a session whose supervisor died (one rule:
/// whoever establishes E takes them at E; docs/try.md -> The supervisor
/// killed). Units, sysctl, network (only in the session's network
/// namespace), each only where its start snapshot exists, through a temp name; then
/// `end_snapshots` (`taken_by`, `at`, `late`, `parts`, `cgroup_empty`).
/// - The watcher (`at_e` null): the parts missing, with whether the
///   session's cgroup was empty (`late`: changes by others since the
///   supervisor died are taken for the session's).
/// - A rollback that emptied the cgroup (`at_e`): the parts missing, and
///   again every part the watcher took while the cgroup still held
///   processes (`replaced`, `replaced_at`); a watcher's taken with the
///   cgroup empty stands, as do the supervisor's own (its session end
///   runs after the cgroup emptied). Called before the rollback acts.
/// Returns whether anything was taken.
pub fn takeEndSnapshotsOf(a: std.mem.Allocator, txdir: []const u8, taken_by: []const u8, late: bool, at_e: ?AtE) bool {
    const dz = a.dupeSentinel(u8, txdir, 0) catch return false;
    const dirfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return false;
    defer sys.close(dirfd);
    const txid = txdir[if (std.mem.findScalarLast(u8, txdir, '/')) |k| k + 1 else 0..];
    const prev = readEndSnaps(a, txdir);
    // Parts to take again: the watcher's, taken while processes ran.
    var again: []const u8 = "";
    if (prev) |pv| {
        if (at_e == null) return false; // the watcher's, once
        if (std.mem.eql(u8, pv.taken_by, "rollback")) return false; // at E already
        if (pv.cgroup_empty orelse false) {
            sys.stderrPrint("hostgraph: {s}: the end snapshots its watcher took at {s} stand (the session's cgroup was empty then)\n", .{ taken_by, pv.at });
            return false;
        }
        again = pv.parts;
    }
    const empty = if (at_e != null) true else cgroupEmpty(txid);
    var parts: std.ArrayList(u8) = .empty;
    const t0 = sys.clockRealtime();
    if (present(dirfd, "systemd-before.txt") and (!present(dirfd, "systemd-after.txt") or hasPart(again, "units"))) {
        if (@import("../units/systemd.zig").save(a, dirfd, "systemd-after.txt")) |why|
            sys.stderrPrint("hostgraph: {s}: no units end snapshot: {s}\n", .{ taken_by, why })
        else
            addPart(a, &parts, "units");
    }
    if (present(dirfd, "sysctl-before.txt") and (!present(dirfd, "sysctl-after.txt") or hasPart(again, "sysctl"))) {
        if (@import("../sysctl/sysctl.zig").save(a, dirfd, "sysctl-after.txt")) |why|
            sys.stderrPrint("hostgraph: {s}: no sysctl end snapshot: {s}\n", .{ taken_by, why })
        else
            addPart(a, &parts, "sysctl");
    }
    if (present(dirfd, "net/before.txt") and (!present(dirfd, "net/after.txt") or hasPart(again, "network"))) {
        const meta = @import("../cmd/view.zig").readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return false, 64 << 20) catch "";
        if (@import("../net/end.zig").sameNetns(jsonread.parse(a, meta) catch null) != true) {
            sys.stderrPrint("hostgraph: {s}: not in the session's network namespace: its network end snapshot is not taken here\n", .{taken_by});
        } else {
            const r = @import("../net/snapshot.zig").save(a, dirfd, "after");
            if (r.err) |e| sys.stderrPrint("hostgraph: {s}: no network end snapshot: {s}\n", .{ taken_by, e }) else addPart(a, &parts, "network");
        }
    }
    if (parts.items.len == 0) {
        if (prev == null) sys.stderrPrint("hostgraph: {s}: the session's end snapshots are all there (session end took them)\n", .{taken_by});
        return false;
    }
    var tb: [24]u8 = undefined;
    var body: std.ArrayList(u8) = .empty;
    body.print(a, "v=1\ntaken_by={s}\nat={s}\nlate={d}\nparts={s}\ncgroup_empty={d}\n", .{
        taken_by, json.formatTs(&tb, t0.sec, t0.nsec), @intFromBool(late), parts.items, @intFromBool(empty),
    }) catch return false;
    if (at_e) |e| {
        body.print(a, "after={s}\nrollback={s}\n", .{ e.after, e.rollback }) catch return false;
        if (prev) |pv| body.print(a, "replaced={s}\nreplaced_at={s}\nreplaced_parts={s}\n", .{ pv.taken_by, pv.at, pv.parts }) catch return false;
    }
    const tmp = std.fmt.allocPrintSentinel(a, ".{s}.{d}.tmp", .{ END_SNAPSHOTS, sys.getpid() }, 0) catch return false;
    {
        const fd = sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return false;
        defer sys.close(fd);
        sys.writeAll(fd, body.items) catch return false;
        sys.fsync(fd) catch {};
    }
    sys.renameat(dirfd, tmp, dirfd, END_SNAPSHOTS) catch return false;
    sys.fsync(dirfd) catch {};
    if (prev) |pv| {
        sys.stderrPrint("hostgraph: {s}: the session's end snapshots taken again at its end ({s}); its watcher's, at {s}, came while processes of the session still ran\n", .{ taken_by, parts.items, pv.at });
    } else {
        sys.stderrPrint("hostgraph: {s}: the session's end snapshots taken ({s}){s}{s}\n", .{
            taken_by, parts.items,
            if (late) "; late: the supervisor was gone when this watcher started" else "",
            if (!empty) "; processes of the session still run: the rollback that stops them takes them again" else "",
        });
    }
    return true;
}

/// `hostgraph _watch TXID`.
pub fn main(gpa: std.mem.Allocator, txid: []const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    own.unattended = true;
    const m = switch (arm.load(a, txid)) {
        .there => |x| x,
        .absent => {
            sys.stderrPrint("hostgraph: watcher: {s} is not armed; nothing to watch\n", .{txid});
            return 0;
        },
        .err => |e| {
            sys.stderrPrint("hostgraph: watcher: {s}/{s} cannot be read ({s}), and no session of that name is in " ++ own.DEFAULT_STATE_DIR ++ "\n", .{ arm.ARMED_DIR, txid, e });
            return 1;
        },
    };
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ m.state_dir, m.tx }) catch return 1;
    const ld = load(a, m, txdir);
    const recs = ld.recs;
    sys.state_dir = m.state_dir;
    var w: W = .{ .a = a, .txid = m.tx, .txdir = txdir, .state_dir = m.state_dir, .st = ld.st, .m = m };
    if (m.from != .marker) sys.stderrPrint("hostgraph: watcher: {s}/{s} cannot be read; {s}\n", .{ arm.ARMED_DIR, txid, if (m.from == .record) "its `armed` record says the same" else "nor can its record" });
    switch (decision.follow(a, txdir)) {
        .undecided => {},
        .unknown => return w.unknown(),
        // Decided before this watcher started (a restart): follow it.
        .decided => |d| {
            if (d.kind == .confirmed) return w.confirmedBy(d);
            if (d.kind == .requested) return w.requestedBy(d);
            w.rec(.watcher, watcherFields(a, w.st.watchers));
            return w.expire();
        },
    }
    if (w.st.ended) |e| {
        sys.stderrPrint("hostgraph: watcher: {s} already ended ({s})\n", .{ txid, e });
        if (std.mem.eql(u8, e, "rolled_back") or std.mem.eql(u8, e, "aborted")) w.disarm();
        return 0;
    }
    if (ld.bad) |e| {
        w.rec_why = e;
        if (w.recordsLost()) |code| return code;
    }
    switch (checks.load(a, txdir)) {
        .absent => {},
        .err => |e| {
            // The deadline stands; said once per `try`.
            const said = for (recs) |r| {
                if (Value.boolean(r.get("checks_unreadable"))) break true;
            } else false;
            if (!said) {
                const f = record.Fields.init(a);
                f.w.fieldBool("checks_unreadable", true) catch {};
                w.rec(.notice, f);
                w.say("hostgraph: {s}: its health checks, {s}/" ++ checks.FILE ++ ", cannot be read ({s}): none are run, and it cannot be confirmed; its deadline stands", .{ shortId(w.txid), txdir, e });
            }
        },
        .there => |l| {
            w.checks = l.config;
            w.start_ports = l.start_ports;
            // A restarted watcher: the failure counts and the clock's first
            // run from the records (the banner probe is not repeated).
            for (recs) |r| {
                if (!std.mem.eql(u8, Value.str(r.get("type")) orelse "", "check")) continue;
                const ph = Value.str(r.get("phase")) orelse "";
                if (!std.mem.eql(u8, ph, "start") and !std.mem.eql(u8, ph, "interval")) continue;
                w.checks_started = true;
                const one = [_]checks.Result{.{ .name = Value.str(r.get("name")) orelse "", .ok = Value.boolean(r.get("ok")) }};
                _ = w.counters.update(a, &one, std.math.maxInt(u32)) catch {};
            }
        },
    }
    w.idle = .{ .limit_ms = w.st.idle_ms, .prompt_since = null };
    // Lines already read by the replay are not followed again.
    w.rec_off = fileSize(a, txdir, record.NAME);
    // The idle limit from the start: at the prompt since the last step's
    // end (a restarted watcher), else since the session's start.
    w.ev_off = 0;
    {
        const now0 = bootNs();
        w.idle.stepEnd(now0 / std.time.ns_per_ms);
        w.followSteps(now0);
        // A restarted watcher: the signal whose clock runs has fired (life
        // after it cancels the clock, the lines typed before it do not);
        // the root's exit has its clock, and the login socket its values.
        if (w.st.clock.loss) |l| if (std.mem.eql(u8, l.signal, "idle")) {
            w.idle.fired = true;
        } else {
            w.sock.fired = l.signal;
        };
        w.clockChange(ld.exit, now0);
        if (w.st.root_exited) w.restoreKeepalive();
    }
    if (w.st.expired) {
        w.rec(.watcher, watcherFields(a, w.st.watchers));
        return w.expire();
    }
    // The supervisor: a pidfd, checked to be the process that armed it.
    w.sup_gone_at_start = !sameProcess(m.pid, m.start_ticks);
    if (sameProcess(m.pid, m.start_ticks)) {
        w.sup_fd = sys.pidfdOpen(@intCast(m.pid)) catch -1;
        if (w.sup_fd >= 0 and !sameProcess(m.pid, m.start_ticks)) {
            sys.close(w.sup_fd);
            w.sup_fd = -1;
        }
    }
    // Keepalive before the `watcher` record: `try` waits for that record
    // and then says which signals cover the session.
    w.setKeepalive();
    if (w.st.max_ms == 0 and w.st.max_fallback_ms > 0 and !w.sock.keepalive) {
        w.st.max_ms = w.st.max_fallback_ms;
        var db: [32]u8 = undefined;
        sys.stderrPrint("hostgraph: watcher: no keepalive on a login socket: the shell's maximum duration is {s}\n", .{arm.fmtDur(&db, w.st.max_ms)});
    }
    if (w.m.test_watcher_slow and w.st.watchers == 0) {
        sys.stderrPrint("hostgraph: watcher: test: the watcher record comes late (--test-watcher-slow)\n", .{});
        sleepMs(@import("arming.zig").WATCHER_WAIT_MS + 5_000);
    }
    w.rec(.watcher, watcherFields(a, w.st.watchers));
    if (w.sup_fd < 0) w.supervisorGone(bootNs());
    const ino = inotifyInit();
    if (ino >= 0) {
        const dz = a.dupeSentinel(u8, txdir, 0) catch return 1;
        _ = linux.syscall3(.inotify_add_watch, @bitCast(@as(isize, ino)), @intFromPtr(dz.ptr), IN_MODIFY | IN_CREATE | IN_MOVED_TO);
    }
    var next_sample: u64 = 0;
    while (true) {
        const now = bootNs();
        w.followRecords(now);
        own.fresh();
        switch (decision.follow(a, txdir)) {
            .undecided => {},
            .unknown => return w.unknown(),
            .decided => |d| switch (d.kind) {
                .confirmed => return w.confirmedBy(d),
                .requested => return w.requestedBy(d),
                // Its rollback runs elsewhere, or did not finish.
                .expired => if (!decision.deciderAlive(d)) return w.expire(),
                .check_failed => return w.rollbackLoop("check-failed"),
            },
        }
        if (w.rec_bad_since != 0 and !w.rec_lost and now - w.rec_bad_since >= own.RETRY_MS * std.time.ns_per_ms)
            if (w.recordsLost()) |code| return code;
        if (w.st.ended) |e| {
            // Confirmed: the login socket's keepalive values go back.
            w.restoreKeepalive();
            sys.stderrPrint("hostgraph: watcher: {s} ({s}); the watcher ends\n", .{ txid, e });
            return 0;
        }
        w.followSteps(now);
        if (now >= next_sample) {
            next_sample = now + loss.SAMPLE_MS * std.time.ns_per_ms;
            w.sample(now);
        }
        if (!w.st.root_exited) w.lossSignal(w.idle.check(now / std.time.ns_per_ms), "", now);
        if (w.st.max_ms > 0 and now >= w.st.start_ns + w.st.max_ms * std.time.ns_per_ms)
            w.clockChange(w.st.clock.onMax(w.st.start_ns + w.st.max_ms * std.time.ns_per_ms), now);
        var wake: u64 = next_sample;
        if (w.st.clock.deadline()) |d| if (now >= d) return w.expire();
        if (w.checksDue()) {
            if (now >= w.next_check) {
                const phase: checks.Phase = if (w.checks_started) .interval else .start;
                w.checks_started = true;
                if (w.runChecks(phase)) |code| return code;
                w.next_check = bootNs() + checks.INTERVAL_MS * std.time.ns_per_ms;
            }
            wake = @min(wake, w.next_check);
        }
        if (w.st.clock.deadline()) |d| {
            if (now >= d) return w.expire();
            const wa = clockmod.warnAt(d);
            if (now >= wa and w.st.warned_for != d) w.warn(d, now);
            if (w.st.warned_for != d) wake = @min(wake, wa);
            wake = @min(wake, d);
        }
        if (w.idle.due()) |du| wake = @min(wake, du * std.time.ns_per_ms);
        if (w.st.max_ms > 0) {
            const mx = w.st.start_ns + w.st.max_ms * std.time.ns_per_ms;
            if (mx > now) wake = @min(wake, mx);
        }
        const ms: i32 = @intCast(@min(@max((wake -| now) / std.time.ns_per_ms, 1), 5_000));
        var fds = [_]sys.pollfd{
            .{ .fd = w.sup_fd, .events = sys.POLLIN, .revents = 0 },
            .{ .fd = ino, .events = sys.POLLIN, .revents = 0 },
        };
        _ = sys.poll(&fds, ms) catch {};
        if (fds[0].revents != 0 and !w.sup_gone) w.supervisorGone(bootNs());
        if (fds[1].revents != 0) {
            var buf: [4096]u8 align(8) = undefined;
            while (sys.read(ino, &buf)) |n| {
                if (n == 0) break;
            } else |_| {}
        }
    }
}

const IN_MODIFY: u32 = 0x2;
const IN_MOVED_TO: u32 = 0x80;
const IN_CREATE: u32 = 0x100;

/// inotify_init1(IN_NONBLOCK | IN_CLOEXEC); -1 when refused (the
/// watcher then polls every 5 s at most, as it does anyway).
fn inotifyInit() sys.fd_t {
    const rc = linux.syscall1(.inotify_init1, sys.O_NONBLOCK | sys.O_CLOEXEC);
    if (sys.errnoOf(rc) != 0) return -1;
    return @intCast(rc);
}

fn fileSize(a: std.mem.Allocator, dir: []const u8, name: []const u8) u64 {
    const p = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0) catch return 0;
    var stx: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, p, 0, &stx) catch return 0;
    return stx.size;
}

test replay {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"v":1,"seq":0,"ts":"x","type":"armed","confirm_ms":300000,"start_boot_ns":1000,"idle_ms":1800000,"keepalive":true,"login":{"pid":40,"start_ticks":7,"inode":99}}
        \\{"v":1,"seq":1,"ts":"x","type":"watcher","pid":5,"n":0}
        \\{"v":1,"seq":2,"ts":"x","type":"keepalive","old":{"on":1,"idle":7200,"intvl":75,"cnt":9},"new":{"on":1,"idle":30,"intvl":10,"cnt":127}}
        \\{"v":1,"seq":3,"ts":"x","type":"loss","signal":"keepalive"}
        \\{"v":1,"seq":4,"ts":"x","type":"clock","source":"loss","start_boot_ns":5000000000,"signal":"keepalive"}
        \\{"v":1,"seq":5,"ts":"x","type":"root_exit","boot_ns":9000000000}
        \\{"v":1,"seq":6,"ts":"x","type":"clock","source":"exit","start_boot_ns":5000000000}
        \\
    ;
    const recs = try record.parseAll(a, body);
    const st = replay(recs);
    try std.testing.expectEqual(@as(u64, 300 * std.time.ns_per_s), st.clock.dur_ns);
    try std.testing.expectEqual(@as(u32, 99), st.login.?.inode);
    try std.testing.expect(st.root_exited);
    try std.testing.expect(st.clock.loss == null);
    try std.testing.expectEqual(clockmod.Source.exit, st.clock.firm.?.source);
    try std.testing.expectEqual(@as(?u64, 305 * std.time.ns_per_s), st.clock.deadline());
    try std.testing.expectEqual(@as(i32, 7200), st.keepalive_old.?.idle);
    try std.testing.expect(!st.keepalive_restored);
    try std.testing.expectEqual(@as(u32, 1), st.watchers);
    try std.testing.expect(st.ended == null);
}

test {
    std.testing.refAllDecls(@This());
}
