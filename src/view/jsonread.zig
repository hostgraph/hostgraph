//! Minimal JSON reader for our own files (events.jsonl, meta.json).
//!
//! Strings come back as the exact bytes the writer escaped: `\udc80`-`\udcff`
//! (Python's surrogateescape, see docs/events.md) become the raw byte again,
//! so a non-UTF-8 path round-trips. Other lone surrogates become U+FFFD.
//! Numbers are kept as their text; `int()` converts.
//!
//! `parseLazy` checks a document and keeps it as its text: objects and
//! arrays are read from the text when asked (`Value.lazy`), so a log of
//! half a million events costs no memory of its own. A document with an
//! escape is parsed in full: a lazy value needs no memory to be read.

const std = @import("std");

pub const Value = union(enum) {
    null,
    bool: bool,
    number: []const u8,
    string: []const u8,
    array: []const Value,
    object: []const Field,
    /// The text of an object or array without escapes, checked by
    /// `parseLazy`: outlived by the document's text.
    lazy: []const u8,

    pub fn get(v: Value, key: []const u8) ?Value {
        switch (v) {
            .object => |o| {
                for (o) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
                return null;
            },
            .lazy => {
                if (!v.isObject()) return null;
                var it = Fields.of(v);
                while (it.next()) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
                return null;
            },
            else => return null,
        }
    }

    pub fn isObject(v: Value) bool {
        return v == .object or (v == .lazy and v.lazy[0] == '{');
    }

    pub fn isArray(v: Value) bool {
        return v == .array or (v == .lazy and v.lazy[0] == '[');
    }

    /// The first element of an array.
    pub fn first(v: Value) ?Value {
        var it = Fields.of(v);
        return if (v.isArray()) (it.next() orelse return null).value else null;
    }

    /// The elements of an array (none for anything else).
    pub fn items(v: Value, a: std.mem.Allocator) error{OutOfMemory}![]const Value {
        if (v == .array) return v.array;
        if (!v.isArray()) return &.{};
        var out: std.ArrayList(Value) = .empty;
        var it = Fields.of(v);
        while (it.next()) |f| try out.append(a, f.value);
        return out.items;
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
        var it = Fields.of(v orelse return &.{});
        if (!it.v.isArray()) return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        while (it.next()) |e| if (e.value == .string) try out.append(gpa, e.value.string);
        return out.toOwnedSlice(gpa);
    }
};

pub const Field = struct { key: []const u8, value: Value };

/// The fields of an object, or the elements of an array (key ""), parsed
/// or lazy; nothing for any other value.
pub const Fields = struct {
    v: Value,
    i: usize,

    pub fn of(v: Value) Fields {
        return .{ .v = v, .i = if (v == .lazy) 1 else 0 };
    }

    pub fn next(it: *Fields) ?Field {
        switch (it.v) {
            .object => |o| {
                if (it.i >= o.len) return null;
                it.i += 1;
                return o[it.i - 1];
            },
            .array => |x| {
                if (it.i >= x.len) return null;
                it.i += 1;
                return .{ .key = "", .value = x[it.i - 1] };
            },
            .lazy => |s| {
                // Checked by parseLazy: every step finds what it expects.
                it.skip(s);
                if (s[it.i] == ',') {
                    it.i += 1;
                    it.skip(s);
                }
                if (s[it.i] == '}' or s[it.i] == ']') return null;
                var key: []const u8 = "";
                if (s[0] == '{') {
                    const e = std.mem.findScalarPos(u8, s, it.i + 1, '"').?;
                    key = s[it.i + 1 .. e];
                    it.i = e + 1;
                    it.skip(s);
                    it.i += 1; // the colon
                    it.skip(s);
                }
                const from = it.i;
                it.i = endOf(s, from);
                const t = s[from..it.i];
                return .{ .key = key, .value = switch (t[0]) {
                    'n' => .null,
                    't' => .{ .bool = true },
                    'f' => .{ .bool = false },
                    '"' => .{ .string = t[1 .. t.len - 1] },
                    '{', '[' => .{ .lazy = t },
                    else => .{ .number = t },
                } };
            },
            else => return null,
        }
    }

    fn skip(it: *Fields, s: []const u8) void {
        while (s[it.i] == ' ' or s[it.i] == '\t' or s[it.i] == '\n' or s[it.i] == '\r') it.i += 1;
    }

    /// Where the value that begins at `from` ends.
    fn endOf(s: []const u8, from: usize) usize {
        switch (s[from]) {
            '"' => return std.mem.findScalarPos(u8, s, from + 1, '"').? + 1,
            '{', '[' => {
                var depth: usize = 0;
                var i = from;
                while (true) : (i += 1) switch (s[i]) {
                    '"' => i = std.mem.findScalarPos(u8, s, i + 1, '"').?,
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        depth -= 1;
                        if (depth == 0) return i + 1;
                    },
                    else => {},
                };
            },
            else => {
                var i = from;
                while (s[i] != ',' and s[i] != '}' and s[i] != ']' and s[i] != ' ' and s[i] != '\t' and s[i] != '\n' and s[i] != '\r') i += 1;
                return i;
            },
        }
    }
};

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

/// As `parse`, an object or array kept as its text (`src` must outlive the
/// value): the same syntax errors, the same answers.
pub fn parseLazy(gpa: std.mem.Allocator, src: []const u8) Error!Value {
    if (std.mem.findScalar(u8, src, '\\') != null) return parse(gpa, src);
    const t = std.mem.trim(u8, src, " \t\r\n");
    if (t.len == 0 or (t[0] != '{' and t[0] != '[')) return parse(gpa, src);
    var p = Parser{ .gpa = gpa, .s = t, .check = true };
    _ = try p.value(0);
    if (p.i != t.len) return error.Syntax;
    return .{ .lazy = t };
}

const Parser = struct {
    gpa: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    /// Only the syntax: nothing is kept.
    check: bool = false,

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
                    const x = try p.value(depth + 1);
                    if (!p.check) try items.append(p.gpa, x);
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
                return .{ .array = if (p.check) &.{} else try items.toOwnedSlice(p.gpa) };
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
                    const x = try p.value(depth + 1);
                    if (!p.check) try fields.append(p.gpa, .{ .key = k, .value = x });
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
                return .{ .object = if (p.check) &.{} else try fields.toOwnedSlice(p.gpa) };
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

test "lazy values answer as parsed ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const same = struct {
        fn f(al: std.mem.Allocator, x: Value, y: Value) !void {
            const t = std.testing;
            try t.expectEqual(x.isObject(), y.isObject());
            try t.expectEqual(x.isArray(), y.isArray());
            if (!x.isObject() and !x.isArray()) return t.expectEqualDeep(x, y);
            var i = Fields.of(x);
            var j = Fields.of(y);
            while (i.next()) |p| {
                const q = j.next().?;
                try t.expectEqualStrings(p.key, q.key);
                try f(al, p.value, q.value);
                if (x.isObject()) try f(al, x.get(p.key).?, y.get(p.key).?);
            }
            try t.expect(j.next() == null);
            try t.expect(y.get("not there") == null);
            try t.expectEqual((try x.items(al)).len, (try y.items(al)).len);
        }
    }.f;
    for ([_][]const u8{
        "{\"v\":1,\"seq\":-41,\"a\":\"x}],{\",\"b\":null,\"c\":{\"d\":[1,[2,{}],{\"e\":true}],\"f\":\"\"},\"g\":[],\"h\":false}",
        " { \"a\" : [ 1 , 2 ] , \"b\" : { } } \n",
        "[]",
        "{}",
        "[\"a\",\"b\"]",
        "{\"p\":\"/a\\nb\",\"q\":[1]}",
        "3",
    }) |src| {
        const x = try parse(a, src);
        const y = try parseLazy(a, src);
        try same(a, x, y);
        try std.testing.expectEqual((try Value.strings(x, a)).len, (try Value.strings(y, a)).len);
    }
    for ([_][]const u8{ "{\"a\":1", "{\"a\":1} x", "{\"a\" 1}", "{\"a\":}", "[1,]", "{\"a\":\"b}", "{\"a\":1]", "", "{" }) |src|
        try std.testing.expectError(error.Syntax, parseLazy(a, src));
}
