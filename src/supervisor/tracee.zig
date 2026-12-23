//! Reading syscall arguments out of the tracee's memory.
//!
//! Every read must be followed by SECCOMP_IOCTL_NOTIF_ID_VALID before the
//! data is trusted: if the tracee died and its pid was reused, we may have
//! read another process's memory.

const std = @import("std");
const sys = @import("../linux/sys.zig");

/// Fault: the program's own address (its call fails with EFAULT), or it is
/// gone. Look: we could not read it (`sys.last_errno`).
pub const ReadError = error{ Fault, TooLong, Look };

fn vmRead(pid: i32, buf: []u8, addr: u64) ReadError!usize {
    return sys.processVmRead(pid, buf, addr) catch switch (sys.last_errno) {
        sys.EFAULT, sys.ESRCH => error.Fault,
        else => error.Look,
    };
}

/// Read a NUL-terminated string at `addr` into buf; returns it without the
/// NUL. Reads page by page so a string ending just before an unmapped page is
/// still read.
pub fn readString(pid: i32, addr: u64, buf: []u8) ReadError![]u8 {
    if (addr == 0) return error.Fault;
    var got: usize = 0;
    var a: u64 = addr;
    while (got < buf.len) {
        const page_left: usize = @intCast(4096 - (a % 4096));
        const want = @min(page_left, buf.len - got);
        const n = try vmRead(pid, buf[got .. got + want], a);
        if (n == 0) return error.Fault;
        if (std.mem.findScalar(u8, buf[got .. got + n], 0)) |i| return buf[0 .. got + i];
        got += n;
        a += n;
    }
    return error.TooLong;
}

/// Read exactly buf.len bytes.
pub fn readBytes(pid: i32, addr: u64, buf: []u8) ReadError!void {
    if (addr == 0) return error.Fault;
    const n = try vmRead(pid, buf, addr);
    if (n != buf.len) return error.Fault;
}

pub const MAX_ARGS = 256;
pub const MAX_ARGV_BYTES = 16 * 1024;
pub const MAX_ARG_LEN = 4096;

pub const Argv = struct {
    args: [][]const u8,
    truncated: bool,
};

/// Read an argv array (NULL-terminated array of string pointers). Stops at
/// MAX_ARGS entries or MAX_ARGV_BYTES total and reports truncation.
pub fn readArgv(pid: i32, addr: u64, arena: std.mem.Allocator) !Argv {
    var list: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    var truncated = false;
    if (addr == 0) return .{ .args = try list.toOwnedSlice(arena), .truncated = false };
    var i: usize = 0;
    while (true) : (i += 1) {
        if (i >= MAX_ARGS) {
            truncated = true;
            break;
        }
        var pbytes: [8]u8 = undefined;
        readBytes(pid, addr + i * 8, &pbytes) catch return error.Fault;
        const p = std.mem.readInt(u64, &pbytes, .little);
        if (p == 0) break;
        var sbuf: [MAX_ARG_LEN]u8 = undefined;
        const s = readString(pid, p, &sbuf) catch |e| switch (e) {
            error.TooLong => blk: {
                truncated = true;
                break :blk sbuf[0..];
            },
            else => return error.Fault,
        };
        if (total + s.len > MAX_ARGV_BYTES) {
            truncated = true;
            break;
        }
        total += s.len;
        try list.append(arena, try arena.dupe(u8, s));
    }
    return .{ .args = try list.toOwnedSlice(arena), .truncated = truncated };
}

pub fn idValid(listener: sys.fd_t, id: u64) bool {
    var v = id;
    _ = sys.ioctl(listener, sys.SECCOMP_IOCTL_NOTIF_ID_VALID, @intFromPtr(&v)) catch return false;
    return true;
}
