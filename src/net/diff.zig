//! Network objects of a snapshot (src/net/snapshot.zig) and the changes
//! between two snapshots (phase 2 step 13). Pure.
//!
//! Every object has a key (also what `show` prints and the nf_tables
//! listener's objects match) and a canonical text: two snapshots hold the
//! same object when the texts are equal. Volatile parts (counters,
//! lifetimes, carrier state, link indexes) are left out of the text.
//!
//! Keys:
//!   table F T, chain F T C, set F T S (maps too), set F T S element E,
//!   KIND F T N (other blocks, KIND one word: ct-helper, counter, ...)
//!     nf_tables: native tables from `nft.txt`, the tables iptables-nft
//!     manages from `ip[6]tables-nft.txt` (F is ip or ip6; such a table is
//!     dropped from the nft listing)
//!   legacy table F T, legacy chain F T C       legacy iptables
//!   ipset S, ipset S element E                 ipset
//!   link NAME, addr NAME LOCAL/PLEN, route4|route6 TABLE TYPE DST metric M,
//!   rule4|rule6 TEXT
//! Kernel routes (protocol kernel, table local), which follow addresses
//! and links, temporary IPv6 addresses and link-local IPv6 addresses
//! (fe80::/10, scope link: the kernel's, with their link) are not objects.
const std = @import("std");
const json = @import("../view/jsonread.zig");
const snapshot = @import("snapshot.zig");

pub const Source = enum {
    nft,
    iptables_nft,
    legacy,
    ipset,
    link,
    addr,
    route,
    rule,
};

pub const Obj = struct {
    source: Source,
    key: []const u8,
    text: []const u8,
};

pub const Change = struct {
    source: Source,
    key: []const u8,
    what: enum { added, removed, changed },
    before: ?[]const u8,
    after: ?[]const u8,
};

/// All objects of a parsed snapshot. A part that was not saved has none:
/// `covered` says which sources were.
pub const Objects = struct {
    list: std.ArrayList(Obj) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn add(o: *Objects, a: std.mem.Allocator, source: Source, key: []const u8, text: []const u8) !void {
        const g = try o.index.getOrPut(a, key);
        if (g.found_existing) {
            // Duplicate keys (two identical rules): append to the text.
            const old = &o.list.items[g.value_ptr.*];
            old.text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ old.text, text });
            return;
        }
        g.value_ptr.* = o.list.items.len;
        try o.list.append(a, .{ .source = source, .key = key, .text = text });
    }

    pub fn get(o: *const Objects, key: []const u8) ?Obj {
        const i = o.index.get(key) orelse return null;
        return o.list.items[i];
    }

    /// Are the objects in the table of `key` the same in `q`?
    pub fn sameTable(p: *const Objects, q: *const Objects, key: []const u8) bool {
        const t = tableOf(key) orelse return true;
        const legacy = std.mem.startsWith(u8, key, "legacy ");
        for ([2][2]*const Objects{ .{ p, q }, .{ q, p } }) |x| for (x[0].list.items) |o| {
            if (std.mem.startsWith(u8, o.key, "legacy ") != legacy) continue;
            if (!std.mem.eql(u8, tableOf(o.key) orelse continue, t)) continue;
            if (!std.mem.eql(u8, (x[1].get(o.key) orelse return false).text, o.text)) return false;
        };
        return true;
    }
};

pub fn objects(a: std.mem.Allocator, s: *const snapshot.Snap) !Objects {
    var o = Objects{};
    // Tables iptables-nft manages: listed by iptables-nft-save.
    var ipt_tables: std.StringHashMapUnmanaged(void) = .empty;
    if (s.get("iptables-nft.txt")) |t| try parseSave(a, &o, t, "ip", .iptables_nft, &ipt_tables);
    if (s.get("ip6tables-nft.txt")) |t| try parseSave(a, &o, t, "ip6", .iptables_nft, &ipt_tables);
    if (s.get("nft.txt")) |t| try parseNft(a, &o, t, &ipt_tables);
    var none: std.StringHashMapUnmanaged(void) = .empty;
    if (s.get("iptables-legacy.txt")) |t| try parseSave(a, &o, t, "ip", .legacy, &none);
    if (s.get("ip6tables-legacy.txt")) |t| try parseSave(a, &o, t, "ip6", .legacy, &none);
    if (s.get("ipset.txt")) |t| try parseIpset(a, &o, t);
    if (s.get("link.json")) |t| try parseLinks(a, &o, t);
    if (s.get("addr.json")) |t| try parseAddrs(a, &o, t);
    if (s.get("route4.json")) |t| try parseRoutes(a, &o, t, "route4");
    if (s.get("route6.json")) |t| try parseRoutes(a, &o, t, "route6");
    if (s.get("rule4.json")) |t| try parseRules(a, &o, t, "rule4");
    if (s.get("rule6.json")) |t| try parseRules(a, &o, t, "rule6");
    return o;
}

/// The objects a session left: as in `left` (the snapshot at the end of
/// its command), but as in `after` (its end) where `late(ctx, object)`
/// says that a process it left running changed it since. No `after`:
/// those keys go to `unknown`, and are as in `left`.
pub fn leftOf(a: std.mem.Allocator, left: *const Objects, after: ?*const Objects, ctx: anytype, unknown: *std.ArrayList([]const u8)) !Objects {
    var o = Objects{};
    for (left.list.items) |x| {
        if (ctx.late(x)) {
            const e = after orelse {
                try unknown.append(a, x.key);
                try o.add(a, x.source, x.key, x.text);
                continue;
            };
            if (e.get(x.key)) |y| try o.add(a, y.source, y.key, y.text);
        } else try o.add(a, x.source, x.key, x.text);
    }
    if (after) |e| for (e.list.items) |y| {
        if (left.get(y.key) == null and ctx.late(y)) try o.add(a, y.source, y.key, y.text);
    };
    return o;
}

test leftOf {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = Objects{};
    var e = Objects{};
    try l.add(a, .link, "link x", "1400");
    try l.add(a, .link, "link y", "1400");
    try l.add(a, .link, "link gone", "1");
    try e.add(a, .link, "link x", "1450");
    try e.add(a, .link, "link y", "1450");
    try e.add(a, .link, "link new", "1");
    try e.add(a, .link, "link admin", "1");
    const Ctx = struct {
        pub fn late(_: @This(), x: Obj) bool {
            return !std.mem.eql(u8, x.key, "link y") and !std.mem.eql(u8, x.key, "link admin");
        }
    };
    var unknown: std.ArrayList([]const u8) = .empty;
    const o = try leftOf(a, &l, &e, Ctx{}, &unknown);
    try t.expectEqualStrings("1450", o.get("link x").?.text);
    try t.expectEqualStrings("1400", o.get("link y").?.text);
    try t.expect(o.get("link gone") == null and o.get("link new") != null and o.get("link admin") == null);
    try t.expectEqual(@as(usize, 0), unknown.items.len);
    const p = try leftOf(a, &l, null, Ctx{}, &unknown);
    try t.expectEqual(@as(usize, 2), unknown.items.len);
    try t.expectEqualStrings("1400", p.get("link x").?.text);
}

/// Changes from `s` to `e`, in `e`'s order then removed objects in `s`'s.
/// "F T" of a key in a table ("chain inet t c" -> "inet t"), or null.
pub fn tableOf(key: []const u8) ?[]const u8 {
    var k = key;
    if (std.mem.startsWith(u8, k, "legacy ")) k = k["legacy ".len..];
    var it = std.mem.tokenizeScalar(u8, k, ' ');
    const kind = it.next() orelse return null;
    if (std.mem.eql(u8, kind, "ipset") or std.mem.eql(u8, kind, "link") or std.mem.eql(u8, kind, "addr") or
        std.mem.startsWith(u8, kind, "route") or std.mem.startsWith(u8, kind, "rule")) return null;
    const f = it.next() orelse return null;
    const t = it.next() orelse return null;
    const start = @intFromPtr(f.ptr) - @intFromPtr(key.ptr);
    const end = @intFromPtr(t.ptr) - @intFromPtr(key.ptr) + t.len;
    return key[start..end];
}

pub fn diff(a: std.mem.Allocator, s: *const Objects, e: *const Objects) ![]Change {
    var out: std.ArrayList(Change) = .empty;
    for (e.list.items) |x| {
        if (s.get(x.key)) |y| {
            if (!std.mem.eql(u8, x.text, y.text)) try out.append(a, .{ .source = x.source, .key = x.key, .what = .changed, .before = y.text, .after = x.text });
        } else try out.append(a, .{ .source = x.source, .key = x.key, .what = .added, .before = null, .after = x.text });
    }
    for (s.list.items) |y| {
        if (e.get(y.key) == null) try out.append(a, .{ .source = y.source, .key = y.key, .what = .removed, .before = y.text, .after = null });
    }
    return out.items;
}

// ------------------------------------------------------------ nf_tables (nft)

fn parseNft(a: std.mem.Allocator, o: *Objects, text: []const u8, ipt: *const std.StringHashMapUnmanaged(void)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var table: ?[]const u8 = null; // "F T"
    var skip_table = false;
    var table_attrs: std.ArrayList(u8) = .empty;
    var block_key: ?[]const u8 = null; // "chain F T C"
    var block_kind: []const u8 = "";
    var block: std.ArrayList(u8) = .empty;
    var elems: ?std.ArrayList(u8) = null; // collecting `elements = { ... }`
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0 or t[0] == '#') continue;
        if (elems) |*el| {
            try el.appendSlice(a, " ");
            try el.appendSlice(a, t);
            if (std.mem.endsWith(u8, t, "}")) {
                if (!skip_table) try addElements(a, o, block_key.?, el.items);
                elems = null;
            }
            continue;
        }
        if (table == null) {
            if (std.mem.startsWith(u8, t, "table ") and std.mem.endsWith(u8, t, " {")) {
                const ft = t["table ".len .. t.len - 2];
                table = ft;
                skip_table = ipt.contains(ft);
                table_attrs = .empty;
            }
            continue;
        }
        if (block_key == null) {
            if (std.mem.eql(u8, t, "}")) {
                if (!skip_table) try o.add(a, .nft, try std.fmt.allocPrint(a, "table {s}", .{table.?}), table_attrs.items);
                table = null;
                continue;
            }
            if (std.mem.endsWith(u8, t, " {")) {
                const hdr = t[0 .. t.len - 2];
                const sp = std.mem.lastIndexOfScalar(u8, hdr, ' ') orelse continue;
                block_kind = hdr[0..sp];
                // One word per kind ("ct helper" -> "ct-helper"); a map is
                // a set to the kernel (and to the listener).
                const label = if (std.mem.eql(u8, block_kind, "map")) "set" else try std.mem.replaceOwned(u8, a, block_kind, " ", "-");
                block_key = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ label, table.?, hdr[sp + 1 ..] });
                block = .empty;
                continue;
            }
            // A table attribute (flags, comment).
            if (table_attrs.items.len > 0) try table_attrs.append(a, '\n');
            try table_attrs.appendSlice(a, t);
            continue;
        }
        if (std.mem.eql(u8, t, "}")) {
            const src: Source = .nft;
            if (!skip_table) try o.add(a, src, block_key.?, block.items);
            block_key = null;
            continue;
        }
        if ((std.mem.eql(u8, block_kind, "set") or std.mem.eql(u8, block_kind, "map")) and std.mem.startsWith(u8, t, "elements = {")) {
            var el: std.ArrayList(u8) = .empty;
            try el.appendSlice(a, t["elements = ".len..]);
            if (std.mem.endsWith(u8, t, "}")) {
                if (!skip_table) try addElements(a, o, block_key.?, el.items);
            } else elems = el;
            continue;
        }
        if (block.items.len > 0) try block.append(a, '\n');
        try block.appendSlice(a, t);
    }
}

/// `{ a, b, c }` -> one object per element, `KEY element E`. Timers
/// (`expires 2m59s`) are not part of an element.
fn addElements(a: std.mem.Allocator, o: *Objects, set_key: []const u8, braced: []const u8) !void {
    const t = std.mem.trim(u8, braced, " ");
    if (t.len < 2 or t[0] != '{' or t[t.len - 1] != '}') return;
    const inner = t[1 .. t.len - 1];
    var depth: usize = 0;
    var quoted = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= inner.len) : (i += 1) {
        const end = i == inner.len;
        const ch: u8 = if (end) ',' else inner[i];
        if (ch == '"') quoted = !quoted;
        if (quoted) continue;
        if (ch == '{') depth += 1;
        if (ch == '}' and depth > 0) depth -= 1;
        if (ch != ',' or depth != 0) continue;
        const el = try stripExpires(a, std.mem.trim(u8, inner[start..i], " \t"));
        start = i + 1;
        if (el.len == 0) continue;
        try o.add(a, .nft, try std.fmt.allocPrint(a, "{s} element {s}", .{ set_key, el }), el);
    }
}

fn stripExpires(a: std.mem.Allocator, el: []const u8) ![]const u8 {
    const k = std.mem.indexOf(u8, el, " expires ") orelse return el;
    var rest = el[k + " expires ".len ..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    rest = rest[sp..];
    return std.fmt.allocPrint(a, "{s}{s}", .{ el[0..k], rest });
}

// ------------------------------------------------------------ iptables-save

fn parseSave(a: std.mem.Allocator, o: *Objects, text: []const u8, family: []const u8, src: Source, tables: *std.StringHashMapUnmanaged(void)) !void {
    const pre: []const u8 = if (src == .legacy) "legacy " else "";
    var table: ?[]const u8 = null;
    // Chain name -> its text, in order of the `:` lines.
    var chains: std.ArrayList([]const u8) = .empty;
    var bodies: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \r");
        if (l.len == 0 or l[0] == '#') continue;
        if (l[0] == '*') {
            table = l[1..];
            chains = .empty;
            bodies = .empty;
            continue;
        }
        const tb = table orelse continue;
        if (std.mem.eql(u8, l, "COMMIT")) {
            const ft = try std.fmt.allocPrint(a, "{s} {s}", .{ family, tb });
            // A legacy table cannot be removed (its module stays loaded):
            // empty, with built-in chains that accept, it filters nothing
            // and counts as absent, so a rollback can reach the start.
            if (src == .legacy and emptyAccept(chains.items, &bodies)) {
                table = null;
                continue;
            }
            try tables.put(a, ft, {});
            try o.add(a, src, try std.fmt.allocPrint(a, "{s}table {s}", .{ pre, ft }), "");
            for (chains.items) |c| {
                try o.add(a, src, try std.fmt.allocPrint(a, "{s}chain {s} {s}", .{ pre, ft, c }), bodies.get(c).?.items);
            }
            table = null;
            continue;
        }
        if (l[0] == ':') {
            // ":NAME POLICY [p:b]" -> "NAME POLICY"
            var it = std.mem.tokenizeScalar(u8, l[1..], ' ');
            const name = it.next() orelse continue;
            const pol = it.next() orelse "-";
            try chains.append(a, name);
            var b: std.ArrayList(u8) = .empty;
            try b.print(a, ":{s} {s}", .{ name, pol });
            try bodies.put(a, name, b);
            continue;
        }
        // "[p:b] -A ..." (with -c) or "-A CHAIN ..."
        var r = l;
        if (r[0] == '[') r = std.mem.trimStart(u8, r[(std.mem.indexOfScalar(u8, r, ']') orelse continue) + 1 ..], " ");
        if (!std.mem.startsWith(u8, r, "-A ")) continue;
        var it = std.mem.tokenizeScalar(u8, r[3..], ' ');
        const name = it.next() orelse continue;
        const g = bodies.getPtr(name) orelse continue;
        try g.append(a, '\n');
        try g.appendSlice(a, r);
    }
}

fn emptyAccept(chains: []const []const u8, bodies: *const std.StringArrayHashMapUnmanaged(std.ArrayList(u8))) bool {
    for (chains) |c| {
        const body = bodies.get(c).?.items;
        if (std.mem.indexOfScalar(u8, body, '\n') != null) return false;
        if (!std.mem.endsWith(u8, body, " ACCEPT")) return false;
    }
    return true;
}

// ------------------------------------------------------------ ipset

fn parseIpset(a: std.mem.Allocator, o: *Objects, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, " \r");
        var it = std.mem.tokenizeScalar(u8, l, ' ');
        const verb = it.next() orelse continue;
        const name = it.next() orelse continue;
        if (std.mem.eql(u8, verb, "create")) {
            try o.add(a, .ipset, try std.fmt.allocPrint(a, "ipset {s}", .{name}), l);
        } else if (std.mem.eql(u8, verb, "add")) {
            // "add S ELEMENT [timeout N] [packets N bytes N] [comment ..]":
            // the element is the key; its options without the remaining
            // timeout (it counts down) and counters are the text.
            const el = it.next() orelse continue;
            var txt: std.ArrayList(u8) = .empty;
            try txt.appendSlice(a, el);
            while (it.next()) |w| {
                if (std.mem.eql(u8, w, "timeout") or std.mem.eql(u8, w, "packets") or std.mem.eql(u8, w, "bytes")) {
                    _ = it.next();
                    continue;
                }
                try txt.print(a, " {s}", .{w});
            }
            try o.add(a, .ipset, try std.fmt.allocPrint(a, "ipset {s} element {s}", .{ name, el }), txt.items);
        }
    }
}

// ------------------------------------------------------------ ip -j

/// Canonical text of `v` (compact JSON, fields in the tool's order).
fn canon(a: std.mem.Allocator, out: *std.ArrayList(u8), v: json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .number => |n| try out.appendSlice(a, n),
        .string => |s| {
            try out.append(a, '"');
            for (s) |c| switch (c) {
                '"', '\\' => {
                    try out.append(a, '\\');
                    try out.append(a, c);
                },
                '\n' => try out.appendSlice(a, "\\n"),
                else => try out.append(a, c),
            };
            try out.append(a, '"');
        },
        .array => |xs| {
            try out.append(a, '[');
            for (xs, 0..) |x, i| {
                if (i > 0) try out.append(a, ',');
                try canon(a, out, x);
            }
            try out.append(a, ']');
        },
        .object => |fs| {
            try out.append(a, '{');
            for (fs, 0..) |f, i| {
                if (i > 0) try out.append(a, ',');
                try canon(a, out, .{ .string = f.key });
                try out.append(a, ':');
                try canon(a, out, f.value);
            }
            try out.append(a, '}');
        },
        // Only a log's values are lazy, never a tool's output.
        .lazy => unreachable,
    }
}

/// The fields of `v` named in `keep`, in that order, as canonical text.
fn pick(a: std.mem.Allocator, v: json.Value, keep: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    var n: usize = 0;
    for (keep) |k| {
        const x = v.get(k) orelse continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try canon(a, &out, .{ .string = k });
        try out.append(a, ':');
        try canon(a, &out, x);
    }
    try out.append(a, '}');
    return out.items;
}

fn parseArray(a: std.mem.Allocator, text: []const u8) ![]const json.Value {
    const t = std.mem.trim(u8, text, " \n");
    if (t.len == 0) return &.{};
    const v = json.parse(a, t) catch return &.{};
    return if (v.isArray()) v.array else &.{};
}

/// Link flags that are configuration (not carrier state).
const link_flags = [_][]const u8{ "UP", "NOARP", "BROADCAST", "MULTICAST", "POINTOPOINT", "LOOPBACK", "PROMISC", "ALLMULTI", "DYNAMIC" };

fn parseLinks(a: std.mem.Allocator, o: *Objects, text: []const u8) !void {
    for (try parseArray(a, text)) |l| {
        const name = json.Value.str(l.get("ifname")) orelse continue;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, try pick(a, l, &.{ "link_type", "mtu", "master", "link", "address", "txqlen", "ifalias" }));
        try out.appendSlice(a, " flags");
        if (l.get("flags")) |fl| if (fl.isArray()) for (fl.array) |f| {
            const s = json.Value.str(f) orelse continue;
            for (link_flags) |k| if (std.mem.eql(u8, s, k)) {
                try out.print(a, " {s}", .{s});
                break;
            };
        };
        if (l.get("linkinfo")) |li| {
            try out.appendSlice(a, " linkinfo ");
            try out.appendSlice(a, try pick(a, li, &.{ "info_kind", "info_data", "info_slave_kind" }));
        }
        try o.add(a, .link, try std.fmt.allocPrint(a, "link {s}", .{name}), out.items);
    }
}

fn parseAddrs(a: std.mem.Allocator, o: *Objects, text: []const u8) !void {
    for (try parseArray(a, text)) |l| {
        const name = json.Value.str(l.get("ifname")) orelse continue;
        const infos = l.get("addr_info") orelse continue;
        if (!infos.isArray()) continue;
        for (infos.array) |ai| {
            if (json.Value.boolean(ai.get("temporary"))) continue;
            const local = json.Value.str(ai.get("local")) orelse continue;
            // The kernel's IPv6 link-local address: comes and goes with
            // its link.
            if (std.mem.startsWith(u8, local, "fe80:") and std.mem.eql(u8, json.Value.str(ai.get("scope")) orelse "", "link")) continue;
            const plen = json.Value.int(ai.get("prefixlen")) orelse continue;
            const t = try pick(a, ai, &.{ "family", "local", "address", "prefixlen", "broadcast", "scope", "label", "noprefixroute", "nodad", "home", "mngtmpaddr", "dynamic" });
            try o.add(a, .addr, try std.fmt.allocPrint(a, "addr {s} {s}/{d}", .{ name, local, plen }), t);
        }
    }
}

fn parseRoutes(a: std.mem.Allocator, o: *Objects, text: []const u8, kind: []const u8) !void {
    for (try parseArray(a, text)) |r| {
        const table = json.Value.str(r.get("table")) orelse "main";
        const proto = json.Value.str(r.get("protocol")) orelse "";
        if (std.mem.eql(u8, table, "local") or std.mem.eql(u8, proto, "kernel")) continue;
        const typ = json.Value.str(r.get("type")) orelse "unicast";
        const dst = json.Value.str(r.get("dst")) orelse "?";
        const metric = json.Value.int(r.get("metric")) orelse 0;
        const tos = json.Value.str(r.get("tos")) orelse json.Value.str(r.get("dsfield")) orelse "";
        const key = try std.fmt.allocPrint(a, "{s} {s} {s} {s} metric {d}{s}{s}", .{ kind, table, typ, dst, metric, if (tos.len > 0) " tos " else "", tos });
        // Configuration only: no expires, no carrier state (linkdown).
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, try pick(a, r, &.{ "type", "dst", "gateway", "via", "dev", "protocol", "scope", "prefsrc", "metric", "table", "pref", "metrics", "nexthops", "nhid", "encap", "tos", "dsfield", "realms", "src" }));
        if (r.get("flags")) |fl| if (fl.isArray()) for (fl.array) |f| {
            const s = json.Value.str(f) orelse continue;
            if (std.mem.eql(u8, s, "onlink")) try out.appendSlice(a, " onlink");
        };
        try o.add(a, .route, key, out.items);
    }
}

fn parseRules(a: std.mem.Allocator, o: *Objects, text: []const u8, kind: []const u8) !void {
    for (try parseArray(a, text)) |r| {
        var out: std.ArrayList(u8) = .empty;
        try canon(a, &out, r);
        try o.add(a, .rule, try std.fmt.allocPrint(a, "{s} {s}", .{ kind, out.items }), out.items);
    }
}

// ------------------------------------------------------------ tests

fn snapOf(a: std.mem.Allocator, parts: []const [2][]const u8) !snapshot.Snap {
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "{s}\n", .{snapshot.header});
    for (parts) |p| {
        const n = std.mem.count(u8, p[1], "\n");
        try b.print(a, "part\t{s}\t{d}\tsaved\n{s}", .{ p[0], n, p[1] });
    }
    return (try snapshot.parse(a, b.items)).?;
}

test "nft objects, iptables-nft tables, set elements" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nft =
        \\table ip filter {
        \\    chain INPUT {
        \\        type filter hook input priority filter; policy accept;
        \\        tcp dport 9  counter drop
        \\    }
        \\}
        \\table inet hgt {
        \\    flags dormant
        \\    set s {
        \\        type ipv4_addr
        \\        elements = { 10.0.0.1, 10.0.0.2,
        \\                 10.0.0.3 expires 2m59s }
        \\    }
        \\    chain c {
        \\        type filter hook input priority filter; policy drop;
        \\        ip saddr @s accept
        \\    }
        \\}
        \\
    ;
    const ipt =
        \\# Generated by iptables-nft-save
        \\*filter
        \\:INPUT ACCEPT [1:52]
        \\:FORWARD ACCEPT [0:0]
        \\:HGT - [0:0]
        \\-A INPUT -p tcp -m tcp --dport 9 -m comment --comment hi -j DROP
        \\-A INPUT -j HGT
        \\COMMIT
        \\
    ;
    const s = try snapOf(a, &.{ .{ "nft.txt", nft }, .{ "iptables-nft.txt", ipt } });
    const o = try objects(a, &s);
    // The iptables-nft table comes from iptables-nft-save, not nft.
    try t.expectEqual(Source.iptables_nft, o.get("chain ip filter INPUT").?.source);
    try t.expectEqualStrings(":INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 9 -m comment --comment hi -j DROP\n-A INPUT -j HGT", o.get("chain ip filter INPUT").?.text);
    try t.expectEqualStrings(":HGT -", o.get("chain ip filter HGT").?.text);
    try t.expect(o.get("table ip filter") != null);
    try t.expectEqualStrings("flags dormant", o.get("table inet hgt").?.text);
    try t.expectEqualStrings("type filter hook input priority filter; policy drop;\nip saddr @s accept", o.get("chain inet hgt c").?.text);
    try t.expectEqualStrings("type ipv4_addr", o.get("set inet hgt s").?.text);
    try t.expect(o.get("set inet hgt s element 10.0.0.2") != null);
    try t.expect(o.get("set inet hgt s element 10.0.0.3") != null);
    try t.expectEqualStrings("inet hgt", tableOf("set inet hgt s element 10.0.0.3").?);
    try t.expectEqualStrings("ip filter", tableOf("legacy chain ip filter INPUT").?);
    try t.expect(tableOf("route4 main unicast default metric 0") == null);

    // Counters do not make a change; a new rule and a removed element do.
    const ipt2 =
        \\*filter
        \\:INPUT ACCEPT [9:999]
        \\:FORWARD ACCEPT [0:0]
        \\:HGT - [0:0]
        \\-A INPUT -p tcp -m tcp --dport 9 -m comment --comment hi -j DROP
        \\-A INPUT -j HGT
        \\-A INPUT -j ACCEPT
        \\COMMIT
        \\
    ;
    const nft2 = try std.mem.replaceOwned(u8, a, nft, "10.0.0.2,", "");
    const s2 = try snapOf(a, &.{ .{ "nft.txt", nft2 }, .{ "iptables-nft.txt", ipt2 } });
    const o2 = try objects(a, &s2);
    const ch = try diff(a, &o, &o2);
    try t.expectEqual(@as(usize, 2), ch.len);
    try t.expectEqualStrings("chain ip filter INPUT", ch[0].key);
    try t.expect(ch[0].what == .changed);
    try t.expectEqualStrings("set inet hgt s element 10.0.0.2", ch[1].key);
    try t.expect(ch[1].what == .removed);
}

test "legacy, ipset, ip objects" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try snapOf(a, &.{
        .{ "iptables-legacy.txt", "*filter\n:INPUT DROP [0:0]\n-A INPUT -i lo -j ACCEPT\nCOMMIT\n*mangle\n:PREROUTING ACCEPT [9:9]\n:INPUT ACCEPT [0:0]\nCOMMIT\n*raw\n:PREROUTING ACCEPT [0:0]\n:X - [0:0]\nCOMMIT\n" },
        .{ "ipset.txt", "create bad hash:ip family inet hashsize 1024 maxelem 65536\nadd bad 192.0.2.7\nadd bad 192.0.2.8 timeout 3591 packets 4 bytes 240 comment \"x y\"\n" },
        .{ "link.json", "[{\"ifindex\":1,\"ifname\":\"lo\",\"flags\":[\"LOOPBACK\",\"UP\",\"LOWER_UP\"],\"mtu\":65536,\"operstate\":\"UNKNOWN\",\"link_type\":\"loopback\",\"address\":\"00:00:00:00:00:00\"}," ++
            "{\"ifindex\":7,\"ifname\":\"hgt0\",\"flags\":[\"BROADCAST\",\"NOARP\"],\"mtu\":1500,\"link_type\":\"ether\",\"address\":\"aa:bb:cc:dd:ee:ff\",\"linkinfo\":{\"info_kind\":\"dummy\"}}]\n" },
        .{ "addr.json", "[{\"ifindex\":2,\"ifname\":\"eth0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"192.0.2.10\",\"prefixlen\":26,\"scope\":\"global\",\"valid_life_time\":4294967295},{\"family\":\"inet6\",\"local\":\"2001:db8::5\",\"prefixlen\":64,\"temporary\":true}]}]\n" },
        .{ "route4.json", "[{\"dst\":\"default\",\"gateway\":\"192.0.2.1\",\"dev\":\"eth0\",\"protocol\":\"static\",\"flags\":[]},{\"dst\":\"192.0.2.0/26\",\"dev\":\"eth0\",\"protocol\":\"kernel\",\"scope\":\"link\"},{\"type\":\"blackhole\",\"dst\":\"198.51.100.0/24\",\"table\":\"4242\",\"flags\":[\"linkdown\"]}]\n" },
        .{ "rule4.json", "[{\"priority\":0,\"src\":\"all\",\"table\":\"local\"},{\"priority\":100,\"src\":\"all\",\"table\":\"4242\"}]\n" },
    });
    const o = try objects(a, &s);
    try t.expectEqualStrings(":INPUT DROP\n-A INPUT -i lo -j ACCEPT", o.get("legacy chain ip filter INPUT").?.text);
    // An empty legacy table that accepts everything counts as absent; one
    // with a user chain does not.
    try t.expect(o.get("legacy table ip mangle") == null);
    try t.expect(o.get("legacy chain ip raw X") != null);
    try t.expect(o.get("ipset bad element 192.0.2.7") != null);
    try t.expectEqualStrings("192.0.2.8 comment \"x y\"", o.get("ipset bad element 192.0.2.8").?.text);
    try t.expect(o.get("ipset bad") != null);
    try t.expectEqualStrings("{\"link_type\":\"loopback\",\"mtu\":65536,\"address\":\"00:00:00:00:00:00\"} flags LOOPBACK UP", o.get("link lo").?.text);
    try t.expect(std.mem.endsWith(u8, o.get("link hgt0").?.text, "linkinfo {\"info_kind\":\"dummy\"}"));
    try t.expectEqualStrings("{\"family\":\"inet\",\"local\":\"192.0.2.10\",\"prefixlen\":26,\"scope\":\"global\"}", o.get("addr eth0 192.0.2.10/26").?.text);
    try t.expect(o.get("addr eth0 2001:db8::5/64") == null); // temporary
    try t.expect(o.get("route4 main unicast default metric 0") != null);
    try t.expect(o.get("route4 main unicast 192.0.2.0/26 metric 0") == null); // kernel
    try t.expectEqualStrings("{\"type\":\"blackhole\",\"dst\":\"198.51.100.0/24\",\"table\":\"4242\"}", o.get("route4 4242 blackhole 198.51.100.0/24 metric 0").?.text);
    try t.expect(o.get("rule4 {\"priority\":100,\"src\":\"all\",\"table\":\"4242\"}") != null);
}
