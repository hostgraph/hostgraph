//! hostgraph CLI: subcommand dispatch. Per-command code is in src/cmd/.

const std = @import("std");
const sys = @import("linux/sys.zig");
const session = @import("supervisor/session.zig");
const probe = @import("probe.zig");
const json = @import("events/json.zig");
const supervise = @import("cmd/supervise.zig");
const client = @import("cmd/client.zig");
const view = @import("cmd/view.zig");
const rollback = @import("cmd/rollback.zig");

const usage =
    \\usage:
++ supervise.usage_trace ++
    \\  hostgraph checkpoint LABEL     inside a session: mark a point
    \\  hostgraph end                  inside a shell session: end it
    \\
++ view.usage_view ++ rollback.usage_rollback ++ rollback.usage_recover ++
    \\  hostgraph probe [--json]
    \\  hostgraph --version | version
    \\
;

pub fn main(init: std.process.Init.Minimal) u8 {
    sys.setSignal(sys.SIGCHLD, sys.SIG_DFL) catch {}; // ignored, no child could be waited for
    const args = init.args.vector;
    const envp: [*:null]const ?[*:0]const u8 = init.environ.block.slice.ptr;
    @import("net/tools.zig").setPath(envp);
    const gpa = std.heap.smp_allocator;

    if (args.len < 2) {
        _ = sys.write(2, usage) catch {};
        return 2;
    }
    const cmd = std.mem.span(args[1]);
    const rest = args[2..];
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        _ = sys.write(1, @import("version.zig").line ++ "\n") catch {};
        return 0;
    }
    if (std.mem.eql(u8, cmd, "probe")) {
        var p = probe.Probe{};
        probe.run(&p);
        if (rest.len > 0 and std.mem.eql(u8, std.mem.span(rest[0]), "--json")) {
            var buf: std.ArrayList(u8) = .empty;
            var w = json.W{ .buf = &buf, .gpa = gpa };
            probe.writeJson(&p, &w) catch return 1;
            buf.append(gpa, '\n') catch return 1;
            _ = sys.write(1, buf.items) catch {};
        } else probe.printHuman(&p);
        return 0;
    }
    // A `--test-*` option before `--` (after it: the session's command)
    // is a test hook: refused (exit 2) by a build without them, whatever
    // command would parse it (src/testhooks.zig lists them).
    for (rest) |r| {
        const x = std.mem.span(r);
        if (std.mem.eql(u8, x, "--")) break;
        if (@import("testhooks.zig").isOption(x)) @import("testhooks.zig").check(x);
    }
    if (std.mem.eql(u8, cmd, "trace")) return supervise.main(gpa, .trace, rest, envp);
    if (std.mem.eql(u8, cmd, "begin")) return supervise.main(gpa, .shell, rest, envp);
    if (std.mem.eql(u8, cmd, "try")) return supervise.mainTry(gpa, rest, envp);
    if (std.mem.eql(u8, cmd, "_watch")) {
        if (rest.len != 1) return 2;
        return @import("try/watch.zig").main(gpa, std.mem.span(rest[0]));
    }
    if (std.mem.eql(u8, cmd, "confirm")) return @import("cmd/confirm.zig").main(gpa, rest);
    if (std.mem.eql(u8, cmd, "checkpoint")) return client.checkpoint(gpa, rest);
    if (std.mem.eql(u8, cmd, "end")) return client.end();
    if (std.mem.eql(u8, cmd, "_step")) return client.step(gpa, rest);
    if (std.mem.eql(u8, cmd, "_risk-zone") or std.mem.eql(u8, cmd, "_crypttab")) @import("testhooks.zig").check(cmd);
    if (std.mem.eql(u8, cmd, "_risk-zone")) return @import("risk/zone.zig").debugMain(gpa, rest);
    // Test only: R5's passphrase check on a crypttab FILE (absent: none)
    // and a kernel command line (test/e2e/scenarios/rb-crypttab.sh).
    if (std.mem.eql(u8, cmd, "_crypttab")) return @import("cmd/rollback.zig").crypttabMain(gpa, rest);
    if (std.mem.eql(u8, cmd, "list")) return view.list(gpa, rest, envp);
    if (std.mem.eql(u8, cmd, "show")) return view.show(gpa, rest, envp);
    if (std.mem.eql(u8, cmd, "blame")) return view.blame(gpa, rest, envp);
    if (std.mem.eql(u8, cmd, "rollback")) return rollback.main(gpa, rest, envp);
    if (std.mem.eql(u8, cmd, "recover")) {
        // `recover --armed`: try's backstop (hostgraph-try.service).
        if (rest.len == 1 and std.mem.eql(u8, std.mem.span(rest[0]), "--armed")) return @import("try/backstop.zig").main(gpa);
        return rollback.recover(gpa, rest, envp);
    }
    _ = sys.write(2, usage) catch {};
    return 2;
}
