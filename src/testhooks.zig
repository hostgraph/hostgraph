//! Test hooks: the `--test-*` options (failpoints and their modifiers, a
//! test sshd standing for the host's, try without its watcher) and the
//! `_crypttab` and `_risk-zone` commands. Only a build with
//! `-Dtest-hooks` has them (test/remote.sh, the crash and boot tests);
//! any other build (scripts/release.sh) refuses one with exit 2, never
//! ignores it: a harness run against a release build fails, it does not
//! pass on nothing.

const std = @import("std");
const sys = @import("linux/sys.zig");

pub const on: bool = @import("build_options").test_hooks;

/// Every `--test-*` option, with the commands that parse it. main.zig
/// refuses any `--test-*` before `--` in a build without hooks; each
/// parser checks its own too. The test below fails when a command
/// parses an option this list lacks, or the list names one nobody
/// parses.
pub const options = [_]struct { opt: []const u8, cmds: []const u8 }{
    .{ .opt = "--test-apt-config", .cmds = "trace, begin, try; rollback" },
    .{ .opt = "--test-confirm-ms", .cmds = "try" },
    .{ .opt = "--test-max-ms", .cmds = "try" },
    .{ .opt = "--test-crash-at", .cmds = "try (watcher-after-decision, after-marker), confirm (after-decision), rollback, recover" },
    .{ .opt = "--test-crash-mode", .cmds = "try, confirm, rollback" },
    .{ .opt = "--test-rollback-crash-at", .cmds = "try (the watcher's rollback)" },
    .{ .opt = "--test-rollback-crash-wait", .cmds = "try (the watcher's rollback)" },
    .{ .opt = "--test-crash-wait", .cmds = "rollback" },
    .{ .opt = "--test-hang-end", .cmds = "trace, begin, try" },
    .{ .opt = "--test-no-watcher", .cmds = "try" },
    .{ .opt = "--test-refuse-getfd", .cmds = "try" },
    .{ .opt = "--test-ssh-units", .cmds = "try, rollback" },
    .{ .opt = "--test-sshd-config", .cmds = "try, rollback" },
    .{ .opt = "--test-watcher-slow", .cmds = "try" },
};

/// `what` is a test hook: in a build without them, refuse (exit 2).
pub fn check(what: []const u8) void {
    if (on) return;
    sys.stderrPrint("hostgraph: {s}: a test hook, and this binary was built without them (zig build -Dtest-hooks)\n", .{what});
    sys.exit(2);
}

/// `arg` names a test option.
pub fn isOption(arg: []const u8) bool {
    return std.mem.startsWith(u8, arg, "--test-");
}

/// The `"--test-..."` literals in `src`.
fn literals(a: std.mem.Allocator, src: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, "\"--test-")) |k| {
        const end = std.mem.indexOfScalarPos(u8, src, k + 1, '"') orelse break;
        const lit = src[k + 1 .. end];
        // An option name alone (not a message that quotes one).
        var name = lit.len > "--test-".len;
        for (lit) |c| if (!(c == '-' or (c >= 'a' and c <= 'z'))) {
            name = false;
        };
        if (name) try out.append(a, lit);
        i = end + 1;
    }
    return out.items;
}

test "every --test-* option a command parses is listed, and every listed one is parsed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const srcs = [_][]const u8{ @embedFile("cmd/supervise.zig"), @embedFile("cmd/confirm.zig"), @embedFile("cmd/rollback.zig"), @embedFile("main.zig") };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (srcs) |src| for (try literals(a, src)) |lit| {
        try seen.put(a, lit, {});
        var listed = false;
        for (options) |o| if (std.mem.eql(u8, o.opt, lit)) {
            listed = true;
        };
        if (!listed) std.debug.print("not in testhooks.options: {s}\n", .{lit});
        try std.testing.expect(listed);
    };
    for (options) |o| {
        if (!seen.contains(o.opt)) std.debug.print("listed, parsed nowhere: {s}\n", .{o.opt});
        try std.testing.expect(seen.contains(o.opt));
    }
}
