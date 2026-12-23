//! SHA-256 by the CPU's SHA instructions: built for a CPU that has them
//! (build.zig), called only on one (sha256.zig asks first).

const V = @Vector(4, u32);

const K = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

/// Whole 64-byte blocks, by the SHA instructions.
export fn hg_sha256_blocks(s: *[8]u32, data: [*]const u8, len: usize) callconv(.c) void {
    const swap: @Vector(16, u8) = .{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12 };
    var x: V = .{ s[5], s[4], s[1], s[0] };
    var y: V = .{ s[7], s[6], s[3], s[2] };
    var off: usize = 0;
    while (off < len) : (off += 64) {
        const x0 = x;
        const y0 = y;
        var w: [16]V = undefined;
        inline for (0..4) |k| {
            w[k] = asm ("pshufb %[m], %[v]"
                : [v] "=x" (-> V),
                : [_] "0" (@as(V, @bitCast(data[off + 16 * k ..][0..16].*))),
                  [m] "x" (swap),
            );
        }
        inline for (0..16) |k| {
            if (k < 12) {
                var t = w[k];
                w[k + 4] = asm (
                    \\ sha256msg1 %[b], %[t]
                    \\ movdqa %[d], %[r]
                    \\ palignr $0x4, %[c], %[r]
                    \\ paddd %[t], %[r]
                    \\ sha256msg2 %[d], %[r]
                    : [t] "=&x" (t),
                      [r] "=&x" (-> V),
                    : [_] "0" (t),
                      [b] "x" (w[k + 1]),
                      [c] "x" (w[k + 2]),
                      [d] "x" (w[k + 3]),
                );
            }
            const kw: V = w[k] +% @as(V, K[4 * k ..][0..4].*);
            y = asm ("sha256rnds2 %[x], %[y]"
                : [y] "=x" (-> V),
                : [_] "0" (y),
                  [x] "x" (x),
                  [_] "{xmm0}" (kw),
            );
            x = asm ("sha256rnds2 %[y], %[x]"
                : [x] "=x" (-> V),
                : [_] "0" (x),
                  [y] "x" (y),
                  [_] "{xmm0}" (@as(V, .{ kw[2], kw[3], 0, 0 })),
            );
        }
        x +%= x0;
        y +%= y0;
    }
    s.* = .{ x[3], x[2], y[3], y[2], x[1], x[0], y[1], y[0] };
}
