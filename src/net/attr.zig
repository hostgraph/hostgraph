//! Who made a network change (phase 2 step 13, D11; phase 3 step 12). Pure:
//! reads the session's events, decides per changed object
//! (src/net/diff.zig).
//!
//! - nf_tables objects (nft, iptables-nft): exact from the listener's
//!   commit events (`net` via `nf_tables`). Session commits that touched
//!   the object name the steps (`by: "process"`). Without one it is
//!   `external` when the log has every nf_tables generation from the start
//!   to the end (`missingIn`); else (the supervisor died before it logged
//!   one, a listener that failed or lost messages) the last change may be
//!   the session's, whoever else changed it: the steps with a netfilter
//!   socket, `unexplained`.
//! - legacy iptables: the replace events name their table (`by:
//!   "process"`).
//! - everything else (ipset, links, addresses, routes, rules): the steps
//!   that ran a tool of that kind or have a matching `net` event (`by:
//!   "step"`, or `"steps"` with several). A netlink route socket alone is
//!   not a candidate: glibc opens one for address lookups.
//! - a command that only reads (`reading`) is no cause.
//! - no candidate: `external` (never restored).
const std = @import("std");
const json = @import("../view/jsonread.zig");
const diff = @import("diff.zig");

pub const Commit = struct {
    /// null: not known (the log of a kernel that did not say).
    gen: ?i64,
    objects: []const []const u8,
    /// null: outside the session.
    step: ?u32,
    outside_name: []const u8 = "",
};

/// Candidate lists: ipset, and the routing objects by what an `ip` command
/// acts on.
pub const Kind = enum { ipset, link, addr, route, rule };

/// What an `ip` command line changes, and so what it can be a cause of:
/// deleting a link or setting it down removes its addresses and routes,
/// removing an address its routes.
const IpObj = enum { link, addr, route, rule, other };

/// The object, and where it is in `argv`.
fn ipObject(argv: []const []const u8) struct { o: IpObj, i: usize } {
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const x = argv[i];
        if (x.len > 0 and x[0] == '-') {
            // Options with an argument.
            for ([_][]const u8{ "-n", "-netns", "-b", "-batch", "-f", "-family", "-rc", "-rcvbuf", "-l", "-loops" }) |o| {
                if (std.mem.eql(u8, x, o)) i += 1;
            }
            if (std.mem.eql(u8, x, "-b") or std.mem.eql(u8, x, "-batch")) break;
            continue;
        }
        const words = [_]struct { w: []const u8, min: usize, o: IpObj }{
            .{ .w = "link", .min = 1, .o = .link },
            .{ .w = "address", .min = 1, .o = .addr },
            .{ .w = "addrlabel", .min = 5, .o = .other },
            .{ .w = "route", .min = 1, .o = .route },
            .{ .w = "rule", .min = 2, .o = .rule },
        };
        for (words) |w| if (x.len >= w.min and x.len <= w.w.len and std.mem.startsWith(u8, w.w, x)) return .{ .o = w.o, .i = i };
        break;
    }
    return .{ .o = .other, .i = i };
}

pub fn among(x: []const u8, list: []const []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, x)) return true;
    return false;
}

/// The forms that only read, by name: any other may change something.
/// With a form, only these options (nft executes `list x -f FILE`).
const reading = [_]struct { tool: []const u8, forms: []const []const u8, options: []const []const u8 = &.{} }{
    .{ .tool = "ip", .forms = &.{ "show", "list", "lst", "ls", "get" } },
    .{ .tool = "ipset", .forms = &.{ "list", "-L", "--list", "save", "-S", "--save", "test", "-T", "--test" } },
    .{ .tool = "nft", .forms = &.{"list"}, .options = &.{ "-a", "--handle", "-s", "--stateless", "-n", "-nn", "--numeric", "-j", "--json", "-y", "-t", "--terse" } },
    .{ .tool = "iptables", .forms = &.{ "-L", "-S", "--list", "--list-rules", "-nL", "-nvL", "-vnL" }, .options = &.{ "-t", "--table", "-n", "--numeric", "-v", "-nv", "-vn", "--verbose", "-x", "--exact", "-w", "--wait", "--line-numbers" } },
};

fn onlyReads(name: []const u8, argv: []const []const u8) bool {
    const ipt = std.mem.startsWith(u8, name, "iptables") or std.mem.startsWith(u8, name, "ip6tables");
    if (ipt and std.mem.endsWith(u8, name, "-save")) return true;
    const r = for (reading) |x| {
        if (std.mem.eql(u8, x.tool, if (ipt) "iptables" else name)) break x;
    } else return false;
    if (std.mem.eql(u8, name, "ip")) {
        const at = ipObject(argv);
        return at.o != .other and (at.i + 1 >= argv.len or among(argv[at.i + 1], r.forms));
    }
    if (std.mem.eql(u8, name, "nft") and (among("-c", argv) or among("--check", argv))) return true;
    var form = false;
    for (argv[@min(1, argv.len)..]) |x| {
        // nft: its arguments are one text (`list ruleset; flush ruleset`).
        if (std.mem.indexOfAny(u8, x, ";\n") != null) return false;
        if (among(x, r.forms)) form = true else if (std.mem.startsWith(u8, x, "-")) {
            if (!among(x, r.options)) return false;
        } else if (!form and !ipt) return false;
    }
    return form;
}

/// The candidate lists an exec of `name` (argv) joins.
fn routeKinds(name: []const u8, argv: []const []const u8) []const Kind {
    if (!std.mem.eql(u8, name, "ip")) return &.{ .link, .addr, .route, .rule };
    return switch (ipObject(argv).o) {
        .link => &.{ .link, .addr, .route },
        .addr => &.{ .addr, .route },
        .route => &.{.route},
        .rule => &.{.rule},
        .other => &.{ .link, .addr, .route, .rule },
    };
}

pub const Log = struct {
    commits: std.ArrayList(Commit) = .empty,
    /// How many commits between two snapshots are not in it (`missingIn`);
    /// 0: complete. null: not known.
    missing: ?u32 = 0,
    /// Legacy replaces: table ("ip filter") and step.
    legacy: std.ArrayList(struct { table: []const u8, step: u32 }) = .empty,
    /// Per kind, the candidate steps (tools run, `net` events), sorted.
    candidates: [5]std.ArrayList(u32) = @splat(.empty),
    /// Steps with a netlink-netfilter socket: what no commit explains
    /// while some are missing, and ipset, fall back to them.
    nf_socket_steps: std.ArrayList(u32) = .empty,
    /// The generation at the session's first such socket: no commit up to it
    /// is the session's. `all`: none is that the log does not have.
    first: u32 = 0,
    pub const all = std.math.maxInt(u32);

    /// The commits after generation `s` up to `e` that are not in the log
    /// and may be the session's.
    pub fn missingIn(log: *const Log, s: ?u32, e: ?u32) ?u32 {
        if (log.first == all) return 0;
        const from = @max(s orelse return null, log.first);
        const to = e orelse return null;
        if (to < s.?) return null; // nf_tables was unloaded in between
        var n = to -| from;
        for (log.commits.items) |c| if (c.gen) |g| if (g > from and g <= to) {
            n -|= 1;
        };
        return n;
    }

    fn addStep(a: std.mem.Allocator, l: *std.ArrayList(u32), step: u32) !void {
        for (l.items) |s| if (s == step) return;
        try l.append(a, step);
        std.mem.sort(u32, l.items, {}, std.sort.asc(u32));
    }
};

const route_tools = [_][]const u8{ "ip", "ifconfig", "route", "ifup", "ifdown", "brctl", "vconfig", "bridge", "netplan", "networkctl", "nmcli", "dhclient", "dhcpcd" };

fn base(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
}

/// The attribution data of a session's events (one JSON object per line).
pub fn fromEvents(a: std.mem.Allocator, events: []const u8) !Log {
    var log = Log{};
    // Processes whose program only reads (since their last exec).
    var readers: std.AutoHashMapUnmanaged(i64, void) = .empty;
    var it = std.mem.splitScalar(u8, events, '\n');
    while (it.next()) |line| {
        const is_exec = std.mem.indexOf(u8, line, "\"op\":\"exec\"") != null;
        const is_net = std.mem.indexOf(u8, line, "\"op\":\"net\"") != null;
        if (!is_exec and !is_net) continue;
        const v = json.parse(a, line) catch continue;
        const step: u32 = @intCast(@max(0, json.Value.int(v.get("step")) orelse 0));
        const pid = json.Value.int(v.get("pid")) orelse 0;
        if (is_exec) {
            const argv = try json.Value.strings(v.get("argv"), a);
            // argv[0] first: a multi-call binary (xtables-nft-multi) is
            // named by it.
            const names = [2][]const u8{ if (argv.len > 0) base(argv[0]) else "", base(json.Value.str(v.get("path")) orelse "") };
            _ = readers.remove(pid);
            for (names) |n| {
                if (onlyReads(n, argv)) {
                    try readers.put(a, pid, {});
                } else if (std.mem.eql(u8, n, "ipset")) {
                    try Log.addStep(a, &log.candidates[@intFromEnum(Kind.ipset)], step);
                } else if (among(n, &route_tools)) {
                    for (routeKinds(n, argv)) |rk| try Log.addStep(a, &log.candidates[@intFromEnum(rk)], step);
                } else continue;
                break;
            }
            continue;
        }
        const via = json.Value.str(v.get("via")) orelse continue;
        if (std.mem.eql(u8, via, "nf_tables")) {
            const outside = v.get("outside_pid") != null;
            try log.commits.append(a, .{
                .gen = json.Value.int(v.get("gen")),
                .objects = try json.Value.strings(v.get("objects"), a),
                .step = if (outside) null else step,
                .outside_name = json.Value.str(v.get("outside_name")) orelse "",
            });
        } else if (std.mem.eql(u8, via, "netlink-netfilter")) {
            if (log.first == 0) log.first = @intCast(json.Value.int(v.get("gen")) orelse 0);
            if (!readers.contains(pid)) try Log.addStep(a, &log.nf_socket_steps, step);
        } else if (std.mem.endsWith(u8, via, "tables-legacy")) {
            for (try json.Value.strings(v.get("tables"), a)) |t| try log.legacy.append(a, .{ .table = t, .step = step });
        } else if (std.mem.eql(u8, via, "ioctl")) {
            for ([_]Kind{ .link, .addr, .route, .rule }) |rk| try Log.addStep(a, &log.candidates[@intFromEnum(rk)], step);
        }
    }
    return log;
}

pub const By = enum { process, step, steps, external };

pub const Attribution = struct {
    by: By,
    steps: []const u32 = &.{},
    /// Names of processes outside the session that also changed it.
    outside: []const []const u8 = &.{},
    /// No commit of the session in the log explains it, and some are
    /// missing: the last change is the session's, or somebody else's.
    unexplained: bool = false,
};

/// Does a commit's object cover change key `key`?
fn covers(obj: []const u8, key: []const u8) bool {
    if (std.mem.eql(u8, obj, key)) return true;
    if (key.len > obj.len and std.mem.startsWith(u8, key, obj) and key[obj.len] == ' ') return true;
    if (std.mem.startsWith(u8, obj, "table ")) if (diff.tableOf(key)) |t| return std.mem.eql(u8, t, obj["table ".len..]);
    return false;
}

fn bySteps(steps: []const u32) Attribution {
    return switch (steps.len) {
        0 => .{ .by = .external },
        1 => .{ .by = .step, .steps = steps },
        else => .{ .by = .steps, .steps = steps },
    };
}

pub fn attribute(a: std.mem.Allocator, log: *const Log, source: diff.Source, key: []const u8) !Attribution {
    switch (source) {
        .nft, .iptables_nft => {
            var steps: std.ArrayList(u32) = .empty;
            var outside: std.ArrayList([]const u8) = .empty;
            for (log.commits.items) |c| {
                const hit = for (c.objects) |o| {
                    if (covers(o, key)) break true;
                } else false;
                if (!hit) continue;
                if (c.step) |s| try Log.addStep(a, &steps, s) else if (!among(c.outside_name, outside.items)) try outside.append(a, c.outside_name);
            }
            if (steps.items.len > 0) return .{ .by = .process, .steps = steps.items, .outside = outside.items };
            var r = if (log.missing == 0) bySteps(&.{}) else bySteps(log.nf_socket_steps.items);
            r.outside = outside.items;
            r.unexplained = r.by != .external;
            return r;
        },
        .legacy => {
            const t = diff.tableOf(key) orelse return .{ .by = .external };
            var steps: std.ArrayList(u32) = .empty;
            for (log.legacy.items) |l| if (std.mem.eql(u8, l.table, t)) try Log.addStep(a, &steps, l.step);
            if (steps.items.len == 0) return .{ .by = .external };
            return .{ .by = .process, .steps = steps.items };
        },
        .ipset => {
            const c = log.candidates[@intFromEnum(Kind.ipset)].items;
            return bySteps(if (c.len > 0) c else log.nf_socket_steps.items);
        },
        inline .link, .addr, .route, .rule => |s| return bySteps(log.candidates[@intFromEnum(@field(Kind, @tagName(s)))].items),
    }
}

test "attribution" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ev =
        \\{"v":1,"seq":0,"step":1,"pid":5,"chain":["sh"],"op":"exec","path":"/usr/sbin/xtables-nft-multi","argv":["iptables","-A","INPUT"]}
        \\{"v":1,"seq":1,"step":1,"pid":5,"chain":["sh","iptables"],"op":"net","via":"netlink-netfilter"}
        \\{"v":1,"seq":2,"step":1,"pid":5,"chain":["sh","iptables"],"op":"net","via":"nf_tables","gen":4,"objects":["chain ip filter INPUT"]}
        \\{"v":1,"seq":3,"step":0,"pid":1,"chain":[],"op":"net","via":"nf_tables","gen":5,"objects":["chain ip filter DOCKER","chain ip filter INPUT"],"outside_pid":77,"outside_name":"dockerd"}
        \\{"v":1,"seq":4,"step":2,"pid":6,"chain":["sh"],"op":"exec","path":"/usr/bin/ip","argv":["ip","route","add"]}
        \\{"v":1,"seq":5,"step":3,"pid":7,"chain":["sh"],"op":"exec","path":"/usr/sbin/ip","argv":["ip","link","del","x"]}
        \\{"v":1,"seq":6,"step":4,"pid":8,"chain":["sh","iptables-legacy"],"op":"net","via":"iptables-legacy","tables":["ip filter"]}
        \\{"v":1,"seq":7,"step":5,"pid":9,"chain":["sh","nft"],"op":"net","via":"nf_tables","gen":6,"objects":["table inet hgt"]}
        \\
    ;
    var log = try fromEvents(a, ev);
    // Generations 4, 5 and 6 are in the log.
    try t.expectEqual(@as(?u32, 0), log.missingIn(3, 6));
    try t.expectEqual(@as(?u32, 0), log.missingIn(4, 4));
    try t.expectEqual(@as(?u32, 2), log.missingIn(2, 7));
    try t.expectEqual(@as(?u32, null), log.missingIn(null, 6));
    try t.expectEqual(@as(?u32, null), log.missingIn(6, 3));
    // The session's first socket was opened at 5; then at 8, after them all.
    log.first = 5;
    try t.expectEqual(@as(?u32, 1), log.missingIn(2, 7));
    log.first = 8;
    try t.expectEqual(@as(?u32, 0), log.missingIn(2, 7));
    try t.expectEqual(@as(?u32, null), log.missingIn(6, 3));
    log.first = Log.all;
    try t.expectEqual(@as(?u32, 0), log.missingIn(null, 6));
    log.first = 0;
    var r = try attribute(a, &log, .iptables_nft, "chain ip filter INPUT");
    try t.expectEqual(By.process, r.by);
    try t.expectEqualSlices(u32, &.{1}, r.steps);
    try t.expectEqualStrings("dockerd", r.outside[0]);
    r = try attribute(a, &log, .iptables_nft, "chain ip filter DOCKER");
    try t.expectEqual(By.external, r.by);
    r = try attribute(a, &log, .nft, "set inet hgt s element 10.0.0.1");
    try t.expectEqualSlices(u32, &.{5}, r.steps);
    // A route: the route step and the link step (a link removed or set
    // down takes its routes); a link: only the link step.
    r = try attribute(a, &log, .route, "route4 main unicast default metric 0");
    try t.expectEqual(By.steps, r.by);
    try t.expectEqualSlices(u32, &.{ 2, 3 }, r.steps);
    r = try attribute(a, &log, .link, "link hgt0");
    try t.expectEqual(By.step, r.by);
    try t.expectEqualSlices(u32, &.{3}, r.steps);
    try t.expectEqual(By.external, (try attribute(a, &log, .rule, "rule4 {}")).by);
    try t.expectEqual(IpObj.route, ipObject(&.{ "ip", "-4", "r", "add" }).o);
    try t.expectEqual(IpObj.rule, ipObject(&.{ "ip", "ru", "add" }).o);
    try t.expectEqual(IpObj.addr, ipObject(&.{ "ip", "-n", "x", "a" }).o);
    try t.expectEqual(IpObj.other, ipObject(&.{ "ip", "-batch", "f" }).o);
    try t.expectEqual(IpObj.other, ipObject(&.{ "ip", "neigh", "add" }).o);
    r = try attribute(a, &log, .legacy, "legacy chain ip filter INPUT");
    try t.expectEqualSlices(u32, &.{4}, r.steps);
    r = try attribute(a, &log, .legacy, "legacy chain ip6 filter INPUT");
    try t.expectEqual(By.external, r.by);
    // Complete, no commit explains it: not the session's.
    try t.expectEqual(By.external, (try attribute(a, &log, .iptables_nft, "chain ip nat POSTROUTING")).by);
    // Commits missing (one, or how many is not known): the steps with a
    // netfilter socket, also when others changed it; what a commit of the
    // session explains stays as it was.
    for ([_]?u32{ 1, null }) |n| {
        log.missing = n;
        r = try attribute(a, &log, .iptables_nft, "chain ip nat POSTROUTING");
        try t.expectEqual(By.step, r.by);
        try t.expectEqualSlices(u32, &.{1}, r.steps);
        try t.expect(r.unexplained and r.outside.len == 0);
        r = try attribute(a, &log, .iptables_nft, "chain ip filter DOCKER");
        try t.expect(r.by == .step and r.unexplained);
        try t.expectEqualStrings("dockerd", r.outside[0]);
        r = try attribute(a, &log, .iptables_nft, "chain ip filter INPUT");
        try t.expect(r.by == .process and !r.unexplained);
    }
    // No process of the session opened one.
    log.nf_socket_steps = .empty;
    r = try attribute(a, &log, .nft, "chain inet other c");
    try t.expect(r.by == .external and !r.unexplained);
}

test onlyReads {
    const t = std.testing;
    const T = struct { reads: bool, argv: []const []const u8 };
    for ([_]T{
        .{ .reads = true, .argv = &.{ "ip", "addr" } },
        .{ .reads = true, .argv = &.{ "ip", "-4", "-j", "a", "show", "dev", "lo" } },
        .{ .reads = true, .argv = &.{ "ip", "r", "get", "192.0.2.1" } },
        .{ .reads = true, .argv = &.{ "ip", "-n", "x", "link", "ls" } },
        .{ .reads = false, .argv = &.{ "ip", "a", "s" } }, // not in the list
        .{ .reads = false, .argv = &.{ "ip", "link", "s", "lo", "up" } },
        .{ .reads = false, .argv = &.{ "ip", "route", "flush", "table", "1" } },
        .{ .reads = false, .argv = &.{ "ip", "-batch", "show" } },
        .{ .reads = false, .argv = &.{ "ip", "netns", "list" } },
        .{ .reads = false, .argv = &.{"ip"} },
        .{ .reads = true, .argv = &.{ "nft", "-a", "list", "ruleset" } },
        .{ .reads = true, .argv = &.{ "nft", "-c", "-f", "x" } },
        .{ .reads = false, .argv = &.{ "nft", "-f", "list" } },
        .{ .reads = false, .argv = &.{ "nft", "list", "ruleset;", "flush", "ruleset" } },
        .{ .reads = false, .argv = &.{ "nft", "list ruleset\nflush ruleset" } },
        .{ .reads = false, .argv = &.{ "nft", "reset", "counters" } },
        .{ .reads = false, .argv = &.{ "nft", "-i" } },
        .{ .reads = true, .argv = &.{ "iptables", "-t", "nat", "-nvL", "PREROUTING", "--line-numbers" } },
        .{ .reads = true, .argv = &.{ "ip6tables-legacy", "-S" } },
        .{ .reads = true, .argv = &.{"iptables-nft-save"} },
        .{ .reads = false, .argv = &.{ "iptables", "-L", "-Z" } },
        .{ .reads = false, .argv = &.{ "iptables", "-C", "INPUT", "-j", "ACCEPT" } },
        .{ .reads = false, .argv = &.{"iptables-restore"} },
        .{ .reads = false, .argv = &.{ "iptables", "-A", "INPUT" } },
        .{ .reads = true, .argv = &.{ "ipset", "list", "s" } },
        .{ .reads = false, .argv = &.{ "ipset", "add", "list", "192.0.2.1" } },
        .{ .reads = false, .argv = &.{ "ipset", "restore" } },
        .{ .reads = false, .argv = &.{"ufw"} },
    }) |x| t.expectEqual(x.reads, onlyReads(x.argv[0], x.argv)) catch |e| {
        std.debug.print("{s} {s}\n", .{ x.argv[0], if (x.argv.len > 1) x.argv[1] else "" });
        return e;
    };
    // Such a command is no cause, its netfilter socket neither; the same
    // process's next program is.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ev =
        \\{"seq":0,"step":1,"pid":5,"op":"exec","path":"/usr/sbin/ip","argv":["ip","addr","show"]}
        \\{"seq":1,"step":2,"pid":6,"op":"exec","path":"/usr/sbin/nft","argv":["nft","list","ruleset"]}
        \\{"seq":2,"step":2,"pid":6,"op":"net","via":"netlink-netfilter","gen":9}
        \\
    ;
    var log = try fromEvents(arena.allocator(), ev);
    try t.expect(!@import("end.zig").activity(&log));
    log = try fromEvents(arena.allocator(), ev ++
        \\{"seq":3,"step":3,"pid":6,"op":"exec","path":"/usr/sbin/nft","argv":["nft","-f","x"]}
        \\{"seq":4,"step":3,"pid":6,"op":"net","via":"netlink-netfilter"}
        \\
    );
    try t.expectEqualSlices(u32, &.{3}, log.nf_socket_steps.items);
    try t.expectEqual(@as(u32, 9), log.first);
}
