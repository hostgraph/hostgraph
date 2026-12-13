//! Who made a network change (phase 2 step 13, D11). Pure: reads the
//! session's events (and meta.json's listener state), decides per changed
//! object (src/net/diff.zig).
//!
//! - nf_tables objects (nft, iptables-nft): exact from the listener's
//!   commit events (`net` via `nf_tables`). Session commits that touched
//!   the object name the steps (`by: "process"`); only commits from
//!   outside make it `external`. When the listener failed or lost
//!   messages: by step, as below.
//! - legacy iptables: the replace events name their table (`by:
//!   "process"`).
//! - everything else (ipset, links, addresses, routes, rules), and
//!   nf_tables without a reliable listener: the steps that ran a tool of
//!   that kind or have a matching `net` event (`by: "step"`, or `"steps"`
//!   with several). A netlink route socket alone is not a candidate:
//!   glibc opens one for address lookups.
//! - no candidate: `external` (never restored).
const std = @import("std");
const json = @import("../view/jsonread.zig");
const diff = @import("diff.zig");

pub const Listener = enum { off, reliable, unreliable };

pub const Commit = struct {
    objects: []const []const u8,
    /// null: outside the session.
    step: ?u32,
    outside_name: []const u8 = "",
};

/// Candidate lists: nf_tables, legacy (unused: replaces name their
/// table), ipset, and the routing objects by what an `ip` command acts on.
pub const Kind = enum { nf, legacy, ipset, link, addr, route, rule };

/// What an `ip` command line changes, and so what it can be a cause of:
/// deleting a link or setting it down removes its addresses and routes,
/// removing an address its routes.
const IpObj = enum { link, addr, route, rule, other };

fn ipObject(argv: []const []const u8) IpObj {
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const x = argv[i];
        if (x.len > 0 and x[0] == '-') {
            // Options with an argument.
            for ([_][]const u8{ "-n", "-netns", "-b", "-batch", "-f", "-family", "-rc", "-rcvbuf", "-l", "-loops" }) |o| {
                if (std.mem.eql(u8, x, o)) i += 1;
            }
            if (std.mem.eql(u8, x, "-b") or std.mem.eql(u8, x, "-batch")) return .other;
            continue;
        }
        const words = [_]struct { w: []const u8, min: usize, o: IpObj }{
            .{ .w = "link", .min = 1, .o = .link },
            .{ .w = "address", .min = 1, .o = .addr },
            .{ .w = "addrlabel", .min = 5, .o = .other },
            .{ .w = "route", .min = 1, .o = .route },
            .{ .w = "rule", .min = 2, .o = .rule },
        };
        for (words) |w| if (x.len >= w.min and x.len <= w.w.len and std.mem.startsWith(u8, w.w, x)) return w.o;
        return .other;
    }
    return .other;
}

/// The candidate lists an exec of `name` (argv) joins.
fn routeKinds(name: []const u8, argv: []const []const u8) []const Kind {
    if (!std.mem.eql(u8, name, "ip")) return &.{ .link, .addr, .route, .rule };
    return switch (ipObject(argv)) {
        .link => &.{ .link, .addr, .route },
        .addr => &.{ .addr, .route },
        .route => &.{.route},
        .rule => &.{.rule},
        .other => &.{ .link, .addr, .route, .rule },
    };
}

pub const Log = struct {
    listener: Listener = .off,
    commits: std.ArrayList(Commit) = .empty,
    /// Legacy replaces: table ("ip filter") and step.
    legacy: std.ArrayList(struct { table: []const u8, step: u32 }) = .empty,
    /// Per kind, the candidate steps (tools run, `net` events), sorted.
    candidates: [7]std.ArrayList(u32) = @splat(.empty),
    /// Steps with a netlink-netfilter socket (ipset falls back to them).
    nf_socket_steps: std.ArrayList(u32) = .empty,

    fn addStep(a: std.mem.Allocator, l: *std.ArrayList(u32), step: u32) !void {
        for (l.items) |s| if (s == step) return;
        try l.append(a, step);
        std.mem.sort(u32, l.items, {}, std.sort.asc(u32));
    }
};

const nf_tools = [_][]const u8{ "nft", "ufw", "firewall-cmd", "ebtables", "arptables", "xtables-nft-multi", "xtables-legacy-multi" };
const route_tools = [_][]const u8{ "ip", "ifconfig", "route", "ifup", "ifdown", "brctl", "vconfig", "bridge", "netplan", "networkctl", "nmcli", "dhclient", "dhcpcd" };

const ToolKind = enum { nf, ipset, routing };

fn toolKind(name: []const u8) ?ToolKind {
    if (std.mem.startsWith(u8, name, "iptables") or std.mem.startsWith(u8, name, "ip6tables")) return .nf;
    for (nf_tools) |t| if (std.mem.eql(u8, name, t)) return .nf;
    if (std.mem.eql(u8, name, "ipset")) return .ipset;
    for (route_tools) |t| if (std.mem.eql(u8, name, t)) return .routing;
    return null;
}

fn base(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
}

/// meta.json `net.nf_tables_listener` -> how far commit events can be
/// trusted.
pub fn listenerOf(meta: ?json.Value) Listener {
    const l = (meta orelse return .unreliable).get("net") orelse return .unreliable;
    const x = l.get("nf_tables_listener") orelse return .unreliable;
    if (json.Value.boolean(x.get("lost"))) return .unreliable;
    const st = json.Value.str(x.get("state")) orelse return .unreliable;
    if (std.mem.eql(u8, st, "off")) return .off;
    if (std.mem.eql(u8, st, "failed")) return .unreliable;
    return .reliable;
}

/// The attribution data of a session's events (one JSON object per line).
pub fn fromEvents(a: std.mem.Allocator, events: []const u8, listener: Listener) !Log {
    var log = Log{ .listener = listener };
    var it = std.mem.splitScalar(u8, events, '\n');
    while (it.next()) |line| {
        const is_exec = std.mem.indexOf(u8, line, "\"op\":\"exec\"") != null;
        const is_net = std.mem.indexOf(u8, line, "\"op\":\"net\"") != null;
        if (!is_exec and !is_net) continue;
        const v = json.parse(a, line) catch continue;
        const step: u32 = @intCast(@max(0, json.Value.int(v.get("step")) orelse 0));
        if (is_exec) {
            const argv = try json.Value.strings(v.get("argv"), a);
            // argv[0] first: a multi-call binary (xtables-nft-multi) is
            // named by it.
            const names = [2][]const u8{ if (argv.len > 0) base(argv[0]) else "", base(json.Value.str(v.get("path")) orelse "") };
            for (names) |n| {
                const k = toolKind(n) orelse continue;
                switch (k) {
                    .nf => try Log.addStep(a, &log.candidates[@intFromEnum(Kind.nf)], step),
                    .ipset => try Log.addStep(a, &log.candidates[@intFromEnum(Kind.ipset)], step),
                    .routing => for (routeKinds(n, argv)) |rk| try Log.addStep(a, &log.candidates[@intFromEnum(rk)], step),
                }
                break;
            }
            continue;
        }
        const via = json.Value.str(v.get("via")) orelse continue;
        if (std.mem.eql(u8, via, "nf_tables")) {
            const outside = v.get("outside_pid") != null;
            try log.commits.append(a, .{
                .objects = try json.Value.strings(v.get("objects"), a),
                .step = if (outside) null else step,
                .outside_name = json.Value.str(v.get("outside_name")) orelse "",
            });
            if (!outside) try Log.addStep(a, &log.candidates[@intFromEnum(Kind.nf)], step);
        } else if (std.mem.eql(u8, via, "netlink-netfilter")) {
            try Log.addStep(a, &log.nf_socket_steps, step);
            try Log.addStep(a, &log.candidates[@intFromEnum(Kind.nf)], step);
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
        .nft, .iptables_nft => switch (log.listener) {
            .off => return .{ .by = .external },
            .unreliable => return bySteps(log.candidates[@intFromEnum(Kind.nf)].items),
            .reliable => {
                var steps: std.ArrayList(u32) = .empty;
                var outside: std.ArrayList([]const u8) = .empty;
                for (log.commits.items) |c| {
                    const hit = for (c.objects) |o| {
                        if (covers(o, key)) break true;
                    } else false;
                    if (!hit) continue;
                    if (c.step) |s| try Log.addStep(a, &steps, s) else {
                        const dup = for (outside.items) |n| {
                            if (std.mem.eql(u8, n, c.outside_name)) break true;
                        } else false;
                        if (!dup) try outside.append(a, c.outside_name);
                    }
                }
                if (steps.items.len == 0) return .{ .by = .external, .outside = outside.items };
                return .{ .by = .process, .steps = steps.items, .outside = outside.items };
            },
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
        .link => return bySteps(log.candidates[@intFromEnum(Kind.link)].items),
        .addr => return bySteps(log.candidates[@intFromEnum(Kind.addr)].items),
        .route => return bySteps(log.candidates[@intFromEnum(Kind.route)].items),
        .rule => return bySteps(log.candidates[@intFromEnum(Kind.rule)].items),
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
        \\{"v":1,"seq":5,"step":3,"pid":7,"chain":["sh"],"op":"exec","path":"/usr/sbin/ip","argv":["ip","link"]}
        \\{"v":1,"seq":6,"step":4,"pid":8,"chain":["sh","iptables-legacy"],"op":"net","via":"iptables-legacy","tables":["ip filter"]}
        \\{"v":1,"seq":7,"step":5,"pid":9,"chain":["sh","nft"],"op":"net","via":"nf_tables","gen":6,"objects":["table inet hgt"]}
        \\
    ;
    const log = try fromEvents(a, ev, .reliable);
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
    try t.expectEqual(IpObj.route, ipObject(&.{ "ip", "-4", "r", "add" }));
    try t.expectEqual(IpObj.rule, ipObject(&.{ "ip", "ru", "add" }));
    try t.expectEqual(IpObj.addr, ipObject(&.{ "ip", "-n", "x", "a" }));
    try t.expectEqual(IpObj.other, ipObject(&.{ "ip", "-batch", "f" }));
    try t.expectEqual(IpObj.other, ipObject(&.{ "ip", "neigh", "add" }));
    r = try attribute(a, &log, .legacy, "legacy chain ip filter INPUT");
    try t.expectEqualSlices(u32, &.{4}, r.steps);
    r = try attribute(a, &log, .legacy, "legacy chain ip6 filter INPUT");
    try t.expectEqual(By.external, r.by);
    // Without a reliable listener: every step with a firewall tool or a
    // netfilter socket.
    const log2 = try fromEvents(a, ev, .unreliable);
    r = try attribute(a, &log2, .iptables_nft, "chain ip filter DOCKER");
    try t.expectEqual(By.steps, r.by);
    try t.expectEqualSlices(u32, &.{ 1, 5 }, r.steps);
    // Nobody opened a netfilter socket: nothing nf_tables is the session's.
    const log3 = try fromEvents(a, ev, .off);
    try t.expectEqual(By.external, (try attribute(a, &log3, .nft, "chain inet hgt c")).by);
}
