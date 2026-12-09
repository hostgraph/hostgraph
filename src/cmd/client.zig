//! Commands that run inside a session and talk to its supervisor over the
//! control socket (supervisor/control.zig): `checkpoint`, `end`, and `_step`
//! (internal, called by the bash step hooks; see supervisor/shellrc.zig).

const std = @import("std");
const sys = @import("../linux/sys.zig");
const control = @import("../supervisor/control.zig");

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    return 1;
}

/// Send a request to the supervisor of the caller's session. On error,
/// prints a message (unless quiet) and returns null.
fn request(txid_buf: []u8, msg: []const u8, reply: []u8, quiet: bool, what: []const u8) ?struct { txid: []const u8, reply: []const u8 } {
    const txid = control.sessionOf(0, txid_buf) orelse {
        if (!quiet) _ = fail("{s}: not in a Hostgraph session (start one with 'hostgraph begin')", .{what});
        return null;
    };
    const r = control.call(txid, msg, reply) catch |e| {
        if (!quiet) switch (e) {
            error.NotRunning => _ = fail("{s}: the supervisor of session {s} is not running", .{ what, control.shortId(txid) }),
            error.Io => _ = fail("{s}: cannot talk to the supervisor of session {s} (errno {d})", .{ what, control.shortId(txid), sys.last_errno }),
        };
        return null;
    };
    if (std.mem.startsWith(u8, r, "err ")) {
        if (!quiet) _ = fail("{s}: {s}", .{ what, r[4..] });
        return null;
    }
    return .{ .txid = txid, .reply = r };
}

pub fn checkpoint(gpa: std.mem.Allocator, args: []const [*:0]const u8) u8 {
    if (args.len == 0) return fail("usage: hostgraph checkpoint LABEL", .{});
    var msg: std.ArrayList(u8) = .empty;
    msg.appendSlice(gpa, "checkpoint\n") catch return 1;
    for (args, 0..) |a, i| {
        if (i > 0) msg.append(gpa, ' ') catch return 1;
        msg.appendSlice(gpa, std.mem.span(a)) catch return 1;
    }
    const label = msg.items["checkpoint\n".len..];
    var tb: [512]u8 = undefined;
    var rb: [256]u8 = undefined;
    const r = request(&tb, msg.items, &rb, false, "checkpoint") orelse return 1;
    // "ok <n> <seq>"
    var it = std.mem.tokenizeScalar(u8, r.reply, ' ');
    _ = it.next();
    const n = it.next() orelse "?";
    const seq = it.next() orelse "?";
    sys.stderrPrint("hostgraph: checkpoint {s} \"{s}\" (seq {s})\n", .{ n, label, seq });
    return 0;
}

pub fn end() u8 {
    var tb: [512]u8 = undefined;
    var rb: [256]u8 = undefined;
    const r = request(&tb, "end", &rb, false, "end") orelse return 1;
    sys.stderrPrint("hostgraph: ending session {s}\n", .{control.shortId(r.txid)});
    return 0;
}

/// `hostgraph _step start HISTNUM LINE` / `hostgraph _step end`. Silent: it
/// runs at every prompt.
pub fn step(gpa: std.mem.Allocator, args: []const [*:0]const u8) u8 {
    if (args.len == 0) return 2;
    const which = std.mem.span(args[0]);
    var tb: [512]u8 = undefined;
    var rb: [256]u8 = undefined;
    if (std.mem.eql(u8, which, "end")) {
        // `_step end [HISTNUM]`
        const msg = if (args.len >= 2)
            std.fmt.allocPrint(gpa, "step-end\n{s}", .{std.mem.span(args[1])}) catch return 1
        else
            "step-end";
        _ = request(&tb, msg, &rb, true, "_step") orelse return 1;
        return 0;
    }
    if (!std.mem.eql(u8, which, "start") or args.len < 3) return 2;
    const msg = std.fmt.allocPrint(gpa, "step-start\n{s}\n{s}", .{ std.mem.span(args[1]), std.mem.span(args[2]) }) catch return 1;
    _ = request(&tb, msg, &rb, true, "_step") orelse return 1;
    return 0;
}
