//! An arena that gives large blocks back. A table or list that grows in a
//! plain arena leaves every smaller copy of itself behind; over the log of
//! a large session that is as much memory again as the data. Here a block
//! of BIG bytes or more is its own mapping, freed or grown in place when
//! its owner frees or grows it; the rest is an ordinary arena.

const std = @import("std");
const Alignment = std.mem.Alignment;

pub const BIG = 64 << 10;
const page = std.heap.page_allocator;

pub const BigArena = struct {
    arena: std.heap.ArenaAllocator,
    big: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) BigArena {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(b: *BigArena) void {
        for (b.big.items) |x| page.rawFree(x, .fromByteUnits(std.heap.page_size_min), @returnAddress());
        b.big.deinit(b.arena.child_allocator);
        b.arena.deinit();
    }

    pub fn allocator(b: *BigArena) std.mem.Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn find(b: *BigArena, mem: []u8) ?usize {
        var i = b.big.items.len;
        while (i > 0) {
            i -= 1;
            if (b.big.items[i].ptr == mem.ptr) return i;
        }
        return null;
    }

    fn alloc(ctx: *anyopaque, len: usize, al: Alignment, ra: usize) ?[*]u8 {
        const b: *BigArena = @ptrCast(@alignCast(ctx));
        if (len < BIG or al.toByteUnits() > std.heap.page_size_min) return b.arena.allocator().rawAlloc(len, al, ra);
        b.big.ensureUnusedCapacity(b.arena.child_allocator, 1) catch return null;
        const p = page.rawAlloc(len, al, ra) orelse return null;
        b.big.appendAssumeCapacity(p[0..len]);
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, al: Alignment, n: usize, ra: usize) bool {
        const b: *BigArena = @ptrCast(@alignCast(ctx));
        const i = (if (mem.len >= BIG) b.find(mem) else null) orelse {
            // Growing past BIG: a mapping of its own.
            if (n >= BIG) return false;
            return b.arena.allocator().rawResize(mem, al, n, ra);
        };
        // Below BIG it would not be found again.
        if (n < BIG or !page.rawResize(mem, al, n, ra)) return false;
        b.big.items[i] = mem.ptr[0..n];
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        const b: *BigArena = @ptrCast(@alignCast(ctx));
        const i = (if (mem.len >= BIG) b.find(mem) else null) orelse return if (resize(ctx, mem, al, n, ra)) mem.ptr else null;
        if (n < BIG) return null;
        const p = page.rawRemap(mem, al, n, ra) orelse return null;
        b.big.items[i] = p[0..n];
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, al: Alignment, ra: usize) void {
        const b: *BigArena = @ptrCast(@alignCast(ctx));
        if (mem.len >= BIG) if (b.find(mem)) |i| {
            page.rawFree(mem, al, ra);
            _ = b.big.swapRemove(i);
            return;
        };
        b.arena.allocator().rawFree(mem, al, ra);
    }
};

test "blocks of every size keep their content, large ones are given back" {
    const t = std.testing;
    var b = BigArena.init(t.allocator);
    defer b.deinit();
    const a = b.allocator();
    var rnd = std.Random.DefaultPrng.init(7);
    const x = rnd.random();
    var have: std.ArrayList(struct { m: []u8, c: u8 }) = .empty;
    defer have.deinit(t.allocator);
    for (0..4000) |k| {
        const n = 1 + x.uintLessThan(usize, if (k % 8 == 0) 5 * BIG else 300);
        switch (x.uintLessThan(u8, 4)) {
            0, 1 => {
                const m = try a.alloc(u8, n);
                @memset(m, @truncate(k));
                try have.append(t.allocator, .{ .m = m, .c = @truncate(k) });
            },
            2 => if (have.items.len > 0) {
                const e = &have.items[x.uintLessThan(usize, have.items.len)];
                const old = e.m.len;
                e.m = try a.realloc(e.m, n);
                for (e.m[0..@min(old, n)]) |c| try t.expectEqual(e.c, c);
                @memset(e.m, e.c);
            },
            else => if (have.items.len > 0) {
                const e = have.swapRemove(x.uintLessThan(usize, have.items.len));
                for (e.m) |c| try t.expectEqual(e.c, c);
                a.free(e.m);
            },
        }
    }
    var big: usize = 0;
    for (have.items) |e| {
        for (e.m) |c| try t.expectEqual(e.c, c);
        big += @intFromBool(e.m.len >= BIG);
    }
    try t.expectEqual(big, b.big.items.len);
    // A list that grows leaves nothing behind.
    var l: std.ArrayList(u64) = .empty;
    for (0..200_000) |k| try l.append(a, k);
    try t.expectEqual(big + 1, b.big.items.len);
    for (l.items, 0..) |v, k| try t.expectEqual(k, v);
}
