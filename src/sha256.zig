//! SHA-256 with the CPU's own instructions where it has them (found at run
//! time: the binary is built for any x86_64), else the standard library's.
//! A rollback reads and hashes everything a session touched, several times;
//! in plain code that is most of its time.

const std = @import("std");
const Std = std.crypto.hash.sha2.Sha256;

/// 0: not asked yet, 1: no, 2: yes.
var known = std.atomic.Value(u8).init(0);

fn cpuHas() bool {
    switch (known.load(.monotonic)) {
        0 => {},
        else => |x| return x == 2,
    }
    const max = cpuid(0, 0).a;
    const c1 = cpuid(1, 0).c;
    // SSSE3 (pshufb, palignr), SSE4.1; leaf 7: SHA.
    const yes = max >= 7 and c1 & (1 << 9) != 0 and c1 & (1 << 19) != 0 and cpuid(7, 0).b & (1 << 29) != 0;
    known.store(if (yes) 2 else 1, .monotonic);
    return yes;
}

fn cpuid(leaf: u32, sub: u32) struct { a: u32, b: u32, c: u32 } {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (sub),
    );
    return .{ .a = a, .b = b, .c = c };
}

pub const Sha256 = struct {
    s: [8]u32 = .{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 },
    buf: [64]u8 = undefined,
    n: usize = 0,
    len: u64 = 0,
    /// The standard library's, on a CPU without the instructions.
    soft: ?Std,

    pub fn init() Sha256 {
        return initWith(cpuHas());
    }

    fn initWith(hw: bool) Sha256 {
        return .{ .soft = if (hw) null else Std.init(.{}) };
    }

    pub fn update(h: *Sha256, data: []const u8) void {
        if (h.soft) |*x| return x.update(data);
        h.len += data.len;
        var d = data;
        if (h.n > 0) {
            const k = @min(64 - h.n, d.len);
            @memcpy(h.buf[h.n..][0..k], d[0..k]);
            h.n += k;
            d = d[k..];
            if (h.n < 64) return;
            blocks(&h.s, &h.buf);
            h.n = 0;
        }
        const whole = d.len & ~@as(usize, 63);
        if (whole > 0) blocks(&h.s, d[0..whole]);
        @memcpy(h.buf[0 .. d.len - whole], d[whole..]);
        h.n = d.len - whole;
    }

    pub fn final(h: *Sha256) [32]u8 {
        var out: [32]u8 = undefined;
        if (h.soft) |*x| {
            x.final(&out);
            return out;
        }
        h.buf[h.n] = 0x80;
        @memset(h.buf[h.n + 1 ..], 0);
        if (h.n + 1 > 56) {
            blocks(&h.s, &h.buf);
            @memset(&h.buf, 0);
        }
        std.mem.writeInt(u64, h.buf[56..64], h.len * 8, .big);
        blocks(&h.s, &h.buf);
        for (h.s, 0..) |w, i| std.mem.writeInt(u32, out[4 * i ..][0..4], w, .big);
        return out;
    }

    pub fn finalHex(h: *Sha256) [64]u8 {
        return std.fmt.bytesToHex(h.final(), .lower);
    }
};

/// Whole 64-byte blocks, by the SHA instructions (src/sha256ni.zig, an
/// object of its own: the rest is built for any x86_64).
extern fn hg_sha256_blocks(s: *[8]u32, data: [*]const u8, len: usize) callconv(.c) void;

fn blocks(s: *[8]u32, data: []const u8) void {
    hg_sha256_blocks(s, data.ptr, data.len);
}

test "the same hashes as the standard library's, any length, any split" {
    const t = std.testing;
    var rnd = std.Random.DefaultPrng.init(3);
    const r = rnd.random();
    var data: [5000]u8 = undefined;
    r.bytes(&data);
    for ([_]bool{ false, true }) |hw| {
        if (hw and !cpuHas()) return error.SkipZigTest;
        for (0..1200) |k| {
            const d = data[0..if (k < 300) k else r.uintLessThan(usize, data.len)];
            var h = Sha256.initWith(hw);
            var off: usize = 0;
            while (off < d.len) {
                const n = @min(d.len - off, 1 + r.uintLessThan(usize, 200));
                h.update(d[off..][0..n]);
                off += n;
            }
            var want: [32]u8 = undefined;
            Std.hash(d, &want, .{});
            try t.expectEqualSlices(u8, &want, &h.final());
        }
    }
}
