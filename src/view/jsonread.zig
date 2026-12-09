//! Minimal JSON reader for our own files (events.jsonl, meta.json).
//!
//! Strings come back as the exact bytes the writer escaped: `\udc80`-`\udcff`
//! (Python's surrogateescape, see docs/events.md) become the raw byte again,
//! so a non-UTF-8 path round-trips. Other lone surrogates become U+FFFD.
//! Numbers are kept as their text; `int()` converts.

const std = @import("std");

pub const Value = union(enum) {
    null,
    bool: bool,
    number: []const u8,
    string: []const u8,
    array: []const Value,
    object: []const Field,

    pub fn get(v: Value, key: []const u8) ?Value {
        if (v != .object) return null;
        for (v.object) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
        return null;
    }

    pub fn has(v: Value, key: []const u8) bool {
        return v.get(key) != null;
    }

    pub fn str(v: ?Value) ?[]const u8 {
        const x = v orelse return null;
        return if (x == .string) x.string else null;
    }

    pub fn int(v: ?Value) ?i64 {
        const x = v orelse return null;
        if (x != .number) return null;
        return std.fmt.parseInt(i64, x.number, 10) catch null;
    }

    pub fn boolean(v: ?Value) bool {
        const x = v orelse return false;
        return x == .bool and x.bool;
    }

    pub fn isNull(v: ?Value) bool {
        const x = v orelse return false;
        return x == .null;
    }

    /// Array of strings (others skipped).
    pub fn strings(v: ?Value, gpa: std.mem.Allocator) ![]const []const u8 {
        const x = v orelse return &.{};
        if (x != .array) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (x.array) |e| if (e == .string) try out.append(gpa, e.string);
        return out.toOwnedSlice(gpa);
    }
};

pub const Field = struct { key: []const u8, value: Value };

pub const Error = error{ Syntax, OutOfMemory, TooDeep };

/// Parse one JSON document. All memory comes from `gpa` (use an arena).
pub fn parse(gpa: std.mem.Allocator, src: []const u8) Error!Value {
    var p = Parser{ .gpa = gpa, .s = src };
    p.ws();
    const v = try p.value(0);
    p.ws();
    if (p.i != p.s.len) return error.Syntax;
    return v;
}

const Parser = struct {
    gpa: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,

    fn ws(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t' or p.s[p.i] == '\n' or p.s[p.i] == '\r')) p.i += 1;
    }

    fn lit(p: *Parser, word: []const u8) Error!void {
        if (!std.mem.startsWith(u8, p.s[p.i..], word)) return error.Syntax;
        p.i += word.len;
    }

    fn value(p: *Parser, depth: u32) Error!Value {
        if (depth > 64) return error.TooDeep;
        if (p.i >= p.s.len) return error.Syntax;
        switch (p.s[p.i]) {
            'n' => {
                try p.lit("null");
                return .null;
            },
            't' => {
                try p.lit("true");
                return .{ .bool = true };
            },
            'f' => {
                try p.lit("false");
                return .{ .bool = false };
            },
            '"' => return .{ .string = try p.string() },
            '[' => {
                p.i += 1;
                var items: std.ArrayList(Value) = .empty;
                p.ws();
                if (p.i < p.s.len and p.s[p.i] == ']') {
                    p.i += 1;
                    return .{ .array = &.{} };
                }
                while (true) {
                    p.ws();
                    try items.append(p.gpa, try p.value(depth + 1));
                    p.ws();
                    if (p.i >= p.s.len) return error.Syntax;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                        continue;
                    }
                    if (p.s[p.i] == ']') {
                        p.i += 1;
                        break;
                    }
                    return error.Syntax;
                }
                return .{ .array = try items.toOwnedSlice(p.gpa) };
            },
            '{' => {
                p.i += 1;
                var fields: std.ArrayList(Field) = .empty;
                p.ws();
                if (p.i < p.s.len and p.s[p.i] == '}') {
                    p.i += 1;
                    return .{ .object = &.{} };
                }
                while (true) {
                    p.ws();
                    if (p.i >= p.s.len or p.s[p.i] != '"') return error.Syntax;
                    const k = try p.string();
                    p.ws();
                    if (p.i >= p.s.len or p.s[p.i] != ':') return error.Syntax;
                    p.i += 1;
                    p.ws();
                    try fields.append(p.gpa, .{ .key = k, .value = try p.value(depth + 1) });
                    p.ws();
                    if (p.i >= p.s.len) return error.Syntax;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                        continue;
                    }
                    if (p.s[p.i] == '}') {
                        p.i += 1;
                        break;
                    }
                    return error.Syntax;
                }
                return .{ .object = try fields.toOwnedSlice(p.gpa) };
            },
            '-', '0'...'9' => {
                const start = p.i;
                p.i += 1;
                while (p.i < p.s.len) : (p.i += 1) {
                    switch (p.s[p.i]) {
                        '0'...'9', '.', 'e', 'E', '+', '-' => {},
                        else => break,
                    }
                }
                return .{ .number = p.s[start..p.i] };
            },
            else => return error.Syntax,
        }
    }

    fn hex4(p: *Parser) Error!u16 {
        if (p.i + 4 > p.s.len) return error.Syntax;
        const v = std.fmt.parseInt(u16, p.s[p.i .. p.i + 4], 16) catch return error.Syntax;
        p.i += 4;
        return v;
    }

    fn string(p: *Parser) Error![]const u8 {
        p.i += 1; // opening quote
        const start = p.i;
        // Fast path: no escapes.
        while (p.i < p.s.len and p.s[p.i] != '"' and p.s[p.i] != '\\') p.i += 1;
        if (p.i < p.s.len and p.s[p.i] == '"') {
            p.i += 1;
            return p.s[start .. p.i - 1];
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.gpa, p.s[start..p.i]);
        while (true) {
            if (p.i >= p.s.len) return error.Syntax;
            const c = p.s[p.i];
            if (c == '"') {
                p.i += 1;
                return out.toOwnedSlice(p.gpa);
            }
            if (c != '\\') {
                try out.append(p.gpa, c);
                p.i += 1;
                continue;
            }
            p.i += 1;
            if (p.i >= p.s.len) return error.Syntax;
            const e = p.s[p.i];
            p.i += 1;
            switch (e) {
                '"', '\\', '/' => try out.append(p.gpa, e),
                'b' => try out.append(p.gpa, 8),
                'f' => try out.append(p.gpa, 12),
                'n' => try out.append(p.gpa, '\n'),
                'r' => try out.append(p.gpa, '\r'),
                't' => try out.append(p.gpa, '\t'),
                'u' => {
                    const u = try p.hex4();
                    var cp: u21 = u;
                    if (u >= 0xdc80 and u <= 0xdcff) {
                        try out.append(p.gpa, @intCast(u - 0xdc00)); // surrogateescape: the raw byte
                        continue;
                    }
                    if (u >= 0xd800 and u <= 0xdbff and p.i + 6 <= p.s.len and p.s[p.i] == '\\' and p.s[p.i + 1] == 'u') {
                        const save = p.i;
                        p.i += 2;
                        const lo = try p.hex4();
                        if (lo >= 0xdc00 and lo <= 0xdfff) {
                            cp = 0x10000 + ((@as(u21, u) - 0xd800) << 10) + (lo - 0xdc00);
                        } else {
                            p.i = save;
                            cp = 0xfffd;
                        }
                    } else if (u >= 0xd800 and u <= 0xdfff) {
                        cp = 0xfffd;
                    }
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &b) catch return error.Syntax;
                    try out.appendSlice(p.gpa, b[0..n]);
                },
                else => return error.Syntax,
            }
        }
    }
};

test "parse objects, arrays, escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parse(a, "{\"a\":1,\"b\":[true,false,null],\"c\":\"x\\ny\\u00e9\",\"d\":{}}");
    try std.testing.expectEqual(@as(i64, 1), Value.int(v.get("a")).?);
    try std.testing.expectEqual(@as(usize, 3), v.get("b").?.array.len);
    try std.testing.expectEqualStrings("x\ny\xc3\xa9", Value.str(v.get("c")).?);
    try std.testing.expect(v.get("zz") == null);
    try std.testing.expectError(error.Syntax, parse(a, "{\"a\":1"));
    try std.testing.expectError(error.Syntax, parse(a, "{\"a\":1} x"));
}

test "surrogateescape gives the raw bytes back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try parse(arena.allocator(), "\"/tmp/a\\udcffb\\ud83d\\ude00\\udc41\"");
    // \udc41 is not in the escape range: replacement character.
    try std.testing.expectEqualStrings("/tmp/a\xffb\xf0\x9f\x98\x80\xef\xbf\xbd", v.string);
}

test "round trip with the event writer" {
    const writer = @import("../events/json.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "/etc/\x1b[31mred\xff\xfe\"q\\";
    var buf: std.ArrayList(u8) = .empty;
    try writer.writeString(&buf, a, raw);
    const v = try parse(a, buf.items);
    try std.testing.expectEqualStrings(raw, v.string);
}
