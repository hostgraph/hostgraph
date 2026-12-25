//! Network kernel state snapshots (phase 2 step 13, docs/events.md ->
//! Transaction directory): `net/<tag>.txt` in the transaction directory
//! (`before`, `after`, `cp-N`), of the supervisor's network namespace (the
//! host's): one section per part, each the output of one tool as it
//! printed it.
//!
//! nf_tables tables are listed twice: `nft -s list ruleset` (for native nft
//! tables) and `ip[6]tables-nft-save` (the tables iptables-nft manages,
//! whose `nft` listing is lossy: `xt match` lines `nft -f` cannot load and
//! no rule comments). A part is taken only when its kernel side is there:
//! nf_tables when the module is loaded (else there is no rule, and `nft
//! list` would load it), legacy iptables when its tables are in use, ipset
//! when ip_set is loaded.
//!
//! Format: the header line, then per part `part<TAB>FILE<TAB>N<TAB>STATUS`
//! and exactly N lines of output (N = 0 unless STATUS is "saved"; a last
//! line without a newline gets one). One file, one fsync; `awk` pulls a
//! section out for rollback.sh.
const std = @import("std");
const sys = @import("../linux/sys.zig");
const tools = @import("tools.zig");

pub const header = "hostgraph net snapshot 1";

pub const Cond = enum { nf_tables, legacy4, legacy6, ip_set, always };

pub const Part = struct {
    file: []const u8,
    tool: []const u8,
    args: []const []const u8,
    cond: Cond,
};

pub const parts = [_]Part{
    .{ .file = "nft.txt", .tool = "nft", .args = &.{ "-s", "list", "ruleset" }, .cond = .nf_tables },
    .{ .file = "iptables-nft.txt", .tool = "iptables-nft-save", .args = &.{}, .cond = .nf_tables },
    .{ .file = "ip6tables-nft.txt", .tool = "ip6tables-nft-save", .args = &.{}, .cond = .nf_tables },
    .{ .file = "iptables-legacy.txt", .tool = "iptables-legacy-save", .args = &.{}, .cond = .legacy4 },
    .{ .file = "ip6tables-legacy.txt", .tool = "ip6tables-legacy-save", .args = &.{}, .cond = .legacy6 },
    .{ .file = "ipset.txt", .tool = "ipset", .args = &.{"save"}, .cond = .ip_set },
    .{ .file = "link.json", .tool = "ip", .args = &.{ "-d", "-j", "link", "show" }, .cond = .always },
    .{ .file = "addr.json", .tool = "ip", .args = &.{ "-j", "addr", "show" }, .cond = .always },
    .{ .file = "rule4.json", .tool = "ip", .args = &.{ "-j", "-4", "rule", "show" }, .cond = .always },
    .{ .file = "rule6.json", .tool = "ip", .args = &.{ "-j", "-6", "rule", "show" }, .cond = .always },
    .{ .file = "route4.json", .tool = "ip", .args = &.{ "-j", "-4", "route", "show", "table", "all" }, .cond = .always },
    .{ .file = "route6.json", .tool = "ip", .args = &.{ "-j", "-6", "route", "show", "table", "all" }, .cond = .always },
};

/// The largest part kept (a docker host's ruleset is a few MiB).
pub const max_out = 256 << 20;

/// Is module `name` loaded, or built into this kernel (/sys/module may then
/// lack it; a kernel without the list of those: as if it were)?
fn module(comptime name: []const u8) bool {
    var st: sys.Statx = undefined;
    if (sys.statx(sys.AT_FDCWD, "/sys/module/" ++ name, 0, &st)) |_| return true else |_| {}
    var u: sys.Utsname = undefined;
    sys.uname(&u);
    var b: [256 << 10]u8 = undefined;
    const p = sys.bufPrintZ(b[0..128], "/lib/modules/{s}/modules.builtin", .{std.mem.sliceTo(&u.release, 0)});
    const t = sys.readFile(p, b[128..]) catch return true;
    return std.mem.indexOf(u8, t, "/" ++ name ++ ".ko") != null;
}

fn nonEmpty(p: [*:0]const u8) bool {
    var b: [64]u8 = undefined;
    const t = sys.readFile(p, &b) catch return false;
    return std.mem.trim(u8, t, " \n").len > 0;
}

/// Why the kernel side of `c` is not there (nothing to snapshot), or null.
pub fn absent(c: Cond) ?[]const u8 {
    return switch (c) {
        .nf_tables => if (module("nf_tables")) null else absent_text[0],
        .legacy4 => if (nonEmpty("/proc/net/ip_tables_names")) null else absent_text[1],
        .legacy6 => if (nonEmpty("/proc/net/ip6_tables_names")) null else absent_text[2],
        .ip_set => if (module("ip_set")) null else absent_text[3],
        .always => null,
    };
}

/// A status that means the part's kernel side was not there: no objects,
/// as good as an empty listing.
pub fn isAbsent(status: []const u8) bool {
    inline for (.{ Cond.nf_tables, Cond.legacy4, Cond.legacy6, Cond.ip_set }) |c|
        if (std.mem.eql(u8, status, absent_text[@intFromEnum(c)])) return true;
    return false;
}

const absent_text = [_][]const u8{ "nf_tables not loaded (no rules)", "no legacy iptables tables", "no legacy ip6tables tables", "ip_set not loaded (no sets)" };

/// Usable for a diff: saved, or its kernel side was not there.
pub fn usable(status: []const u8) bool {
    return std.mem.eql(u8, status, "saved") or isAbsent(status);
}

/// Copies of `s` and `e` that keep only the parts usable in both (a part
/// one of them lacks would look like objects added or removed); the
/// names of the parts dropped go to `dropped`.
pub fn common(a: std.mem.Allocator, s: *const Snap, e: *const Snap, dropped: *std.ArrayList([]const u8)) !struct { s: Snap, e: Snap } {
    var s2 = Snap{};
    var e2 = Snap{};
    for (parts) |p| {
        const ss = s.status(p.file);
        const es = e.status(p.file);
        if (usable(ss) and usable(es)) {
            if (s.sections.get(p.file)) |x| try s2.sections.put(a, p.file, x);
            if (e.sections.get(p.file)) |x| try e2.sections.put(a, p.file, x);
        } else try dropped.append(a, p.file);
    }
    return .{ .s = s2, .e = e2 };
}

pub const Result = struct {
    /// Per part (same order as `parts`): "saved" or why not.
    status: [parts.len][]const u8,
    /// null: written and synced; else why the snapshot as a whole failed.
    err: ?[]const u8 = null,

    fn failed(r: Result, why: []const u8) Result {
        return .{ .status = r.status, .err = why };
    }
};

/// The section whose status is the nf_tables generation, read before the
/// tools ran (listener.zig `generation`): no older rule set is in it.
const GEN = "nf_tables.generation";

/// Take the live state: the snapshot text and per part its status
/// (allocated with `a`).
pub fn take(a: std.mem.Allocator) !struct { text: []u8, status: [parts.len][]const u8 } {
    // (A namespace starts at 1; to ask would load the module.)
    const generation: ?u32 = if (absent(.nf_tables) != null) 1 else @import("listener.zig").generation();
    var status: [parts.len][]const u8 = undefined;
    var bodies: [parts.len][]const u8 = undefined;
    // The parts whose kernel side is there run, all at once.
    var todo: [parts.len]tools.Job = undefined;
    var map: [parts.len]usize = undefined;
    var n: usize = 0;
    for (parts, 0..) |p, i| {
        bodies[i] = "";
        if (absent(p.cond)) |why| {
            status[i] = why;
            continue;
        }
        todo[n] = .{ .tool = p.tool, .args = p.args };
        map[n] = i;
        n += 1;
    }
    tools.runAll(a, todo[0..n], max_out, 20_000);
    defer for (todo[0..n]) |*j| j.deinit();
    for (todo[0..n], map[0..n]) |j, i| {
        const p = parts[i];
        status[i] = if (j.err) |e|
            (if (std.mem.eql(u8, e, "not found")) try std.fmt.allocPrint(a, "no {s}", .{p.tool}) else try std.fmt.allocPrint(a, "{s}: {s}", .{ p.tool, e }))
        else if (j.timed_out)
            try std.fmt.allocPrint(a, "{s} timed out", .{p.tool})
        else if (j.status != 0)
            try std.fmt.allocPrint(a, "{s} failed (exit {d})", .{ p.tool, j.status })
        else if (j.truncated)
            try std.fmt.allocPrint(a, "over {d} MiB", .{max_out >> 20})
        else
            "saved";
        if (std.mem.eql(u8, status[i], "saved")) bodies[i] = j.out.items;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}\n", .{header});
    if (generation) |g| try out.print(a, "part\t" ++ GEN ++ "\t0\t{d}\n", .{g});
    for (parts, 0..) |p, i| {
        const body = bodies[i];
        const lines = std.mem.count(u8, body, "\n") + @intFromBool(body.len > 0 and body[body.len - 1] != '\n');
        // A status is one line.
        const st = try a.dupe(u8, status[i]);
        std.mem.replaceScalar(u8, st, '\n', ' ');
        std.mem.replaceScalar(u8, st, '\t', ' ');
        try out.print(a, "part\t{s}\t{d}\t{s}\n", .{ p.file, lines, st });
        try out.appendSlice(a, body);
        if (body.len > 0 and body[body.len - 1] != '\n') try out.append(a, '\n');
    }
    return .{ .text = out.items, .status = status };
}

/// Take a snapshot and save it as `net/<tag>.txt` under transaction
/// directory `dirfd`, synced with its directory (the start snapshot is
/// durable before the session runs). A part that cannot be taken is
/// noted, never fatal.
pub fn save(gpa: std.mem.Allocator, dirfd: sys.fd_t, tag: []const u8) Result {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Result{ .status = undefined };
    for (&r.status) |*s| s.* = "not taken";
    const t = take(a) catch return r.failed("out of memory");
    for (t.status, 0..) |s, i| r.status[i] = gpa.dupe(u8, s) catch "?";
    sys.mkdirat(dirfd, "net", 0o700) catch if (sys.last_errno != sys.EEXIST) return r.failed("cannot create net/");
    const netfd = sys.openat(dirfd, "net", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return r.failed("cannot open net/");
    defer sys.close(netfd);
    const name = std.fmt.allocPrintSentinel(a, "{s}.txt", .{tag}, 0) catch return r.failed("out of memory");
    // Through a temp name: a crash never leaves half a snapshot under its
    // name (after.txt is the end state rollback trusts).
    const tmp = std.fmt.allocPrintSentinel(a, "{s}.txt.tmp", .{tag}, 0) catch return r.failed("out of memory");
    {
        const f = sys.openat(netfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return r.failed("cannot write the snapshot");
        defer sys.close(f);
        sys.writeAll(f, t.text) catch return r.failed("cannot write the snapshot");
        sys.fsync(f) catch return r.failed("cannot sync the snapshot");
    }
    sys.renameat(netfd, tmp, netfd, name) catch return r.failed("cannot write the snapshot");
    for ([_]sys.fd_t{ netfd, dirfd }) |d| sys.fsync(d) catch return r.failed("cannot sync the snapshot");
    return r;
}

pub const Section = struct { status: []const u8, text: []const u8 };

/// A parsed snapshot: part file -> its section.
pub const Snap = struct {
    sections: std.StringArrayHashMapUnmanaged(Section) = .empty,

    /// The part's output when it was saved, else null.
    pub fn get(s: *const Snap, file: []const u8) ?[]const u8 {
        const x = s.sections.get(file) orelse return null;
        return if (std.mem.eql(u8, x.status, "saved")) x.text else null;
    }

    pub fn status(s: *const Snap, file: []const u8) []const u8 {
        return if (s.sections.get(file)) |x| x.status else "not in the snapshot";
    }

    /// null: not recorded (v0.1.0-alpha.1), or not known.
    pub fn gen(s: *const Snap) ?u32 {
        return std.fmt.parseInt(u32, s.status(GEN), 10) catch null;
    }
};

/// Parse a snapshot; null when the text is not one (or is cut short).
pub fn parse(a: std.mem.Allocator, text: []const u8) !?Snap {
    var s = Snap{};
    var pos: usize = 0;
    const h = nextLine(text, &pos) orelse return null;
    if (!std.mem.eql(u8, h, header)) return null;
    while (nextLine(text, &pos)) |l| {
        var it = std.mem.splitScalar(u8, l, '\t');
        if (!std.mem.eql(u8, it.next() orelse return null, "part")) return null;
        const file = it.next() orelse return null;
        const n = std.fmt.parseInt(usize, it.next() orelse return null, 10) catch return null;
        const st = it.rest();
        const start = pos;
        var k: usize = 0;
        while (k < n) : (k += 1) _ = nextLine(text, &pos) orelse return null;
        try s.sections.put(a, file, .{ .status = st, .text = text[start..pos] });
    }
    return s;
}

fn nextLine(text: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= text.len) return null;
    const e = std.mem.indexOfScalarPos(u8, text, pos.*, '\n') orelse return null;
    const l = text[pos.*..e];
    pos.* = e + 1;
    return l;
}

test "snapshot parse" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const text = header ++ "\npart\tnft.txt\t2\tsaved\ntable inet x {\n}\npart\tipset.txt\t0\tip_set not loaded (no sets)\npart\tlink.json\t1\tsaved\n[]\n";
    const s = (try parse(arena.allocator(), text)).?;
    try t.expectEqualStrings("table inet x {\n}\n", s.get("nft.txt").?);
    try t.expect(s.get("ipset.txt") == null);
    try t.expectEqualStrings("ip_set not loaded (no sets)", s.status("ipset.txt"));
    try t.expectEqualStrings("[]\n", s.get("link.json").?);
    // Without a generation (v0.1.0-alpha.1), and with one.
    try t.expect(s.gen() == null);
    try t.expectEqual(@as(?u32, 7), (try parse(arena.allocator(), header ++ "\npart\tnf_tables.generation\t0\t7\n")).?.gen());
    // Cut short: not a snapshot.
    try t.expect((try parse(arena.allocator(), header ++ "\npart\tnft.txt\t3\tsaved\na\n")) == null);
    try t.expect((try parse(arena.allocator(), "other\n")) == null);
}
