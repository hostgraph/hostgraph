//! Text and JSON views of a transaction: `hostgraph show` (flat list or
//! `--tree`), `--json`, and the `hostgraph list` table. Pure: files (undo
//! blobs, current files) come through `Files`.
//!
//! Everything from the session (paths, argv, lines, labels) is untrusted:
//! control characters, invalid UTF-8, C1 controls and bidi overrides are
//! printed escaped (`\x1b`), so a file name cannot drive the terminal. No line
//! is wider than `Style.width` (columns counted as code points).

const std = @import("std");
const J = @import("jsonread.zig");
const txpkg = @import("../pkg/txpkg.zig");
const Value = J.Value;
const model = @import("model.zig");
const Model = model.Model;
const Change = model.Change;
const diff = @import("diff.zig");
const jw = @import("../events/json.zig");
const pathclass = @import("../pathclass.zig");
const tz = @import("tz.zig");

pub const Style = struct {
    utf8: bool = true,
    width: usize = 80,
    /// --all: everything (steps without changes, hidden classes, files
    /// unchanged now, collapsed groups expanded).
    all: bool = false,
    /// `show`: the header and what is counted, not every path (--files, --all).
    summary: bool = false,
    /// Time zone for local times (start of a session).
    zone: *const tz.Zone = &tz.Zone.utc,

    fn ell(s: Style) []const u8 {
        return if (s.utf8) "…" else "...";
    }
    fn arrow(s: Style) []const u8 {
        return if (s.utf8) "→" else "->";
    }
    fn tee(s: Style) []const u8 {
        return if (s.utf8) "├─ " else "|- ";
    }
    fn last(s: Style) []const u8 {
        return if (s.utf8) "└─ " else "`- ";
    }
    fn bar(s: Style) []const u8 {
        return if (s.utf8) "│  " else "|  ";
    }
    fn rule(s: Style) []const u8 {
        return if (s.utf8) "──" else "--";
    }
};

pub const Blob = union(enum) {
    missing,
    not_regular,
    too_large: u64,
    data: []const u8,
};

pub const Files = struct {
    ctx: *anyopaque,
    /// The file at `path` as it is now (not following a final symlink).
    current: *const fn (ctx: *anyopaque, path: []const u8) Blob,
    /// An undo blob by sha256.
    blob: *const fn (ctx: *anyopaque, sha256: []const u8) Blob,
};

/// Derived status: meta's, except a `running` or `arming` session whose
/// supervisor is gone is `crashed`.
pub fn status(m: *const Model, supervisor_alive: bool) []const u8 {
    if ((std.mem.eql(u8, m.meta.status, "running") or std.mem.eql(u8, m.meta.status, "arming")) and !supervisor_alive) return "crashed";
    return m.meta.status;
}

// ------------------------------------------------------------ text utils

/// Escape untrusted bytes for the terminal.
pub fn safe(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var clean = true;
    for (s) |c| if (c < 0x20 or c >= 0x7f or c == '\\') {
        clean = false;
        break;
    };
    if (clean) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            if (c < 0x20 or c == 0x7f) {
                try out.print(a, "\\x{x:0>2}", .{c});
            } else if (c == '\\') {
                try out.appendSlice(a, "\\\\");
            } else try out.append(a, c);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (len != 0 and i + len <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + len])) |cp| {
                const bad = (cp >= 0x80 and cp <= 0x9f) or (cp >= 0x202a and cp <= 0x202e) or
                    (cp >= 0x2066 and cp <= 0x2069) or cp == 0x200e or cp == 0x200f or cp == 0x061c;
                if (bad) {
                    for (s[i .. i + len]) |b| try out.print(a, "\\x{x:0>2}", .{b});
                } else try out.appendSlice(a, s[i .. i + len]);
                i += len;
                continue;
            } else |_| {}
        }
        try out.print(a, "\\x{x:0>2}", .{c});
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Columns of an already safe (valid UTF-8) string.
pub fn cols(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c & 0xc0 != 0x80) n += 1;
    }
    return n;
}

/// Byte offset where the last `n` columns start.
fn tailStart(s: []const u8, n: usize) usize {
    var seen: usize = 0;
    var i: usize = s.len;
    while (i > 0) {
        i -= 1;
        if (s[i] & 0xc0 != 0x80) {
            seen += 1;
            if (seen == n) return i;
        }
    }
    return 0;
}

/// Byte offset after the first `n` columns.
fn headEnd(s: []const u8, n: usize) usize {
    var seen: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] & 0xc0 != 0x80) {
            if (seen == n) return i;
            seen += 1;
        }
    }
    return s.len;
}

/// Shorten a safe path to `max` columns, keeping its end, cut at a '/'.
pub fn fitPath(a: std.mem.Allocator, s: []const u8, max: usize, st: Style) ![]const u8 {
    if (cols(s) <= max) return s;
    const e = st.ell();
    var pos: usize = 1;
    while (std.mem.findScalarPos(u8, s, pos, '/')) |j| : (pos = j + 1) {
        if (cols(e) + cols(s[j..]) <= max) return std.mem.concat(a, u8, &.{ e, s[j..] });
    }
    if (max <= cols(e)) return e[0..headEnd(e, max)];
    return std.mem.concat(a, u8, &.{ e, s[tailStart(s, max - cols(e))..] });
}

/// Shorten in the middle.
pub fn fitMiddle(a: std.mem.Allocator, s: []const u8, max: usize, st: Style) ![]const u8 {
    if (cols(s) <= max) return s;
    const e = st.ell();
    if (max <= cols(e)) return e[0..headEnd(e, max)];
    const keep = max - cols(e);
    const head = (keep + 1) / 2;
    return std.mem.concat(a, u8, &.{ s[0..headEnd(s, head)], e, s[tailStart(s, keep - head)..] });
}

/// A command line: long path arguments become `…/name`, then the middle is cut.
pub fn fitCommand(a: std.mem.Allocator, s: []const u8, max: usize, st: Style) ![]const u8 {
    if (cols(s) <= max) return s;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ' ');
    var first = true;
    while (it.next()) |w| {
        if (!first) try out.append(a, ' ');
        first = false;
        const slash = std.mem.findScalarLast(u8, w, '/');
        if (slash != null and slash.? + 1 < w.len and cols(w) > 16) {
            try out.appendSlice(a, st.ell());
            try out.appendSlice(a, w[slash.?..]);
        } else try out.appendSlice(a, w);
    }
    return fitMiddle(a, out.items, max, st);
}

/// argv for display: arguments that are empty or contain blanks or quotes
/// are single-quoted, so `postinst configure ''` and `checkpoint 'after mv'`
/// read as they were passed.
fn joinArgv(a: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (argv, 0..) |x, i| {
        if (i > 0) try out.append(a, ' ');
        const plain = x.len > 0 and std.mem.findAny(u8, x, " \t\n'\"") == null;
        if (plain) {
            try out.appendSlice(a, x);
            continue;
        }
        try out.append(a, '\'');
        for (x) |ch| {
            if (ch == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, ch);
        }
        try out.append(a, '\'');
    }
    return out.items;
}

pub fn fmtDuration(buf: []u8, ms: i64) []const u8 {
    const v: u64 = @intCast(@max(ms, 0));
    if (v < 60_000) return std.fmt.bufPrint(buf, "{d}.{d}s", .{ v / 1000, (v % 1000) / 100 }) catch "?";
    const s = v / 1000;
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ s / 60, s % 60 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}h{d:0>2}m", .{ s / 3600, (s % 3600) / 60 }) catch "?";
}

fn fmtSize(buf: []u8, n: u64) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(buf, "{d}B", .{n}) catch "?";
    if (n < 1024 * 1024) return std.fmt.bufPrint(buf, "{d}.{d}K", .{ n / 1024, (n % 1024) * 10 / 1024 }) catch "?";
    if (n < 1024 * 1024 * 1024) return std.fmt.bufPrint(buf, "{d}.{d}M", .{ n >> 20, (n % (1 << 20)) * 10 >> 20 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d}G", .{ n >> 30, (n % (1 << 30)) * 10 >> 30 }) catch "?";
}

// --------------------------------------------------------------- details

pub const Lines = struct { added: usize, removed: usize, approximate: bool };

pub const Detail = struct {
    text: []const u8,
    lines: ?Lines = null,
    original_saved: bool = false,
    /// Opened for writing, but the file is byte for byte the saved original
    /// now (lock files, `touch`). Hidden in --tree unless --all.
    unchanged: bool = false,
    /// The file now differs from what the session left there (its `final`
    /// event): the line counts include changes made after the session.
    changed_since: bool = false,
    /// What the line counts compare with (null: no counts): "session end"
    /// when the file now has the content its `final` event recorded,
    /// "current file" when it differs or there is no `final` hash.
    lines_against: ?[]const u8 = null,
};

const EndMatch = enum { no_final, same, differs };

/// Whether `cur` (the file at `path` now) has the content the session's
/// `final` event recorded for it. `no_final` when there is no such record
/// (older logs, crashed sessions, content not hashed) or `cur` is not
/// readable content.
fn endMatch(m: *const Model, path: []const u8, cur: Blob) EndMatch {
    const want = m.finalSha(path) orelse return .no_final;
    if (cur != .data) return .no_final;
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cur.data, &h, .{});
    const hex = std.fmt.bytesToHex(h, .lower);
    return if (std.mem.eql(u8, &hex, want)) .same else .differs;
}

fn againstText(e: EndMatch) []const u8 {
    return if (e == .same) "session end" else "current file";
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// A sysctl value for a line: whitespace collapsed, quoted if it has
/// several fields, cut at 60 bytes.
fn sysctlShow(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " \t\n");
    var n: usize = 0;
    while (it.next()) |t| : (n += 1) {
        if (n > 0) try out.append(a, ' ');
        try out.appendSlice(a, t);
    }
    var r: []const u8 = out.items;
    if (r.len > 60) r = try std.mem.concat(a, u8, &.{ r[0..57], "..." });
    r = try safe(a, r);
    return if (n != 1) try std.fmt.allocPrint(a, "\"{s}\"", .{r}) else r;
}

fn blobSize(b: Blob) ?u64 {
    return switch (b) {
        .data => |d| d.len,
        .too_large => |n| n,
        else => null,
    };
}

fn fateText(a: std.mem.Allocator, path: []const u8, f: model.Fate) ![]const u8 {
    return switch (f.kind) {
        .removed => std.fmt.allocPrint(a, "removed in step {d}", .{f.step}),
        .renamed => blk: {
            const to = f.to orelse "?";
            const shown = if (sameDir(path, to)) base(to) else to;
            break :blk std.fmt.allocPrint(a, "renamed to {s} in step {d}", .{ try safe(a, shown), f.step });
        },
        .changed_again => std.fmt.allocPrint(a, "changed again in step {d}", .{f.step}),
    };
}

/// What happened to one path, as a short phrase. `fate`: what later steps
/// did to it (step scope only); when they removed or renamed it, the file
/// there now is not this step's result, so no line counts.
pub fn detail(m: *const Model, a: std.mem.Allocator, c: Change, files: Files, st: Style, fate: ?model.Fate) !Detail {
    var parts: std.ArrayList([]const u8) = .empty;
    var d = Detail{ .text = "" };
    const orig = m.original(c.path);
    const before: ?Value = if (orig) |o| (if (o.before.isObject()) o.before else null) else null;
    const record_only = if (orig) |o| o.record_only else false;
    d.original_saved = model.originalSaved(m, c);
    const final_path = c.to orelse c.path;
    const gone_later = if (fate) |f| f.kind != .changed_again else false;
    var sb: [32]u8 = undefined;
    var sb2: [32]u8 = undefined;
    if (c.sysctl_key) |k| {
        // A kernel parameter: key and values (the value the session left
        // is in its `final` event; none in a step's scope that is not the
        // last to set it, or for a crashed session).
        const was = if (c.sysctl_before) |v| try sysctlShow(a, v) else "?";
        const now: ?[]const u8 = if (fate != null) null else c.sysctl_end;
        if (c.sysctl_before) |v| if (now) |n| {
            d.unchanged = std.mem.eql(u8, v, n);
        };
        if (now) |v|
            try parts.append(a, try std.fmt.allocPrint(a, "sysctl {s}: {s} {s} {s}", .{ try safe(a, k), was, st.arrow(), try sysctlShow(a, v) }))
        else
            try parts.append(a, try std.fmt.allocPrint(a, "sysctl {s}, was {s}", .{ try safe(a, k), was }));
    } else switch (c.kind) {
        .denied => try parts.append(a, try std.fmt.allocPrint(a, "denied ({s})", .{try safe(a, c.denied_reason orelse "?")})),
        .removed => {
            const k = if (before) |b| Value.str(b.get("kind")) orelse "file" else "file";
            try parts.append(a, if (std.mem.eql(u8, k, "dir")) "removed dir" else "removed");
        },
        .created => {
            const by = c.created_by orelse .create;
            switch (by) {
                .mkdir => try parts.append(a, "new dir"),
                .symlink => {
                    const target = if (c.created_raw) |r| Value.str(r.get("target")) orelse "?" else "?";
                    try parts.append(a, try std.fmt.allocPrint(a, "new symlink {s} {s}", .{ st.arrow(), try safe(a, target) }));
                },
                .link => try parts.append(a, "new hard link"),
                else => {
                    const node = if (c.created_raw) |r| Value.str(r.get("node")) else null;
                    if (node) |n| {
                        try parts.append(a, try std.fmt.allocPrint(a, "new {s}", .{try safe(a, n)}));
                    } else if (gone_later) {
                        try parts.append(a, "new");
                    } else switch (files.current(files.ctx, final_path)) {
                        .data => |data| {
                            const em = endMatch(m, final_path, .{ .data = data });
                            d.changed_since = em == .differs;
                            if (diff.isText(data)) {
                                d.lines_against = againstText(em);
                                const n = diff.lineCount(data);
                                try parts.append(a, try std.fmt.allocPrint(a, "new, {d} line{s}", .{ n, plural(n) }));
                            } else try parts.append(a, try std.fmt.allocPrint(a, "new, {s}", .{fmtSize(&sb, data.len)}));
                        },
                        .too_large => |n| try parts.append(a, try std.fmt.allocPrint(a, "new, {s}", .{fmtSize(&sb, n)})),
                        .missing => try parts.append(a, "new (missing now)"),
                        .not_regular => try parts.append(a, "new"),
                    }
                },
            }
        },
        .changed, .renamed => {
            if (c.kind == .renamed) try parts.append(a, if (m.isRollback()) "moved back" else "renamed");
            const kind = if (before) |b| Value.str(b.get("kind")) orelse "" else "";
            const sha = if (before) |b| Value.str(b.get("sha256")) else null;
            if (gone_later) {
                if (c.content and c.kind == .changed) try parts.append(a, "changed");
            } else if (c.content and std.mem.eql(u8, kind, "file")) {
                const cur = files.current(files.ctx, final_path);
                const em = endMatch(m, final_path, cur);
                d.changed_since = em == .differs;
                const old: Blob = if (sha) |h| files.blob(files.ctx, h) else .missing;
                const only_content = c.mode_to == null and c.uid_to == null and c.gid_to == null and !c.xattr;
                if (c.kind == .changed and only_content and cur == .data and old == .data and std.mem.eql(u8, cur.data, old.data)) {
                    d.unchanged = true;
                    try parts.append(a, "unchanged now");
                } else if (cur == .data and old == .data and diff.isText(cur.data) and diff.isText(old.data)) {
                    const cnt = try diff.count(a, old.data, cur.data, 4096);
                    d.lines = .{ .added = cnt.added, .removed = cnt.removed, .approximate = cnt.approximate };
                    d.lines_against = againstText(em);
                    const approx = if (cnt.approximate) " (approx.)" else "";
                    if (cnt.added == 0 and cnt.removed == 0) {
                        if (c.kind == .changed) try parts.append(a, "same lines");
                    } else if (cnt.added == cnt.removed) {
                        try parts.append(a, try std.fmt.allocPrint(a, "~{d} line{s}{s}", .{ cnt.added, plural(cnt.added), approx }));
                    } else {
                        try parts.append(a, try std.fmt.allocPrint(a, "+{d} -{d} lines{s}", .{ cnt.added, cnt.removed, approx }));
                    }
                } else if (record_only and blobSize(cur) != null) {
                    // A record-only class: its content was not copied.
                    if (if (before) |b| Value.int(b.get("size")) else null) |from| {
                        try parts.append(a, try std.fmt.allocPrint(a, "changed, {s} {s} {s} (content not copied)", .{ fmtSize(&sb, @intCast(from)), st.arrow(), fmtSize(&sb2, blobSize(cur).?) }));
                    } else try parts.append(a, "changed (content not copied)");
                } else if (cur == .missing) {
                    try parts.append(a, "changed (missing now)");
                } else if (blobSize(old) != null and blobSize(cur) != null) {
                    try parts.append(a, try std.fmt.allocPrint(a, "binary, {s} {s} {s}", .{ fmtSize(&sb, blobSize(old).?), st.arrow(), fmtSize(&sb2, blobSize(cur).?) }));
                } else if (c.kind == .changed) try parts.append(a, "changed");
            } else if (c.content and c.kind == .changed) try parts.append(a, "changed");
            if (c.mode_to) |md| {
                const from = if (before) |b| Value.int(b.get("mode")) else null;
                if (from) |f| {
                    if (f != md) try parts.append(a, try std.fmt.allocPrint(a, "mode {o:0>3} {s} {o:0>3}", .{ @as(u64, @intCast(f)), st.arrow(), @as(u64, @intCast(md)) }));
                } else try parts.append(a, try std.fmt.allocPrint(a, "mode {s} {o:0>3}", .{ st.arrow(), @as(u64, @intCast(md)) }));
            }
            if (c.uid_to != null or c.gid_to != null) {
                const fu = if (before) |b| Value.int(b.get("uid")) else null;
                const fg = if (before) |b| Value.int(b.get("gid")) else null;
                const tu = c.uid_to orelse fu orelse -1;
                const tg = c.gid_to orelse fg orelse -1;
                if (fu != tu or fg != tg)
                    try parts.append(a, try std.fmt.allocPrint(a, "owner {d}:{d} {s} {d}:{d}", .{ fu orelse -1, fg orelse -1, st.arrow(), tu, tg }));
            }
            if (c.xattr) try parts.append(a, "attributes");
            if (parts.items.len == 0) try parts.append(a, "touched");
        },
    }
    if (d.changed_since) try parts.append(a, "edited later");
    if (c.uncaptured) |r| try parts.append(a, try std.fmt.allocPrint(a, "original not saved: {s}", .{try safe(a, r)}));
    d.text = try std.mem.join(a, ", ", parts.items);
    if (fate) |f| d.text = try std.mem.concat(a, u8, &.{ d.text, "; ", try fateText(a, final_path, f) });
    return d;
}

// ---------------------------------------------------- classes and noise

/// A change with what `show` says about it.
pub const Shown = struct {
    c: Change,
    d: Detail,
    class: pathclass.Class,
    fate: ?model.Fate = null,
};

/// What the default view leaves out, for the footer. Each path counts once.
const Hidden = struct {
    /// path -> class, or UNCHANGED
    paths: std.StringArrayHashMapUnmanaged(u8) = .empty,
    steps: usize = 0,
    const UNCHANGED: u8 = 255;
    /// A kernel parameter written with the value it had.
    const SAME_VALUE: u8 = 254;

    fn add(h: *Hidden, a: std.mem.Allocator, path: []const u8, why: u8) !void {
        const g = try h.paths.getOrPut(a, path);
        if (!g.found_existing) g.value_ptr.* = why;
    }

    /// "(hidden: 3 steps without changes, 4 runtime, 2 unchanged now; --all
    /// shows them)", wrapped to the width.
    fn footer(h: *const Hidden, o: *Out) !void {
        const a = o.a;
        var parts: std.ArrayList([]const u8) = .empty;
        if (h.steps > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} step{s} without changes", .{ h.steps, plural(h.steps) }));
        var counts: [256]usize = @splat(0);
        for (h.paths.values()) |w| counts[w] += 1;
        for (std.enums.values(pathclass.Class)) |c| {
            const n = counts[@intFromEnum(c)];
            if (n > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} {s}", .{ n, c.name() }));
        }
        if (counts[UNCHANGED] > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} unchanged now", .{counts[UNCHANGED]}));
        if (counts[SAME_VALUE] > 0) try parts.append(a, try std.fmt.allocPrint(a, same_value, .{ counts[SAME_VALUE], plural(counts[SAME_VALUE]), if (counts[SAME_VALUE] == 1) "its" else "their" }));
        if (parts.items.len > 0) try o.wrap("(hidden: ", " ", parts.items, "; --all shows them)");
    }
};

/// Detail, class and fate of each change; drops what the default view
/// hides (classes shown only with --all, files unchanged now). `step`: the
/// step the changes belong to (null: whole session).
fn prepare(m: *const Model, a: std.mem.Allocator, cs: []const Change, files: Files, st: Style, step: ?u32, hidden: *Hidden) ![]Shown {
    var out: std.ArrayList(Shown) = .empty;
    for (cs) |c| {
        const final_path = c.to orelse c.path;
        // A denial changed nothing: listed with the system paths, untagged
        // (denials are beneath the state dir or Hostgraph's own directory).
        const class: pathclass.Class = if (c.kind == .denied) .system else pathclass.classify(final_path);
        const fate: ?model.Fate = if (step) |s| (if (c.kind == .removed or c.kind == .denied) null else model.fateAfter(m, final_path, c.last_seq, s)) else null;
        var d = try detail(m, a, c, files, st, fate);
        // A step's keys are listed: another step may have set one first.
        if (step != null and c.sysctl_key != null) d.unchanged = false;
        if (!st.all) {
            if (pathclass.policy(class).show == .hidden) {
                try hidden.add(a, final_path, @intFromEnum(class));
                continue;
            }
            if (d.unchanged) {
                try hidden.add(a, final_path, if (c.sysctl_key != null) Hidden.SAME_VALUE else Hidden.UNCHANGED);
                continue;
            }
        }
        try out.append(a, .{ .c = c, .d = d, .class = class, .fate = fate });
    }
    return out.items;
}

/// The width of a row's label.
const col9 = "         ";
const same_value = "{d} key{s} written with {s} current value";

const Group = struct {
    n: usize,
    dir: []const u8,
    created: usize = 0,
    changed: usize = 0,
    removed: usize = 0,
    class: pathclass.Class,
};

const Entry = union(enum) {
    one: Shown,
    group: Group,
};

fn makeGroup(members: []const Shown, class: pathclass.Class) Group {
    var g = Group{ .n = members.len, .dir = dirname(members[0].c.path), .class = class };
    for (members) |s| {
        while (!within(s.c.path, g.dir)) g.dir = dirname(g.dir);
        if (s.c.to) |to| while (!within(to, g.dir)) {
            g.dir = dirname(g.dir);
        };
        switch (s.c.kind) {
            .created => g.created += 1,
            .removed => g.removed += 1,
            else => g.changed += 1,
        }
    }
    return g;
}

/// Tree order (first touch). Collapsed classes (dpkg-db, log) become one
/// entry when there is more than one path; otherwise more than 5 changes
/// under one top-level directory become one entry. --all: one per path.
fn arrangeTree(a: std.mem.Allocator, shown: []const Shown, st: Style) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    if (st.all) {
        for (shown) |s| try out.append(a, .{ .one = s });
        return out.items;
    }
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Shown)) = .empty;
    var order: std.ArrayList(?[]const u8) = .empty; // null: a single change kept in place
    var singles: std.ArrayList(Shown) = .empty;
    for (shown) |s| {
        const key: ?[]const u8 = if (pathclass.policy(s.class).show == .collapsed)
            try std.mem.concat(a, u8, &.{ "class:", s.class.name() })
        else if (topDir(s.c.path)) |t|
            try std.mem.concat(a, u8, &.{ s.class.name(), ":", t })
        else
            null;
        if (key) |k| {
            const g = try groups.getOrPut(a, k);
            if (!g.found_existing) {
                g.value_ptr.* = .empty;
                try order.append(a, k);
            }
            try g.value_ptr.append(a, s);
        } else {
            try singles.append(a, s);
            try order.append(a, null);
        }
    }
    var si: usize = 0;
    for (order.items) |k| {
        if (k == null) {
            try out.append(a, .{ .one = singles.items[si] });
            si += 1;
            continue;
        }
        const members = groups.get(k.?).?.items;
        const class = members[0].class;
        const limit: usize = if (pathclass.policy(class).show == .collapsed) 1 else 5;
        if (members.len <= limit) {
            for (members) |s| try out.append(a, .{ .one = s });
        } else try out.append(a, .{ .group = makeGroup(members, class) });
    }
    return out.items;
}

fn topDir(p: []const u8) ?[]const u8 {
    if (p.len < 2 or p[0] != '/') return null;
    const j = std.mem.findScalarPos(u8, p, 1, '/') orelse return null;
    return p[0..j];
}

fn dirname(p: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, p, '/') orelse return "/";
    return if (i == 0) "/" else p[0..i];
}

fn within(p: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return true;
    return std.mem.startsWith(u8, p, dir) and p.len > dir.len and p[dir.len] == '/';
}

fn base(p: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, p, '/')) |i| p[i + 1 ..] else p;
}

fn sameDir(x: []const u8, y: []const u8) bool {
    const i = std.mem.findScalarLast(u8, x, '/') orelse return false;
    const j = std.mem.findScalarLast(u8, y, '/') orelse return false;
    return std.mem.eql(u8, x[0..i], y[0..j]);
}

/// " [log]", " [app-data: never restored]", "" for system.
fn classTag(class: pathclass.Class) []const u8 {
    return switch (class) {
        .system => "",
        .app_data => " [app-data: never restored]",
        .dpkg_db => " [dpkg-db]",
        .log => " [log]",
        .runtime => " [runtime]",
        .run_config => " [run-config]",
        .shell_history => " [shell-history]",
        .cache => " [cache]",
        .hostgraph => " [hostgraph: never restored]",
    };
}

// ---------------------------------------------------------------- output

const Out = struct {
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    st: Style,

    /// One line, cut at the width as a last resort.
    fn line(o: *Out, parts: []const []const u8) !void {
        var total: usize = 0;
        for (parts) |p| {
            const c = cols(p);
            if (total + c <= o.st.width) {
                try o.buf.appendSlice(o.a, p);
                total += c;
            } else {
                try o.buf.appendSlice(o.a, p[0..headEnd(p, o.st.width - total)]);
                break;
            }
        }
        try o.buf.append(o.a, '\n');
    }

    /// `head`, then `parts` with commas and `end` after the last, wrapped to
    /// the width; further lines begin with `indent`.
    fn wrap(o: *Out, head: []const u8, indent: []const u8, parts: []const []const u8, end: []const u8) !void {
        var l: std.ArrayList(u8) = .empty;
        try l.appendSlice(o.a, head);
        for (parts, 0..) |p, i| {
            const sep = if (i + 1 == parts.len) end else ",";
            if (i > 0 and cols(l.items) + 1 + cols(p) + cols(sep) > o.st.width) {
                try o.line(&.{l.items});
                l = .empty;
                try l.appendSlice(o.a, indent);
            } else if (i > 0) try l.append(o.a, ' ');
            const at = if (i == 0) cols(l.items) else cols(indent);
            try l.appendSlice(o.a, try fitMiddle(o.a, p, o.st.width -| (at + cols(sep)), o.st));
            try l.appendSlice(o.a, sep);
        }
        try o.line(&.{l.items});
    }

    /// A row of the summary: at most `max` parts (--all: every one), the rest
    /// counted, with the option that lists them.
    fn row(o: *Out, label: []const u8, parts: []const []const u8, max: usize, option: []const u8) !void {
        if (parts.len == 0) return;
        if (o.st.all or parts.len <= max) return o.wrap(label, col9, parts, "");
        const more = try std.fmt.allocPrint(o.a, "+{d} more ({s})", .{ parts.len - max, option });
        try o.wrap(label, col9, try std.mem.concat(o.a, []const u8, &.{ parts[0..max], &.{more} }), "");
    }

    fn pad(o: *Out, left: []const u8, right: []const u8) !void {
        const lc = cols(left);
        const rc = cols(right);
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(o.a, left);
        var n = if (lc + rc + 2 <= o.st.width) o.st.width - lc - rc else 2;
        while (n > 0) : (n -= 1) try buf.append(o.a, ' ');
        try buf.appendSlice(o.a, right);
        try o.line(&.{buf.items});
    }
};

/// `path  detail[tag]`, shortening the path (or both) to fit after `prefix`.
fn changeLine(o: *Out, prefix: []const u8, s: Shown, tag: []const u8) !void {
    const a = o.a;
    const c = s.c;
    const w = o.st.width -| (cols(prefix) + cols(tag));
    var dt = s.d.text;
    if (cols(dt) > w / 2) dt = try fitMiddle(a, dt, w / 2, o.st);
    const avail = w -| (cols(dt) + 2);
    var p: []const u8 = undefined;
    if (c.to) |t| {
        const sp = try safe(a, c.path);
        const tp = try safe(a, t);
        const arrow = o.st.arrow();
        const half = (avail -| (cols(arrow) + 2)) / 2;
        // a → b in the same directory: the full source, the new name only.
        if (sameDir(c.path, t) and cols(sp) + cols(arrow) + 2 + cols(base(tp)) <= avail) {
            p = try std.mem.concat(a, u8, &.{ sp, " ", arrow, " ", base(tp) });
        } else if (cols(sp) + cols(tp) + cols(arrow) + 2 <= avail) {
            p = try std.mem.concat(a, u8, &.{ sp, " ", arrow, " ", tp });
        } else {
            p = try std.mem.concat(a, u8, &.{ try fitPath(a, sp, half, o.st), " ", arrow, " ", try fitPath(a, tp, avail -| (half + cols(arrow) + 2), o.st) });
        }
    } else p = try fitPath(a, try safe(a, c.path), avail, o.st);
    try o.line(&.{ prefix, p, "  ", dt, tag });
}

fn groupLine(o: *Out, prefix: []const u8, g: Group, tag: []const u8) !void {
    const a = o.a;
    var parts: std.ArrayList([]const u8) = .empty;
    if (g.created > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} new", .{g.created}));
    if (g.changed > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} changed", .{g.changed}));
    if (g.removed > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} removed", .{g.removed}));
    const head = try std.fmt.allocPrint(a, "{d} files in ", .{g.n});
    const tail = try std.fmt.allocPrint(a, "  ({s}){s}", .{ try std.mem.join(a, ", ", parts.items), tag });
    const avail = o.st.width -| (cols(prefix) + cols(head) + cols(tail));
    try o.line(&.{ prefix, head, try fitPath(a, try safe(a, g.dir), avail, o.st), tail });
}

fn entryLine(o: *Out, prefix: []const u8, e: Entry) !void {
    switch (e) {
        .one => |s| try changeLine(o, prefix, s, classTag(s.class)),
        .group => |g| try groupLine(o, prefix, g, classTag(g.class)),
    }
}

// ------------------------------------------------------------- the header

/// "alice" for a plain login; "login alice, sudo from alice, as root" when
/// they differ. null for transactions recorded before meta had `user`.
fn userText(a: std.mem.Allocator, raw: Value) !?[]const u8 {
    const u = raw.get("user") orelse return null;
    const name = if (Value.str(u.get("name"))) |n| try safe(a, n) else try std.fmt.allocPrint(a, "uid {d}", .{Value.int(u.get("uid")) orelse -1});
    const login: ?[]const u8 = if (Value.str(u.get("login_name"))) |n| try safe(a, n) else if (Value.int(u.get("login_uid"))) |l| try std.fmt.allocPrint(a, "uid {d}", .{l}) else null;
    const sudo: ?[]const u8 = if (Value.str(u.get("sudo_user"))) |s| try safe(a, s) else null;
    if (sudo == null and (login == null or std.mem.eql(u8, login.?, name))) return name;
    var parts: std.ArrayList([]const u8) = .empty;
    if (login) |l| try parts.append(a, try std.fmt.allocPrint(a, "login {s}", .{l}));
    if (sudo) |s| try parts.append(a, try std.fmt.allocPrint(a, "sudo from {s}", .{s}));
    try parts.append(a, try std.fmt.allocPrint(a, "as {s}", .{name}));
    return try std.mem.join(a, ", ", parts.items);
}

/// The person behind a session, for `list`: login user, else sudo user, else
/// the effective user.
pub fn listUser(a: std.mem.Allocator, raw: Value) ![]const u8 {
    const u = raw.get("user") orelse return "?";
    if (Value.str(u.get("login_name"))) |n| return safe(a, n);
    if (Value.int(u.get("login_uid"))) |l| return std.fmt.allocPrint(a, "{d}", .{l});
    if (Value.str(u.get("sudo_user"))) |s| return safe(a, s);
    if (Value.str(u.get("name"))) |n| return safe(a, n);
    return std.fmt.allocPrint(a, "{d}", .{Value.int(u.get("uid")) orelse -1});
}

fn localTime(a: std.mem.Allocator, ts: []const u8, st: Style, seconds: bool) ![]const u8 {
    const ms = model.parseTsMs(ts) orelse return safe(a, ts);
    var b: [64]u8 = undefined;
    return a.dupe(u8, tz.format(&b, st.zone, @divFloor(ms, 1000), seconds));
}

fn headerLines(o: *Out, m: *const Model, stat: []const u8, all_changes: []const Change, steps_with_changes: usize) !void {
    const a = o.a;
    const mt = &m.meta;
    var desc: std.ArrayList(u8) = .empty;
    try desc.print(a, "{s}, {s}", .{ try safe(a, mt.kind), try safe(a, stat) });
    if (mt.end_reason) |r| try desc.print(a, " ({s})", .{try safe(a, r)});
    if (mt.finished_by) |b| try desc.print(a, " by {s}", .{try safe(a, b)});
    if (mt.exit_code) |c| try desc.print(a, ", status {d}", .{c});
    try o.line(&.{ "session  ", try safe(a, mt.txid), "  ", desc.items });
    if (try userText(a, mt.raw)) |u| try o.line(&.{ "user     ", try fitMiddle(a, u, o.st.width - 9, o.st) });
    try o.line(&.{ "host     ", try fitMiddle(a, try std.fmt.allocPrint(a, "{s}, {s}, kernel {s}", .{ try safe(a, mt.hostname), try safe(a, mt.os), try safe(a, mt.kernel) }), o.st.width - 9, o.st) });
    var cmd = try safe(a, try joinArgv(a, mt.command));
    cmd = try fitCommand(a, cmd, o.st.width - 9, o.st);
    try o.line(&.{ "command  ", cmd });
    if (mt.start) |s| {
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(a, try localTime(a, s, o.st, true));
        var db: [32]u8 = undefined;
        const sm = model.parseTsMs(s);
        const em = if (mt.end) |e| model.parseTsMs(e) else null;
        if (sm != null and em != null) {
            try t.print(a, ", ran {s}", .{fmtDuration(&db, em.? - sm.?)});
        } else if (std.mem.eql(u8, stat, "running")) try t.appendSlice(a, ", still running");
        try o.line(&.{ "started  ", t.items });
    }
    const saved = model.originalsSaved(m, all_changes);
    var uncaptured: usize = 0;
    for (all_changes) |c| uncaptured += @intFromBool(c.uncaptured != null);
    var ch: std.ArrayList(u8) = .empty;
    if (m.isRollback()) {
        const n = m.actions();
        try ch.print(a, "{d} path{s} by {d} action{s}, {d} state{s} saved first", .{ all_changes.len, plural(all_changes.len), n, plural(n), saved, plural(saved) });
    } else try ch.print(a, "{d} path{s} in {d} step{s}, {d} original{s} saved", .{ all_changes.len, plural(all_changes.len), steps_with_changes, plural(steps_with_changes), saved, plural(saved) });
    if (uncaptured > 0) try ch.print(a, ", {d} not saved{s}", .{ uncaptured, if (o.st.summary) " (--files)" else "" });
    if (m.checkpoints.len > 0) try ch.print(a, ", {d} checkpoint{s}", .{ m.checkpoints.len, plural(m.checkpoints.len) });
    try o.line(&.{ "changes  ", ch.items });
    if (m.net.len > 0) {
        var mine: usize = 0;
        for (m.net) |c| {
            if (!c.external()) mine += 1;
        }
        const ext = m.net.len - mine;
        try o.line(&.{ "network  ", try std.fmt.allocPrint(a, "{d} object{s} changed by the session{s}", .{ mine, plural(mine), if (ext > 0) try std.fmt.allocPrint(a, ", {d} outside it{s}", .{ ext, if (o.st.summary) " (--files)" else "" }) else "" }) });
    }
    if (mt.raw.get("packages")) |pk| {
        const pc = try txpkg.readChanges(a, pk);
        const max = if (o.st.all) pc.len else 3;
        if (pc.len > 0 and !o.st.summary and !o.st.all) {
            try o.line(&.{ "packages ", try fitMiddle(a, try safe(a, try txpkg.summary(a, pc, max)), o.st.width - 9, o.st) });
        } else if (pc.len > 0) {
            var it = std.mem.splitSequence(u8, try safe(a, try txpkg.summary(a, pc, max)), ", ");
            var parts: std.ArrayList([]const u8) = .empty;
            while (it.next()) |x| try parts.append(a, x);
            try o.wrap("packages ", col9, parts.items, if (o.st.summary and pc.len > max) " (--all)" else "");
        }
    }
    // A rollback's package files put back from kept .debs (D24).
    if (mt.raw.get("from_package")) |fp| if (fp.isArray() and fp.array.len > 0) {
        const first = Value.str(fp.array[0].get("path")) orelse "?";
        const more = if (fp.array.len > 1) try std.fmt.allocPrint(a, ", +{d}", .{fp.array.len - 1}) else "";
        try o.line(&.{ "from .deb", " ", try fitMiddle(a, try std.fmt.allocPrint(a, "{s}{s}: restored from the package archive (the original's content was not recorded)", .{ try safe(a, first), more }), o.st.width - 10, o.st) });
    };
    // A rollback's files that had several names, not all one file now.
    if (mt.raw.get("links")) |lk| if (lk.isArray() and lk.array.len > 0) {
        const n0 = lk.array[0];
        const first = if (n0.get("names")) |ns| (if (ns.isArray() and ns.array.len > 0) Value.str(ns.array[0]) orelse "?" else "?") else "?";
        const more = if (lk.array.len > 1) try std.fmt.allocPrint(a, ", +{d}", .{lk.array.len - 1}) else "";
        const nb = Value.int(n0.get("nlink_before")) orelse 0;
        const nn = Value.int(n0.get("nlink_now")) orelse 0;
        try o.line(&.{ "links    ", try fitMiddle(a, try std.fmt.allocPrint(a, "{s}{s}: {d} names before the session, {d} now (content and metadata back)", .{ try safe(a, first), more, nb, nn }), o.st.width - 9, o.st) });
    };
    if (o.st.summary) {} else if (m.finals.count() > 0) {
        try o.line(&.{"lines    counted against the files now (edited later: changed after the session)"});
    } else try o.line(&.{"lines    counted against the files as they are now"});
    if (m.partial_tail) try o.line(&.{"log      last line incomplete (still being written, or the supervisor died)"});
    if (m.bad_lines > 0) try o.line(&.{ "log      ", try std.fmt.allocPrint(a, "{d} unreadable line{s} skipped", .{ m.bad_lines, plural(m.bad_lines) }) });
}

// ----------------------------------------------------------------- show

fn symbol(c: Change) []const u8 {
    if (c.uncaptured != null) return "!";
    return switch (c.kind) {
        .created => "+",
        .changed => "M",
        .removed => "-",
        .renamed => "R",
        .denied => "x",
    };
}

/// Steps that have changes.
fn stepCounts(m: *const Model, a: std.mem.Allocator) !usize {
    var n: usize = 0;
    for (m.steps) |*s| {
        const cs = try model.changes(m, a, s.events.items);
        const net = for (m.net) |c| {
            if (!c.external() and c.inStep(s.n)) break true;
        } else false;
        if (cs.len > 0 or net) n += 1;
    }
    return n;
}

const class_order = [_]pathclass.Class{ .system, .run_config, .app_data, .dpkg_db, .log, .runtime, .shell_history, .cache, .hostgraph };

comptime {
    // `show` lists classes in this order: a class missing here would be
    // left out of its output.
    const info = @typeInfo(pathclass.Class).@"enum";
    for (info.field_names, info.field_values) |n, v| {
        if (std.mem.findScalar(pathclass.Class, &class_order, @enumFromInt(v)) == null)
            @compileError("class_order lacks " ++ n);
    }
}

/// What the summary says that is not in the log's changes (cmd/view.zig).
pub const More = struct {
    units: []const []const u8 = &.{},
    /// Units that changed during the session, which did not name them.
    other_units: []const []const u8 = &.{},
    not_covered: []const []const u8 = &.{},
    /// Lines the caller prints after it.
    after: usize = 0,
};

/// The summary leaves a line of a 24-row terminal for the prompt (D22).
const summary_rows = 23;

/// The summary's rows after the header. THE INVARIANT: what a decision needs
/// and is not listed here is counted here, with the option that lists it.
fn summaryRows(o: *Out, m: *const Model, all: []const Change, more: More) !void {
    const a = o.a;
    try o.row("units    ", more.units, 6, "--all");
    if (o.st.all) try o.row("         ", more.other_units, 0, "") else if (more.other_units.len > 0)
        try o.line(&.{ if (more.units.len > 0) "         " else "units    ", try std.fmt.allocPrint(a, "{d} other{s} changed, the session did not name {s} (--all)", .{ more.other_units.len, plural(more.other_units.len), if (more.other_units.len == 1) "it" else "them" }) });
    var keys: std.ArrayList([]const u8) = .empty;
    var same: usize = 0;
    for (all) |c| if (c.sysctl_key) |k| {
        const was = if (c.sysctl_before) |v| try sysctlShow(a, v) else "?";
        if (c.sysctl_before != null and c.sysctl_end != null and std.mem.eql(u8, c.sysctl_before.?, c.sysctl_end.?)) {
            same += 1;
        } else try keys.append(a, try std.fmt.allocPrint(a, "{s} {s} {s} {s}", .{ try safe(a, k), was, o.st.arrow(), if (c.sysctl_end) |v| try sysctlShow(a, v) else "?" }));
    };
    try o.row("sysctl   ", keys.items, 6, "--files");
    if (same > 0) try o.line(&.{ if (keys.items.len > 0) "         " else "sysctl   ", try std.fmt.allocPrint(a, same_value ++ " (--all)", .{ same, plural(same), if (same == 1) "its" else "their" }) });
    // Network objects: the header has their counts.
    var mine: std.ArrayList(model.NetChange) = .empty;
    for (m.net) |c| if (!c.external()) try mine.append(a, c);
    const net = try netLines(a, mine.items, o.st);
    const nmax = if (o.st.all) net.len else @min(net.len, 3);
    for (net[0..nmax]) |l| try o.line(&.{ "         ", try fitMiddle(a, l, o.st.width -| 9, o.st) });
    if (net.len > nmax) try o.line(&.{ "         ", try std.fmt.allocPrint(a, "+{d} more (--files)", .{net.len - nmax}) });
    try o.row("not covered by a rollback: ", more.not_covered, 3, "--all");
    if (m.outside.len > 0) try o.line(&.{ "outside  ", try std.fmt.allocPrint(a, "{d} path{s} changed outside the session, a rollback leaves {s} (--files)", .{ m.outside.len, plural(m.outside.len), if (m.outside.len == 1) "it" else "them" }) });
}

/// The paths of the summary: at most 10, fewer if the rows do not suffice,
/// never under 3: those a rollback cannot put back first, then what no other
/// row explains, then what dpkg left (the row "packages"), each with the paths
/// that existed before first; and the count of every class by top directory.
fn summaryPaths(out: *Out, m: *const Model, all: []const Change, shown: []const Shown, after: usize) !void {
    const a = out.a;
    var counts = Out{ .a = a, .st = out.st };
    const o = &counts;
    const Listed = struct { rank: u8, s: Shown };
    var first: std.ArrayList(Listed) = .empty;
    for (shown) |s| if (s.c.sysctl_key == null and (s.class == .system or s.c.uncaptured != null)) {
        const new = @intFromBool(s.c.kind == .created);
        try first.append(a, .{ .s = s, .rank = if (s.c.uncaptured != null) 0 else if (underDpkg(m, s.c.last_seq)) 3 + @as(u8, new) else 1 + @as(u8, new) });
    };
    std.mem.sort(Listed, first.items, {}, struct {
        fn lt(_: void, x: Listed, y: Listed) bool {
            return if (x.rank != y.rank) x.rank < y.rank else std.mem.order(u8, x.s.c.path, y.s.c.path) == .lt;
        }
    }.lt);
    var others: std.ArrayList([]const u8) = .empty;
    for (class_order) |class| {
        var dirs: std.StringArrayHashMapUnmanaged(usize) = .empty;
        var n: usize = 0;
        var new: usize = 0;
        for (all) |c| {
            const p = c.to orelse c.path;
            if (c.sysctl_key != null or pathclass.classify(p) != class) continue;
            n += 1;
            new += @intFromBool(c.kind == .created);
            const dir = if (class == .app_data) pathclass.appDataDir(p) else topDir(p) orelse "/";
            (try dirs.getOrPutValue(a, dir, 0)).value_ptr.* += 1;
        }
        if (n == 0) continue;
        var by: std.ArrayList([]const u8) = .empty;
        for (dirs.keys(), dirs.values()) |d, k| try by.append(a, try std.fmt.allocPrint(a, "{d} in {s}", .{ k, try safe(a, d) }));
        switch (class) {
            .system => try o.wrap(try std.fmt.allocPrint(a, "files    {d} new, {d} changed: ", .{ new, n - new }), col9, by.items, ""),
            .app_data => try o.wrap("app data ", col9, by.items, ", never restored"),
            else => try others.append(a, if (by.items.len == 1) try std.fmt.allocPrint(a, "{s} {s}", .{ class.name(), by.items[0] }) else try std.fmt.allocPrint(a, "{s} {d} ({s})", .{ class.name(), n, try std.mem.join(a, "; ", by.items) })),
        }
    }
    if (others.items.len > 0) try o.wrap("others   ", col9, others.items, "");
    const id = m.meta.txid;
    try o.line(&.{ "hostgraph show ", try safe(a, if (std.mem.findScalarLast(u8, id, '-')) |i| id[i + 1 ..] else id), " --files: every path, --tree: by command, --all: all" });
    const used = std.mem.count(u8, out.buf.items, "\n") + std.mem.count(u8, o.buf.items, "\n") + after;
    const max = std.math.clamp(summary_rows -| used, 3, 10);
    for (first.items[0..@min(max, first.items.len)]) |l| try changeLine(out, try std.mem.concat(a, u8, &.{ "  ", symbol(l.s.c), "  " }), l.s, classTag(l.s.class));
    try out.buf.appendSlice(a, o.buf.items);
}

fn eventAt(m: *const Model, seq: u64) ?*const model.Ev {
    const i = std.sort.lowerBound(model.Ev, m.events, seq, struct {
        fn order(x: u64, e: model.Ev) std.math.Order {
            return std.math.order(x, e.seq);
        }
    }.order);
    return if (i < m.events.len and m.events[i].seq == seq) &m.events[i] else null;
}

/// Whether event `seq` was made by dpkg or what it ran (a maintainer script).
fn underDpkg(m: *const Model, seq: u64) bool {
    for ((eventAt(m, seq) orelse return false).chain) |n| if (std.mem.eql(u8, n, "dpkg")) return true;
    return false;
}

/// `hostgraph show TX`: the header and a summary; with --files (--all) the
/// net change of each path over the session, grouped by class and sorted by
/// path; the same noise rules as --tree (hidden classes and files unchanged
/// now only with --all, collapsed classes as one line).
pub fn show(gpa: std.mem.Allocator, m: *const Model, stat: []const u8, files: Files, st: Style, more: More) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o = Out{ .a = a, .st = st };
    const all = try model.changes(m, a, try model.allEvents(m, a));
    try headerLines(&o, m, stat, all, try stepCounts(m, a));
    if (st.summary or st.all) try summaryRows(&o, m, all, more);
    var hidden = Hidden{};
    const shown = try prepare(m, a, all, files, st, null, &hidden);
    if (st.summary and all.len > 0) {
        try summaryPaths(&o, m, all, shown, more.after);
        return gpa.dupe(u8, o.buf.items);
    }
    try o.line(&.{""});
    if (shown.len == 0 and m.net.len == 0) try o.line(&.{if (all.len == 0) "no changes" else "no changes shown"});
    try sessionNetBlock(&o, m);
    var several = false;
    for (class_order) |class| {
        var members: std.ArrayList(Shown) = .empty;
        for (shown) |s| if (s.class == class) try members.append(a, s);
        if (members.items.len == 0) continue;
        std.mem.sort(Shown, members.items, {}, struct {
            fn lt(_: void, x: Shown, y: Shown) bool {
                return std.mem.order(u8, x.c.path, y.c.path) == .lt;
            }
        }.lt);
        if (class == .system) {
            try o.line(&.{"system"});
        } else try o.line(&.{ class.name(), " (", pathclass.policy(class).note, ")" });
        if (!st.all and pathclass.policy(class).show == .collapsed and members.items.len > 1) {
            several = true;
            try groupLine(&o, "  *  ", makeGroup(members.items, class), "");
            continue;
        }
        for (members.items) |s| try changeLine(&o, try std.mem.concat(a, u8, &.{ "  ", symbol(s.c), "  " }), s, "");
    }
    try externalNetBlock(&o, m);
    try outsideBlock(&o, m);
    try o.line(&.{""});
    try hidden.footer(&o);
    try o.line(&.{if (several)
        "+ new  M changed  - removed  R renamed  ! not saved  x denied  * several"
    else
        "+ new  M changed  - removed  R renamed  ! original not saved  x denied"});
    return gpa.dupe(u8, o.buf.items);
}

/// The label of a process node: its argv, after its nearest ancestor in the
/// same step when that is not the step's top process (`postinst → systemctl
/// restart nginx`); deeper ancestors fold into `…`.
fn procLabel(a: std.mem.Allocator, m: *const Model, pid: i32, st: Style) ![]const u8 {
    const p = m.proc(pid) orelse return "?";
    const self = if (p.argv) |argv| try joinArgv(a, argv) else p.name;
    var label: []const u8 = try safe(a, self);
    if (p.pid == rootPid(m)) return std.mem.concat(a, u8, &.{ label, " (session shell)" });
    const par = if (p.ppid) |pp| m.proc(pp) else null;
    if (par) |q| {
        if (q.step == p.step and q.pid != rootPid(m) and !isTop(m, q)) {
            const gp = if (q.ppid) |x| m.proc(x) else null;
            const deeper = if (gp) |g| g.step == p.step and g.pid != rootPid(m) and !isTop(m, g) else false;
            label = try std.mem.concat(a, u8, &.{ if (deeper) try std.mem.concat(a, u8, &.{ st.ell(), " ", st.arrow(), " " }) else "", try safe(a, q.name), " ", st.arrow(), " ", label });
        }
    }
    return label;
}

fn rootPid(m: *const Model) i32 {
    if (m.meta.raw.get("supervisor")) |s| {
        if (Value.int(s.get("root_pid"))) |r| return @intCast(r);
    }
    return -1;
}

/// A process whose parent is outside its step (or is the session root).
fn isTop(m: *const Model, p: *const model.Proc) bool {
    const pp = p.ppid orelse return true;
    if (pp == rootPid(m)) return true;
    const q = m.proc(pp) orelse return true;
    return q.step != p.step;
}

/// The packages a step unpacked or removed (meta.json `packages`, matched
/// by their info/*.list files).
fn stepPackagesLine(a: std.mem.Allocator, m: *const Model, s: *const model.Step) !?[]const u8 {
    const pk = m.meta.raw.get("packages") orelse return null;
    const pc = try txpkg.readChanges(a, pk);
    if (pc.len == 0) return null;
    var paths: std.ArrayList([]const u8) = .empty;
    for (s.events.items) |i| {
        const e = &m.events[i];
        if (e.path) |p| try paths.append(a, p);
        if (e.to) |p| try paths.append(a, p);
    }
    const sc = try txpkg.stepPackages(a, paths.items, pc);
    if (sc.len == 0) return null;
    return try safe(a, try txpkg.summary(a, sc, 3));
}

/// A shell session: `begin`, or a `try` without a command.
fn isShell(m: *const Model) bool {
    return std.mem.eql(u8, m.meta.kind, "shell") or (std.mem.eql(u8, m.meta.kind, "try") and m.meta.shell != null);
}

fn stepLabel(a: std.mem.Allocator, m: *const Model, s: *const model.Step) ![]const u8 {
    // A rollback's events carry the step of the session they undo.
    if (m.isRollback()) {
        const t = Value.str(m.meta.raw.get("rolls_back")) orelse "?";
        const short = if (std.mem.findScalarLast(u8, t, '-')) |i| t[i + 1 ..] else t;
        return std.fmt.allocPrint(a, "undoing step {d} of {s}", .{ s.n, try safe(a, short) });
    }
    if (s.typed) return if (s.line) |l| safe(a, l) else "(line not in history)";
    if (s.n == 0) {
        if (isShell(m)) return "(session shell)";
        return safe(a, try joinArgv(a, m.meta.command));
    }
    // Process rule: the argv of the step's top process.
    var best: ?*const model.Proc = null;
    for (m.procs.values()) |*p| {
        if (p.step != s.n or p.internal) continue;
        if (best == null or (isTop(m, p) and !isTop(m, best.?))) best = p;
        if (isTop(m, p) and p.argv != null) {
            best = p;
            break;
        }
    }
    const p = best orelse return "?";
    if (p.argv) |argv| return safe(a, try joinArgv(a, argv));
    return std.fmt.allocPrint(a, "({s})", .{try safe(a, p.name)});
}

/// The process whose changes go directly under the step: the only process
/// with changes, or the step's single top-level process when its argv is
/// the step's label (`dpkg -i x.deb` typed as such is not repeated). Only
/// direct children of the root count: a process whose parent we never saw
/// (a subshell that did not exec) descends from one of them.
fn inlineProc(m: *const Model, a: std.mem.Allocator, s: *const model.Step, label: []const u8, nodes: []const i32, daemons: usize) !?i32 {
    if (nodes.len == 1 and daemons == 0) return nodes[0];
    var top: ?*const model.Proc = null;
    for (m.procs.values()) |*p| {
        if (p.step != s.n or p.internal or p.pid == rootPid(m)) continue;
        if ((p.ppid orelse rootPid(m)) != rootPid(m)) continue;
        if (top != null) return null; // more than one
        top = p;
    }
    const t = top orelse return null;
    const argv = t.argv orelse return null;
    if (!std.mem.eql(u8, try safe(a, try joinArgv(a, argv)), label)) return null;
    for (nodes) |n| if (n == t.pid) return t.pid;
    return null;
}

// ----------------------------------------------------------------- network

/// The group of a network object and its name within the group:
/// "firewall ip filter" + "chain INPUT", "route" + "4242 blackhole ...".
fn netGroup(a: std.mem.Allocator, c: model.NetChange) !struct { group: []const u8, name: []const u8 } {
    const k = c.object;
    const fw = std.mem.eql(u8, c.source, "nft") or std.mem.eql(u8, c.source, "iptables_nft") or std.mem.eql(u8, c.source, "legacy");
    if (fw) {
        const legacy = std.mem.startsWith(u8, k, "legacy ");
        const kk = if (legacy) k["legacy ".len..] else k;
        var it = std.mem.tokenizeScalar(u8, kk, ' ');
        const kind = it.next() orelse "?";
        const f = it.next() orelse "?";
        const t = it.next() orelse "?";
        const rest = std.mem.trim(u8, it.rest(), " ");
        const group = try std.fmt.allocPrint(a, "firewall {s}{s} {s}", .{ if (legacy) "legacy " else "", f, t });
        const name = if (std.mem.eql(u8, kind, "table")) "table" else try std.fmt.allocPrint(a, "{s} {s}", .{ kind, rest });
        return .{ .group = group, .name = name };
    }
    const sp = std.mem.indexOfScalar(u8, k, ' ') orelse return .{ .group = c.source, .name = k };
    const head = k[0..sp];
    if (std.mem.eql(u8, head, "ipset")) {
        var it = std.mem.tokenizeScalar(u8, k[sp + 1 ..], ' ');
        const set = it.next() orelse "?";
        const rest = std.mem.trim(u8, it.rest(), " ");
        return .{ .group = try std.fmt.allocPrint(a, "ipset {s}", .{set}), .name = if (rest.len == 0) "set" else rest };
    }
    if (std.mem.startsWith(u8, head, "route")) return .{ .group = "route", .name = try routeName(a, k[sp + 1 ..]) };
    if (std.mem.startsWith(u8, head, "rule")) return .{ .group = "rule", .name = try ruleName(a, k[sp + 1 ..]) };
    return .{ .group = if (std.mem.eql(u8, head, "addr")) "address" else head, .name = k[sp + 1 ..] };
}

/// "GROUP: NAME" of a network object (rollback reports).
pub fn netLabel(a: std.mem.Allocator, source: []const u8, key: []const u8) []const u8 {
    const g = netGroup(a, .{ .seq = 0, .object = key, .source = source, .change = "", .by = "", .steps = &.{}, .outside = &.{} }) catch return key;
    return std.fmt.allocPrint(a, "{s}: {s}", .{ g.group, g.name }) catch key;
}

/// "TABLE TYPE DST metric M[ tos T]" -> "[TYPE ]DST[ table TABLE][ metric M]..."
/// (main, unicast and metric 0 left out).
fn routeName(a: std.mem.Allocator, rest: []const u8) ![]const u8 {
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    const table = it.next() orelse return rest;
    const typ = it.next() orelse return rest;
    const dst = it.next() orelse return rest;
    var b: std.ArrayList(u8) = .empty;
    if (!std.mem.eql(u8, typ, "unicast")) try b.print(a, "{s} ", .{typ});
    try b.appendSlice(a, dst);
    if (!std.mem.eql(u8, table, "main")) try b.print(a, " table {s}", .{table});
    while (it.next()) |w| {
        const v = it.next() orelse break;
        if (std.mem.eql(u8, w, "metric") and std.mem.eql(u8, v, "0")) continue;
        try b.print(a, " {s} {s}", .{ w, v });
    }
    return b.items;
}

/// A rule's JSON -> "priority 4242 lookup 4242" (+ its selectors).
fn ruleName(a: std.mem.Allocator, js: []const u8) ![]const u8 {
    const v = J.parse(a, js) catch return js;
    if (!v.isObject()) return js;
    var b: std.ArrayList(u8) = .empty;
    for (v.object) |f| {
        const val: []const u8 = switch (f.value) {
            .string => |x| x,
            .number => |x| x,
            else => continue,
        };
        if (std.mem.eql(u8, f.key, "src") and std.mem.eql(u8, val, "all")) continue;
        const key = if (std.mem.eql(u8, f.key, "table")) "lookup" else f.key;
        try b.print(a, "{s}{s} {s}", .{ if (b.items.len > 0) " " else "", key, val });
    }
    return b.items;
}

/// One line per group and kind of change: "firewall ip filter: added
/// chain a, chain b". At most 3 names unless --all.
fn netLines(a: std.mem.Allocator, changes: []const model.NetChange, st: Style) ![]const []const u8 {
    var groups: std.StringArrayHashMapUnmanaged([3]std.ArrayList([]const u8)) = .empty;
    var notes: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty;
    for (changes) |c| {
        const g = try netGroup(a, c);
        const e = try groups.getOrPut(a, g.group);
        if (!e.found_existing) e.value_ptr.* = .{ .empty, .empty, .empty };
        const i: usize = if (std.mem.eql(u8, c.change, "added")) 0 else if (std.mem.eql(u8, c.change, "removed")) 2 else 1;
        try e.value_ptr[i].append(a, try safe(a, g.name));
        const n = try notes.getOrPut(a, g.group);
        if (!n.found_existing) n.value_ptr.* = .empty;
        for (c.outside) |x| {
            const t = try safe(a, x);
            if (std.mem.indexOf(u8, n.value_ptr.items, t) == null) {
                try n.value_ptr.appendSlice(a, if (n.value_ptr.items.len == 0) "" else ", ");
                try n.value_ptr.appendSlice(a, t);
            }
        }
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (groups.keys(), groups.values()) |g, v| {
        for (v, [_][]const u8{ "added", "changed", "removed" }) |names, word| {
            if (names.items.len == 0) continue;
            var b: std.ArrayList(u8) = .empty;
            try b.print(a, "{s}: {s} ", .{ g, word });
            const max: usize = if (st.all) names.items.len else 3;
            for (names.items[0..@min(max, names.items.len)], 0..) |n, i| try b.print(a, "{s}{s}", .{ if (i > 0) ", " else "", n });
            if (names.items.len > max) try b.print(a, " (+{d})", .{names.items.len - max});
            try out.append(a, b.items);
        }
        const n = notes.get(g).?.items;
        if (n.len > 0) try out.append(a, try std.fmt.allocPrint(a, "{s}: also changed outside the session by {s}", .{ g, n }));
    }
    return out.items;
}

/// The network changes shown under step `n`: those attributed to it,
/// and those attributed to several steps when `n` is the last of them
/// (shown once, with the list).
fn stepNet(a: std.mem.Allocator, m: *const Model, n: u32) ![]const model.NetChange {
    var out: std.ArrayList(model.NetChange) = .empty;
    for (m.net) |c| {
        if (c.external() or c.steps.len == 0) continue;
        if (c.steps.len == 1 and c.steps[0] == n) try out.append(a, c);
        if (c.steps.len > 1 and c.steps[c.steps.len - 1] == n) try out.append(a, c);
    }
    return out.items;
}

/// "2, 5-8, 11" (steps sorted).
fn stepList(a: std.mem.Allocator, steps: []const u32) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < steps.len) {
        var j = i;
        while (j + 1 < steps.len and steps[j + 1] == steps[j] + 1) j += 1;
        if (b.items.len > 0) try b.appendSlice(a, ", ");
        if (j >= i + 2) {
            try b.print(a, "{d}-{d}", .{ steps[i], steps[j] });
        } else {
            for (steps[i .. j + 1], 0..) |s, k| try b.print(a, "{s}{d}", .{ if (k > 0) ", " else "", s });
        }
        i = j + 1;
    }
    return b.items;
}

/// Changes outside the session in the risk zone that rollback leaves.
fn outsideBlock(o: *Out, m: *const Model) !void {
    const a = o.a;
    if (m.outside.len == 0) return;
    try o.line(&.{""});
    try o.line(&.{"changed outside the session (rollback leaves them):"});
    for (m.outside) |x| {
        const sym = if (x.no_copy) "!" else if (std.mem.eql(u8, x.change, "created")) "+" else if (std.mem.eql(u8, x.change, "removed")) "-" else "M";
        const note = try std.fmt.allocPrint(a, "  ({s})", .{x.reason});
        const p = try safe(a, x.path);
        if (4 + cols(p) + cols(note) <= o.st.width) {
            try o.line(&.{ "  ", sym, " ", p, note });
        } else {
            // The path matters more than the reason: the reason goes below.
            try o.line(&.{ "  ", sym, " ", try fitMiddle(a, p, o.st.width -| 4, o.st) });
            try o.line(&.{ "     ", try fitMiddle(a, note[2..], o.st.width -| 5, o.st) });
        }
    }
}

/// Network changes nobody in the session made: shown, never rolled back.
fn externalNetBlock(o: *Out, m: *const Model) !void {
    const a = o.a;
    const ext = try externalNet(a, m);
    if (ext.len == 0) return;
    try o.line(&.{""});
    try o.line(&.{"network changes outside the session (rollback leaves them):"});
    for (try netLines(a, ext, o.st)) |l| try o.line(&.{ "  ", try fitMiddle(a, l, o.st.width -| 2, o.st) });
}

/// `show` without --tree: the session's network changes, one line per
/// group, with their steps.
fn sessionNetBlock(o: *Out, m: *const Model) !void {
    const a = o.a;
    var mine: std.ArrayList(model.NetChange) = .empty;
    for (m.net) |c| if (!c.external()) try mine.append(a, c);
    if (mine.items.len == 0) return;
    try o.line(&.{"network (rolled back with the session)"});
    // Grouped per step list, so each line can say its steps.
    var by: std.StringArrayHashMapUnmanaged(std.ArrayList(model.NetChange)) = .empty;
    for (mine.items) |c| {
        const g = try by.getOrPut(a, try stepList(a, c.steps));
        if (!g.found_existing) g.value_ptr.* = .empty;
        try g.value_ptr.append(a, c);
    }
    for (by.keys(), by.values()) |k, v| {
        const note = try std.fmt.allocPrint(a, "  (step{s} {s})", .{ if (v.items[0].steps.len > 1) "s" else "", k });
        for (try netLines(a, v.items, o.st)) |l| try o.line(&.{ "  ", try fitMiddle(a, l, o.st.width -| (2 + cols(note)), o.st), note });
    }
}

fn externalNet(a: std.mem.Allocator, m: *const Model) ![]const model.NetChange {
    var out: std.ArrayList(model.NetChange) = .empty;
    for (m.net) |c| if (c.external()) try out.append(a, c);
    return out.items;
}

/// `hostgraph show TX --tree`.
pub fn tree(gpa: std.mem.Allocator, m: *const Model, stat: []const u8, files: Files, st: Style) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o = Out{ .a = a, .st = st };
    const all = try model.changes(m, a, try model.allEvents(m, a));
    try headerLines(&o, m, stat, all, try stepCounts(m, a));
    try o.line(&.{""});

    var hidden = Hidden{};
    var daemon_shown = false;
    var cp_i: usize = 0;
    var shown_steps: usize = 0;
    for (m.steps) |*s| {
        while (cp_i < m.checkpoints.len and m.checkpoints[cp_i].seq < s.first_seq) : (cp_i += 1) {
            try checkpointLine(&o, m.checkpoints[cp_i]);
        }
        const shown = try prepare(m, a, try model.changes(m, a, s.events.items), files, st, s.n, &hidden);
        // Nodes: processes with shown changes, plus daemon clients.
        var nodes: std.AutoArrayHashMapUnmanaged(i32, std.ArrayList(Shown)) = .empty;
        for (shown) |x| {
            const g = try nodes.getOrPut(a, x.c.pid);
            if (!g.found_existing) g.value_ptr.* = .empty;
            try g.value_ptr.append(a, x);
        }
        var daemons: std.ArrayList(i32) = .empty;
        for (m.procs.values()) |*p| {
            if (p.step == s.n and p.daemon and !p.internal and !nodes.contains(p.pid)) try daemons.append(a, p.pid);
        }
        const snet = try stepNet(a, m, s.n);
        if (shown.len == 0 and daemons.items.len == 0 and snet.len == 0 and !st.all) {
            hidden.steps += 1;
            continue;
        }
        shown_steps += 1;
        // Header: step N  label  duration
        var db: [32]u8 = undefined;
        const dur = if (s.n == 0) "" else fmtDuration(&db, s.end_ms - s.start_ms);
        const left = try std.fmt.allocPrint(a, "step {d}  ", .{s.n});
        const avail = st.width -| (cols(left) + cols(dur) + 2);
        const label = try stepLabel(a, m, s);
        const label_fit = try fitCommand(a, label, avail, st);
        if (dur.len == 0) {
            try o.line(&.{ left, label_fit });
        } else try o.pad(try std.mem.concat(a, u8, &.{ left, label_fit }), dur);
        if (try stepPackagesLine(a, m, s)) |pl| try o.line(&.{ "  packages: ", try fitMiddle(a, pl, st.width -| 12, st) });
        if (snet.len > 0) {
            // Several candidate steps: say so on every one of them.
            var multi: std.ArrayList(model.NetChange) = .empty;
            var single: std.ArrayList(model.NetChange) = .empty;
            for (snet) |c| try (if (c.steps.len > 1) &multi else &single).append(a, c);
            for (try netLines(a, single.items, st)) |l| try o.line(&.{ "  ", try fitMiddle(a, l, st.width -| 2, st) });
            // Grouped by their step lists.
            var lists: std.StringArrayHashMapUnmanaged(std.ArrayList(model.NetChange)) = .empty;
            // Exact attribution (`process`): each of those steps changed
            // it; by step: one of them did.
            for (multi.items) |c| {
                const exact = std.mem.eql(u8, c.by, "process");
                const g = try lists.getOrPut(a, try std.fmt.allocPrint(a, "  by {s}steps {s}:", .{ if (exact) "" else "one of ", try stepList(a, c.steps) }));
                if (!g.found_existing) g.value_ptr.* = .empty;
                try g.value_ptr.append(a, c);
            }
            for (lists.keys(), lists.values()) |k, v| {
                try o.line(&.{k});
                for (try netLines(a, v.items, st)) |l| try o.line(&.{ "    ", try fitMiddle(a, l, st.width -| 4, st) });
            }
        }
        if (shown.len == 0 and daemons.items.len == 0) continue;

        // Entries under the step: the inline process's changes, then one
        // node per other process (in order of first appearance).
        const inline_pid = try inlineProc(m, a, s, label, nodes.keys(), daemons.items.len);
        const TreeEntry = union(enum) { item: Entry, node: i32 };
        var entries: std.ArrayList(TreeEntry) = .empty;
        if (inline_pid) |ip| {
            for (try arrangeTree(a, nodes.get(ip).?.items, st)) |e| try entries.append(a, .{ .item = e });
        }
        for (m.procs.values()) |*p| {
            if (p.step != s.n) continue;
            if (inline_pid != null and p.pid == inline_pid.?) continue;
            if (nodes.contains(p.pid) or std.mem.indexOfScalar(i32, daemons.items, p.pid) != null) try entries.append(a, .{ .node = p.pid });
        }
        for (entries.items, 0..) |en, i| {
            const is_last = i + 1 == entries.items.len;
            const br = if (is_last) st.last() else st.tee();
            switch (en) {
                .item => |e| try entryLine(&o, try std.mem.concat(a, u8, &.{ "  ", br }), e),
                .node => |pid| {
                    const p = m.proc(pid).?;
                    const note = if (p.daemon) "  (executed by systemd)" else "";
                    if (p.daemon) daemon_shown = true;
                    const plabel = try fitCommand(a, try procLabel(a, m, pid, st), st.width -| (2 + cols(br) + cols(note)), st);
                    try o.line(&.{ "  ", br, plabel, note });
                    if (nodes.get(pid)) |plist| {
                        const indent = try std.mem.concat(a, u8, &.{ "  ", if (is_last) "   " else st.bar() });
                        const items = try arrangeTree(a, plist.items, st);
                        for (items, 0..) |e, j| {
                            const br2 = if (j + 1 == items.len) st.last() else st.tee();
                            try entryLine(&o, try std.mem.concat(a, u8, &.{ indent, br2 }), e);
                        }
                    }
                },
            }
        }
    }
    while (cp_i < m.checkpoints.len) : (cp_i += 1) try checkpointLine(&o, m.checkpoints[cp_i]);
    if (shown_steps == 0 and hidden.steps == 0) try o.line(&.{"no steps"});
    try externalNetBlock(&o, m);
    try outsideBlock(&o, m);
    try hidden.footer(&o);
    if (daemon_shown) {
        try o.line(&.{"(executed by systemd): a daemon outside the session does the work;"});
        try o.line(&.{"what it changes is not recorded."});
    }
    return gpa.dupe(u8, o.buf.items);
}

fn checkpointLine(o: *Out, cp: model.Checkpoint) !void {
    const a = o.a;
    const head = try std.fmt.allocPrint(a, "{s} checkpoint {d}: ", .{ o.st.rule(), cp.n });
    const tail = try std.mem.concat(a, u8, &.{ " ", o.st.rule() });
    const label = try fitMiddle(a, try safe(a, cp.label), o.st.width -| (cols(head) + cols(tail)), o.st);
    try o.line(&.{ head, label, tail });
}

// ----------------------------------------------------------------- JSON

fn writeValue(w: *jw.W, v: Value) !void {
    switch (v) {
        .null => try w.null_(),
        .bool => |b| try w.boolean(b),
        .number => |n| try w.rawValue(n),
        .string => |s| try w.str(s),
        .array => |xs| {
            try w.beginArray();
            for (xs) |x| try writeValue(w, x);
            try w.endArray();
        },
        .object => |fs| {
            try w.beginObject();
            for (fs) |f| {
                try w.key(f.key);
                try writeValue(w, f.value);
            }
            try w.endObject();
        },
        .lazy => |t| try w.rawValue(t),
    }
}

fn writeShown(w: *jw.W, s: Shown) !void {
    const c = s.c;
    const d = s.d;
    try w.beginObject();
    try w.fieldStr("path", c.path);
    if (c.to) |t| try w.fieldStr("to", t);
    try w.fieldStr("change", @tagName(c.kind));
    try w.fieldStr("class", s.class.name());
    try w.fieldStr("detail", d.text);
    try w.fieldBool("unchanged_now", d.unchanged);
    try w.fieldBool("changed_since_session", d.changed_since);
    try w.fieldOptStr("lines_against", d.lines_against);
    try w.fieldBool("hidden_by_default", d.unchanged or pathclass.policy(s.class).show == .hidden);
    try w.fieldBool("original_saved", d.original_saved);
    try w.fieldOptStr("uncaptured", c.uncaptured);
    if (c.sysctl_key) |k| {
        try w.key("sysctl");
        try w.beginObject();
        try w.fieldStr("key", k);
        try w.fieldOptStr("before", c.sysctl_before);
        try w.fieldOptStr("end", c.sysctl_end);
        try w.endObject();
    }
    if (d.lines) |l| {
        try w.key("lines");
        try w.beginObject();
        try w.fieldInt("added", l.added);
        try w.fieldInt("removed", l.removed);
        try w.fieldBool("approximate", l.approximate);
        try w.endObject();
    } else try w.fieldNull("lines");
    if (s.fate) |f| {
        try w.key("fate");
        try w.beginObject();
        try w.fieldStr("kind", @tagName(f.kind));
        if (f.to) |t| try w.fieldStr("to", t);
        try w.fieldInt("step", f.step);
        try w.endObject();
    } else try w.fieldNull("fate");
    try w.fieldInt("pid", c.pid);
    try w.fieldInt("first_seq", c.first_seq);
    try w.endObject();
}

/// `hostgraph show TX --json`: one document derived from the log (see
/// docs/events.md, "Derived views"). Everything, including what the text
/// views hide (`hidden_by_default`).
pub fn showJson(gpa: std.mem.Allocator, m: *const Model, stat: []const u8, files: Files) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    var w = jw.W{ .buf = &buf, .gpa = a };
    const everything = Style{ .all = true };
    var hidden = Hidden{};
    try w.beginObject();
    try w.fieldInt("v", 1);
    try w.fieldStr("view", "show");
    try w.fieldStr("txid", m.meta.txid);
    try w.fieldStr("status", stat);
    if (m.meta.finished_by) |b| try w.fieldStr("finished_by", b);
    try w.fieldStr("lines_against", "current files");
    try w.fieldBool("log_partial_tail", m.partial_tail);
    try w.fieldInt("log_bad_lines", m.bad_lines);
    try w.fieldInt("originals_saved", model.originalsSaved(m, try model.changes(m, a, try model.allEvents(m, a))));
    try w.key("checkpoints");
    try w.beginArray();
    for (m.checkpoints) |cp| {
        try w.beginObject();
        try w.fieldInt("n", cp.n);
        try w.fieldStr("label", cp.label);
        try w.fieldInt("seq", cp.seq);
        try w.fieldStr("ts", cp.ts);
        try w.fieldInt("step", cp.step);
        try w.endObject();
    }
    try w.endArray();
    try w.key("steps");
    try w.beginArray();
    for (m.steps) |*s| {
        const shown = try prepare(m, a, try model.changes(m, a, s.events.items), files, everything, s.n, &hidden);
        try w.beginObject();
        try w.fieldInt("step", s.n);
        try w.fieldStr("label", try stepLabel(a, m, s));
        try w.fieldBool("typed", s.typed);
        if (s.typed) try w.fieldOptStr("line", s.line);
        try w.fieldInt("first_seq", s.first_seq);
        try w.fieldInt("duration_ms", s.end_ms - s.start_ms);
        try w.fieldBool("ended", s.ended);
        try w.key("processes");
        try w.beginArray();
        for (m.procs.values()) |*p| {
            if (p.step != s.n or p.internal) continue;
            try w.beginObject();
            try w.fieldInt("pid", p.pid);
            if (p.ppid) |pp| try w.fieldInt("ppid", pp) else try w.fieldNull("ppid");
            try w.fieldStr("name", p.name);
            if (p.argv) |argv| {
                try w.key("argv");
                try w.beginArray();
                for (argv) |x| try w.str(x);
                try w.endArray();
            } else try w.fieldNull("argv");
            try w.fieldBool("daemon_client", p.daemon);
            try w.endObject();
        }
        try w.endArray();
        try w.key("changes");
        try w.beginArray();
        for (shown) |x| try writeShown(&w, x);
        try w.endArray();
        try w.endObject();
    }
    try w.endArray();
    try w.key("paths");
    try w.beginArray();
    for (try prepare(m, a, try model.changes(m, a, try model.allEvents(m, a)), files, everything, null, &hidden)) |x| try writeShown(&w, x);
    try w.endArray();
    // Risk zone: changes outside the session that rollback leaves.
    try w.key("outside");
    try w.beginArray();
    for (m.outside) |x| {
        try w.beginObject();
        try w.fieldStr("path", x.path);
        try w.fieldStr("change", x.change);
        try w.fieldStr("found", x.found);
        try w.fieldStr("reason", x.reason);
        try w.fieldBool("copied", !x.no_copy);
        try w.endObject();
    }
    try w.endArray();
    // Network objects (`netstate`): the session's and those changed
    // outside it (`by: "external"`).
    try w.key("network");
    try w.beginArray();
    for (m.net) |c| {
        try w.beginObject();
        try w.fieldStr("object", c.object);
        try w.fieldStr("source", c.source);
        try w.fieldStr("change", c.change);
        try w.fieldStr("by", c.by);
        try w.key("steps");
        try w.beginArray();
        for (c.steps) |x| try w.int(x);
        try w.endArray();
        try w.key("outside");
        try w.beginArray();
        for (c.outside) |x| try w.str(x);
        try w.endArray();
        try w.endObject();
    }
    try w.endArray();
    try w.key("meta");
    try writeValue(&w, m.meta.raw);
    try w.endObject();
    try buf.append(a, '\n');
    return gpa.dupe(u8, buf.items);
}

// ---------------------------------------------------------------- blame

/// `hostgraph blame PATH`: the net change per step that `show --tree` has, of
/// one path, in every transaction (`add`, newest first).
pub const Blame = struct {
    a: std.mem.Allocator,
    st: Style,
    /// PATH, before each rename of it or of a directory above it: older.
    name: []const u8,
    rows: std.ArrayList(Line) = .empty,

    pub const Line = struct { ms: i64, tx: []const u8, text: []const u8 };

    fn row(b: *Blame, m: *const Model, e: *const model.Ev, what: []const u8, how: []const u8) !void {
        const id = m.meta.txid[if (std.mem.findScalarLast(u8, m.meta.txid, '-')) |i| i + 1 else 0..];
        try b.rows.append(b.a, .{ .ms = e.ms, .tx = try b.a.dupe(u8, m.meta.txid), .text = try std.fmt.allocPrint(b.a, "{s}  {s}  {s}\n    {s}\n", .{ try localTime(b.a, e.ts, b.st, false), try safe(b.a, id), what, how }) });
    }

    pub fn add(b: *Blame, m: *Model) !void {
        const a = m.alloc();
        // The value a step left is the one the next found, at last the end's.
        var value = m.sysctl_finals.get(b.name);
        // Steps interleave: their changes by event. (A rollback is one change.)
        const Made = struct { seq: u64, c: Change, s: *const model.Step };
        var made: std.ArrayList(Made) = .empty;
        for (m.steps[0..if (m.isRollback()) @min(m.steps.len, 1) else m.steps.len]) |*s|
            for (try model.changes(m, a, if (m.isRollback()) try model.allEvents(m, a) else s.events.items)) |c|
                try made.append(a, .{ .seq = if (c.to orelse c.over == null) c.last_seq else c.rename_seq, .c = c, .s = s });
        std.mem.sort(Made, made.items, {}, struct {
            fn later(_: void, x: Made, y: Made) bool {
                return x.seq > y.seq;
            }
        }.later);
        for (made.items) |x| {
            const c, const n = .{ x.c, b.name };
            const to = c.to orelse c.over orelse "";
            const above = to.len > 0 and (within(n, to) or within(n, c.path));
            if (c.kind == .denied or !above and !std.mem.eql(u8, n, c.path) and !std.mem.eql(u8, n, c.to orelse "")) continue;
            if (above and within(n, to) or std.mem.eql(u8, n, c.to orelse "")) b.name = try std.mem.concat(b.a, u8, &.{ c.path, n[to.len..] });
            const e = eventAt(m, c.last_seq) orelse continue;
            var what: std.ArrayList(u8) = .empty;
            try what.print(a, "{s}  ", .{try listUser(a, m.meta.raw)});
            if (c.sysctl_key != null) {
                try what.print(a, "{s} {s} {s}", .{ try sysctlShow(a, c.sysctl_before orelse "?"), b.st.arrow(), try sysctlShow(a, value orelse "?") });
                value = c.sysctl_before;
            } else if (above or c.kind == .renamed) {
                try what.print(a, "{s}renamed from {s} to {s}", .{ if (above) "its directory " else "", try safe(a, c.path), try safe(a, to) });
            } else try what.appendSlice(a, @tagName(c.kind));
            // (`by`: the client of the daemon that made an `external` change.)
            if (!m.isRollback()) try what.print(a, " by {s}", .{try safe(a, if (e.chain.len > 0) e.chain[e.chain.len - 1] else Value.str(e.raw.get("by")) orelse "?")});
            if (c.uncaptured) |r| try what.print(a, " (original not saved: {s})", .{try safe(a, r)});
            try b.row(m, e, what.items, if (m.isRollback()) try safe(a, try rowCommand(a, m)) else try std.fmt.allocPrint(a, "step {d}: {s}", .{ x.s.n, try stepLabel(a, m, x.s) }));
        }
        for (m.events) |*e| if (e.eff == .external and std.mem.eql(u8, e.path orelse "", b.name))
            try b.row(m, e, try std.fmt.allocPrint(a, "{s} outside the session", .{Value.str(e.raw.get("change")) orelse "changed"}), try safe(a, Value.str(e.raw.get("reason")) orelse ""));
    }
};

// ----------------------------------------------------------------- list

pub const Row = struct {
    txid: []const u8,
    kind: []const u8,
    status: []const u8,
    /// Steps with changes (a rollback's: the session steps it undid).
    steps: usize,
    changes: usize,
    command: []const u8,
    /// Rollback transactions: the actions of the plan (the table's STEPS).
    actions: ?usize = null,
    user: []const u8 = "?",
    /// local time, for the table
    started: []const u8 = "?",
    start: ?[]const u8 = null,
    end: ?[]const u8 = null,
    /// A `try`: its state (waiting, confirmed, expired, requested), from
    /// its decision and marker; the table adds it to the status.
    try_state: ?[]const u8 = null,
};

/// The command column: the shell's name for shell sessions, else the argv.
pub fn rowCommand(a: std.mem.Allocator, m: *const Model) ![]const u8 {
    if (std.mem.eql(u8, m.meta.kind, "rollback")) {
        const t = Value.str(m.meta.raw.get("rolls_back")) orelse "?";
        const short = if (std.mem.findScalarLast(u8, t, '-')) |i| t[i + 1 ..] else t;
        if (m.meta.raw.get("to_checkpoint")) |tc| if (tc.isObject()) if (Value.int(tc.get("n"))) |n|
            return std.fmt.allocPrint(a, "rollback {s} --to {d}", .{ short, n });
        return std.fmt.allocPrint(a, "rollback {s}", .{short});
    }
    if (isShell(m)) {
        if (m.meta.shell) |sh| return std.fmt.allocPrint(a, "{s} (shell)", .{base(sh)});
    }
    return joinArgv(a, m.meta.command);
}

pub fn rowOf(a: std.mem.Allocator, m: *const Model, stat: []const u8, st: Style) !Row {
    const all = try model.changes(m, a, try model.allEvents(m, a));
    return .{
        .txid = m.meta.txid,
        .kind = m.meta.kind,
        .status = stat,
        .steps = try stepCounts(m, a),
        .changes = all.len,
        .actions = if (m.isRollback()) m.actions() else null,
        .command = try rowCommand(a, m),
        .user = try listUser(a, m.meta.raw),
        .started = if (m.meta.start) |s| try localTime(a, s, st, false) else "?",
        .start = m.meta.start,
        .end = m.meta.end,
    };
}

fn padRight(a: std.mem.Allocator, s: []const u8, w: usize) ![]const u8 {
    const c = cols(s);
    if (c >= w) return s;
    const sp = try a.alloc(u8, w - c);
    @memset(sp, ' ');
    return std.mem.concat(a, u8, &.{ s, sp });
}

/// `hostgraph list`: short id (what `show` takes), local start time, the
/// person behind the session, kind, status, counts, command.
pub fn list(gpa: std.mem.Allocator, rows: []const Row, st: Style) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o = Out{ .a = a, .st = st };
    var sw: usize = "STARTED".len;
    var uw: usize = "USER".len;
    var kw: usize = 5; // "trace", "shell"
    var stw: usize = 10;
    for (rows) |r| {
        sw = @max(sw, cols(try safe(a, r.started)));
        uw = @max(uw, @min(cols(try safe(a, r.user)), 12));
        kw = @max(kw, cols(try safe(a, r.kind)));
        stw = @max(stw, cols(try safe(a, r.status)) + 1);
    }
    try o.line(&.{ "ID      ", try padRight(a, "STARTED", sw), "  ", try padRight(a, "USER", uw), "  ", try padRight(a, "KIND", kw), " ", try padRight(a, "STATUS", stw), "STEPS CHANGES  COMMAND" });
    for (rows) |r| {
        const id = if (std.mem.findScalarLast(u8, r.txid, '-')) |i| r.txid[i + 1 ..] else r.txid;
        const left = try std.fmt.allocPrint(a, "{s}  {s}  {s}  {s} {s}{d: >5} {d: >7}  ", .{
            try padRight(a, try safe(a, id), 6),
            try padRight(a, try safe(a, r.started), sw),
            try padRight(a, try fitMiddle(a, try safe(a, r.user), uw, st), uw),
            try padRight(a, try safe(a, r.kind), kw),
            try padRight(a, try safe(a, r.status), stw),
            r.actions orelse r.steps,
            r.changes,
        });
        // A rollback's command ("rollback a1b2c3 --to 2") names what it
        // rolled back: never cut, even past the width.
        const roll = std.mem.eql(u8, r.kind, "rollback");
        if (roll) {
            try o.buf.appendSlice(a, left);
            try o.buf.appendSlice(a, try safe(a, r.command));
            try o.buf.append(a, '\n');
            continue;
        }
        const cmd = try fitCommand(a, try safe(a, r.command), st.width -| cols(left), st);
        try o.line(&.{ left, cmd });
    }
    if (rows.len == 0) try o.line(&.{"(no transactions)"});
    return gpa.dupe(u8, o.buf.items);
}

pub fn listJson(gpa: std.mem.Allocator, rows: []const Row) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: std.ArrayList(u8) = .empty;
    var w = jw.W{ .buf = &buf, .gpa = a };
    try w.beginArray();
    for (rows) |r| {
        try w.beginObject();
        try w.fieldStr("txid", r.txid);
        try w.fieldStr("kind", r.kind);
        try w.fieldStr("status", r.status);
        if (r.try_state) |t| try w.fieldStr("try", t);
        try w.fieldStr("user", r.user);
        try w.fieldInt("steps_with_changes", r.steps);
        if (r.actions) |n| try w.fieldInt("actions", n);
        try w.fieldInt("paths_changed", r.changes);
        try w.fieldStr("command", r.command);
        try w.fieldOptStr("start", r.start);
        try w.fieldOptStr("end", r.end);
        try w.endObject();
    }
    try w.endArray();
    try buf.append(a, '\n');
    return gpa.dupe(u8, buf.items);
}

// ----------------------------------------------------------------- tests

const TestFiles = struct {
    fn current(_: *anyopaque, path: []const u8) Blob {
        if (std.mem.eql(u8, path, "/etc/demo/b.conf")) return .{ .data = "y\n" };
        if (std.mem.eql(u8, path, "/etc/pkg.conf")) return .{ .data = "a=1\nb=2\n" };
        if (std.mem.eql(u8, path, "/var/log/pkg.log")) return .{ .data = "w\nmore\n" };
        if (std.mem.startsWith(u8, path, "/usr/share/pkg/")) return .{ .data = "one\n" };
        return .missing;
    }
    fn blob(_: *anyopaque, sha: []const u8) Blob {
        if (std.mem.eql(u8, sha, "aa11")) return .{ .data = "w\n" };
        return .missing;
    }
    var dummy: u8 = 0;
    fn files() Files {
        return .{ .ctx = &dummy, .current = current, .blob = blob };
    }
};

fn testModel(a: std.mem.Allocator) !*Model {
    return model.load(std.testing.allocator, model.testing_meta, try model.testingLog(a));
}

fn freeModel(m: *Model) void {
    m.deinit();
    std.testing.allocator.destroy(m);
}

fn expectWidth(text: []const u8, width: usize) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (cols(l) > width) {
            std.debug.print("too wide ({d} > {d}): {s}\n", .{ cols(l), width, l });
            return error.TooWide;
        }
        // Nothing from the session reaches the terminal unescaped.
        try std.testing.expect(std.mem.findScalar(u8, l, 0x1b) == null);
    }
}

const cet = tz.Zone{ .posix = .{ .std_abbr = "CET", .std_off = 3600, .dst_abbr = "CEST", .dst_off = 7200, .start = .{ .month = 3, .week = 5, .wday = 0, .time = 7200 }, .end = .{ .month = 10, .week = 5, .wday = 0, .time = 10800 } } };

test "tree: golden output, 80 columns, UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try testModel(arena.allocator());
    defer freeModel(m);
    const out = try tree(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet });
    defer std.testing.allocator.free(out);
    try expectWidth(out, 80);
    try std.testing.expectEqualStrings(
        \\session  20261209T101512.031Z-a1b2c3  shell, finished (exit), status 0
        \\user     login alice, sudo from alice, as root
        \\host     box, Ubuntu 26.04.1 LTS, kernel 7.0.0
        \\command  bash --rcfile /s/tx/x/shellrc -i
        \\started  2026-12-09 11:15:12 CET, ran 1m12s
        \\changes  12 paths in 5 steps, 2 originals saved, 1 checkpoint
        \\lines    counted against the files as they are now
        \\log      last line incomplete (still being written, or the supervisor died)
        \\
        \\step 1  echo x > /etc/demo/a.conf                                           0.0s
        \\  └─ /etc/demo/a.conf  changed; renamed to b.conf in step 3
        \\step 2  sed -i s/x/y/ /etc/demo/a.conf                                      0.4s
        \\  └─ /etc/demo/a.conf  changed; renamed to b.conf in step 3
        \\step 3  mv /etc/demo/a.conf /etc/demo/b.conf                                0.0s
        \\  └─ /etc/demo/a.conf → b.conf  renamed, ~1 line
        \\── checkpoint 1: after mv ──
        \\step 5  dpkg -i /var/tmp/pkg/hostgraph-testpkg.deb                          2.4s
        \\  ├─ 7 files in /usr/share/pkg  (7 new)
        \\  ├─ /etc/pkg.conf  new, 2 lines
        \\  ├─ /var/lib/dpkg/info/pkg.postinst configure
        \\  │  └─ /var/log/pkg.log  +1 -0 lines [log]
        \\  └─ pkg.postinst → systemctl restart nginx  (executed by systemd)
        \\step 6  (line not in history)                                               0.0s
        \\  ├─ /tmp/\x1b[31mred\xff  new (missing now)
        \\  └─ /var/lib/hostgraph/tx/x/events.jsonl  denied (beneath the state dir)
        \\(hidden: 1 step without changes; --all shows them)
        \\(executed by systemd): a daemon outside the session does the work;
        \\what it changes is not recorded.
        \\
    , out);
}

test "show: final events mark files edited after the session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // sha256("a=1\nb=2\n"): pkg.conf is as the session left it; pkg.log
    // was appended to afterwards.
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("a=1\nb=2\n", &h, .{});
    const same = std.fmt.bytesToHex(h, .lower);
    const head = "{\"v\":1,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":101,\"ppid\":100,\"chain\":[\"bash\"],";
    const log = try std.mem.concat(a, u8, &.{
        head, "\"seq\":0,\"op\":\"create\",\"path\":\"/etc/pkg.conf\",\"flags\":193,\"before\":null,\"after\":null}\n",
        head, "\"seq\":1,\"op\":\"create\",\"path\":\"/var/log/pkg.log\",\"flags\":193,\"before\":null,\"after\":null}\n",
        head, "\"seq\":2,\"op\":\"final\",\"path\":\"/etc/pkg.conf\",\"state\":{\"kind\":\"file\",\"sha256\":\"", &same, "\"},\"before\":null,\"after\":null}\n",
        head, "\"seq\":3,\"op\":\"final\",\"path\":\"/var/log/pkg.log\",\"state\":{\"kind\":\"file\",\"sha256\":\"00\"},\"before\":null,\"after\":null}\n",
    });
    const m = try model.load(std.testing.allocator, model.testing_meta, log);
    defer freeModel(m);
    try std.testing.expectEqual(@as(usize, 2), m.finals.count());
    const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet, .all = true }, .{});
    defer std.testing.allocator.free(out);
    try expectWidth(out, 80);
    try std.testing.expect(std.mem.find(u8, out, "(edited later: changed after the session)") != null);
    try std.testing.expect(std.mem.find(u8, out, "/etc/pkg.conf  new, 2 lines\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "/var/log/pkg.log  new, 2 lines, edited later\n") != null);
    const js = try showJson(std.testing.allocator, m, "finished", TestFiles.files());
    defer std.testing.allocator.free(js);
    try std.testing.expect(std.mem.find(u8, js, "\"changed_since_session\":true") != null);
    try std.testing.expect(std.mem.find(u8, js, "\"changed_since_session\":false") != null);
    try std.testing.expect(std.mem.find(u8, js, "\"path\":\"/etc/pkg.conf\",\"change\":\"created\"") != null);
    try std.testing.expect(std.mem.find(u8, js, "\"changed_since_session\":false,\"lines_against\":\"session end\"") != null);
    try std.testing.expect(std.mem.find(u8, js, "\"changed_since_session\":true,\"lines_against\":\"current file\"") != null);
}

test "show: the summary counts what it does not list, one count of originals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "{\"v\":1,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":101,\"ppid\":100,\"chain\":[\"bash\"],\"after\":null,";
    var log: std.ArrayList(u8) = .empty;
    for (0..30) |i| try log.print(a, "{s}\"seq\":{d},\"op\":\"write\",\"path\":\"/etc/x/{d}\",\"before\":{{\"kind\":\"file\",\"sha256\":\"00\"}}}}\n", .{ head, i, i });
    try log.print(a, "{s}\"seq\":30,\"op\":\"uncaptured\",\"for\":\"write\",\"path\":\"/srv/big\",\"reason\":\"too large\",\"before\":{{\"kind\":\"file\"}}}}\n", .{head});
    try log.print(a, "{s}\"seq\":31,\"op\":\"create\",\"path\":\"/var/lib/mysql/db/t\",\"before\":null}}\n", .{head});
    try log.print(a, "{s}\"seq\":32,\"op\":\"sysctl\",\"path\":\"/proc/sys/vm/swappiness\",\"key\":\"vm.swappiness\",\"value_before\":\"60\",\"before\":null}}\n", .{head});
    const m = try model.load(std.testing.allocator, model.testing_meta, log.items);
    defer freeModel(m);
    const cs = try model.changes(m, a, try model.allEvents(m, a));
    try std.testing.expectEqual(@as(usize, 31), model.originalsSaved(m, cs));
    const notes = [_][]const u8{ "step 1 ran mount", "step 1 ran tc", "step 2 ran tc", "step 3 ran tc" };
    for ([_]usize{ 0, 2, 5 }) |after| {
        const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet, .summary = true }, .{ .units = &.{"nginx.service started enabled"}, .other_units = &.{"cron.service"}, .not_covered = &notes, .after = after });
        defer std.testing.allocator.free(out);
        try expectWidth(out, 80);
        try std.testing.expect(std.mem.count(u8, out, "\n") + after <= summary_rows);
        for ([_][]const u8{
            "31 originals saved, 1 not saved (--files)\n",
            "units    nginx.service started enabled\n         1 other changed, the session did not name it (--all)\n",
            "sysctl   vm.swappiness 60 ",
            "not covered by a rollback: step 1 ran mount, step 1 ran tc, step 2 ran tc,\n         +1 more (--all)\n",
            "\n  !  /srv/big ",
            "\nfiles    0 new, 31 changed: 30 in /etc, 1 in /srv\n",
            "\napp data 1 in /var/lib/mysql, never restored\n",
        }) |want| std.testing.expect(std.mem.find(u8, out, want) != null) catch |e| {
            std.debug.print("no '{s}' in:\n{s}", .{ want, out });
            return e;
        };
    }
}

test "show: the summary lists what no other row explains before dpkg's files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log: std.ArrayList(u8) = .empty;
    const evs = [_]struct { chain: []const u8, path: []const u8, new: bool }{
        .{ .chain = "\"bash\",\"apt-get\",\"dpkg\"", .path = "/etc/a-pkg-old", .new = false },
        .{ .chain = "\"bash\",\"apt-get\",\"dpkg\"", .path = "/etc/a-pkg-new", .new = true },
        .{ .chain = "\"bash\",\"apt-get\",\"dpkg\"", .path = "/etc/n.conf", .new = true },
        .{ .chain = "\"bash\",\"sed\"", .path = "/etc/n.conf", .new = false },
        .{ .chain = "\"bash\",\"tee\"", .path = "/etc/y-new", .new = true },
        .{ .chain = "\"bash\",\"tee\"", .path = "/etc/z-old", .new = false },
    };
    for (evs, 0..) |e, i| try log.print(a, "{{\"v\":1,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":101,\"ppid\":100,\"chain\":[{s}],\"after\":null,\"seq\":{d},\"op\":\"{s}\",\"path\":\"{s}\",\"before\":{s}}}\n", .{ e.chain, i, if (e.new) "create" else "write", e.path, if (e.new) "null" else "{\"kind\":\"file\",\"sha256\":\"00\"}" });
    const m = try model.load(std.testing.allocator, model.testing_meta, log.items);
    defer freeModel(m);
    const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet, .summary = true }, .{});
    defer std.testing.allocator.free(out);
    var at: usize = 0;
    for ([_][]const u8{ "/etc/z-old", "/etc/n.conf", "/etc/y-new", "/etc/a-pkg-old", "/etc/a-pkg-new" }) |w| {
        at = std.mem.findPos(u8, out, at, w) orelse {
            std.debug.print("'{s}' is missing or too early in:\n{s}", .{ w, out });
            return error.TestUnexpectedResult;
        };
    }
}

test "show: a record-only file (content not copied)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "{\"v\":1,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":101,\"ppid\":100,\"chain\":[\"bash\"],";
    const log = try std.mem.concat(a, u8, &.{
        head, "\"seq\":0,\"op\":\"write\",\"path\":\"/var/log/pkg.log\",\"flags\":1089,\"record_only\":\"log\",\"before\":{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":2,\"nlink\":1,\"ino\":5},\"after\":null}\n",
        head, "\"seq\":1,\"op\":\"final\",\"path\":\"/var/log/pkg.log\",\"record_only\":\"log\",\"state\":{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":7,\"nlink\":1,\"ino\":5},\"before\":null,\"after\":null}\n",
    });
    const m = try model.load(std.testing.allocator, model.testing_meta, log);
    defer freeModel(m);
    const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet, .all = true }, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.find(u8, out, "/var/log/pkg.log  changed, 2B → 7B (content not copied)") != null);
    try std.testing.expect(std.mem.find(u8, out, ", edited later") == null);
    try std.testing.expect(std.mem.find(u8, out, "1 path in 1 step, 0 originals saved") != null);
}

test "tree: ASCII and a narrow terminal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try testModel(arena.allocator());
    defer freeModel(m);
    const out = try tree(std.testing.allocator, m, "finished", TestFiles.files(), .{ .utf8 = false, .width = 40, .all = true });
    defer std.testing.allocator.free(out);
    try expectWidth(out, 40);
    for (out) |c| try std.testing.expect(c < 0x80);
    try std.testing.expect(std.mem.find(u8, out, "step 4  hostgraph ch") != null);
    try std.testing.expect(std.mem.find(u8, out, "/usr/share/pkg/f6") != null); // --all expands
}

test "show: golden output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try testModel(a);
    defer freeModel(m);
    const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet }, .{});
    defer std.testing.allocator.free(out);
    try expectWidth(out, 80);
    try std.testing.expectEqualStrings(
        \\session  20261209T101512.031Z-a1b2c3  shell, finished (exit), status 0
        \\user     login alice, sudo from alice, as root
        \\host     box, Ubuntu 26.04.1 LTS, kernel 7.0.0
        \\command  bash --rcfile /s/tx/x/shellrc -i
        \\started  2026-12-09 11:15:12 CET, ran 1m12s
        \\changes  12 paths in 5 steps, 2 originals saved, 1 checkpoint
        \\lines    counted against the files as they are now
        \\log      last line incomplete (still being written, or the supervisor died)
        \\
        \\system
        \\  R  /etc/demo/a.conf → b.conf  renamed, ~1 line
        \\  +  /etc/pkg.conf  new, 2 lines
        \\  +  /tmp/\x1b[31mred\xff  new (missing now)
        \\  +  /usr/share/pkg/f0  new, 1 line
        \\  +  /usr/share/pkg/f1  new, 1 line
        \\  +  /usr/share/pkg/f2  new, 1 line
        \\  +  /usr/share/pkg/f3  new, 1 line
        \\  +  /usr/share/pkg/f4  new, 1 line
        \\  +  /usr/share/pkg/f5  new, 1 line
        \\  +  /usr/share/pkg/f6  new, 1 line
        \\  x  /var/lib/hostgraph/tx/x/events.jsonl  denied (beneath the state dir)
        \\log (never restored)
        \\  M  /var/log/pkg.log  +1 -0 lines
        \\
        \\+ new  M changed  - removed  R renamed  ! original not saved  x denied
        \\
    , out);
}

test "list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try testModel(a);
    defer freeModel(m);
    const rows = [_]Row{try rowOf(a, m, "finished", .{ .zone = &cet })};
    const l = try list(std.testing.allocator, &rows, .{});
    defer std.testing.allocator.free(l);
    try expectWidth(l, 80);
    try std.testing.expectEqualStrings(
        \\ID      STARTED               USER   KIND  STATUS    STEPS CHANGES  COMMAND
        \\a1b2c3  2026-12-09 11:15 CET  alice  shell finished      5      12  bash (shell)
        \\
    , l);
}

test "blame: a step's net change per row, the name before a rename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try testModel(a);
    defer freeModel(m);
    const t = std.testing;
    var b = Blame{ .a = a, .st = .{ .utf8 = false }, .name = "/etc/demo/b.conf" };
    try b.add(m);
    var out: std.ArrayList(u8) = .empty;
    for (b.rows.items) |r| try out.appendSlice(a, r.text);
    try t.expectEqualStrings(
        \\2026-12-09 10:15 UTC  a1b2c3  alice  renamed from /etc/demo/a.conf to /etc/demo/b.conf by mv
        \\    step 3: mv /etc/demo/a.conf /etc/demo/b.conf
        \\2026-12-09 10:15 UTC  a1b2c3  alice  changed by sed
        \\    step 2: sed -i s/x/y/ /etc/demo/a.conf
        \\2026-12-09 10:15 UTC  a1b2c3  alice  changed by bash
        \\    step 1: echo x > /etc/demo/a.conf
        \\
    , out.items);
    try t.expectEqualStrings("/etc/demo/a.conf", b.name);
    // A temp name that is gone again, and what the guard refused: no change.
    for ([_][]const u8{ "/etc/demo/sedAbc", "/var/lib/hostgraph/tx/x/events.jsonl", "/etc" }) |n| {
        var c = Blame{ .a = a, .st = .{}, .name = n };
        try c.add(m);
        try t.expectEqual(@as(usize, 0), c.rows.items.len);
    }
}

test "rollback transactions: actions, moves back, labels, the command never cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const meta =
        \\{"v":1,"txid":"20261209T111500.000Z-d4e5f6","mode":"rollback","kind":"rollback","rolls_back":"20261209T101512.031Z-a1b2c3","to_checkpoint":{"n":2,"label":"x","seq":9},"status":"finished","command":["hostgraph","rollback","20261209T101512.031Z-a1b2c3","--to","2"],"start":"2026-12-09T11:15:00.000Z","end":"2026-12-09T11:15:01.000Z","exit_code":0,"user":{"uid":0,"name":"root"},"host":{"hostname":"box","os":"Ubuntu 26.04.1 LTS","kernel":"7.0.0"},"summary":{"steps":3}}
    ;
    // A directory moved back (no `before`: rollback saves no state for
    // moves), a file removed.
    const log =
        \\{"v":1,"seq":0,"ts":"2026-12-09T11:15:00.100Z","step":4,"pid":7,"chain":[],"op":"rename","path":"/etc/demo/d2","id":{"dev":"253:1","ino":5,"btime":"1.0","kind":"dir"},"to":"/etc/demo/d","to_before":null,"rb_step":0,"rb_of":30,"before":null,"after":null}
        \\{"v":1,"seq":1,"ts":"2026-12-09T11:15:00.200Z","step":3,"pid":7,"chain":[],"op":"unlink","path":"/etc/demo/n","id":{"dev":"253:1","ino":6,"btime":"1.0","kind":"file"},"rb_step":1,"rb_of":20,"before":{"kind":"file","mode":420,"uid":0,"gid":0,"size":2},"after":null}
        \\
    ;
    const m = try model.load(std.testing.allocator, meta, log);
    defer freeModel(m);
    try std.testing.expectEqual(@as(usize, 3), m.actions());
    const out = try show(std.testing.allocator, m, "finished", TestFiles.files(), .{}, .{});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "changes  2 paths by 3 actions, 1 state saved first\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "  R  /etc/demo/d2 → d  moved back\n") != null);
    const tr = try tree(std.testing.allocator, m, "finished", TestFiles.files(), .{});
    defer std.testing.allocator.free(tr);
    try std.testing.expect(std.mem.indexOf(u8, tr, "step 4  undoing step 4 of a1b2c3") != null);
    const rows = [_]Row{try rowOf(a, m, "finished", .{})};
    try std.testing.expectEqual(@as(usize, 3), rows[0].actions.?);
    const l = try list(std.testing.allocator, &rows, .{ .width = 60 });
    defer std.testing.allocator.free(l);
    try std.testing.expect(std.mem.indexOf(u8, l, " finished      3       2  rollback") != null);
    try std.testing.expect(std.mem.indexOf(u8, l, "  rollback a1b2c3 --to 2\n") != null);
}

test "json view parses and keeps raw bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try testModel(a);
    defer freeModel(m);
    const out = try showJson(std.testing.allocator, m, "finished", TestFiles.files());
    defer std.testing.allocator.free(out);
    const v = try J.parse(a, out);
    try std.testing.expectEqualStrings("finished", Value.str(v.get("status")).?);
    var found = false;
    for (v.get("paths").?.array) |p| {
        if (std.mem.eql(u8, Value.str(p.get("path")).?, "/tmp/\x1b[31mred\xff")) found = true;
        if (std.mem.eql(u8, Value.str(p.get("path")).?, "/var/log/pkg.log"))
            try std.testing.expectEqualStrings("log", Value.str(p.get("class")).?);
    }
    try std.testing.expect(found);
    const steps = v.get("steps").?.array;
    try std.testing.expectEqual(@as(usize, 6), steps.len);
    // Step 1's change knows its fate.
    const c1 = steps[1].get("changes").?.array[0];
    try std.testing.expectEqualStrings("renamed", Value.str(c1.get("fate").?.get("kind")).?);
}

test "safe and fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a\\x1b[0m\\xff\\x07\\\\b", try safe(a, "a\x1b[0m\xff\x07\\b"));
    try std.testing.expectEqualStrings("\\xe2\\x80\\xaeevil", try safe(a, "\u{202e}evil"));
    try std.testing.expectEqualStrings("é", try safe(a, "é"));
    const st = Style{};
    try std.testing.expectEqualStrings("…/sites-enabled/default", try fitPath(a, "/etc/nginx/sites-enabled/default", 24, st));
    try std.testing.expectEqualStrings("…/default", try fitPath(a, "/etc/nginx/sites-enabled/default", 12, st));
    try std.testing.expectEqualStrings("sed -i s/a/b/ …/default", try fitCommand(a, "sed -i s/a/b/ /etc/nginx/sites-enabled/default", 30, st));
    try std.testing.expectEqual(@as(usize, 10), cols(try fitMiddle(a, "abcdefghijklmnopqrstuvwxyz", 10, st)));
}

test "unchanged files, hidden classes, quoted argv, inline process" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = "{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":2,\"nlink\":1,\"ino\":5,\"sha256\":\"aa11\"}";
    const ev = "{\"v\":1,\"seq\":";
    const log =
        ev ++ "0,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":300,\"ppid\":101,\"chain\":[\"bash\"],\"op\":\"step\",\"path\":null,\"line\":\"p configure '' 'a b'\",\"before\":null,\"after\":null}\n" ++
        ev ++ "1,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":300,\"ppid\":101,\"chain\":[\"bash\"],\"op\":\"exec\",\"path\":\"/usr/bin/p\",\"argv\":[\"p\",\"configure\",\"\",\"a b\"],\"before\":null,\"after\":null}\n" ++
        ev ++ "2,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":300,\"ppid\":101,\"chain\":[\"bash\",\"p\"],\"op\":\"write\",\"path\":\"/etc/x\",\"before\":" ++ f ++ ",\"after\":null}\n" ++
        ev ++ "3,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":300,\"ppid\":101,\"chain\":[\"bash\",\"p\"],\"op\":\"create\",\"path\":\"/etc/new\",\"before\":null,\"after\":null}\n" ++
        ev ++ "4,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":300,\"ppid\":101,\"chain\":[\"bash\",\"p\"],\"op\":\"create\",\"path\":\"/run/p.pid\",\"before\":null,\"after\":null}\n" ++
        ev ++ "5,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":301,\"ppid\":300,\"chain\":[\"bash\",\"p\"],\"op\":\"exec\",\"path\":\"/usr/bin/q\",\"argv\":[\"q\"],\"before\":null,\"after\":null}\n" ++
        ev ++ "6,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":301,\"ppid\":300,\"chain\":[\"bash\",\"p\",\"q\"],\"op\":\"create\",\"path\":\"/etc/q\",\"before\":null,\"after\":null}\n" ++
        // Parent 299 never seen (a subshell of p that did not exec): not a
        // second top-level process.
        ev ++ "7,\"ts\":\"2026-12-09T10:15:13.000Z\",\"step\":1,\"pid\":302,\"ppid\":299,\"chain\":[\"bash\",\"?\"],\"op\":\"exec\",\"path\":\"/usr/bin/r\",\"argv\":[\"r\"],\"before\":null,\"after\":null}\n";
    const m = try model.load(std.testing.allocator, model.testing_meta, log);
    defer freeModel(m);
    const Files2 = struct {
        fn current(_: *anyopaque, path: []const u8) Blob {
            if (std.mem.eql(u8, path, "/etc/x")) return .{ .data = "w\n" }; // same as the blob
            return .{ .data = "n\n" };
        }
    };
    const files = Files{ .ctx = &TestFiles.dummy, .current = Files2.current, .blob = TestFiles.blob };
    const t = try tree(a, m, "finished", files, .{});
    try std.testing.expect(std.mem.find(u8, t, "/etc/x") == null);
    try std.testing.expect(std.mem.find(u8, t, "/run/p.pid") == null);
    try std.testing.expect(std.mem.find(u8, t, "(hidden: 1 runtime, 1 unchanged now; --all shows them)") != null);
    // p's own change sits directly under the step; q is a node.
    try std.testing.expect(std.mem.find(u8, t, "step 1  p configure '' 'a b'") != null);
    try std.testing.expect(std.mem.find(u8, t, "\n  ├─ /etc/new  new, 1 line\n  └─ q\n     └─ /etc/q  new, 1 line\n") != null);
    const ta = try tree(a, m, "finished", files, .{ .all = true });
    try std.testing.expect(std.mem.find(u8, ta, "/etc/x  unchanged now") != null);
    try std.testing.expect(std.mem.find(u8, ta, "/run/p.pid  new, 1 line [runtime]") != null);
    const s = try show(a, m, "finished", files, .{}, .{});
    try std.testing.expect(std.mem.find(u8, s, "/etc/x") == null);
    const sa = try show(a, m, "finished", files, .{ .all = true }, .{});
    try std.testing.expect(std.mem.find(u8, sa, "  M  /etc/x  unchanged now") != null);
    try std.testing.expect(std.mem.find(u8, sa, "runtime (never restored)\n  +  /run/p.pid") != null);
}

test "network changes: per step, several steps, outside the session" {
    const t = std.testing;
    const meta =
        \\{"v":1,"txid":"20261213T050000.000Z-abcdef","mode":"transact","kind":"trace","status":"finished","command":["sh","-c","x"],"start":"2026-12-13T05:00:00.000Z","end":"2026-12-13T05:00:01.000Z","exit_code":0,"end_reason":"exit","supervisor":{"pid":100,"root_pid":101}}
    ;
    const log =
        \\{"v":1,"seq":0,"ts":"2026-12-13T05:00:00.100Z","step":1,"pid":102,"ppid":101,"chain":["sh"],"op":"exec","path":"/usr/sbin/ufw","sys":"execve","argv":["ufw","--force","enable"],"before":null,"after":null}
        \\{"v":1,"seq":1,"ts":"2026-12-13T05:00:00.200Z","step":2,"pid":103,"ppid":101,"chain":["sh"],"op":"exec","path":"/usr/bin/ip","sys":"execve","argv":["ip","route","add","blackhole","198.51.100.0/24"],"before":null,"after":null}
        \\{"v":1,"seq":2,"ts":"2026-12-13T05:00:00.300Z","step":3,"pid":104,"ppid":101,"chain":["sh"],"op":"exec","path":"/usr/bin/ip","sys":"execve","argv":["ip","link","add","hgt0","type","dummy"],"before":null,"after":null}
        \\{"v":1,"seq":3,"ts":"2026-12-13T05:00:00.900Z","step":1,"pid":100,"ppid":null,"chain":[],"op":"netstate","path":null,"object":"chain ip filter INPUT","source":"iptables_nft","change":"changed","by":"process","steps":[1],"before":null,"after":null}
        \\{"v":1,"seq":4,"ts":"2026-12-13T05:00:00.900Z","step":1,"pid":100,"ppid":null,"chain":[],"op":"netstate","path":null,"object":"chain ip filter ufw-user-input","source":"iptables_nft","change":"added","by":"process","steps":[1],"outside":["dockerd"],"before":null,"after":null}
        \\{"v":1,"seq":5,"ts":"2026-12-13T05:00:00.900Z","step":0,"pid":100,"ppid":null,"chain":[],"op":"netstate","path":null,"object":"route4 main blackhole 198.51.100.0/24 metric 0","source":"route","change":"added","by":"steps","steps":[2,3],"before":null,"after":null}
        \\{"v":1,"seq":6,"ts":"2026-12-13T05:00:00.900Z","step":0,"pid":100,"ppid":null,"chain":[],"op":"netstate","path":null,"object":"chain ip filter DOCKER","source":"iptables_nft","change":"changed","by":"external","outside":["dockerd"],"before":null,"after":null}
        \\
    ;
    const m = try model.load(t.allocator, meta, log);
    defer freeModel(m);
    try t.expectEqual(@as(usize, 4), m.net.len);
    // The supervisor's netstate events are not a process or a step.
    try t.expect(m.proc(100) == null);
    const out = try tree(t.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet });
    defer t.allocator.free(out);
    try t.expect(std.mem.indexOf(u8, out, "step 1  ufw --force enable") != null);
    try t.expect(std.mem.indexOf(u8, out, "changes  0 paths in 3 steps, 0 originals saved\nnetwork  3 objects changed by the session, 1 outside it\n") != null);
    try t.expect(std.mem.indexOf(u8, out, "  firewall ip filter: added chain ufw-user-input\n  firewall ip filter: changed chain INPUT\n  firewall ip filter: also changed outside the session by dockerd\n") != null);
    const by = std.mem.indexOf(u8, out, "0.0s\n  by one of steps 2, 3:\n    route: added blackhole 198.51.100.0/24\n") orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, out, "step 3  ip link add hgt0 type dummy").? < by);
    try t.expect(std.mem.indexOf(u8, out, "network changes outside the session (rollback leaves them):\n  firewall ip filter: changed chain DOCKER\n  firewall ip filter: also changed outside the session by dockerd\n") != null);
    // Both candidate steps show the route.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out, "route: added blackhole"));
    const sh = try show(t.allocator, m, "finished", TestFiles.files(), .{ .zone = &cet }, .{});
    defer t.allocator.free(sh);
    try t.expect(std.mem.indexOf(u8, sh, "network (rolled back with the session)\n") != null);
    try t.expect(std.mem.indexOf(u8, sh, "  route: added blackhole 198.51.100.0/24  (steps 2, 3)\n") != null);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("2, 5-8, 11, 13, 14", try stepList(a, &.{ 2, 5, 6, 7, 8, 11, 13, 14 }));
    try t.expectEqualStrings("203.0.113.0/24 table 4242 tos 0x10", try routeName(a, "4242 unicast 203.0.113.0/24 metric 0 tos 0x10"));
    try t.expectEqualStrings("default metric 100", try routeName(a, "main unicast default metric 100"));
    try t.expectEqualStrings("priority 4242 lookup 4242", try ruleName(a, "{\"priority\":4242,\"src\":\"all\",\"table\":\"4242\"}"));
}
