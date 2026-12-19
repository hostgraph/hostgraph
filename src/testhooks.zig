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
