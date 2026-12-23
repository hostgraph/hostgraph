//! Pure path helpers (no syscalls), unit-tested anywhere.

const std = @import("std");

pub const Split = struct { dir: []const u8, name: []const u8 };

/// Split a path into its parent part and final component, the way the kernel
/// sees it: trailing slashes are ignored ("a/b/" -> "a", "b"), a bare name has
/// dir "." and a name directly under / has dir "/".
pub fn splitParent(path: []const u8) Split {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    const p = path[0..end];
    if (std.mem.findScalarLast(u8, p, '/')) |i| {
        const name = p[i + 1 ..];
        var dir_end = i;
        while (dir_end > 0 and p[dir_end - 1] == '/') dir_end -= 1;
        const dir = if (dir_end == 0) "/" else p[0..dir_end];
        return .{ .dir = dir, .name = name };
    }
    return .{ .dir = ".", .name = p };
}

pub fn basename(path: []const u8) []const u8 {
    return splitParent(path).name;
}

/// Rewrite /proc/self and /proc/thread-self to the tracee's own pid, since the
/// supervisor resolves paths and /proc/self would otherwise mean the
/// supervisor. Returns null if no rewrite was needed.
pub fn rewriteProcSelf(buf: []u8, path: []const u8, tgid: i32, tid: i32) ?[]const u8 {
    const Pfx = struct { p: []const u8, thread: bool };
    const pfxs = [_]Pfx{ .{ .p = "/proc/self", .thread = false }, .{ .p = "/proc/thread-self", .thread = true } };
    for (pfxs) |x| {
        if (std.mem.startsWith(u8, path, x.p) and (path.len == x.p.len or path[x.p.len] == '/')) {
            const rest = path[x.p.len..];
            const s = if (x.thread)
                std.fmt.bufPrint(buf, "/proc/{d}/task/{d}{s}", .{ tgid, tid, rest })
            else
                std.fmt.bufPrint(buf, "/proc/{d}{s}", .{ tgid, rest });
            return s catch null;
        }
    }
    return null;
}

/// The same for the names in /dev that are links to /proc/self/fd: the
/// program's fds, not the supervisor's. `follow`: a last link is followed
/// (else /dev/stdout is the link itself).
pub fn rewriteDevFd(buf: []u8, path: []const u8, tgid: i32, follow: bool) ?[]const u8 {
    if (std.mem.startsWith(u8, path, "/dev/fd/"))
        return std.fmt.bufPrint(buf, "/proc/{d}/fd/{s}", .{ tgid, path["/dev/fd/".len..] }) catch null;
    if (!follow) return null;
    for ([_][]const u8{ "/dev/stdin", "/dev/stdout", "/dev/stderr" }, 0..) |p, i| {
        if (std.mem.eql(u8, path, p)) return std.fmt.bufPrint(buf, "/proc/{d}/fd/{d}", .{ tgid, i }) catch null;
    }
    return null;
}

test rewriteDevFd {
    const t = std.testing;
    var b: [64]u8 = undefined;
    try t.expectEqualStrings("/proc/7/fd/3", rewriteDevFd(&b, "/dev/fd/3", 7, false).?);
    try t.expectEqualStrings("/proc/7/fd/1", rewriteDevFd(&b, "/dev/stdout", 7, true).?);
    try t.expect(rewriteDevFd(&b, "/dev/stdout", 7, false) == null);
    try t.expect(rewriteDevFd(&b, "/dev/stdoutx", 7, true) == null);
}

/// Value of a "Key:\tvalue" line in /proc/<pid>/status.
pub fn statusField(status: []const u8, k: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, status, '\n');
    while (it.next()) |line| {
        if (line.len > k.len and std.mem.startsWith(u8, line, k) and line[k.len] == ':') {
            return std.mem.trim(u8, line[k.len + 1 ..], " \t");
        }
    }
    return null;
}

/// "populated 0|1" from cgroup.events.
/// Start time (field 22, clock ticks since boot) from /proc/<pid>/stat. The
/// command name (field 2) is in parentheses and may contain spaces and ')',
/// so fields are counted after the last ')'.
pub fn statStartTime(stat: []const u8) ?u64 {
    const close = std.mem.findScalarLast(u8, stat, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    var field: usize = 3;
    while (it.next()) |tok| : (field += 1) {
        if (field == 22) return std.fmt.parseInt(u64, std.mem.trimEnd(u8, tok, "\n"), 10) catch null;
    }
    return null;
}

pub fn cgroupPopulated(events: []const u8) ?bool {
    const v = statusFieldSpace(events, "populated") orelse return null;
    return std.mem.eql(u8, v, "1");
}

fn statusFieldSpace(s: []const u8, k: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| {
        if (line.len > k.len and std.mem.startsWith(u8, line, k) and line[k.len] == ' ') {
            return std.mem.trim(u8, line[k.len + 1 ..], " \t");
        }
    }
    return null;
}

/// The open flags of an fd from /proc/<pid>/fdinfo/<fd> ("flags:\t0100002",
/// octal).
pub fn fdinfoFlags(fdinfo: []const u8) ?u32 {
    var it = std.mem.splitScalar(u8, fdinfo, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "flags:")) continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, line["flags:".len..], " \t"), 8) catch null;
    }
    return null;
}

/// True if `path` is `dir` or lies below it (both canonical, absolute).
pub fn isUnder(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

/// Hostgraph's own fixed directory: pending markers, the boot unit's
/// binary (`bin/`), and the default state dir. Spike 1d's rule
/// (invariant 10): guarded, never restored, record-only, whatever
/// `--state-dir` is.
pub const own_dir = "/var/lib/hostgraph";

/// Whether `path` is Hostgraph's own: beneath the session's state dir
/// (empty: none) or beneath `own_dir`.
pub fn isOwn(path: []const u8, state_dir: []const u8) bool {
    return isUnder(path, own_dir) or (state_dir.len > 0 and isUnder(path, state_dir));
}

test isOwn {
    try std.testing.expect(isOwn("/var/lib/hostgraph/pending/x", "/var/tmp/st"));
    try std.testing.expect(isOwn("/var/lib/hostgraph", ""));
    try std.testing.expect(isOwn("/var/tmp/st/tx/1", "/var/tmp/st"));
    try std.testing.expect(!isOwn("/var/lib/hostgraphx", "/var/tmp/st"));
    try std.testing.expect(!isOwn("/var/tmp/x", ""));
}

test splitParent {
    const T = struct {
        fn check(p: []const u8, d: []const u8, n: []const u8) !void {
            const s = splitParent(p);
            try std.testing.expectEqualStrings(d, s.dir);
            try std.testing.expectEqualStrings(n, s.name);
        }
    };
    try T.check("/etc/hosts", "/etc", "hosts");
    try T.check("/etc//hosts", "/etc", "hosts");
    try T.check("/hosts", "/", "hosts");
    try T.check("hosts", ".", "hosts");
    try T.check("a/b/", "a", "b");
    try T.check("a/b//", "a", "b");
    try T.check("/", "/", ""); // root has no final component
    try T.check("../x", "..", "x");
}

test rewriteProcSelf {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/proc/12/fd/3", rewriteProcSelf(&buf, "/proc/self/fd/3", 12, 13).?);
    try std.testing.expectEqualStrings("/proc/12/task/13/fd/3", rewriteProcSelf(&buf, "/proc/thread-self/fd/3", 12, 13).?);
    try std.testing.expect(rewriteProcSelf(&buf, "/proc/selfish", 12, 13) == null);
    try std.testing.expect(rewriteProcSelf(&buf, "/etc/x", 12, 13) == null);
}

test statusField {
    const s = "Name:\tbash\nUmask:\t0022\nState:\tS (sleeping)\nTgid:\t2231\nPPid:\t2200\n";
    try std.testing.expectEqualStrings("bash", statusField(s, "Name").?);
    try std.testing.expectEqualStrings("2231", statusField(s, "Tgid").?);
    try std.testing.expectEqualStrings("2200", statusField(s, "PPid").?);
    try std.testing.expect(statusField(s, "Pid") == null);
    try std.testing.expectEqual(true, cgroupPopulated("populated 1\nfrozen 0\n").?);
    try std.testing.expectEqual(false, cgroupPopulated("populated 0\nfrozen 0\n").?);
}

test isUnder {
    try std.testing.expect(isUnder("/var/lib/hostgraph/tx/1", "/var/lib/hostgraph"));
    try std.testing.expect(isUnder("/var/lib/hostgraph", "/var/lib/hostgraph"));
    try std.testing.expect(!isUnder("/var/lib/hostgraphx", "/var/lib/hostgraph"));
    try std.testing.expect(isUnder("/x", "/"));
}

test statStartTime {
    const st = "2231 (a b) c) S 2230 2231 2230 34816 2231 4194304 98 0 0 0 0 0 0 0 20 0 1 0 123456 9076736 914 18446744073709551615\n";
    try std.testing.expectEqual(@as(?u64, 123456), statStartTime(st));
    try std.testing.expectEqual(@as(?u64, null), statStartTime("1 (x) S 0"));
}

test fdinfoFlags {
    try std.testing.expectEqual(@as(?u32, 0o100002), fdinfoFlags("pos:\t0\nflags:\t0100002\nmnt_id:\t31\nino:\t12\n"));
    try std.testing.expectEqual(@as(?u32, 0o2001), fdinfoFlags("pos:\t5\nflags:\t02001\n"));
    try std.testing.expectEqual(@as(?u32, null), fdinfoFlags("pos:\t0\n"));
}
