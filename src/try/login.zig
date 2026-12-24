//! The confirming login (D15): the per-connection sshd process above the
//! process that runs `confirm`, when it started, and the terminal kind.
//! Pure parts (stat parsing, the ancestor walk, the start-time rule, the
//! terminal kind) are unit-tested; `chainOf` reads /proc.

const std = @import("std");
const sys = @import("../linux/sys.zig");

/// One process of the ancestry, from `/proc/PID/stat` and `cmdline`.
pub const Proc = struct {
    pid: u32,
    ppid: u32,
    comm: []const u8,
    /// Field 3: `Z` is a zombie.
    state: u8 = '?',
    /// Field 6: the session id.
    sid: i32 = 0,
    /// argv joined with spaces (the process title sshd sets).
    title: []const u8 = "",
    /// Field 22: clock ticks since boot (CLOCK_BOOTTIME on 5.3 and later).
    start_ticks: u64,
    /// Field 7: the controlling terminal's device number (0: none).
    tty_nr: u32,
};

/// Fields of `/proc/PID/stat`. The comm is between the first '(' and the
/// last ')' (it may hold spaces and parentheses).
pub fn parseStat(body: []const u8) ?Proc {
    const lp = std.mem.findScalar(u8, body, '(') orelse return null;
    const rp = std.mem.findScalarLast(u8, body, ')') orelse return null;
    if (rp < lp) return null;
    const pid = std.fmt.parseInt(u32, std.mem.trim(u8, body[0..lp], " "), 10) catch return null;
    var it = std.mem.tokenizeScalar(u8, body[rp + 1 ..], ' ');
    // Field 3 (state) is the first token after the comm.
    var f: usize = 3;
    var ppid: u32 = 0;
    var tty: u32 = 0;
    var start: u64 = 0;
    var state: u8 = '?';
    var sid: i32 = 0;
    while (it.next()) |t| : (f += 1) {
        switch (f) {
            3 => state = t[0],
            6 => sid = std.fmt.parseInt(i32, t, 10) catch return null,
            4 => ppid = std.fmt.parseInt(u32, t, 10) catch return null,
            7 => tty = @bitCast(std.fmt.parseInt(i32, t, 10) catch return null),
            22 => {
                start = std.fmt.parseInt(u64, t, 10) catch return null;
                break;
            },
            else => {},
        }
    }
    if (f != 22) return null;
    return .{ .pid = pid, .ppid = ppid, .comm = body[lp + 1 .. rp], .start_ticks = start, .tty_nr = tty, .state = state, .sid = sid };
}

fn isSshd(p: Proc) bool {
    return std.mem.eql(u8, p.comm, "sshd") or std.mem.eql(u8, p.comm, "sshd-session") or std.mem.eql(u8, p.comm, "sshd-auth");
}

/// The listening sshd: its title says `[listener]` (OpenSSH 8.x to 10.x:
/// "sshd: /usr/sbin/sshd -D [listener] 0 of 10-100 startups").
fn isListener(p: Proc) bool {
    return isSshd(p) and std.mem.find(u8, p.title, "[listener]") != null;
}

/// In `chain` (the process first, then its parent, up to PID 1), the
/// per-connection sshd process: the topmost sshd process that is not the
/// listener (`sshd-session: root [priv]` on 10.x, `sshd: root@pts/0` on
/// 9.6; under socket activation with `Accept=yes`, the one whose parent
/// is systemd). Its index in `chain`, or null without one.
pub fn perConnection(chain: []const Proc) ?usize {
    var found: ?usize = null;
    for (chain, 0..) |p, i| {
        if (isListener(p)) break;
        if (isSshd(p)) found = i else if (found != null) break;
    }
    return found;
}

pub const Tty = enum { none, pts, console, other };

/// The kind of a controlling terminal by device number: a virtual console
/// (`/dev/ttyN`, major 4 minor 1-63), a serial one (`ttyS*`, major 4
/// minor 64-255), `hvc*` (major 229), a pseudo-terminal (majors 136-143).
pub fn ttyKind(tty_nr: u32) Tty {
    if (tty_nr == 0) return .none;
    // Kernel encoding: major in bits 8-19, minor in 0-7 and 20-31.
    const major = (tty_nr >> 8) & 0xfff;
    const minor = (tty_nr & 0xff) | ((tty_nr >> 12) & 0xfff00);
    if (major >= 136 and major <= 143) return .pts;
    if (major == 4 and minor >= 1) return .console;
    if (major == 229) return .console;
    return .other;
}

/// The start-time rule (D15): the per-connection sshd started after the
/// session's last recorded change. Both in CLOCK_BOOTTIME ns. `start` is
/// the tick (10 ms) the process started in, so its real start lies in
/// [start, start + tick); `window_ns` (20 ms) is added so that a doubt
/// refuses.
pub fn startedAfter(start_boot_ns: u64, change_boot_ns: u64, window_ns: u64) bool {
    return order(start_boot_ns, change_boot_ns, window_ns) == .newer;
}

/// The connection against the last change (D15, three outcomes):
/// `newer` (started more than `window_ns` after it), `older` (even its
/// latest possible start, `start + tick`, lies more than `window_ns`
/// before it), else `close`: too close to tell which came first.
pub const Order = enum { newer, close, older };

pub fn order(start_boot_ns: u64, change_boot_ns: u64, window_ns: u64) Order {
    if (start_boot_ns > change_boot_ns + window_ns) return .newer;
    if (start_boot_ns + ticksToNs(1) + window_ns < change_boot_ns) return .older;
    return .close;
}

/// `confirm`'s refusal for a connection that is not `newer` (null for
/// `newer`). `what`: the change ("step 1, chown /root/.bash_history"),
/// `at`: its time, `start_boot_ns` and `change_boot_ns` as for `order`.
pub fn orderRefusal(a: std.mem.Allocator, o: Order, what: []const u8, at: []const u8, start_boot_ns: u64, change_boot_ns: u64) ?[]const u8 {
    return switch (o) {
        .newer => null,
        .older => std.fmt.allocPrint(a, "this SSH connection is older than the last change ({s}, {s}): confirm from a new one. A login made after the old shell or command has exited is accepted; a channel of an older connection (ControlMaster) is no new login", .{ what, at }) catch null,
        .close => blk: {
            const d = if (start_boot_ns > change_boot_ns) start_boot_ns - change_boot_ns else change_boot_ns - start_boot_ns;
            // Its real start lies up to a tick after `start`: the larger distance.
            const far = @max(d, if (start_boot_ns + ticksToNs(1) > change_boot_ns) start_boot_ns + ticksToNs(1) - change_boot_ns else 0);
            const n = @max(1, (far + 999_999) / 1_000_000);
            break :blk std.fmt.allocPrint(a, "this connection started within {d} ms of the last change ({s}, {s}): too close to tell which came first; open a new connection and confirm again", .{ n, what, at }) catch null;
        },
    };
}

/// `confirm`'s refusal when the last change comes from a process of the
/// session that still runs. Facts only: what it is, what it changed and
/// when, when a login is accepted, what --from-any gives up. Never what
/// to do with the process: it may be a daemon, or dpkg in the middle of
/// an upgrade. `what` and `at` as for `orderRefusal`.
pub fn leftoverRefusal(a: std.mem.Allocator, what: []const u8, at: []const u8, comm: []const u8, pid: i32) ?[]const u8 {
    return std.fmt.allocPrint(a, "this SSH connection is not newer than the last change ({s}, {s}), which comes from {s}, pid {d}, a process of the session that is still running. A login made after its last write is accepted; while it goes on writing, none is. --from-any accepts this login, and gives up the proof that a login still works after the last change", .{ what, at, comm, pid }) catch null;
}

/// The same when the old shell is not idle and what runs in it (`busy`:
/// "step 4 `apt full-upgrade`", "dpkg (pid 812)") made the change.
pub fn runningRefusal(a: std.mem.Allocator, what: []const u8, at: []const u8, busy: []const u8, root: i32) ?[]const u8 {
    return std.fmt.allocPrint(a, "this SSH connection is not newer than the last change ({s}, {s}), and {s} is still running in the old shell, pid {d}: let it finish, then confirm from a new connection (the clock keeps running). --from-any accepts this login (with --wait once it has ended, with --end by ending it now), and gives up the proof that a login still works after the last change", .{ what, at, busy, root }) catch null;
}

/// `confirm --wait`: the command changed something while it ran, so the
/// login is older than the last change now.
pub fn waitedRefusal(a: std.mem.Allocator, what: []const u8, at: []const u8) ?[]const u8 {
    return std.fmt.allocPrint(a, "what ran in the old shell has ended, and it changed something while this login waited ({s}, {s}): this SSH connection is not newer than the last change any more. Nothing was ended or confirmed (the clock keeps running): confirm from a new connection", .{ what, at }) catch null;
}

/// `confirm`'s last judgment, right before the decision: something
/// changed after this login was made. The old shell has ended (`ended`:
/// this confirm ended it, that pid); `from`: a process of the session
/// that made the change and still runs; `when`: when the deadline rolls
/// it back.
pub fn lateRefusal(a: std.mem.Allocator, what: []const u8, at: []const u8, ended: ?i32, from: []const u8, when: []const u8) ?[]const u8 {
    const by = if (ended) |r| std.fmt.allocPrint(a, " (this confirm ended its root, pid {d})", .{r}) catch return null else "";
    const who = if (from.len > 0) std.fmt.allocPrint(a, ", which comes from {s}, a process of the session that is still running (a login made after its last write is accepted)", .{from}) catch return null else "";
    return std.fmt.allocPrint(a, "nothing was confirmed: the session has ended{s}, and its last change ({s}, {s}){s} is not older than this SSH connection, which proves nothing about it. It is rolled back at {s} unless confirmed: confirm from a new connection", .{ by, what, at, who, when }) catch null;
}

test "refusals: a running process is never to be killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_][]const u8{
        leftoverRefusal(a, "step 1, write /etc/x", "07:01:27 UTC", "sh", 812).?,
        runningRefusal(a, "step 4, write /etc/x", "07:01:27 UTC", "step 4 `apt full-upgrade`", 2231).?,
        waitedRefusal(a, "step 4, write /etc/x", "07:01:27 UTC").?,
        lateRefusal(a, "step 4, write /etc/x", "07:01:27 UTC", 2231, "sh, pid 812", "07:05:00 UTC (in 211 s)").?,
        lateRefusal(a, "step 4, write /etc/x", "07:01:27 UTC", null, "", "07:05:00 UTC (in 211 s)").?,
    };
    for (all) |t| {
        try std.testing.expect(std.mem.find(u8, t, "/etc/x, 07:01:27 UTC") != null);
        try std.testing.expect(std.mem.find(u8, t, "kill") == null and std.mem.find(u8, t, "stop it") == null);
    }
    try std.testing.expect(std.mem.find(u8, all[0], "which comes from sh, pid 812, a process of the session that is still running") != null);
}

/// Who made a change, by the log: the pid that made it, then its
/// ancestors as the events name them (`ppids`: a process's parent at its
/// last event), nearest first. The writer itself is often gone: a daemon
/// that runs `date > FILE` writes through a child.
pub fn ancestry(a: std.mem.Allocator, pid: i32, ppids: *const std.AutoHashMapUnmanaged(i32, i32)) []const i32 {
    var out: std.ArrayList(i32) = .empty;
    var cur = pid;
    while (cur > 1 and out.items.len < 64) {
        if (std.mem.findScalar(i32, out.items, cur) != null) break;
        out.append(a, cur) catch break;
        cur = ppids.get(cur) orelse break;
    }
    return out.items;
}

test ancestry {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: std.AutoHashMapUnmanaged(i32, i32) = .empty;
    try m.put(a, 50, 40);
    try m.put(a, 40, 30);
    try std.testing.expectEqualSlices(i32, &.{ 50, 40, 30 }, ancestry(a, 50, &m));
    try std.testing.expectEqualSlices(i32, &.{7}, ancestry(a, 7, &m));
    // Reused pids can make a loop.
    try m.put(a, 30, 50);
    try std.testing.expectEqualSlices(i32, &.{ 50, 40, 30 }, ancestry(a, 50, &m));
    try std.testing.expectEqual(@as(usize, 0), ancestry(a, 0, &m).len);
}

pub const CLK_TCK: u64 = 100;

pub fn ticksToNs(t: u64) u64 {
    return t * (1_000_000_000 / CLK_TCK);
}

/// The ancestry of `pid`, from `/proc`: the process first. At most 64.
pub fn chainOf(a: std.mem.Allocator, pid: u32) ![]Proc {
    var out: std.ArrayList(Proc) = .empty;
    var cur = pid;
    while (cur > 0 and out.items.len < 64) {
        var pb: [64]u8 = undefined;
        var sb: [1024]u8 = undefined;
        const st = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{cur}), &sb) catch break;
        var p = parseStat(st) orelse break;
        p.comm = try a.dupe(u8, p.comm);
        var cb: [1024]u8 = undefined;
        if (sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/cmdline", .{cur}), &cb)) |c| {
            const t = try a.dupe(u8, std.mem.trimEnd(u8, c, "\x00"));
            std.mem.replaceScalar(u8, t, 0, ' ');
            p.title = t;
        } else |_| {}
        try out.append(a, p);
        if (cur == 1) break;
        cur = p.ppid;
    }
    return out.items;
}

test parseStat {
    const p = parseStat("2231 (sshd-session) S 2230 2231 2231 34816 2231 4194560 1 0 0 0 0 0 0 0 20 0 1 0 98765 1000 100").?;
    try std.testing.expectEqual(@as(u32, 2231), p.pid);
    try std.testing.expectEqual(@as(u32, 2230), p.ppid);
    try std.testing.expectEqualStrings("sshd-session", p.comm);
    try std.testing.expectEqual(@as(u64, 98765), p.start_ticks);
    try std.testing.expectEqual(@as(u32, 34816), p.tty_nr);
    const q = parseStat("9 (a) b) c) R 1 9 9 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 77 0 0").?;
    try std.testing.expectEqualStrings("a) b) c", q.comm);
    try std.testing.expectEqual(@as(u64, 77), q.start_ticks);
    try std.testing.expect(parseStat("9 (x) R 1") == null);
}

test perConnection {
    // OpenSSH 10: bash <- sshd-session root@pts/0 <- sshd-session [priv] <- listener <- systemd.
    const c10 = [_]Proc{
        .{ .pid = 50, .ppid = 40, .comm = "bash", .start_ticks = 9, .tty_nr = 0 },
        .{ .pid = 40, .ppid = 30, .comm = "sshd-session", .title = "sshd-session: root@pts/0", .start_ticks = 8, .tty_nr = 0 },
        .{ .pid = 30, .ppid = 20, .comm = "sshd-session", .title = "sshd-session: root [priv]", .start_ticks = 8, .tty_nr = 0 },
        .{ .pid = 20, .ppid = 1, .comm = "sshd", .title = "sshd: /usr/sbin/sshd -D [listener] 0 of 10-100 startups", .start_ticks = 1, .tty_nr = 0 },
        .{ .pid = 1, .ppid = 0, .comm = "systemd", .start_ticks = 0, .tty_nr = 0 },
    };
    try std.testing.expectEqual(@as(?usize, 2), perConnection(&c10));
    // OpenSSH 9.6: bash <- sshd: root@pts/0 <- listener.
    const c96 = [_]Proc{
        .{ .pid = 50, .ppid = 40, .comm = "bash", .start_ticks = 9, .tty_nr = 0 },
        .{ .pid = 40, .ppid = 20, .comm = "sshd", .title = "sshd: root@pts/0", .start_ticks = 8, .tty_nr = 0 },
        .{ .pid = 20, .ppid = 1, .comm = "sshd", .title = "sshd: /usr/sbin/sshd -D [listener] 0 of 10-100 startups", .start_ticks = 1, .tty_nr = 0 },
    };
    try std.testing.expectEqual(@as(?usize, 1), perConnection(&c96));
    // A tmux pane: bash <- tmux server <- systemd.
    const pane = [_]Proc{
        .{ .pid = 50, .ppid = 40, .comm = "bash", .start_ticks = 9, .tty_nr = 0 },
        .{ .pid = 40, .ppid = 1, .comm = "tmux: server", .start_ticks = 8, .tty_nr = 0 },
        .{ .pid = 1, .ppid = 0, .comm = "systemd", .start_ticks = 0, .tty_nr = 0 },
    };
    try std.testing.expectEqual(@as(?usize, null), perConnection(&pane));
    // `ssh localhost` from inside a session: the inner login is the nearest
    // connection, below the ssh client of the outer one.
    const nested = [_]Proc{
        .{ .pid = 70, .ppid = 60, .comm = "bash", .start_ticks = 9, .tty_nr = 0 },
        .{ .pid = 60, .ppid = 20, .comm = "sshd", .title = "sshd: root@pts/1", .start_ticks = 9, .tty_nr = 0 },
        .{ .pid = 20, .ppid = 1, .comm = "sshd", .title = "sshd: /usr/sbin/sshd -D [listener] 1 of 10-100 startups", .start_ticks = 1, .tty_nr = 0 },
    };
    try std.testing.expectEqual(@as(?usize, 1), perConnection(&nested));
}

test ttyKind {
    try std.testing.expectEqual(Tty.none, ttyKind(0));
    try std.testing.expectEqual(Tty.pts, ttyKind(136 << 8 | 2));
    try std.testing.expectEqual(Tty.console, ttyKind(4 << 8 | 63));
    try std.testing.expectEqual(Tty.console, ttyKind(4 << 8 | 64)); // ttyS0
    try std.testing.expectEqual(Tty.console, ttyKind(229 << 8));
    try std.testing.expectEqual(Tty.other, ttyKind(5 << 8 | 1));
}

test startedAfter {
    const ms = 1_000_000;
    try std.testing.expect(startedAfter(ticksToNs(1000), 9_000 * ms, 20 * ms));
    try std.testing.expect(!startedAfter(ticksToNs(1000), 9_985 * ms, 20 * ms));
    try std.testing.expect(!startedAfter(ticksToNs(1000), 10_000 * ms, 20 * ms));
}

test "order: newer, close, older" {
    const ms = 1_000_000;
    const t = ticksToNs(1000); // 10 000 ms
    try std.testing.expectEqual(Order.newer, order(t, 9_979 * ms, 20 * ms));
    try std.testing.expectEqual(Order.close, order(t, 9_980 * ms, 20 * ms));
    try std.testing.expectEqual(Order.close, order(t, 10_000 * ms, 20 * ms));
    // Its latest possible start, 10 010 ms, plus the window: 10 030 ms.
    try std.testing.expectEqual(Order.close, order(t, 10_030 * ms, 20 * ms));
    try std.testing.expectEqual(Order.older, order(t, 10_031 * ms, 20 * ms));
}

test "orderRefusal: the three texts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ms = 1_000_000;
    const t = ticksToNs(1000);
    const what = "step 1, chown /root/.bash_history";
    try std.testing.expect(orderRefusal(a, .newer, what, "07:01:27", t, 9_000 * ms) == null);
    try std.testing.expectEqualStrings(
        "this SSH connection is older than the last change (step 1, chown /root/.bash_history, 07:01:27): confirm from a new one. A login made after the old shell or command has exited is accepted; a channel of an older connection (ControlMaster) is no new login",
        orderRefusal(a, .older, what, "07:01:27", t, 11_000 * ms).?,
    );
    // Started 5 ms after the change (by its tick: 5 to 15 ms): within 15 ms.
    try std.testing.expectEqualStrings(
        "this connection started within 15 ms of the last change (step 1, chown /root/.bash_history, 07:01:27): too close to tell which came first; open a new connection and confirm again",
        orderRefusal(a, .close, what, "07:01:27", t, 9_995 * ms).?,
    );
    // The change 25 ms after its tick: within 25 ms.
    try std.testing.expectEqualStrings(
        "this connection started within 25 ms of the last change (step 1, chown /root/.bash_history, 07:01:27): too close to tell which came first; open a new connection and confirm again",
        orderRefusal(a, .close, what, "07:01:27", t, 10_025 * ms).?,
    );
}

test {
    std.testing.refAllDecls(@This());
}
