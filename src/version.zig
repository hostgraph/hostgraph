//! The release version, set at build time (`zig build -Dversion=X`; default
//! in build.zig). `version` is the bare string meta.json and rollback.sh
//! record; `line` is what `hostgraph --version` prints.

const builtin = @import("builtin");
const options = @import("build_options");

pub const version: []const u8 = options.version;

pub const line = "hostgraph " ++ version ++ " (" ++ @tagName(builtin.cpu.arch) ++ "-" ++
    @tagName(builtin.os.tag) ++ ", zig " ++ builtin.zig_version_string ++ ")";

test "version line" {
    const std = @import("std");
    try std.testing.expect(version.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, line, "hostgraph " ++ version ++ " ("));
    try std.testing.expect(std.mem.endsWith(u8, line, ", zig " ++ builtin.zig_version_string ++ ")"));
}
