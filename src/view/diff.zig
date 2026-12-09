//! Line counts for `hostgraph show`: how many lines were added and removed
//! between the saved original and the file as it is now. Myers' O(ND)
//! algorithm on lines (only the edit distance is needed: with n and m lines
//! and distance d, removed = (n - m + d) / 2, added = (m - n + d) / 2).
//! Past `max_d` it falls back to a multiset count of lines, which never
//! undercounts a change and is marked approximate.

const std = @import("std");

pub const Counts = struct {
    added: usize,
    removed: usize,
    approximate: bool = false,
};

/// Text: at most 1 MiB and no NUL byte.
pub const MAX_TEXT = 1024 * 1024;

pub fn isText(data: []const u8) bool {
    return data.len <= MAX_TEXT and std.mem.findScalar(u8, data, 0) == null;
}

fn splitLines(gpa: std.mem.Allocator, data: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        if (data[i] == '\n') {
            try out.append(gpa, data[start .. i + 1]);
            start = i + 1;
        }
    }
    if (start < data.len) try out.append(gpa, data[start..]);
    return out.toOwnedSlice(gpa);
}

pub fn lineCount(data: []const u8) usize {
    if (data.len == 0) return 0;
    var n = std.mem.count(u8, data, "\n");
    if (data[data.len - 1] != '\n') n += 1;
    return n;
}

pub fn count(gpa: std.mem.Allocator, old: []const u8, new: []const u8, max_d: usize) !Counts {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var x = try splitLines(a, old);
    var y = try splitLines(a, new);
    // Common prefix and suffix cost nothing.
    while (x.len > 0 and y.len > 0 and std.mem.eql(u8, x[0], y[0])) {
        x = x[1..];
        y = y[1..];
    }
    while (x.len > 0 and y.len > 0 and std.mem.eql(u8, x[x.len - 1], y[y.len - 1])) {
        x = x[0 .. x.len - 1];
        y = y[0 .. y.len - 1];
    }
    const n = x.len;
    const m = y.len;
    if (n == 0 or m == 0) return .{ .added = m, .removed = n };
    const limit = @min(n + m, max_d);
    const off = limit + 1;
    const v = try a.alloc(isize, 2 * limit + 3);
    @memset(v, 0);
    var d: usize = 0;
    while (d <= limit) : (d += 1) {
        const di: isize = @intCast(d);
        var k: isize = -di;
        while (k <= di) : (k += 2) {
            const ki: usize = @intCast(k + @as(isize, @intCast(off)));
            var xi: isize = if (k == -di or (k != di and v[ki - 1] < v[ki + 1])) v[ki + 1] else v[ki - 1] + 1;
            var yi: isize = xi - k;
            while (xi < n and yi < m and yi >= 0 and std.mem.eql(u8, x[@intCast(xi)], y[@intCast(yi)])) {
                xi += 1;
                yi += 1;
            }
            v[ki] = xi;
            if (xi >= n and yi >= m) {
                return .{ .added = (m + d - n) / 2, .removed = (n + d - m) / 2 };
            }
        }
    }
    return multiset(a, x, y);
}

fn multiset(a: std.mem.Allocator, x: []const []const u8, y: []const []const u8) !Counts {
    var counts: std.StringHashMapUnmanaged(isize) = .empty;
    for (x) |l| {
        const g = try counts.getOrPut(a, l);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }
    var added: usize = 0;
    for (y) |l| {
        const g = try counts.getOrPut(a, l);
        if (!g.found_existing) g.value_ptr.* = 0;
        if (g.value_ptr.* > 0) g.value_ptr.* -= 1 else added += 1;
    }
    var removed: usize = 0;
    var it = counts.valueIterator();
    while (it.next()) |c| if (c.* > 0) {
        removed += @intCast(c.*);
    };
    return .{ .added = added, .removed = removed, .approximate = true };
}

test count {
    const gpa = std.testing.allocator;
    const t = std.testing;
    try t.expectEqual(Counts{ .added = 1, .removed = 1 }, try count(gpa, "a\nb\nc\n", "a\nB\nc\n", 1000));
    try t.expectEqual(Counts{ .added = 2, .removed = 0 }, try count(gpa, "a\n", "a\nb\nc\n", 1000));
    try t.expectEqual(Counts{ .added = 0, .removed = 0 }, try count(gpa, "same\n", "same\n", 1000));
    try t.expectEqual(Counts{ .added = 1, .removed = 2 }, try count(gpa, "x\ny\nz\n", "y\nw\n", 1000));
    // No trailing newline is a different last line.
    try t.expectEqual(Counts{ .added = 1, .removed = 1 }, try count(gpa, "a\nb\n", "a\nb", 1000));
    try t.expectEqual(Counts{ .added = 3, .removed = 0 }, try count(gpa, "", "1\n2\n3", 1000));
    // Interleaved edits.
    try t.expectEqual(Counts{ .added = 2, .removed = 2 }, try count(gpa, "1\n2\n3\n4\n5\n", "1\nX\n3\nY\n5\n", 1000));
    // Fallback past max_d.
    const c = try count(gpa, "1\n2\n3\n4\n", "4\n3\n2\n1\n", 1);
    try t.expect(c.approximate and c.added == 0 and c.removed == 0);
}

test lineCount {
    try std.testing.expectEqual(@as(usize, 0), lineCount(""));
    try std.testing.expectEqual(@as(usize, 2), lineCount("a\nb"));
    try std.testing.expectEqual(@as(usize, 2), lineCount("a\nb\n"));
}
