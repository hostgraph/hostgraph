//! The backstop (phase 3 step 5): `hostgraph recover --armed`, run by
//! hostgraph-try.service every 30 s while a marker is armed. For every
//! armed marker whose watcher is not active it restarts the watcher; the
//! new watcher carries on from try.jsonl (the clock, its deadline, an
//! expiry). If the restart fails, an expired marker is rolled back here;
//! one not yet expired is reported (journal, wall) and tried again at the
//! next run. With nothing armed it stops its own timer (a stop a crash
//! skipped). Markers of an earlier boot are the boot units' (they roll
//! them back at boot), never acted on here.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const arm = @import("arm.zig");
const record = @import("record.zig");
const decision = @import("decision.zig");
const arming = @import("arming.zig");
const units = @import("units.zig");
const watch = @import("watch.zig");
const tools = @import("../net/tools.zig");
const rollback_cmd = @import("../cmd/rollback.zig");

fn systemctl(a: std.mem.Allocator, args: []const []const u8) u8 {
    var ob: [1024]u8 = undefined;
    const r = tools.run(a, "systemctl", args, &ob, false) catch return 127;
    return r.status;
}

fn wall(a: std.mem.Allocator, msg: []const u8) void {
    sys.stderrPrint("{s}\n", .{msg});
    var ob: [256]u8 = undefined;
    _ = tools.run(a, "wall", &.{msg}, &ob, false) catch {};
}

fn startWatcher(a: std.mem.Allocator, m: arm.Marker, netns: []const u8) bool {
    _ = systemctl(a, &.{ "reset-failed", m.unit });
    const argv = units.watcherArgv(a, .{ .unit = m.unit, .exe = rollback_cmd.COPY, .txid = m.tx, .netns_path = netns }) catch return false;
    var ob: [2048]u8 = undefined;
    const r = tools.run(a, "systemd-run", argv[1..], &ob, true) catch return false;
    if (r.status != 0) sys.stderrPrint("hostgraph: backstop: systemd-run {s}: exit {d}: {s}\n", .{ m.unit, r.status, std.mem.trimEnd(u8, r.out, "\n") });
    return r.status == 0;
}

fn watchers(a: std.mem.Allocator, txdir: []const u8) u32 {
    const recs = record.readAll(a, txdir) catch return 0;
    return watch.replay(recs).watchers;
}

pub fn main(gpa: std.mem.Allocator) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ids: []const []const u8 = arm.list(a, arm.ARMED_DIR) catch &.{};
    if (ids.len == 0) {
        // Nothing armed: the timer goes (a stop a crash skipped).
        _ = systemctl(a, &.{ "stop", "--no-block", units.TIMER });
        return 0;
    }
    var bb: [64]u8 = undefined;
    const boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    var rc: u8 = 0;
    for (ids) |id| {
        const m = arm.read(a, arm.ARMED_DIR, id) catch {
            sys.stderrPrint("hostgraph: backstop: {s}/{s}: unreadable marker (errno {d}); left for a person\n", .{ arm.ARMED_DIR, id, sys.last_errno });
            rc = 1;
            continue;
        };
        if (!std.mem.eql(u8, m.boot, boot)) {
            sys.stderrPrint("hostgraph: backstop: {s} was armed in another boot: the boot units roll it back (hostgraph recover)\n", .{watch.shortId(id)});
            continue;
        }
        if (systemctl(a, &.{ "is-active", "--quiet", m.unit }) == 0) continue;
        const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ m.state_dir, m.tx }) catch continue;
        const st = watch.replay(record.readAll(a, txdir) catch &.{});
        const decided = decision.follow(a, txdir);
        if (decided) |d| if (d.kind == .confirmed) {
            _ = arming.followConfirmed(a, m.tx, txdir, d, "backstop");
            continue;
        };
        if (st.ended) |e| {
            // Ended, the marker left behind: confirm or the rollback
            // removes it; a crash between may not have.
            if (!std.mem.eql(u8, e, "confirmed")) _ = arm.remove(a, arm.ARMED_DIR, id) catch {};
            continue;
        }
        const before = watchers(a, txdir);
        var started = startWatcher(a, m, m.netns);
        // A namespace by /proc/PID (a supervisor that is gone) cannot be
        // joined: the watcher then runs in the host's, and keeps the clock.
        if (!started and std.mem.startsWith(u8, m.netns, "/proc/")) started = startWatcher(a, m, "");
        if (started) {
            var k: u32 = 0;
            while (k < 100) : (k += 1) {
                if (watchers(a, txdir) > before) break;
                var pf = [0]sys.pollfd{};
                _ = sys.poll(&pf, 100) catch {};
            }
            if (watchers(a, txdir) > before) {
                sys.stderrPrint("hostgraph: backstop: restarted the watcher of {s} ({s})\n", .{ watch.shortId(id), m.unit });
                continue;
            }
        }
        // The watcher does not start. Past the deadline: the rollback here.
        const expired = decided != null or st.expired or if (st.clock.deadline()) |d| watch.bootNs() >= d else false;
        if (expired) {
            // The decision first (decision.zig); a confirm that took it is followed.
            var reason: [*:0]const u8 = "expired";
            switch (decision.take(a, txdir, .expired, "backstop") catch {
                sys.stderrPrint("hostgraph: backstop: cannot write {s}/" ++ decision.NAME ++ " (errno {d}); the next run\n", .{ txdir, sys.last_errno });
                rc = 1;
                continue;
            }) {
                .won => {},
                .lost => |d| switch (d.kind) {
                    .confirmed => {
                        _ = arming.followConfirmed(a, m.tx, txdir, d, "backstop");
                        continue;
                    },
                    // A person's rollback: theirs while it runs.
                    .requested => {
                        if (decision.deciderAlive(d)) continue;
                        reason = "requested";
                    },
                    .check_failed => reason = "check-failed",
                    .expired => {},
                },
            }
            wall(a, std.fmt.allocPrint(a, "hostgraph: the watcher of {s} does not start: the backstop rolls it back", .{watch.shortId(id)}) catch "hostgraph: backstop: rolling back");
            if (!st.expired and reason[0] == 'e') _ = record.append(a, txdir, .expired, null, true) catch {};
            var eb: [4096]u8 = undefined;
            const exe = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &eb) catch continue;
            const exe_z = a.dupeSentinel(u8, exe, 0) catch continue;
            const sd = a.dupeSentinel(u8, m.state_dir, 0) catch continue;
            const tx = a.dupeSentinel(u8, m.tx, 0) catch continue;
            const argv = [_:null]?[*:0]const u8{ exe_z.ptr, "rollback", "--state-dir", sd.ptr, tx.ptr, "--unattended", reason };
            const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C" };
            const code = sys.runWait(&argv, &envp) catch 127;
            switch (code) {
                0, 3, 4 => {
                    const f = record.Fields.init(a);
                    f.w.fieldInt("exit_code", code) catch {};
                    f.w.fieldStr("by", "backstop") catch {};
                    _ = record.append(a, txdir, .rolled_back, f, true) catch {};
                    _ = arm.remove(a, arm.ARMED_DIR, id) catch {};
                },
                // Deferred (another rollback runs, a supervisor that
                // survived SIGKILL): wall says why; the next run retries.
                5 => {
                    wall(a, std.fmt.allocPrint(a, "hostgraph: the rollback of {s} is deferred ({s}); the backstop retries in 30 s", .{ watch.shortId(id), watch.deferredWhy(a, txdir) }) catch "hostgraph: backstop: deferred");
                    rc = 1;
                },
                // Failed: the next run.
                else => rc = 1,
            }
        } else {
            wall(a, std.fmt.allocPrint(a, "hostgraph: the watcher of {s} does not start; the backstop tries again in 30 s", .{watch.shortId(id)}) catch "hostgraph: backstop: no watcher");
            rc = 1;
        }
    }
    const left: []const []const u8 = arm.list(a, arm.ARMED_DIR) catch &.{};
    if (left.len == 0) _ = systemctl(a, &.{ "stop", "--no-block", units.TIMER });
    return rc;
}

test {
    std.testing.refAllDecls(@This());
}
