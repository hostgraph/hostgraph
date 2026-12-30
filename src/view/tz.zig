//! Local time without libc: a TZif reader (RFC 8536, /etc/localtime or
//! /usr/share/zoneinfo/<TZ>) and the POSIX TZ rules in its footer (or in
//! $TZ itself), enough to print a timestamp in the viewer's zone. Pure: the
//! caller reads the file. Unknown or broken data falls back to UTC.

const std = @import("std");

pub const Type = struct { off: i32, abbr: []const u8 };

/// POSIX TZ string ("CET-1CEST,M3.5.0,M10.5.0/3"); only the `M` rule form.
pub const Posix = struct {
    std_abbr: []const u8,
    std_off: i32, // seconds east of UTC
    dst_abbr: ?[]const u8 = null,
    dst_off: i32 = 0,
    start: ?Rule = null,
    end: ?Rule = null,

    pub const Rule = struct { month: u8, week: u8, wday: u8, time: i32 };
};

pub const Zone = struct {
    times: []const i64 = &.{},
    idx: []const u8 = &.{},
    types: []const Type = &.{},
    posix: ?Posix = null,

    pub const utc = Zone{ .posix = .{ .std_abbr = "UTC", .std_off = 0 } };

    pub fn at(z: *const Zone, t: i64) Type {
        if (z.times.len > 0 and t >= z.times[0] and (t < z.times[z.times.len - 1] or z.posix == null)) {
            // Last transition at or before t.
            var lo: usize = 0;
            var hi: usize = z.times.len;
            while (hi - lo > 1) {
                const mid = (lo + hi) / 2;
                if (z.times[mid] <= t) lo = mid else hi = mid;
            }
            return z.types[z.idx[lo]];
        }
        if (z.posix) |p| {
            if (z.times.len == 0 or t >= z.times[z.times.len - 1]) return posixAt(p, t);
        }
        if (z.types.len > 0) return z.types[0];
        return .{ .off = 0, .abbr = "UTC" };
    }
};

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// Parse a TZif file. Slices point into `data` and `a`.
pub fn parseTzif(a: std.mem.Allocator, data: []const u8) !Zone {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return error.Bad;
    var off: usize = 0;
    var tsize: usize = 4;
    if (data[4] >= '2') {
        // Skip the v1 block, use the 64-bit one.
        const c = counts(data[0..44]);
        off = 44 + c.timecnt * 4 + c.timecnt + c.typecnt * 6 + c.charcnt + c.leapcnt * 8 + c.isstdcnt + c.isutcnt;
        if (data.len < off + 44 or !std.mem.eql(u8, data[off .. off + 4], "TZif")) return error.Bad;
        tsize = 8;
    }
    const c = counts(data[off .. off + 44]);
    var p = off + 44;
    const need = c.timecnt * tsize + c.timecnt + c.typecnt * 6 + c.charcnt;
    if (data.len < p + need or c.typecnt == 0) return error.Bad;
    const times = try a.alloc(i64, c.timecnt);
    for (times, 0..) |*t, i| {
        const b = data[p + i * tsize ..];
        t.* = if (tsize == 8) std.mem.readInt(i64, b[0..8], .big) else @as(i32, @bitCast(be32(b)));
    }
    p += c.timecnt * tsize;
    const idx = data[p .. p + c.timecnt];
    for (idx) |x| if (x >= c.typecnt) return error.Bad;
    p += c.timecnt;
    const tdata = data[p .. p + c.typecnt * 6];
    p += c.typecnt * 6;
    const chars = data[p .. p + c.charcnt];
    p += c.charcnt;
    const types = try a.alloc(Type, c.typecnt);
    for (types, 0..) |*ty, i| {
        const r = tdata[i * 6 ..];
        const ai = r[5];
        const abbr = if (ai < chars.len) std.mem.sliceTo(chars[ai..], 0) else "";
        ty.* = .{ .off = @bitCast(be32(r)), .abbr = abbr };
    }
    var z = Zone{ .times = times, .idx = idx, .types = types };
    if (tsize == 8) {
        p += c.leapcnt * 12 + c.isstdcnt + c.isutcnt;
        if (p < data.len and data[p] == '\n') {
            const rest = data[p + 1 ..];
            if (std.mem.findScalar(u8, rest, '\n')) |e| z.posix = parsePosix(rest[0..e]) catch null;
        }
    }
    return z;
}

const Counts = struct { isutcnt: usize, isstdcnt: usize, leapcnt: usize, timecnt: usize, typecnt: usize, charcnt: usize };

fn counts(h: []const u8) Counts {
    return .{
        .isutcnt = be32(h[20..]),
        .isstdcnt = be32(h[24..]),
        .leapcnt = be32(h[28..]),
        .timecnt = be32(h[32..]),
        .typecnt = be32(h[36..]),
        .charcnt = be32(h[40..]),
    };
}

const Px = struct {
    s: []const u8,
    i: usize = 0,

    fn abbr(x: *Px) ![]const u8 {
        if (x.i < x.s.len and x.s[x.i] == '<') {
            const e = std.mem.findScalarPos(u8, x.s, x.i, '>') orelse return error.Bad;
            const r = x.s[x.i + 1 .. e];
            x.i = e + 1;
            return r;
        }
        const st = x.i;
        while (x.i < x.s.len and std.ascii.isAlphabetic(x.s[x.i])) x.i += 1;
        if (x.i - st < 3) return error.Bad;
        return x.s[st..x.i];
    }

    fn num(x: *Px) !i32 {
        const st = x.i;
        while (x.i < x.s.len and std.ascii.isDigit(x.s[x.i])) x.i += 1;
        if (x.i == st) return error.Bad;
        return std.fmt.parseInt(i32, x.s[st..x.i], 10) catch error.Bad;
    }

    /// [+-]hh[:mm[:ss]] in seconds.
    fn time(x: *Px) !i32 {
        var sign: i32 = 1;
        if (x.i < x.s.len and (x.s[x.i] == '+' or x.s[x.i] == '-')) {
            if (x.s[x.i] == '-') sign = -1;
            x.i += 1;
        }
        var v = try x.num() * 3600;
        if (x.i < x.s.len and x.s[x.i] == ':') {
            x.i += 1;
            v += try x.num() * 60;
            if (x.i < x.s.len and x.s[x.i] == ':') {
                x.i += 1;
                v += try x.num();
            }
        }
        return sign * v;
    }

    fn rule(x: *Px) !Posix.Rule {
        if (x.i >= x.s.len or x.s[x.i] != 'M') return error.Unsupported;
        x.i += 1;
        const m = try x.num();
        if (x.i >= x.s.len or x.s[x.i] != '.') return error.Bad;
        x.i += 1;
        const w = try x.num();
        if (x.i >= x.s.len or x.s[x.i] != '.') return error.Bad;
        x.i += 1;
        const d = try x.num();
        if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return error.Bad;
        var t: i32 = 2 * 3600;
        if (x.i < x.s.len and x.s[x.i] == '/') {
            x.i += 1;
            t = try x.time();
        }
        return .{ .month = @intCast(m), .week = @intCast(w), .wday = @intCast(d), .time = t };
    }
};

pub fn parsePosix(s: []const u8) !Posix {
    var x = Px{ .s = s };
    var p = Posix{ .std_abbr = try x.abbr(), .std_off = 0 };
    p.std_off = -(try x.time()); // POSIX offsets are west of UTC
    if (x.i == x.s.len) return p;
    p.dst_abbr = try x.abbr();
    p.dst_off = p.std_off + 3600;
    if (x.i < x.s.len and x.s[x.i] != ',') p.dst_off = -(try x.time());
    if (x.i >= x.s.len) return error.Unsupported; // DST without rules
    if (x.s[x.i] != ',') return error.Bad;
    x.i += 1;
    p.start = try x.rule();
    if (x.i >= x.s.len or x.s[x.i] != ',') return error.Bad;
    x.i += 1;
    p.end = try x.rule();
    return p;
}

/// Days since the epoch of a date (Howard Hinnant).
pub fn daysFromCivil(y: i64, m: i64, d: i64) i64 {
    const yy = if (m <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { y: i64, m: u8, d: u8, hh: u8, mm: u8, ss: u8 };

pub fn civil(t: i64) Civil {
    const days = @divFloor(t, 86400);
    const sod: u64 = @intCast(@mod(t, 86400));
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return .{ .y = y, .m = @intCast(m), .d = @intCast(d), .hh = @intCast(sod / 3600), .mm = @intCast(sod % 3600 / 60), .ss = @intCast(sod % 60) };
}

/// Local seconds since the epoch at which rule r fires in year y (local
/// wall clock of the offset in force before the switch).
fn ruleLocal(y: i64, r: Posix.Rule) i64 {
    const first = daysFromCivil(y, r.month, 1);
    const wday_first: i64 = @mod(first + 4, 7); // 1970-01-01 was a Thursday
    var day = first + @mod(@as(i64, r.wday) - wday_first, 7) + (@as(i64, r.week) - 1) * 7;
    const next_month = if (r.month == 12) daysFromCivil(y + 1, 1, 1) else daysFromCivil(y, r.month + 1, 1);
    while (day >= next_month) day -= 7; // week 5 = last
    return day * 86400 + r.time;
}

fn posixAt(p: Posix, t: i64) Type {
    const dst_abbr = p.dst_abbr orelse return .{ .off = p.std_off, .abbr = p.std_abbr };
    const s = p.start orelse return .{ .off = p.std_off, .abbr = p.std_abbr };
    const e = p.end orelse return .{ .off = p.std_off, .abbr = p.std_abbr };
    const y = civil(t + p.std_off).y;
    const start = ruleLocal(y, s) - p.std_off; // UTC
    const end = ruleLocal(y, e) - p.dst_off;
    const in_dst = if (start < end) (t >= start and t < end) else (t >= start or t < end); // southern hemisphere
    return if (in_dst) .{ .off = p.dst_off, .abbr = dst_abbr } else .{ .off = p.std_off, .abbr = p.std_abbr };
}

/// "2026-12-09 01:31 CET" (with seconds if `seconds`).
pub fn format(buf: []u8, z: *const Zone, t: i64, seconds: bool) []const u8 {
    const ty = z.at(t);
    const c = civil(t + ty.off);
    const abbr = if (ty.abbr.len > 0) ty.abbr else "?";
    if (seconds) return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s}", .{ @as(u64, @intCast(c.y)), c.m, c.d, c.hh, c.mm, c.ss, abbr }) catch "?";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} {s}", .{ @as(u64, @intCast(c.y)), c.m, c.d, c.hh, c.mm, abbr }) catch "?";
}

test "posix rules" {
    const p = try parsePosix("CET-1CEST,M3.5.0,M10.5.0/3");
    try std.testing.expectEqual(@as(i32, 3600), p.std_off);
    try std.testing.expectEqual(@as(i32, 7200), p.dst_off);
    const z = Zone{ .posix = p };
    var b: [64]u8 = undefined;
    // 2026-12-09T00:31:20Z -> winter.
    try std.testing.expectEqualStrings("2026-12-09 01:31 CET", format(&b, &z, 1796776280, false));
    // 2026-07-01T12:00:00Z -> summer.
    try std.testing.expectEqualStrings("2026-07-01 14:00:00 CEST", format(&b, &z, 1782907200, true));
    // DST starts 2026-03-29 01:00Z: one second before and at.
    try std.testing.expectEqualStrings("CET", z.at(1774746000 - 1).abbr);
    try std.testing.expectEqualStrings("CEST", z.at(1774746000).abbr);
    // Ends 2026-10-25 01:00Z.
    try std.testing.expectEqualStrings("CEST", z.at(1792890000 - 1).abbr);
    try std.testing.expectEqualStrings("CET", z.at(1792890000).abbr);
    // Southern hemisphere and <+0530>-style names.
    const au = Zone{ .posix = try parsePosix("AEST-10AEDT,M10.1.0,M4.1.0/3") };
    try std.testing.expectEqualStrings("AEDT", au.at(1796776280).abbr);
    const in = Zone{ .posix = try parsePosix("<+0530>-5:30") };
    try std.testing.expectEqualStrings("2026-12-09 06:01 +0530", format(&b, &in, 1796776280, false));
    try std.testing.expectEqualStrings("2026-12-09 00:31 UTC", format(&b, &Zone.utc, 1796776280, false));
}

test "tzif" {
    // A v2 file with one transition (to +01:00 "ONE" at t=1000) and a footer.
    var f: std.ArrayList(u8) = .empty;
    defer f.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    const hdr = struct {
        fn put(l: *std.ArrayList(u8), al: std.mem.Allocator, ver: u8, timecnt: u32, typecnt: u32, charcnt: u32) !void {
            try l.appendSlice(al, "TZif");
            try l.append(al, ver);
            try l.appendNTimes(al, 0, 15);
            for ([_]u32{ 0, 0, 0, timecnt, typecnt, charcnt }) |v| {
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, v, .big);
                try l.appendSlice(al, &b);
            }
        }
    };
    // v1 block: no transitions, one type.
    try hdr.put(&f, a, '2', 0, 1, 4);
    try f.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0 });
    try f.appendSlice(a, "UTC\x00");
    // v2 block.
    try hdr.put(&f, a, '2', 1, 2, 8);
    var t8: [8]u8 = undefined;
    std.mem.writeInt(i64, &t8, 1000, .big);
    try f.appendSlice(a, &t8);
    try f.append(a, 1);
    try f.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0 }); // UTC, abbr 0
    try f.appendSlice(a, &.{ 0, 0, 0x0e, 0x10, 0, 4 }); // +3600, abbr 4
    try f.appendSlice(a, "UTC\x00ONE\x00");
    try f.appendSlice(a, "\n<ONE>-1\n");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const z = try parseTzif(arena.allocator(), f.items);
    try std.testing.expectEqualStrings("UTC", z.at(999).abbr);
    try std.testing.expectEqualStrings("ONE", z.at(1000).abbr);
    try std.testing.expectEqual(@as(i32, 3600), z.at(5_000_000_000).off); // footer
    try std.testing.expectError(error.Bad, parseTzif(arena.allocator(), "TZif2"));
}
