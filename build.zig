const std = @import("std");

// Hostgraph ships one static x86_64 Linux binary without libc. `zig build`
// cross-compiles it from any host. `zig build test` runs the unit tests on the
// host: only pure modules (no syscalls) are part of the unit tests, so they run
// anywhere, including macOS. Everything that needs a Linux kernel is covered by
// the e2e suite (test/e2e, run as root on the sandbox or matrix VMs).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none },
    });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });

    // The release version (`hostgraph --version`, meta.json, rollback.sh).
    // scripts/release.sh passes the tag without its leading "v".
    const version = b.option([]const u8, "version", "release version (default 0.1.0-alpha.1-dev)") orelse "0.1.0-alpha.1-dev";
    for (version) |c| switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '.', '-', '+' => {},
        else => std.debug.panic("-Dversion: only [0-9A-Za-z.+-] allowed, got '{s}'", .{version}),
    };
    // Test hooks (src/testhooks.zig): failpoints and the other `--test-*`
    // options. Off by default and in releases; test/remote.sh and the
    // crash and boot tests build with -Dtest-hooks.
    const test_hooks = b.option(bool, "test-hooks", "test hooks: failpoints and the other --test-* options (default off)") orelse false;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(bool, "test_hooks", test_hooks);

    const exe = b.addExecutable(.{
        .name = "hostgraph",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
        }),
    });
    exe.root_module.addOptions("build_options", build_options);
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);
    // `hgr`: short name for interactive use, a symlink to the same binary.
    const hgr = b.addSystemCommand(&.{ "ln", "-sfn", "hostgraph", "hgr" });
    hgr.setCwd(.{ .relative = .{ .base = .install_bin } });
    hgr.step.dependOn(&install_exe.step);
    b.getInstallStep().dependOn(&hgr.step);

    // Test helper used by e2e scenarios: issues syscalls that coreutils does not
    // (openat2, O_TMPFILE + linkat, io_uring_setup, legacy syscall numbers, ...).
    const sys_mod = b.createModule(.{
        .root_source_file = b.path("src/linux/sys.zig"),
        .target = target,
        .optimize = optimize,
    });
    const helper = b.addExecutable(.{
        .name = "hg-testhelper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/helpers/testhelper.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = false,
            .imports = &.{
                .{ .name = "sys", .module = sys_mod },
                .{ .name = "landlock", .module = b.createModule(.{
                    .root_source_file = b.path("src/landlock.zig"),
                    .target = target,
                    .optimize = optimize,
                }) },
            },
        }),
    });
    b.installArtifact(helper);

    const unit = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/unit_tests.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    unit.root_module.addOptions("build_options", build_options);
    const run_unit = b.addRunArtifact(unit);
    const test_step = b.step("test", "Run unit tests (no root, any host)");
    test_step.dependOn(&run_unit.step);
}
