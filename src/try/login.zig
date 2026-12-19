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
    while (it.next()) |t| : (f += 1) {
        switch (f) {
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
    return .{ .pid = pid, .ppid = ppid, .comm = body[lp + 1 .. rp], .start_ticks = start, .tty_nr = tty };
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
    return start_boot_ns > change_boot_ns + window_ns;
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

test {
    std.testing.refAllDecls(@This());
}
