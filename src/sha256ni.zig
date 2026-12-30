//! The standard library's SHA-256 built for a CPU with the SHA instructions
//! and AVX2 (build.zig), called only on one (sha256.zig asks first).
const Sha256 = @import("std").crypto.hash.sha2.Sha256;

export fn hg_sha256_update(h: *Sha256, data: [*]const u8, len: usize) callconv(.c) void {
    h.update(data[0..len]);
}

export fn hg_sha256_final(h: *Sha256, out: *[32]u8) callconv(.c) void {
    h.final(out);
}
