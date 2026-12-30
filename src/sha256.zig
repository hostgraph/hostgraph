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
    const c1 = cpuid(1, 0).c;
    // AVX2 as the kernel lets it be used (OSXSAVE, XCR0: xmm and ymm), SHA.
    const b7 = if (cpuid(0, 0).a >= 7) cpuid(7, 0).b else 0;
    const yes = c1 & (1 << 27) != 0 and xcr0() & 6 == 6 and b7 & (1 << 5) != 0 and b7 & (1 << 29) != 0;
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

fn xcr0() u32 {
    return asm volatile ("xgetbv"
        : [a] "={eax}" (-> u32),
        : [c] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
}

pub const Sha256 = struct {
    h: Std = .init(.{}),
    hw: bool,

    pub fn init() Sha256 {
        return .{ .hw = cpuHas() };
    }

    pub fn update(x: *Sha256, data: []const u8) void {
        if (x.hw) hg_sha256_update(&x.h, data.ptr, data.len) else x.h.update(data);
    }

    pub fn final(x: *Sha256) [32]u8 {
        var out: [32]u8 = undefined;
        if (x.hw) hg_sha256_final(&x.h, &out) else x.h.final(&out);
        return out;
    }

    pub fn finalHex(h: *Sha256) [64]u8 {
        return std.fmt.bytesToHex(h.final(), .lower);
    }
};

/// src/sha256ni.zig, an object of its own: the rest is built for any x86_64.
extern fn hg_sha256_update(h: *Std, data: [*]const u8, len: usize) callconv(.c) void;
extern fn hg_sha256_final(h: *Std, out: *[32]u8) callconv(.c) void;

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
            var h = Sha256{ .hw = hw };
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
