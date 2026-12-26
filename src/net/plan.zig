//! Rollback of network state (phase 2 step 13, docs/rollback.md ->
//! Network): the objects the session changed (src/net/diff.zig, attributed
//! by src/net/attr.zig), judged against the live state, and the actions
//! that put them back. Pure.
//!
//! Three snapshots: S (start, or checkpoint N), E (end) and L (live, at
//! rollback time). Per object the session changed (S != E, not external):
//! L == S is done, L == E is to do, anything else is a conflict (another
//! process changed it after the session), which stops the rollback unless
//! --force (--skip-conflicts leaves it).
//!
//! Actions, in this order:
//!   ipset (before): sets the session removed are created again, with
//!     elements, so firewall rules that use them load;
//!   nft: one `nft -f` script, one kernel transaction, for the native
//!     nf_tables tables;
//!   iptables-nft, ip6tables-nft: one `*-restore --noflush` per table
//!     (atomic per table), for the chains the session changed;
//!   netlink: a table (or base chain) iptables-nft created in the session
//!     is deleted over netlink once empty (iptables cannot delete tables);
//!   legacy: `ip[6]tables-legacy-restore --noflush` per table;
//!   ipset (after): elements and sets the session added are removed;
//!   ip: one command per object (links, addresses, routes, rules), in
//!     dependency order; not atomic (rtnetlink has no transactions).
const std = @import("std");
const diff = @import("diff.zig");
const attr = @import("attr.zig");
const json = @import("../view/jsonread.zig");
const Value = json.Value;

pub const Verdict = enum { todo, done, conflict };

pub const Item = struct {
    change: diff.Change,
    attribution: attr.Attribution,
    /// The live text (null: the object is not there).
    live: ?[]const u8,
    verdict: Verdict,
    /// Why it cannot be put back (a physical link, an unsupported
    /// attribute): reported, never acted on.
    cannot: ?[]const u8 = null,
    /// Why it is left this time though it could be put back (a conflict
    /// in its table, its link not put back): set by `plan`.
    blocked: ?[]const u8 = null,
    /// A conflict because what the session left is not known (no end
    /// snapshot, a commit not logged), not because it changed since.
    not_known: bool = false,

    pub fn conflictWhy(it: *const Item) []const u8 {
        return if (it.not_known) "what the session left is not known" else "it changed after the session";
    }
};

pub const Backend = enum {
    ipset_before,
    nft,
    iptables_nft,
    ip6tables_nft,
    netlink,
    iptables_legacy,
    ip6tables_legacy,
    ipset_after,
    ip,

    /// The tool it runs (netlink: none, the binary does it).
    pub fn tool(b: Backend) []const u8 {
        return switch (b) {
            .ipset_before, .ipset_after => "ipset",
            .nft => "nft",
            .iptables_nft => "iptables-nft-restore",
            .ip6tables_nft => "ip6tables-nft-restore",
            .netlink => "",
            .iptables_legacy => "iptables-legacy-restore",
            .ip6tables_legacy => "ip6tables-legacy-restore",
            .ip => "ip",
        };
    }
};

pub const Action = struct {
    backend: Backend,
    /// What it restores, for the report ("firewall ip filter").
    label: []const u8,
    args: []const []const u8 = &.{},
    /// stdin of the tool.
    input: []const u8 = "",
    /// netlink: delete table `family table` (and `chain` when set).
    family: []const u8 = "",
    table: []const u8 = "",
    chain: []const u8 = "",
    /// The items (indexes into Plan.items) it puts back.
    items: []const usize,
};

pub const Plan = struct {
    items: []Item = &.{},
    actions: []Action = &.{},

    pub fn conflicts(p: *const Plan) usize {
        var n: usize = 0;
        for (p.items) |it| {
            if (it.verdict == .conflict and it.cannot == null and it.blocked == null) n += 1;
        }
        return n;
    }

    pub fn todo(p: *const Plan) usize {
        var n: usize = 0;
        for (p.items) |it| {
            if (it.verdict == .todo and it.cannot == null and it.blocked == null) n += 1;
        }
        return n;
    }
};

pub fn eqOpt(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// Items: the session's changes against the live objects.
pub fn items(a: std.mem.Allocator, changes: []const diff.Change, log: *const attr.Log, live: *const diff.Objects, e: *const diff.Objects) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (changes) |c| {
        const at = try attr.attribute(a, log, c.source, c.key);
        if (at.by == .external) continue;
        const l: ?[]const u8 = if (live.get(c.key)) |o| o.text else null;
        var v: Verdict = if (eqOpt(l, c.before)) .done else if (eqOpt(l, c.after)) .todo else .conflict;
        // A table the session created goes as a whole: anything else in
        // it now (not in E) would go with it.
        if (v == .todo and c.what == .added and std.mem.startsWith(u8, c.key, "table ") and !sameTable(live, e, c.key)) v = .conflict;
        if (v == .todo and c.what == .added and std.mem.startsWith(u8, c.key, "legacy table ") and !sameTable(live, e, c.key)) v = .conflict;
        // The log lacks a commit, and somebody else changed it too.
        const nk = v == .todo and at.unexplained and at.outside.len > 0;
        try out.append(a, .{ .change = c, .attribution = at, .live = l, .verdict = if (nk) .conflict else v, .not_known = nk, .cannot = try cannot(a, c) });
    }
    return out.items;
}

/// Are the objects in table `key` ("table F T") the same live as in E?
fn sameTable(live: *const diff.Objects, e: *const diff.Objects, key: []const u8) bool {
    const t = diff.tableOf(key) orelse return true;
    const legacy = std.mem.startsWith(u8, key, "legacy ");
    for ([2]*const diff.Objects{ live, e }, 0..) |x, side| {
        const other = if (side == 0) e else live;
        for (x.list.items) |o| {
            if (std.mem.startsWith(u8, o.key, "legacy ") != legacy) continue;
            const ot = diff.tableOf(o.key) orelse continue;
            if (!std.mem.eql(u8, ot, t)) continue;
            const p = other.get(o.key) orelse return false;
            if (!std.mem.eql(u8, p.text, o.text)) return false;
        }
    }
    return true;
}

/// Why an object cannot be put back, or null.
fn cannot(a: std.mem.Allocator, c: diff.Change) !?[]const u8 {
    switch (c.source) {
        .link => {
            // A link the session removed comes back only if it is virtual
            // and of a kind `ip link add` can make from what was saved; one
            // it added goes only if it is virtual (a physical one appears
            // under a new name: renamed, or a device plugged in).
            if (c.what == .added) {
                const kind = linkKind(c.after.?) orelse return "a physical link cannot be deleted (renamed or plugged in during the session)";
                _ = kind;
                return null;
            }
            if (c.what != .removed) return null;
            const kind = linkKind(c.before.?) orelse return "a physical link cannot be created again";
            for (recreatable) |k| if (std.mem.eql(u8, k, kind)) return null;
            return try std.fmt.allocPrint(a, "a {s} link cannot be created again from the snapshot", .{kind});
        },
        .ipset => {
            if (c.what == .changed and std.mem.indexOf(u8, c.key, " element ") == null)
                return "a set redefined in the session (type or options) is not put back";
            return null;
        },
        .route => {
            const t = c.before orelse return null;
            if (std.mem.indexOf(u8, t, "\"nexthops\"") != null or std.mem.indexOf(u8, t, "\"encap\"") != null or std.mem.indexOf(u8, t, "\"nhid\"") != null)
                return "a multipath, encapsulated or nexthop-object route is not put back";
            return null;
        },
        else => return null,
    }
}

const recreatable = [_][]const u8{ "dummy", "bridge", "vlan", "macvlan", "ipvlan", "ifb", "nlmon" };

/// The link kind from a link's text (`... linkinfo {"info_kind":"x"...}`).
fn linkKind(text: []const u8) ?[]const u8 {
    const k = "\"info_kind\":\"";
    const i = std.mem.indexOf(u8, text, k) orelse return null;
    const rest = text[i + k.len ..];
    const j = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..j];
}

pub const Mode = enum { stop, skip, force };

/// The actions for the selected items: to do, and with --force the
/// conflicts too. `s` holds the objects of the start snapshot (a chain's
/// rules, a removed table's contents).
pub fn plan(a: std.mem.Allocator, its: []Item, s: *const diff.Objects, mode: Mode) !Plan {
    var p = Plan{ .items = its };
    var acts: std.ArrayList(Action) = .empty;
    // The `ip` commands first: an item whose command cannot be built
    // cannot be put back.
    const ipargs = try ipArgs(a, its);
    for (its) |*it| it.blocked = null;
    const wanted = struct {
        fn f(it: Item, m: Mode) bool {
            return it.cannot == null and it.blocked == null and (it.verdict == .todo or (it.verdict == .conflict and m == .force));
        }
    }.f;
    // A firewall table is restored in one transaction: one with a
    // conflict left whole (unless --force); ipset sets likewise.
    // A set that cannot be put back keeps its elements as they are.
    for (its) |c| {
        const conflict = mode != .force and c.verdict == .conflict and c.cannot == null;
        const cannot_set = c.cannot != null and c.verdict != .done and c.change.source == .ipset;
        if (!conflict and !cannot_set) continue;
        const g = group(c.change) orelse continue;
        const why = if (conflict)
            try std.fmt.allocPrint(a, "{s} has a conflict ({s})", .{ g, c.change.key })
        else
            try std.fmt.allocPrint(a, "{s} is not put back", .{g});
        for (its) |*it| if (it.blocked == null and wanted(it.*, mode)) if (group(it.change)) |g2| if (std.mem.eql(u8, g, g2)) {
            it.blocked = why;
        };
    }
    // Addresses and routes on a link that is not put back are left too
    // (deleting them but not the link can cut access).
    for (its) |l| {
        if (l.change.source != .link or wanted(l, mode)) continue;
        if (l.verdict == .done) continue;
        const name = l.change.key["link ".len..];
        const why = try std.fmt.allocPrint(a, "its link {s} is not put back", .{name});
        for (its) |*it| {
            if (it.blocked != null or !wanted(it.*, mode)) continue;
            const dev = devOf(it.change) orelse continue;
            if (std.mem.eql(u8, dev, name)) it.blocked = why;
        }
    }
    var sel: std.ArrayList(usize) = .empty;
    for (its, 0..) |it, i| if (wanted(it, mode)) try sel.append(a, i);
    try ipsetActions(a, &acts, its, sel.items, s, true);
    try nftActions(a, &acts, its, sel.items, s);
    for ([_]Backend{ .iptables_nft, .ip6tables_nft, .iptables_legacy, .ip6tables_legacy }) |b| try iptActions(a, &acts, its, sel.items, b);
    try ipsetActions(a, &acts, its, sel.items, s, false);
    try ipActions(a, &acts, its, sel.items, ipargs);
    p.actions = acts.items;
    return p;
}

/// The unit restored in one transaction: a firewall table, an ipset set.
fn group(c: diff.Change) ?[]const u8 {
    switch (c.source) {
        .nft, .iptables_nft, .legacy => {
            const t = diff.tableOf(c.key) orelse return null;
            // "legacy ip filter" and "ip filter" are different tables.
            if (c.source == .legacy) return c.key[0 .. std.mem.indexOf(u8, c.key, t).? + t.len];
            return t;
        },
        .ipset => {
            const rest = c.key["ipset ".len..];
            return c.key[0 .. "ipset ".len + (std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len)];
        },
        else => return null,
    }
}

/// The link an address or route is on.
fn devOf(c: diff.Change) ?[]const u8 {
    switch (c.source) {
        .addr => {
            const k = c.key["addr ".len..];
            return k[0 .. std.mem.indexOfScalar(u8, k, ' ') orelse return null];
        },
        .route => {
            const t = c.before orelse c.after orelse return null;
            const k = "\"dev\":\"";
            const i = std.mem.indexOf(u8, t, k) orelse return null;
            const r = t[i + k.len ..];
            return r[0 .. std.mem.indexOfScalar(u8, r, '"') orelse return null];
        },
        else => return null,
    }
}

// ------------------------------------------------------------ nft

/// Words of a key: "chain inet t c" -> kind, family, table, name...
fn words(key: []const u8) [5][]const u8 {
    var w: [5][]const u8 = .{ "", "", "", "", "" };
    var it = std.mem.tokenizeScalar(u8, key, ' ');
    var i: usize = 0;
    while (i < 4) : (i += 1) w[i] = it.next() orelse "";
    w[4] = std.mem.trim(u8, it.rest(), " ");
    return w;
}

/// Is this chain line part of the chain's definition (not a rule)?
fn chainHeader(l: []const u8) bool {
    for ([_][]const u8{ "type ", "policy ", "comment ", "devices " }) |p| if (std.mem.startsWith(u8, l, p)) return true;
    return false;
}

fn chainParts(a: std.mem.Allocator, text: []const u8) !struct { header: []const u8, rules: []const []const u8 } {
    var h: std.ArrayList(u8) = .empty;
    var r: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        if (chainHeader(l)) {
            try h.appendSlice(a, l);
            try h.append(a, ' ');
        } else try r.append(a, l);
    }
    return .{ .header = std.mem.trim(u8, h.items, " "), .rules = r.items };
}

/// One `nft -f` per table (a table is one kernel transaction; nothing
/// refers across tables).
fn nftActions(a: std.mem.Allocator, acts: *std.ArrayList(Action), its: []Item, sel: []const usize, s: *const diff.Objects) !void {
    var tables: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    for (sel) |i| {
        if (its[i].change.source != .nft) continue;
        const t = diff.tableOf(its[i].change.key) orelse continue;
        const g = try tables.getOrPut(a, t);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, i);
    }
    for (tables.keys(), tables.values()) |t, list| try nftAction(a, acts, its, list.items, s, t);
}

fn nftAction(a: std.mem.Allocator, acts: *std.ArrayList(Action), its: []Item, sel: []const usize, s: *const diff.Objects, table_name: []const u8) !void {
    // Phases: 0 flush, 1 delete, 2 add containers, 3 rules and elements.
    var ph: [4]std.ArrayList(u8) = @splat(.empty);
    var mine: std.ArrayList(usize) = .empty;
    // Tables put back or removed whole: their other items are covered.
    var whole: std.StringHashMapUnmanaged(void) = .empty;
    for (sel) |i| {
        const c = its[i].change;
        if (c.source != .nft or !std.mem.startsWith(u8, c.key, "table ")) continue;
        try whole.put(a, c.key["table ".len..], {});
        try mine.append(a, i);
        const w = words(c.key);
        switch (c.what) {
            .added => try ph[1].print(a, "delete table {s} {s}\n", .{ w[1], w[2] }),
            .removed => try addTable(a, &ph, s, w[1], w[2], c.before.?),
            .changed => {
                // Table attributes (flags, comment).
                try ph[2].print(a, "add table {s} {s}{s}\n", .{ w[1], w[2], try braced(a, try oneLine(a, c.before.?)) });
            },
        }
    }
    // Sets the session removed or redefined come back with all their
    // elements: their element items are covered.
    var full_sets: std.StringHashMapUnmanaged(void) = .empty;
    for (sel) |i| {
        const c = its[i].change;
        if (c.source != .nft or std.mem.startsWith(u8, c.key, "table ")) continue;
        const t = diff.tableOf(c.key) orelse continue;
        if (whole.contains(t) and !isTableChange(its, sel, t, .changed)) continue;
        const w = words(c.key);
        const kind = w[0];
        if (std.mem.eql(u8, kind, "set") and std.mem.indexOf(u8, c.key, " element ") == null and c.what != .added) try full_sets.put(a, c.key, {});
    }
    for (sel) |i| {
        const c = its[i].change;
        if (c.source != .nft or std.mem.startsWith(u8, c.key, "table ")) continue;
        const t = diff.tableOf(c.key) orelse continue;
        if (whole.contains(t) and !isTableChange(its, sel, t, .changed)) {
            try mine.append(a, i);
            continue;
        }
        try mine.append(a, i);
        const w = words(c.key);
        const kind = w[0];
        const name = w[3];
        if (std.mem.eql(u8, kind, "chain")) {
            switch (c.what) {
                .added => {
                    try ph[0].print(a, "flush chain {s} {s} {s}\n", .{ w[1], w[2], name });
                    try ph[1].print(a, "delete chain {s} {s} {s}\n", .{ w[1], w[2], name });
                },
                .removed, .changed => {
                    const cp = try chainParts(a, c.before.?);
                    try ph[2].print(a, "add chain {s} {s} {s}{s}\n", .{ w[1], w[2], name, try braced(a, cp.header) });
                    if (c.what == .changed) try ph[0].print(a, "flush chain {s} {s} {s}\n", .{ w[1], w[2], name });
                    for (cp.rules) |r| try ph[3].print(a, "add rule {s} {s} {s} {s}\n", .{ w[1], w[2], name, r });
                },
            }
        } else if (std.mem.eql(u8, kind, "set") and std.mem.indexOf(u8, c.key, " element ") != null) {
            const set_key = c.key[0..std.mem.indexOf(u8, c.key, " element ").?];
            if (full_sets.contains(set_key)) continue;
            const el = c.key[set_key.len + " element ".len ..];
            switch (c.what) {
                .added => try ph[1].print(a, "delete element {s} {s} {s} {{ {s} }}\n", .{ w[1], w[2], name, el }),
                .removed => try ph[3].print(a, "add element {s} {s} {s} {{ {s} }}\n", .{ w[1], w[2], name, el }),
                .changed => {
                    try ph[1].print(a, "delete element {s} {s} {s} {{ {s} }}\n", .{ w[1], w[2], name, el });
                    try ph[3].print(a, "add element {s} {s} {s} {{ {s} }}\n", .{ w[1], w[2], name, el });
                },
            }
        } else {
            // A set, map or other named object.
            const nkind = if (std.mem.eql(u8, kind, "set")) setKind(c.before orelse c.after orelse "") else try std.mem.replaceOwned(u8, a, kind, "-", " ");
            if (c.what != .removed) try ph[1].print(a, "delete {s} {s} {s} {s}\n", .{ nkind, w[1], w[2], name });
            if (c.what != .added) {
                try ph[2].print(a, "add {s} {s} {s} {s}{s}\n", .{ nkind, w[1], w[2], name, try braced(a, try oneLine(a, c.before.?)) });
                if (std.mem.eql(u8, kind, "set")) try addElements(a, &ph[3], s, c.key, w[1], w[2], name);
            }
        }
    }
    if (mine.items.len == 0) return;
    var script: std.ArrayList(u8) = .empty;
    for (ph) |x| try script.appendSlice(a, x.items);
    try acts.append(a, .{ .backend = .nft, .label = try std.fmt.allocPrint(a, "firewall {s}", .{table_name}), .args = &.{ "-f", "-" }, .input = script.items, .items = mine.items });
}

fn isTableChange(its: []Item, sel: []const usize, t: []const u8, what: @TypeOf(@as(diff.Change, undefined).what)) bool {
    for (sel) |i| {
        const c = its[i].change;
        if (c.source == .nft and std.mem.startsWith(u8, c.key, "table ") and std.mem.eql(u8, c.key["table ".len..], t)) return c.what == what;
    }
    return false;
}

/// " { body }", or nothing for an empty body.
fn braced(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    const t = std.mem.trimEnd(u8, body, " ");
    if (t.len == 0) return "";
    // nft wants each statement in braces ended (`{ type x; }`).
    return std.fmt.allocPrint(a, " {{ {s}{s} }}", .{ t, if (t[t.len - 1] == ';') "" else ";" });
}

/// A set block's kind: a map when it has a `type a : b` line.
fn setKind(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "type ") and std.mem.indexOf(u8, l, " : ") != null) return "map";
    return "set";
}

/// Lines of a block as one statement list ("a; b").
fn oneLine(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        if (b.items.len > 0) try b.appendSlice(a, "; ");
        try b.appendSlice(a, std.mem.trimEnd(u8, l, ";"));
    }
    return b.items;
}

fn addElements(a: std.mem.Allocator, out: *std.ArrayList(u8), s: *const diff.Objects, set_key: []const u8, f: []const u8, t: []const u8, name: []const u8) !void {
    const pre = try std.fmt.allocPrint(a, "{s} element ", .{set_key});
    for (s.list.items) |o| {
        if (!std.mem.startsWith(u8, o.key, pre)) continue;
        try out.print(a, "add element {s} {s} {s} {{ {s} }}\n", .{ f, t, name, o.text });
    }
}

/// A table the session deleted, from S: the table, its sets and other
/// objects, its chains, then rules and elements.
fn addTable(a: std.mem.Allocator, ph: *[4]std.ArrayList(u8), s: *const diff.Objects, f: []const u8, t: []const u8, attrs: []const u8) !void {
    const ft = try std.fmt.allocPrint(a, "{s} {s}", .{ f, t });
    try ph[2].print(a, "add table {s} {s}{s}\n", .{ f, t, try braced(a, try oneLine(a, attrs)) });
    // Objects other than chains first (rules use them).
    for ([_]bool{ false, true }) |chains| {
        for (s.list.items) |o| {
            if (o.source != .nft) continue;
            const ot = diff.tableOf(o.key) orelse continue;
            if (!std.mem.eql(u8, ot, ft) or std.mem.startsWith(u8, o.key, "table ")) continue;
            if (std.mem.indexOf(u8, o.key, " element ") != null) continue;
            const w = words(o.key);
            const is_chain = std.mem.eql(u8, w[0], "chain");
            if (is_chain != chains) continue;
            if (is_chain) {
                const cp = try chainParts(a, o.text);
                try ph[2].print(a, "add chain {s} {s} {s}{s}\n", .{ f, t, w[3], try braced(a, cp.header) });
                for (cp.rules) |r| try ph[3].print(a, "add rule {s} {s} {s} {s}\n", .{ f, t, w[3], r });
            } else {
                const nkind = if (std.mem.eql(u8, w[0], "set")) setKind(o.text) else try std.mem.replaceOwned(u8, a, w[0], "-", " ");
                try ph[2].print(a, "add {s} {s} {s} {s}{s}\n", .{ nkind, f, t, w[3], try braced(a, try oneLine(a, o.text)) });
                if (std.mem.eql(u8, w[0], "set")) try addElements(a, &ph[3], s, o.key, f, t, w[3]);
            }
        }
    }
}

// ------------------------------------------------------------ iptables

const builtin = [_][]const u8{ "INPUT", "FORWARD", "OUTPUT", "PREROUTING", "POSTROUTING" };

fn isBuiltin(c: []const u8) bool {
    for (builtin) |b| if (std.mem.eql(u8, b, c)) return true;
    return false;
}

fn iptActions(a: std.mem.Allocator, acts: *std.ArrayList(Action), its: []Item, sel: []const usize, b: Backend) !void {
    const legacy = b == .iptables_legacy or b == .ip6tables_legacy;
    const fam: []const u8 = if (b == .iptables_nft or b == .iptables_legacy) "ip" else "ip6";
    const src: diff.Source = if (legacy) .legacy else .iptables_nft;
    const pre: []const u8 = if (legacy) "legacy " else "";
    // Per table: its items.
    var tables: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    for (sel) |i| {
        const c = its[i].change;
        if (c.source != src) continue;
        const t = diff.tableOf(c.key) orelse continue;
        if (!std.mem.startsWith(u8, t, fam) or t[fam.len] != ' ') continue;
        const g = try tables.getOrPut(a, t[fam.len + 1 ..]);
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, i);
    }
    for (tables.keys(), tables.values()) |table, list| {
        const tkey = try std.fmt.allocPrint(a, "{s}table {s} {s}", .{ pre, fam, table });
        // A table iptables-nft created in the session: deleted whole over
        // netlink (its items are covered).
        var created = false;
        for (list.items) |i| {
            if (std.mem.eql(u8, its[i].change.key, tkey) and its[i].change.what == .added) created = true;
        }
        if (created and !legacy) {
            try acts.append(a, .{ .backend = .netlink, .label = try std.fmt.allocPrint(a, "firewall {s} {s}", .{ fam, table }), .family = fam, .table = table, .items = list.items });
            continue;
        }
        var decl: std.ArrayList(u8) = .empty;
        var flush: std.ArrayList(u8) = .empty;
        var del: std.ArrayList(u8) = .empty;
        var rules: std.ArrayList(u8) = .empty;
        var builtin_added: std.ArrayList([]const u8) = .empty;
        for (list.items) |i| {
            const c = its[i].change;
            const w = words(if (legacy) c.key["legacy ".len..] else c.key);
            if (!std.mem.eql(u8, w[0], "chain")) continue;
            const chain = w[3];
            switch (c.what) {
                .added => {
                    try flush.print(a, "-F {s}\n", .{chain});
                    if (isBuiltin(chain)) {
                        try decl.print(a, ":{s} ACCEPT [0:0]\n", .{chain});
                        try builtin_added.append(a, chain);
                    } else try del.print(a, "-X {s}\n", .{chain});
                },
                .removed, .changed => {
                    var lines = std.mem.splitScalar(u8, c.before.?, '\n');
                    while (lines.next()) |l| {
                        if (l.len == 0) continue;
                        if (l[0] == ':') {
                            try decl.print(a, "{s} [0:0]\n", .{l});
                        } else try rules.print(a, "{s}\n", .{l});
                    }
                    if (c.what == .changed) try flush.print(a, "-F {s}\n", .{chain});
                },
            }
        }
        var input: std.ArrayList(u8) = .empty;
        try input.print(a, "*{s}\n{s}{s}{s}{s}COMMIT\n", .{ table, decl.items, flush.items, del.items, rules.items });
        try acts.append(a, .{ .backend = b, .label = try std.fmt.allocPrint(a, "firewall {s}{s} {s}", .{ pre, fam, table }), .args = &.{"--noflush"}, .input = input.items, .items = list.items });
        // A base chain iptables-nft created lazily in an existing table:
        // deleted over netlink once flushed.
        if (!legacy) for (builtin_added.items) |ch| {
            try acts.append(a, .{ .backend = .netlink, .label = try std.fmt.allocPrint(a, "firewall {s} {s} chain {s}", .{ fam, table, ch }), .family = fam, .table = table, .chain = ch, .items = &.{} });
        };
    }
}

// ------------------------------------------------------------ ipset

/// One action per set (rollback.sh checks a set as a whole): `before`,
/// sets the session destroyed come back with their entries and entries
/// it removed are added (before the firewall, which may refer to them);
/// after, entries and sets it added go.
fn ipsetActions(a: std.mem.Allocator, acts: *std.ArrayList(Action), its: []Item, sel: []const usize, s: *const diff.Objects, before: bool) !void {
    var sets: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (sel) |i| {
        const c = its[i].change;
        if (c.source != .ipset) continue;
        try sets.put(a, setName(c.key), {});
    }
    for (sets.keys()) |name| {
        var input: std.ArrayList(u8) = .empty;
        var mine: std.ArrayList(usize) = .empty;
        // The set itself: created again, or destroyed with its entries.
        var whole = false;
        for (sel) |i| {
            const c = its[i].change;
            if (c.source != .ipset or !std.mem.eql(u8, setName(c.key), name) or std.mem.indexOf(u8, c.key, " element ") != null) continue;
            if (before and c.what == .removed) {
                try input.print(a, "{s}\n", .{c.before.?});
                const pre = try std.fmt.allocPrint(a, "{s} element ", .{c.key});
                for (s.list.items) |o| if (std.mem.startsWith(u8, o.key, pre)) try input.print(a, "add {s} {s}\n", .{ name, o.text });
                whole = true;
                try mine.append(a, i);
            } else if (!before and c.what == .added) {
                try input.print(a, "destroy {s}\n", .{name});
                whole = true;
                try mine.append(a, i);
            }
        }
        for (sel) |i| {
            const c = its[i].change;
            if (c.source != .ipset or !std.mem.eql(u8, setName(c.key), name)) continue;
            const k = std.mem.indexOf(u8, c.key, " element ") orelse continue;
            const el = c.key[k + " element ".len ..];
            if (whole) {
                try mine.append(a, i);
                continue;
            }
            if (before and c.what != .added) {
                // Removed, or its options changed: as it was.
                if (c.what == .changed) try input.print(a, "del {s} {s}\n", .{ name, el });
                try input.print(a, "add {s} {s}\n", .{ name, c.before.? });
                try mine.append(a, i);
            } else if (!before and c.what == .added) {
                try input.print(a, "del {s} {s}\n", .{ name, el });
                try mine.append(a, i);
            }
        }
        if (mine.items.len == 0) continue;
        try acts.append(a, .{ .backend = if (before) .ipset_before else .ipset_after, .label = try std.fmt.allocPrint(a, "ipset {s}", .{name}), .args = &.{ "-exist", "restore" }, .input = input.items, .items = mine.items });
    }
}

/// "ipset S" or "ipset S element E" -> S.
fn setName(key: []const u8) []const u8 {
    const rest = key["ipset ".len..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len];
}

// ------------------------------------------------------------ ip

fn field(a: std.mem.Allocator, text: []const u8, prefix_json: bool) !?Value {
    _ = prefix_json;
    // Link texts are "{...} flags ... linkinfo {...}": the first object.
    const end = matchBrace(text) orelse return null;
    return json.parse(a, text[0..end]) catch null;
}

fn matchBrace(t: []const u8) ?usize {
    if (t.len == 0 or t[0] != '{') return null;
    var depth: usize = 0;
    var quoted = false;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const ch = t[i];
        if (quoted) {
            if (ch == '\\') i += 1 else if (ch == '"') quoted = false;
            continue;
        }
        switch (ch) {
            '"' => quoted = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

fn str(v: Value, k: []const u8) ?[]const u8 {
    const x = v.get(k) orelse return null;
    return switch (x) {
        .string => |s| s,
        .number => |n| n,
        else => null,
    };
}

/// `ip -4|-6 route ...` arguments for a route's text.
fn routeArgs(a: std.mem.Allocator, out: *std.ArrayList([]const u8), text: []const u8, full: bool) !void {
    const end = matchBrace(text) orelse return error.Syntax;
    const v = json.parse(a, text[0..end]) catch return error.Syntax;
    if (str(v, "type")) |t| try out.append(a, t);
    try out.append(a, str(v, "dst") orelse "default");
    if (str(v, "tos") orelse str(v, "dsfield")) |t| try out.appendSlice(a, &.{ "tos", t });
    try out.appendSlice(a, &.{ "table", str(v, "table") orelse "main" });
    try out.appendSlice(a, &.{ "metric", str(v, "metric") orelse "0" });
    if (!full) return;
    if (str(v, "gateway")) |g| try out.appendSlice(a, &.{ "via", g });
    if (str(v, "dev")) |d| try out.appendSlice(a, &.{ "dev", d });
    if (str(v, "protocol")) |p| try out.appendSlice(a, &.{ "proto", p });
    if (str(v, "scope")) |s| try out.appendSlice(a, &.{ "scope", s });
    if (str(v, "prefsrc")) |s| try out.appendSlice(a, &.{ "src", s });
    if (str(v, "pref")) |s| try out.appendSlice(a, &.{ "pref", s });
    if (str(v, "src")) |s| try out.appendSlice(a, &.{ "from", s });
    if (str(v, "realms")) |s| try out.appendSlice(a, &.{ "realms", s });
    if (v.get("metrics")) |ms| if (ms.isArray()) for (ms.array) |m| if (m.isObject()) for (m.object) |f| {
        const val: []const u8 = switch (f.value) {
            .number => |n| n,
            .string => |s| s,
            else => continue,
        };
        try out.appendSlice(a, &.{ f.key, val });
    };
    if (std.mem.indexOf(u8, text, " onlink") != null) try out.append(a, "onlink");
}

fn ruleArgs(a: std.mem.Allocator, out: *std.ArrayList([]const u8), text: []const u8) !void {
    const v = json.parse(a, text) catch return error.Syntax;
    if (!v.isObject()) return error.Syntax;
    for (v.object) |f| {
        const val: []const u8 = switch (f.value) {
            .number => |n| n,
            .string => |s| s,
            else => continue,
        };
        const k = f.key;
        if (std.mem.eql(u8, k, "priority")) try out.appendSlice(a, &.{ "priority", val }) else if (std.mem.eql(u8, k, "src")) {
            if (!std.mem.eql(u8, val, "all")) try out.appendSlice(a, &.{ "from", try withLen(a, v, val, "srclen") });
        } else if (std.mem.eql(u8, k, "dst")) {
            try out.appendSlice(a, &.{ "to", try withLen(a, v, val, "dstlen") });
        } else if (std.mem.eql(u8, k, "table")) try out.appendSlice(a, &.{ "lookup", val }) else if (std.mem.eql(u8, k, "iif") or std.mem.eql(u8, k, "oif") or std.mem.eql(u8, k, "fwmark") or std.mem.eql(u8, k, "tos") or std.mem.eql(u8, k, "ipproto") or std.mem.eql(u8, k, "sport") or std.mem.eql(u8, k, "dport") or std.mem.eql(u8, k, "uidrange") or std.mem.eql(u8, k, "suppress_prefixlength") or std.mem.eql(u8, k, "realms") or std.mem.eql(u8, k, "goto")) {
            try out.appendSlice(a, &.{ k, val });
        } else if (std.mem.eql(u8, k, "action")) {
            try out.append(a, val);
        } else if (std.mem.eql(u8, k, "srclen") or std.mem.eql(u8, k, "dstlen") or std.mem.eql(u8, k, "protocol") or std.mem.eql(u8, k, "flags")) {} else return error.Unsupported;
    }
}

fn withLen(a: std.mem.Allocator, v: Value, addr: []const u8, k: []const u8) ![]const u8 {
    const l = str(v, k) orelse return addr;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ addr, l });
}

fn family(key: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, key, "route6") or std.mem.startsWith(u8, key, "rule6")) "-6" else "-4";
}

/// The `ip` commands of each routing item (null: none), built before the
/// plan decides what runs; an item whose commands cannot be built gets
/// `cannot`. A removed link has two: `link add`, then `link set`.
fn ipArgs(a: std.mem.Allocator, its: []Item) ![]?[2]?[]const []const u8 {
    const out = try a.alloc(?[2]?[]const []const u8, its.len);
    for (its, 0..) |*it, i| {
        out[i] = null;
        if (it.cannot != null or it.verdict == .done) continue;
        out[i] = ipArgsOf(a, it.change) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                it.cannot = switch (it.change.source) {
                    .rule => "a rule with a selector `ip rule` cannot be given from the snapshot",
                    else => "its saved state cannot be read back as an `ip` command",
                };
                continue;
            },
        };
    }
    return out;
}

const IpError = error{ OutOfMemory, Syntax, Unsupported };

fn ipArgsOf(a: std.mem.Allocator, c: diff.Change) IpError!?[2]?[]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var first: ?[]const []const u8 = null;
    switch (c.source) {
        .link => {
            const name = c.key["link ".len..];
            if (c.what == .added) {
                try args.appendSlice(a, &.{ "link", "del", name });
            } else {
                const v = (try field(a, c.before.?, true)) orelse return error.Syntax;
                if (c.what == .removed) {
                    // Created again: its kind and data, then its settings.
                    var add: std.ArrayList([]const u8) = .empty;
                    try add.appendSlice(a, &.{ "link", "add", name });
                    if (str(v, "link")) |l| try add.appendSlice(a, &.{ "link", l });
                    try add.appendSlice(a, &.{ "type", linkKind(c.before.?) orelse return error.Unsupported });
                    try linkData(a, &add, c.before.?);
                    first = add.items;
                }
                try args.appendSlice(a, &.{ "link", "set", "dev", name });
                if (str(v, "mtu")) |m| try args.appendSlice(a, &.{ "mtu", m });
                if (str(v, "address")) |m| if (linkKind(c.before.?) != null) try args.appendSlice(a, &.{ "address", m });
                if (str(v, "txqlen")) |m| try args.appendSlice(a, &.{ "txqlen", m });
                if (str(v, "master")) |m| try args.appendSlice(a, &.{ "master", m }) else try args.append(a, "nomaster");
                try args.append(a, if (hasFlag(c.before.?, "UP")) "up" else "down");
            }
        },
        .addr => {
            const k = c.key["addr ".len..];
            const sp = std.mem.indexOfScalar(u8, k, ' ') orelse return error.Syntax;
            const dev = k[0..sp];
            const local = k[sp + 1 ..];
            if (c.what == .added) {
                try args.appendSlice(a, &.{ "addr", "del", local, "dev", dev });
            } else {
                const v = json.parse(a, c.before.?) catch return error.Syntax;
                try args.appendSlice(a, &.{ "addr", "replace", local });
                if (str(v, "address")) |p| try args.appendSlice(a, &.{ "peer", try withLen(a, v, p, "prefixlen") });
                if (str(v, "broadcast")) |b| try args.appendSlice(a, &.{ "broadcast", b });
                if (str(v, "scope")) |sc| try args.appendSlice(a, &.{ "scope", sc });
                if (str(v, "label")) |l| if (!std.mem.eql(u8, l, dev)) try args.appendSlice(a, &.{ "label", l });
                for ([_][]const u8{ "noprefixroute", "nodad", "home", "mngtmpaddr" }) |f| if (v.get(f) != null) try args.append(a, f);
                try args.appendSlice(a, &.{ "dev", dev });
            }
        },
        .route => {
            try args.appendSlice(a, &.{ family(c.key), "route" });
            if (c.what == .added) {
                try args.append(a, "del");
                try routeArgs(a, &args, c.after.?, false);
            } else {
                try args.append(a, "replace");
                try routeArgs(a, &args, c.before.?, true);
            }
        },
        .rule => {
            try args.appendSlice(a, &.{ family(c.key), "rule" });
            if (c.what == .added) {
                try args.append(a, "del");
                try ruleArgs(a, &args, c.after.?);
            } else {
                // A changed rule is a different key: never `changed`.
                try args.append(a, "add");
                try ruleArgs(a, &args, c.before.?);
            }
        },
        else => return null,
    }
    return .{ first, args.items };
}

fn ipActions(a: std.mem.Allocator, acts: *std.ArrayList(Action), its: []Item, sel: []const usize, ipargs: []const ?[2]?[]const []const u8) !void {
    // Dependency order: rules, routes, addresses, links the session added
    // go first (in that order); then links, addresses, routes, rules come
    // back (in that order).
    const Order = struct { src: diff.Source, del: bool };
    const order = [_]Order{
        .{ .src = .rule, .del = true }, .{ .src = .route, .del = true }, .{ .src = .addr, .del = true }, .{ .src = .link, .del = true },
        .{ .src = .link, .del = false }, .{ .src = .addr, .del = false }, .{ .src = .route, .del = false }, .{ .src = .rule, .del = false },
    };
    for (order) |o| for (sel) |i| {
        const c = its[i].change;
        if (c.source != o.src or (c.what == .added) != o.del) continue;
        const cmds = ipargs[i] orelse continue;
        for (cmds) |x| if (x) |args| {
            try acts.append(a, .{ .backend = .ip, .label = c.key, .args = args, .items = try a.dupe(usize, &.{i}) });
        };
    };
}

fn hasFlag(text: []const u8, f: []const u8) bool {
    const i = std.mem.indexOf(u8, text, " flags") orelse return false;
    var rest = text[i + " flags".len ..];
    if (std.mem.indexOf(u8, rest, " linkinfo ")) |j| rest = rest[0..j];
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, f)) return true;
    return false;
}

/// `ip link add ... type KIND` data from the saved linkinfo.
fn linkData(a: std.mem.Allocator, out: *std.ArrayList([]const u8), text: []const u8) !void {
    const i = std.mem.indexOf(u8, text, " linkinfo ") orelse return;
    const li = json.parse(a, text[i + " linkinfo ".len ..]) catch return;
    const d = li.get("info_data") orelse return;
    const kind = str(li, "info_kind") orelse return;
    if (std.mem.eql(u8, kind, "vlan")) {
        if (str(d, "id")) |x| try out.appendSlice(a, &.{ "id", x });
        if (str(d, "protocol")) |x| try out.appendSlice(a, &.{ "protocol", x });
    } else if (std.mem.eql(u8, kind, "macvlan") or std.mem.eql(u8, kind, "ipvlan")) {
        if (str(d, "mode")) |x| try out.appendSlice(a, &.{ "mode", x });
    }
}

// ------------------------------------------------------------ tests

fn testSnap(a: std.mem.Allocator, parts: []const [2][]const u8) !diff.Objects {
    const snapshot = @import("snapshot.zig");
    var b: std.ArrayList(u8) = .empty;
    try b.print(a, "{s}\n", .{snapshot.header});
    for (parts) |p| try b.print(a, "part\t{s}\t{d}\tsaved\n{s}", .{ p[0], std.mem.count(u8, p[1], "\n"), p[1] });
    const s = (try snapshot.parse(a, b.items)).?;
    return diff.objects(a, &s);
}

/// Everything is the session's: step 1 ran every kind of tool, and no
/// commit is in its log.
fn testLog(a: std.mem.Allocator) !attr.Log {
    var log = attr.Log{ .missing = 1 };
    try log.nf_socket_steps.append(a, 1);
    for (&log.candidates) |*c| try c.append(a, 1);
    try log.legacy.append(a, .{ .table = "ip filter", .step = 1 });
    return log;
}

test "nft and iptables actions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s_nft =
        \\table inet hgt {
        \\    set s {
        \\        type ipv4_addr
        \\        elements = { 10.0.0.1 }
        \\    }
        \\    chain mine {
        \\        type filter hook input priority filter; policy accept;
        \\        ip saddr @s accept
        \\    }
        \\}
        \\
    ;
    const e_nft =
        \\table inet hgt {
        \\    set s {
        \\        type ipv4_addr
        \\        elements = { 10.0.0.1, 10.0.0.2 }
        \\    }
        \\    chain mine {
        \\        type filter hook input priority filter; policy drop;
        \\        ip saddr @s accept
        \\        tcp dport 9 drop
        \\        jump new
        \\    }
        \\    chain new {
        \\        counter
        \\    }
        \\}
        \\table inet made {
        \\    chain c {
        \\    }
        \\}
        \\
    ;
    const s_ipt = "*filter\n:INPUT ACCEPT [0:0]\n:FORWARD DROP [0:0]\n-A INPUT -i lo -j ACCEPT\nCOMMIT\n";
    const e_ipt = "*filter\n:INPUT ACCEPT [5:9]\n:FORWARD DROP [0:0]\n:HGT - [0:0]\n-A INPUT -i lo -j ACCEPT\n-A INPUT -j HGT\n-A HGT -j DROP\nCOMMIT\n*nat\n:PREROUTING ACCEPT [0:0]\nCOMMIT\n";
    const s = try testSnap(a, &.{ .{ "nft.txt", s_nft }, .{ "iptables-nft.txt", s_ipt } });
    const e = try testSnap(a, &.{ .{ "nft.txt", e_nft }, .{ "iptables-nft.txt", e_ipt } });
    const changes = try diff.diff(a, &s, &e);
    const log = try testLog(a);
    // Live: as the session left it.
    const its = try items(a, changes, &log, &e, &e);
    for (its) |it| try t.expectEqual(Verdict.todo, it.verdict);
    const p = try plan(a, its, &s, .stop);
    try t.expectEqual(@as(usize, 4), p.actions.len);
    try t.expectEqual(Backend.nft, p.actions[1].backend);
    try t.expectEqualStrings("delete table inet made\n", p.actions[1].input);
    try t.expectEqual(Backend.nft, p.actions[0].backend);
    try t.expectEqualStrings(
        \\flush chain inet hgt mine
        \\flush chain inet hgt new
        \\delete element inet hgt s { 10.0.0.2 }
        \\delete chain inet hgt new
        \\add chain inet hgt mine { type filter hook input priority filter; policy accept; }
        \\add rule inet hgt mine ip saddr @s accept
        \\
    , p.actions[0].input);
    try t.expectEqual(Backend.iptables_nft, p.actions[2].backend);
    try t.expectEqualStrings("*filter\n:INPUT ACCEPT [0:0]\n-F INPUT\n-F HGT\n-X HGT\n-A INPUT -i lo -j ACCEPT\nCOMMIT\n", p.actions[2].input);
    // The nat table iptables-nft created: deleted over netlink.
    try t.expectEqual(Backend.netlink, p.actions[3].backend);
    try t.expectEqualStrings("nat", p.actions[3].table);

    // Live differs from both: a conflict; nothing for it unless --force.
    var live_ipt = try testSnap(a, &.{ .{ "nft.txt", e_nft }, .{ "iptables-nft.txt", "*filter\n:INPUT ACCEPT [0:0]\n:FORWARD DROP [0:0]\n:HGT - [0:0]\n-A INPUT -i lo -j ACCEPT\n-A INPUT -j HGT\n-A INPUT -j DOCKER\n-A HGT -j DROP\nCOMMIT\n*nat\n:PREROUTING ACCEPT [0:0]\nCOMMIT\n" } });
    const its2 = try items(a, changes, &log, &live_ipt, &e);
    var n: usize = 0;
    for (its2) |it| if (it.verdict == .conflict) {
        n += 1;
        try t.expectEqualStrings("chain ip filter INPUT", it.change.key);
    };
    try t.expectEqual(@as(usize, 1), n);
    // --skip-conflicts: the table with the conflict is left whole.
    const p2 = try plan(a, its2, &s, .skip);
    for (p2.actions) |x| try t.expect(x.backend != .iptables_nft);
    for (its2) |it| if (std.mem.startsWith(u8, it.change.key, "chain ip filter HGT")) try t.expect(it.blocked != null);
    const p3 = try plan(a, its2, &s, .force);
    try t.expect(std.mem.indexOf(u8, p3.actions[2].input, "-F INPUT") != null);
    // Already put back: done.
    const its3 = try items(a, changes, &log, &s, &e);
    for (its3) |it| try t.expectEqual(Verdict.done, it.verdict);
    try t.expectEqual(@as(usize, 0), (try plan(a, its3, &s, .stop)).actions.len);
}

test "ip and ipset actions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try testSnap(a, &.{
        .{ "ipset.txt", "create old hash:ip family inet\nadd old 192.0.2.1\n" },
        .{ "link.json", "[{\"ifname\":\"lo\",\"flags\":[\"LOOPBACK\",\"UP\"],\"mtu\":65536,\"link_type\":\"loopback\"}]\n" },
        .{ "addr.json", "[]\n" },
        .{ "route4.json", "[{\"type\":\"blackhole\",\"dst\":\"198.51.100.1\",\"table\":\"4242\",\"flags\":[]}]\n" },
        .{ "rule4.json", "[]\n" },
    });
    const e = try testSnap(a, &.{
        .{ "ipset.txt", "create new hash:ip family inet\nadd new 192.0.2.7\n" },
        .{ "link.json", "[{\"ifname\":\"lo\",\"flags\":[\"LOOPBACK\",\"UP\"],\"mtu\":65536,\"link_type\":\"loopback\"},{\"ifname\":\"hgt0\",\"flags\":[\"BROADCAST\",\"UP\"],\"mtu\":1500,\"link_type\":\"ether\",\"linkinfo\":{\"info_kind\":\"dummy\"}}]\n" },
        .{ "addr.json", "[{\"ifname\":\"hgt0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"192.0.2.10\",\"prefixlen\":24,\"scope\":\"global\"}]}]\n" },
        .{ "route4.json", "[{\"dst\":\"203.0.113.0/24\",\"gateway\":\"192.0.2.1\",\"dev\":\"hgt0\",\"table\":\"4242\",\"flags\":[]}]\n" },
        .{ "rule4.json", "[{\"priority\":4242,\"src\":\"all\",\"table\":\"4242\"}]\n" },
    });
    const changes = try diff.diff(a, &s, &e);
    const log = try testLog(a);
    const its = try items(a, changes, &log, &e, &e);
    const p = try plan(a, its, &s, .stop);
    var lines: std.ArrayList(u8) = .empty;
    for (p.actions) |x| {
        try lines.print(a, "{s}:", .{@tagName(x.backend)});
        for (x.args) |w| try lines.print(a, " {s}", .{w});
        if (x.input.len > 0) try lines.print(a, " <<{s}", .{x.input});
        try lines.append(a, '\n');
    }
    try t.expectEqualStrings(
        \\ipset_before: -exist restore <<create old hash:ip family inet
        \\add old 192.0.2.1
        \\
        \\ipset_after: -exist restore <<destroy new
        \\
        \\ip: -4 rule del priority 4242 lookup 4242
        \\ip: -4 route del 203.0.113.0/24 table 4242 metric 0
        \\ip: addr del 192.0.2.10/24 dev hgt0
        \\ip: link del hgt0
        \\ip: -4 route replace blackhole 198.51.100.1 table 4242 metric 0
        \\
    , lines.items);
}

test "a link not put back keeps its addresses and routes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // eth0 renamed to wan0 in the session: neither can be acted on.
    const s = try testSnap(a, &.{
        .{ "link.json", "[{\"ifname\":\"eth0\",\"flags\":[\"UP\"],\"mtu\":1500,\"link_type\":\"ether\"}]\n" },
        .{ "addr.json", "[{\"ifname\":\"eth0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"10.1.0.5\",\"prefixlen\":24}]}]\n" },
        .{ "route4.json", "[{\"dst\":\"default\",\"gateway\":\"10.1.0.1\",\"dev\":\"eth0\",\"flags\":[]}]\n" },
    });
    const e = try testSnap(a, &.{
        .{ "link.json", "[{\"ifname\":\"wan0\",\"flags\":[\"UP\"],\"mtu\":1500,\"link_type\":\"ether\"}]\n" },
        .{ "addr.json", "[{\"ifname\":\"wan0\",\"addr_info\":[{\"family\":\"inet\",\"local\":\"10.1.0.5\",\"prefixlen\":24}]}]\n" },
        .{ "route4.json", "[{\"dst\":\"default\",\"gateway\":\"10.1.0.1\",\"dev\":\"wan0\",\"flags\":[]}]\n" },
    });
    const changes = try diff.diff(a, &s, &e);
    const log = try testLog(a);
    const its = try items(a, changes, &log, &e, &e);
    const p = try plan(a, its, &s, .stop);
    try t.expectEqual(@as(usize, 0), p.actions.len);
    var n_cannot: usize = 0;
    var blocked: usize = 0;
    for (p.items) |it| {
        if (it.cannot != null) n_cannot += 1;
        if (it.blocked != null) blocked += 1;
    }
    try t.expectEqual(@as(usize, 2), n_cannot);
    // The addresses and routes of both names (the route key is the same:
    // changed, on wan0 now, eth0 before).
    try t.expectEqual(@as(usize, 3), blocked);
    try t.expectEqual(@as(usize, 0), p.todo());
}

test "a removed table comes back whole" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s_nft =
        \\table inet doomed {
        \\    set d {
        \\        type inet_service
        \\        elements = { 22, 80 }
        \\    }
        \\    chain c {
        \\        type filter hook output priority filter; policy accept;
        \\        tcp dport @d accept
        \\    }
        \\}
        \\
    ;
    const s = try testSnap(a, &.{.{ "nft.txt", s_nft }});
    const e = try testSnap(a, &.{.{ "nft.txt", "" }});
    const changes = try diff.diff(a, &s, &e);
    const log = try testLog(a);
    const its = try items(a, changes, &log, &e, &e);
    const p = try plan(a, its, &s, .stop);
    try t.expectEqual(@as(usize, 1), p.actions.len);
    try t.expectEqualStrings(
        \\add table inet doomed
        \\add set inet doomed d { type inet_service; }
        \\add chain inet doomed c { type filter hook output priority filter; policy accept; }
        \\add element inet doomed d { 22 }
        \\add element inet doomed d { 80 }
        \\add rule inet doomed c tcp dport @d accept
        \\
    , p.actions[0].input);
}
