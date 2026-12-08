//! Minimal JSON writer for event lines and meta.json.
//!
//! Strings are byte strings (paths, argv). Valid UTF-8 is written as is
//! (with JSON escapes). Bytes that are not valid UTF-8 are written as lone
//! surrogates \udc80..\udcff ("surrogateescape", PEP 383), so the original
//! bytes can be recovered exactly: Python reads them with json.loads and
//! os.fsencode(). A path is never silently altered.

const std = @import("std");

pub const W = struct {
    buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    need_comma: bool = false,

    pub const Error = std.mem.Allocator.Error;

    fn raw(w: *W, s: []const u8) Error!void {
        try w.buf.appendSlice(w.gpa, s);
    }

    fn sep(w: *W) Error!void {
        if (w.need_comma) try w.raw(",");
        w.need_comma = true;
    }

    pub fn beginObject(w: *W) Error!void {
        try w.sep();
        try w.raw("{");
        w.need_comma = false;
    }
    pub fn endObject(w: *W) Error!void {
        try w.raw("}");
        w.need_comma = true;
    }
    pub fn beginArray(w: *W) Error!void {
        try w.sep();
        try w.raw("[");
        w.need_comma = false;
    }
    pub fn endArray(w: *W) Error!void {
        try w.raw("]");
        w.need_comma = true;
    }

    /// Object key; the next value call writes the value.
    pub fn key(w: *W, k: []const u8) Error!void {
        try w.sep();
        try writeString(w.buf, w.gpa, k);
        try w.raw(":");
        w.need_comma = false;
    }

    pub fn str(w: *W, s: []const u8) Error!void {
        try w.sep();
        try writeString(w.buf, w.gpa, s);
    }
    pub fn int(w: *W, v: anytype) Error!void {
        try w.sep();
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
        try w.raw(s);
    }
    pub fn boolean(w: *W, v: bool) Error!void {
        try w.sep();
        try w.raw(if (v) "true" else "false");
    }
    pub fn null_(w: *W) Error!void {
        try w.sep();
        try w.raw("null");
    }
    /// Pre-encoded JSON value.
    pub fn rawValue(w: *W, s: []const u8) Error!void {
        try w.sep();
        try w.raw(s);
    }

    pub fn fieldStr(w: *W, k: []const u8, v: []const u8) Error!void {
        try w.key(k);
        try w.str(v);
    }
    pub fn fieldInt(w: *W, k: []const u8, v: anytype) Error!void {
        try w.key(k);
        try w.int(v);
    }
    pub fn fieldBool(w: *W, k: []const u8, v: bool) Error!void {
        try w.key(k);
        try w.boolean(v);
    }
    pub fn fieldNull(w: *W, k: []const u8) Error!void {
        try w.key(k);
        try w.null_();
    }
    pub fn fieldOptStr(w: *W, k: []const u8, v: ?[]const u8) Error!void {
        try w.key(k);
        if (v) |s| try w.str(s) else try w.null_();
    }
};

const hex = "0123456789abcdef";

pub fn writeString(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!void {
    try buf.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            switch (c) {
                '"' => try buf.appendSlice(gpa, "\\\""),
                '\\' => try buf.appendSlice(gpa, "\\\\"),
                '\n' => try buf.appendSlice(gpa, "\\n"),
                '\r' => try buf.appendSlice(gpa, "\\r"),
                '\t' => try buf.appendSlice(gpa, "\\t"),
                0...8, 11, 12, 14...0x1f, 0x7f => {
                    try buf.appendSlice(gpa, "\\u00");
                    try buf.append(gpa, hex[c >> 4]);
                    try buf.append(gpa, hex[c & 0xf]);
                },
                else => try buf.append(gpa, c),
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (len != 0 and i + len <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + len])) |_| {
                try buf.appendSlice(gpa, s[i .. i + len]);
                i += len;
                continue;
            } else |_| {}
        }
        // Invalid byte: surrogateescape.
        try buf.appendSlice(gpa, "\\udc");
        try buf.append(gpa, hex[c >> 4]);
        try buf.append(gpa, hex[c & 0xf]);
        i += 1;
    }
    try buf.append(gpa, '"');
}

/// RFC 3339 UTC timestamp with milliseconds: 2026-12-08T18:40:12.345Z
pub fn formatTs(out: *[24]u8, sec: i64, nsec: i64) []const u8 {
    const days = @divFloor(sec, 86400);
    const sod: u64 = @intCast(@mod(sec, 86400));
    // Howard Hinnant's civil_from_days.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = @as(i64, @intCast(yoe)) + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    const ms: u64 = @intCast(@divFloor(nsec, 1_000_000));
    const s = std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(y)), m, d, sod / 3600, (sod / 60) % 60, sod % 60, ms,
    }) catch unreachable;
    return s;
}

/// Compact form for transaction ids: 20261208T184012Z
pub fn formatCompactTs(out: *[16]u8, sec: i64) []const u8 {
    var full: [24]u8 = undefined;
    const f = formatTs(&full, sec, 0);
    out.* = .{ f[0], f[1], f[2], f[3], f[5], f[6], f[8], f[9], 'T', f[11], f[12], f[14], f[15], f[17], f[18], 'Z' };
    return out;
}

test "string escaping" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try writeString(&buf, gpa, "a\"b\\c\nd\x01é\xff/");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001é\\udcff/\"", buf.items);
}

test "truncated utf8 sequence is escaped bytewise" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try writeString(&buf, gpa, "x\xc3");
    try std.testing.expectEqualStrings("\"x\\udcc3\"", buf.items);
}

test "object writer" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var w = W{ .buf = &buf, .gpa = gpa };
    try w.beginObject();
    try w.fieldInt("v", 1);
    try w.key("chain");
    try w.beginArray();
    try w.str("bash");
    try w.str("sed");
    try w.endArray();
    try w.fieldNull("after");
    try w.key("before");
    try w.beginObject();
    try w.fieldInt("mode", 420);
    try w.endObject();
    try w.endObject();
    try std.testing.expectEqualStrings("{\"v\":1,\"chain\":[\"bash\",\"sed\"],\"after\":null,\"before\":{\"mode\":420}}", buf.items);
}

test "timestamps" {
    var out: [24]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", formatTs(&out, 0, 0));
    try std.testing.expectEqualStrings("2026-12-08T18:40:12.345Z", formatTs(&out, 1796755212, 345_999_999));
    try std.testing.expectEqualStrings("2000-02-29T23:59:59.001Z", formatTs(&out, 951868799, 1_000_000));
    var c: [16]u8 = undefined;
    try std.testing.expectEqualStrings("20261208T184012Z", formatCompactTs(&c, 1796755212));
}
